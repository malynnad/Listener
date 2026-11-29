import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/config.dart';
import '../../core/format.dart';
import '../../core/json_store.dart';
import '../../core/media_store.dart';

/// B 站音轨下载器。
///
/// DASH 音频是分片 MP4（`.m4s`）。桌面端若本机有 ffmpeg 就无损转封装成 `.m4a`，
/// 没有则直接改名保存：分片 MP4 的音频在 mpv / ExoPlayer / VLC 中一般可直接播放，
/// 但部分系统播放器可能不识别。Android 端不内置 ffmpeg（体积成本过高），统一走后者。
class BiliDownloader {
  BiliDownloader({Dio? dio})
      : _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 15),
                receiveTimeout: Duration.zero,
                headers: const <String, String>{
                  ...AppConfig.biliMediaHeaders,
                  'Accept': '*/*',
                  'Accept-Language': 'zh-CN,zh;q=0.9',
                },
              ),
            );

  final Dio _dio;

  Future<Directory> targetDir() => AppPaths.downloadDir();

  /// [onProgress] 参数为 0~1，总长度未知时传 -1。
  ///
  /// [backupUrls] 是同一档音源的其他 CDN；[url] 403 时依次再试。
  /// [duration] 只用来写进 MediaStore 的 DURATION 列——分片 MP4 的头部时长是 0，
  /// 不补这一列，系统音乐播放器看到的也是「未知时长」。
  Future<File> download({
    required String url,
    List<String> backupUrls = const <String>[],
    required String baseName,
    String? qualityLabel,
    Duration? duration,
    void Function(double progress)? onProgress,
  }) async {
    final String safeBase = sanitizeFileName(baseName);
    final List<String> candidates = <String>[
      url,
      for (final String backup in backupUrls)
        if (backup.isNotEmpty && backup != url) backup,
    ];

    BiliDownloadException? lastError;
    for (int i = 0; i < candidates.length; i++) {
      try {
        final File file = await _fetchOne(
          url: candidates[i],
          safeBase: safeBase,
          duration: duration,
          onProgress: onProgress,
        );
        return file;
      } on BiliDownloadException catch (error) {
        // 只有「这个地址拿不到」才值得换下一个 CDN；
        // 存不进媒体库是本地问题，换几个地址都一样。
        lastError = error;
        if (!error.retryable) rethrow;
        onProgress?.call(0);
      }
    }
    throw lastError ?? const BiliDownloadException('下载失败', retryable: true);
  }

  Future<File> _fetchOne({
    required String url,
    required String safeBase,
    Duration? duration,
    void Function(double progress)? onProgress,
  }) async {
    if (Platform.isAndroid) {
      return _downloadViaMediaStore(
        url: url,
        baseName: safeBase,
        name: '$safeBase.m4a',
        duration: duration,
        onProgress: onProgress,
      );
    }

    final Directory dir = await targetDir();
    final File outFile = _dedupe(dir, safeBase);
    final File tempFile = File('${outFile.path}.part');

    await _downloadTo(url, tempFile.path, onProgress);
    final String? invalid = _sniffInvalid(tempFile);
    if (invalid != null) {
      await _delete(tempFile);
      throw BiliDownloadException(invalid, retryable: true);
    }

    final bool remuxed = await _tryRemux(tempFile, outFile);
    if (remuxed) {
      await _delete(tempFile);
      onProgress?.call(1);
      return outFile;
    }
    await tempFile.rename(outFile.path);
    onProgress?.call(1);
    return outFile;
  }

  /// Android：先落到缓存目录，再交给 MediaStore 写入公共 `Music/Listener`。
  ///
  /// 分区存储下不能直接写公共目录，所以必须两段式：临时文件 → 系统媒体库。
  /// 通道不可用时退回应用私有目录，保证文件不丢。
  Future<File> _downloadViaMediaStore({
    required String url,
    required String baseName,
    required String name,
    Duration? duration,
    void Function(double progress)? onProgress,
  }) async {
    final Directory tmpDir = await getTemporaryDirectory();
    final File temp = File(
      p.join(tmpDir.path, 'bili_${DateTime.now().microsecondsSinceEpoch}.m4a'),
    );
    try {
      await _downloadTo(url, temp.path, onProgress);
      final String? invalid = _sniffInvalid(temp);
      if (invalid != null) {
        throw BiliDownloadException(invalid, retryable: true);
      }
      final String? saved = await MediaSaver.saveAudio(
        path: temp.path,
        name: name,
        durationMs: duration?.inMilliseconds,
      );
      if (saved != null) {
        onProgress?.call(1);
        return File(saved);
      }
      // 走到这里说明 MediaStore 与直写公共目录都失败了。保留文件优先，
      // 但把落点打出来——这种文件在文件管理器里看不到、卸载即丢。
      final Directory dir = await AppPaths.downloadDir();
      final File out = _dedupe(dir, baseName);
      await temp.copy(out.path);
      debugPrint('[BiliDownloader] 公共目录写入失败，已降级到私有目录：${out.path}');
      onProgress?.call(1);
      return out;
    } finally {
      await _delete(temp);
    }
  }

  /// 真正的网络抓取：把 Dio 的各类异常翻成能看懂、且知道要不要降档的错误。
  Future<void> _downloadTo(
    String url,
    String path,
    void Function(double progress)? onProgress,
  ) async {
    try {
      await _dio.download(
        url,
        path,
        options: Options(
          responseType: ResponseType.stream,
          headers: const <String, String>{
            ...AppConfig.biliMediaHeaders,
            'Accept': '*/*',
          },
        ),
        onReceiveProgress: (int received, int total) {
          if (onProgress == null) return;
          onProgress(total > 0 ? received / total : -1);
        },
      );
    } on DioException catch (error) {
      throw _translate(error);
    }
  }

  BiliDownloadException _translate(DioException error) {
    final int? status = error.response?.statusCode;
    if (status == 403 || status == 404 || status == 410) {
      // 这一档音源的直链失效 / 账号没这个权限。换下一档还能救。
      return BiliDownloadException(
        'HTTP $status（该音质不可用）',
        retryable: true,
        statusCode: status,
      );
    }
    if (status != null && status >= 500) {
      return BiliDownloadException('服务器错误 HTTP $status', retryable: true,
          statusCode: status);
    }
    if (status != null) {
      return BiliDownloadException('HTTP $status', retryable: true,
          statusCode: status);
    }
    return switch (error.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout =>
        BiliDownloadException('连接超时', retryable: true),
      DioExceptionType.connectionError =>
        const BiliDownloadException('网络不可用', retryable: true),
      DioExceptionType.cancel =>
        const BiliDownloadException('下载已取消', retryable: false),
      _ => BiliDownloadException(error.message ?? '下载失败', retryable: true),
    };
  }

  /// 服务器用 200 回一个 JSON/HTML 错误页时，文件是「下下来了」但不能播。
  String? _sniffInvalid(File file) {
    try {
      if (!file.existsSync()) return '下载内容为空，音源链接可能已过期';
      final int length = file.lengthSync();
      if (length == 0) return '下载内容为空，音源链接可能已过期';
      final RandomAccessFile raf = file.openSync();
      final List<int> head = raf.readSync(48);
      raf.closeSync();
      final String text =
          String.fromCharCodes(head).replaceFirst(RegExp(r'^[\s\uFEFF]+'), '');
      if (text.startsWith('{') || text.startsWith('<')) {
        return '服务器返回的是错误页而不是音频';
      }
      if (length < 4096) return '音频文件过小，可能没下完';
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _delete(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 删临时文件失败不影响结果。
    }
  }

  File _dedupe(Directory dir, String baseName) {
    File candidate = File(p.join(dir.path, '$baseName.m4a'));
    int index = 1;
    while (candidate.existsSync()) {
      candidate = File(p.join(dir.path, '$baseName ($index).m4a'));
      index++;
    }
    return candidate;
  }

  /// 桌面端调用系统 ffmpeg 做 `-c copy` 转封装；失败返回 false 由调用方降级。
  Future<bool> _tryRemux(File input, File output) async {
    if (Platform.isAndroid || Platform.isIOS) return false;
    try {
      final ProcessResult result = await Process.run(
        'ffmpeg',
        <String>[
          '-hide_banner',
          '-loglevel',
          'error',
          '-y',
          '-i',
          input.path,
          '-vn',
          '-c:a',
          'copy',
          output.path,
        ],
      );
      if (result.exitCode != 0) return false;
      return await output.exists() && await output.length() > 0;
    } catch (_) {
      // 没装 ffmpeg：走改名兜底。
      return false;
    }
  }
}

class BiliDownloadException implements Exception {
  const BiliDownloadException(
    this.message, {
    this.retryable = false,
    this.statusCode,
  });

  final String message;

  /// true 表示「这个地址/这一档拿不到」，换下一个候选还有机会。
  final bool retryable;

  final int? statusCode;

  @override
  String toString() => message;
}
