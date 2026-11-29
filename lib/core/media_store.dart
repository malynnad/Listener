import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// 把下载好的音频放进系统媒体库。
///
/// Android 10+ 的分区存储不允许应用直接往 `/storage/emulated/0/Music` 写文件，
/// 必须经 MediaStore 申请记录再写入（Kotlin 侧实现），否则一律 Permission denied。
/// 桌面端不需要通道，直接落到 `~/Music/Listener`。
class MediaSaver {
  MediaSaver._();

  static const MethodChannel _channel = MethodChannel('listener/media');

  /// 保存成功返回文件绝对路径；失败返回 null，由调用方决定降级策略。
  ///
  /// [durationMs] 会写进 MediaStore 的 DURATION 列。B 站 DASH 是分片 MP4，
  /// 头部 `mvhd` 的时长是 0，不补这一列，系统音乐播放器看到的是「未知时长」。
  static Future<String?> saveAudio({
    required String path,
    required String name,
    int? durationMs,
  }) async {
    if (!Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<String>(
        'saveAudio',
        <String, Object>{
          'path': path,
          'name': name,
          if (durationMs != null && durationMs > 0) 'durationMs': durationMs,
        },
      );
    } on PlatformException catch (error) {
      // 不能静默返回 null：调用方会据此降级到应用私有目录，用户就找不到歌了。
      // 打出 Android 侧的真实原因（例如 ColorOS 的 Read-only file system）方便定位。
      debugPrint('[MediaSaver] saveAudio 失败：${error.code} ${error.message}');
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 文件是否落在公共 `Music/Listener`（而不是应用私有目录）。
  ///
  /// 下载器在 MediaStore 与直写都失败时会退回 `Android/data/.../downloads`，
  /// 那种文件在文件管理器里看不到、卸载即丢，所以提示必须如实区分。
  static bool isInPublicMusic(String path) =>
      path.replaceAll(r'\', '/').contains('/Music/Listener/');

  /// 用系统解码器问一下文件时长。
  ///
  /// B 站下载的分片 MP4 时长写在 `sidx` / 片段头里，Dart 侧的读取器只认
  /// `mvhd`，拿到的是 0；系统这一层（MediaMetadataRetriever）能算出来。
  /// 拿不到返回 null，调用方保留原值。
  static Future<Duration?> probeDuration(String path) async {
    if (!Platform.isAndroid) return null;
    try {
      final int? ms = await _channel.invokeMethod<int>(
        'probeDuration',
        <String, String>{'path': path},
      );
      if (ms == null || ms <= 0) return null;
      return Duration(milliseconds: ms);
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 让系统媒体库重新扫一个文件（文件被重命名后调用）。
  ///
  /// 不做这件事，系统音乐和文件管理器会继续显示那条指向旧路径的记录，
  /// 用户看到的是「歌重名了但列表里还是原名 + 一条点不开的旧条目」。
  /// 失败无妨，下次系统扫描会自己纠正，所以不抛异常。
  static Future<void> scanFile(String path) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<bool>(
        'scanFile',
        <String, String>{'path': path},
      );
    } on PlatformException {
      // 刷新失败不影响文件本身，忽略。
    } on MissingPluginException {
      // 桌面端或测试环境没有这个通道。
    }
  }
}
