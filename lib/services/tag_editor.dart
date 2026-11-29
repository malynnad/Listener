import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../core/json_store.dart';
import '../models/track.dart';

/// 标签写回结果。
enum TagWriteStatus {
  /// 已写入文件，且重新读取校验一致。
  written,

  /// 文件容器里没有可写的标签块（例如裸 mp3，既无 ID3v2 也无 ID3v1）。
  /// 这类文件只能保留在应用内覆盖层。
  unsupported,

  /// 没有写权限（Android 分区存储下改别的应用创建的媒体文件会这样）。
  noPermission,

  /// 文件不存在或已被移走。
  missing,

  /// 写入过程抛异常，原因见 message。
  failed,
}

class TagWriteResult {
  const TagWriteResult(
    this.status, {
    this.message,
    this.coverWritten = false,
    this.backupPath,
    this.rolledBack = false,
  });

  final TagWriteStatus status;
  final String? message;

  /// 封面是否真的进了文件。只在这次请求了写封面时才有意义；
  /// 与 [status] 分开是因为文本写成功、封面却可能单独失败。
  final bool coverWritten;

  /// 写入前的原文件备份路径（应用私有目录）。
  final String? backupPath;

  /// 写坏之后是否已用备份把文件还原。
  ///
  /// 这个字段存在的意义：只要它是 true，用户手上的文件一定还是原来那份，
  /// 界面可以放心地说「没有改动」，而不是让人担心歌被写坏了。
  final bool rolledBack;

  bool get ok => status == TagWriteStatus.written;
}

/// 一次标签编辑对用户可见的结果。
class TagEditOutcome {
  const TagEditOutcome({
    required this.written,
    required this.message,
    this.track,
    this.needsPermission = false,
  });

  /// true 表示改动已写进音频文件本身，外部播放器也能看到。
  final bool written;

  /// 直接在界面上提示的文案，已包含失败原因。
  final String message;

  /// 编辑后的曲目。本地曲目改名成功时，这里的 id / uri 已经是新路径；
  /// 没改名或写入失败时为 null。
  final Track? track;

  /// 失败原因是缺「所有文件访问权限」——界面该给一个「去授权」的按钮，
  /// 而不是只说一句「写入失败」让用户干瞪眼。
  final bool needsPermission;
}

/// 起一个 isolate 去写标签。
///
/// 单独抽成同步顶层函数的理由：`Isolate.run` 的闭包会连带复制它所在的整个
/// 变量表，而调用它的 `TagEditor.write` 是 async 方法——栈帧里的 Future
/// 不可发送，个别情况下会直接抛 `object is unsendable`。
Future<String> _runWrite(
  String path,
  String? title,
  String? artist,
  String? album,
  int? year,
  int? trackNumber,
  String? lyrics,
  String? coverPath,
) {
  return Isolate.run(
    () => TagEditor._writeSync(
      path,
      title,
      artist,
      album,
      year,
      trackNumber,
      lyrics,
      coverPath,
    ),
  );
}

/// 把歌名/歌手/专辑/年份/歌词/封面写回本地音频文件。
///
/// 用 `updateMetadata` 而不是 `replaceMetadata`：前者先读出完整标签（连封面
/// 一起）再改指定字段，后者会按库里认识的结构重建，不认识的自定义字段会丢。
///
/// **写入前一定先备份**。即便用了 `updateMetadata`，底层 writer 最终仍是
/// 重建标签块——`Mp4Writer` 只保留 ©nam/©ART/©alb/©gen/©day/©lyr/covr/
/// trkn/disk，作曲（©wrt）、注释（©cmt）、专辑艺人（aART）等不在列表里的
/// atom 会被丢弃。备份是这种损失的唯一兜底。
///
/// **写完必须校验，校验不过必须还原**。用户的原话是「修改歌名后文件也无法
/// 读取」，这类事故一旦发生就没法从界面补救——文件是用户的，不能冒这个险。
class TagEditor {
  const TagEditor._();

  /// 备份保留份数。m4a 通常 5~10 MB，12 份约 100 MB 量级，够回滚又不至于
  /// 把手机塞满。
  static const int _maxBackups = 12;

  static Future<TagWriteResult> write(
    String path, {
    String? title,
    String? artist,
    String? album,
    int? year,
    int? trackNumber,
    String? lyrics,
    String? coverPath,
  }) async {
    final bool wantText = title != null ||
        artist != null ||
        album != null ||
        year != null ||
        trackNumber != null ||
        lyrics != null;
    if (!wantText && coverPath == null) {
      return const TagWriteResult(TagWriteStatus.written, coverWritten: true);
    }
    final File file = File(path);
    if (!await file.exists()) {
      return const TagWriteResult(TagWriteStatus.missing, message: '文件不存在');
    }

    final int sizeBefore = await file.length();
    final String? backup = await _backup(path);
    try {
      // 同步 IO 放 isolate：FLAC/APE 要重写整个标签块，大文件能到几百毫秒；
      // 嵌入封面还要把图片整个读进来，放主线程会掉帧。
      final String raw = await _runWrite(
        path,
        title,
        artist,
        album,
        year,
        trackNumber,
        lyrics,
        coverPath,
      );
      // 返回码格式：`<kind>` 或 `<kind>|<说明>`。异常说明必须带出来，
      // 否则「写入失败」这四个字对用户没有任何可操作性。
      final int bar = raw.indexOf('|');
      final String code = bar < 0 ? raw : raw.substring(0, bar);
      final String? detail = bar < 0 ? null : raw.substring(bar + 1);
      return switch (code) {
        'ok' => TagWriteResult(
            TagWriteStatus.written,
            // 没请求写封面时也算「封面这一项没问题」，避免调用方误判。
            coverWritten: true,
            backupPath: backup,
          ),
        'text_ok' => TagWriteResult(
            TagWriteStatus.written,
            coverWritten: false,
            backupPath: backup,
            message: '标签已写入，但这张图没能嵌进文件',
          ),
        'cover_ok' => TagWriteResult(
            TagWriteStatus.unsupported,
            coverWritten: true,
            backupPath: backup,
            message: '封面已嵌入，但文本标签没能写入',
          ),
        'cover_broken' => TagWriteResult(
            TagWriteStatus.unsupported,
            backupPath: backup,
            message: '封面图片读取失败',
          ),
        'cover_fail' => TagWriteResult(
            TagWriteStatus.unsupported,
            backupPath: backup,
            message: '封面没能嵌入文件',
          ),
        'unsupported' => TagWriteResult(
            TagWriteStatus.unsupported,
            message: '该文件没有可写入的标签块',
            backupPath: backup,
          ),
        'noperm' => TagWriteResult(
            TagWriteStatus.noPermission,
            message: detail ?? '没有写入权限',
            backupPath: backup,
          ),
        'missing' => const TagWriteResult(TagWriteStatus.missing),
        'broken' => TagWriteResult(
            TagWriteStatus.failed,
            message: detail ?? '写入后文件校验不通过',
            backupPath: backup,
            rolledBack: await _restore(backup, path),
          ),
        _ => TagWriteResult(
            TagWriteStatus.failed,
            backupPath: backup,
            message: detail ?? '写入失败',
          ),
      };
    } on FileSystemException catch (e) {
      return TagWriteResult(
        TagWriteStatus.noPermission,
        message: e.osError?.message ?? '没有写入权限',
        backupPath: backup,
      );
    } catch (e) {
      return TagWriteResult(
        TagWriteStatus.failed,
        message: e.toString(),
        backupPath: backup,
      );
    } finally {
      // 文件被写得明显变小（丢掉 mdat / 只剩标签）时，宁可报失败也要还原。
      // 正常写标签只会在几百字节到一张封面之间波动。
      if (sizeBefore > 64 * 1024) {
        final int? sizeAfter = await _safeLength(file);
        if (sizeAfter != null && sizeAfter < sizeBefore * 0.5) {
          await _restore(backup, path);
        }
      }
    }
  }

  static Future<int?> _safeLength(File file) async {
    try {
      return await file.length();
    } catch (_) {
      return null;
    }
  }

  /// 用备份覆盖回去。返回是否成功。
  static Future<bool> _restore(String? backup, String path) async {
    if (backup == null) return false;
    try {
      final File src = File(backup);
      if (!await src.exists()) return false;
      await src.copy(path);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 返回码而不是对象：跨 isolate 传结构体虽然可行，但字符串最不容易出岔子。
  ///
  /// - `ok`           全部写成功（没请求的项算成功）
  /// - `text_ok`      文本写成功，封面没进去
  /// - `cover_ok`     封面进去了，文本没写成功
  /// - `cover_broken` 封面图读不出来 / 格式不认识
  /// - `unsupported`  文本没写成功
  /// - `broken`       写完回读不一致或文件结构异常，调用方要还原备份
  static String _writeSync(
    String path,
    String? title,
    String? artist,
    String? album,
    int? year,
    int? trackNumber,
    String? lyrics,
    String? coverPath,
  ) {
    final File file = File(path);

    Uint8List? coverBytes;
    String? coverMime;
    if (coverPath != null) {
      try {
        coverBytes = File(coverPath).readAsBytesSync();
        coverMime = _sniffImage(coverBytes);
      } catch (_) {
        return 'cover_broken';
      }
      // 库的 MP4 writer 只认 jpeg/png；其它格式写进去会被静默丢掉，
      // 与其假装成功，不如直接告诉用户没成。
      if (coverMime == null) return 'cover_broken';
    }

    final bool wantText = title != null ||
        artist != null ||
        album != null ||
        year != null ||
        trackNumber != null ||
        lyrics != null;
    final bool wantCover = coverBytes != null;

    try {
      updateMetadata(file, (metadata) {
        // setTitle/setArtist/setAlbum 会按实际容器类型分发到对应字段
        // （Mp3 写 songName/leadPerformer，MP4 写 ©nam/©ART 等），
        // 直接改字段名只对某一种格式有效。
        if (title != null) {
          metadata.setTitle(title.trim().isEmpty ? null : title.trim());
        }
        if (artist != null) {
          metadata.setArtist(artist.trim().isEmpty ? null : artist.trim());
        }
        if (album != null) {
          metadata.setAlbum(album.trim().isEmpty ? null : album.trim());
        }
        if (year != null) {
          final int value = year;
          metadata.setYear(value <= 0 ? null : DateTime(value));
        }
        if (trackNumber != null) {
          final int value = trackNumber;
          metadata.setTrackNumber(value <= 0 ? null : value);
        }
        if (lyrics != null) {
          metadata.setLyrics(lyrics.trim().isEmpty ? null : lyrics);
        }
        if (coverBytes != null) {
          _setPicture(
            metadata,
            Picture(coverBytes, coverMime!, PictureType.coverFront),
          );
        }
      });
    } on FileSystemException catch (error) {
      // 最常见的一种：文件是别的应用创建的，分区存储下只有读权限。
      // 直接退化成「写入失败」会让用户完全不知道该去开「所有文件访问权限」。
      return 'noperm|${error.osError?.message ?? error.message}';
    } catch (error) {
      return 'fail|$error';
    }

    // 库在没有 writer 匹配时会静默跳过写入，必须读回来确认，
    // 否则用户会看到「保存成功」但标签根本没变。
    bool textOk = true;
    bool coverOk = true;
    try {
      final AudioMetadata after = readMetadata(file, getImage: wantCover);
      if (title != null) {
        final String expect = title.trim();
        final String actual = (after.title ?? '').trim();
        if (expect.isNotEmpty && actual != expect) textOk = false;
      }
      if (artist != null) {
        final String expect = artist.trim();
        final String actual = (after.artist ?? '').trim();
        if (expect.isNotEmpty && actual != expect) textOk = false;
      }
      if (album != null) {
        final String expect = album.trim();
        final String actual = (after.album ?? '').trim();
        if (expect.isNotEmpty && actual != expect) textOk = false;
      }
      if (year != null) {
        final int expectYear = year;
        if (expectYear > 0) {
          // 各容器的年份精度不同（有些只存年份、有些存完整日期），只比年份。
          final int? actual = after.year?.year;
          if (actual != null && actual > 0 && actual != expectYear) {
            textOk = false;
          }
        }
      }
      if (trackNumber != null) {
        final int expectNo = trackNumber;
        if (expectNo > 0) {
          final int? actual = after.trackNumber;
          if (actual != null && actual != expectNo) textOk = false;
        }
      }
      if (wantCover) {
        // 同一个 isolate 里的同一个文件：长度一致就可以确认是这张图。
        coverOk = after.pictures
            .any((Picture pic) => pic.bytes.length == coverBytes!.length);
      }
    } catch (error) {
      // 写进去了却读不回来，说明文件已经被写坏——这是最该报错并还原的情况。
      return 'broken|写入后回读失败：$error';
    }

    if (wantCover && !coverOk) {
      return wantText && textOk ? 'text_ok' : 'cover_fail';
    }
    if (wantText && !textOk) {
      return wantCover && coverOk ? 'cover_ok' : 'unsupported';
    }
    return 'ok';
  }

  /// 按容器把封面塞进对应的结构。
  ///
  /// 参数声明成 Object 是因为包的 barrel 文件没有导出 `ParserTag`；
  /// 这里靠运行时类型判断，效果一样。
  static void _setPicture(Object metadata, Picture picture) {
    if (metadata is Mp4Metadata) {
      metadata.picture = picture;
    } else if (metadata is Mp3Metadata) {
      metadata.pictures = <Picture>[picture];
    } else if (metadata is VorbisMetadata) {
      metadata.pictures = <Picture>[picture];
    } else if (metadata is ApeMetadata) {
      metadata.pictures = <Picture>[picture];
    } else if (metadata is RiffMetadata) {
      metadata.pictures = <Picture>[picture];
    }
  }

  /// 按文件头判断图片格式。
  ///
  /// 不看扩展名：iTunes 给的图有时叫 `.m4a.jpg` 之外的名字，甚至没有扩展名，
  /// 而且把 png 标成 jpeg 会被 MP4 writer 原样写进去，播放器直接不认。
  static String? _sniffImage(Uint8List bytes) {
    if (bytes.length < 12) return null;
    // JPEG: FF D8 FF
    if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) {
      return 'image/jpeg';
    }
    // PNG: 89 50 4E 47 0D 0A 1A 0A
    if (bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return 'image/png';
    }
    return null;
  }

  /// 备份原文件到应用私有目录。
  ///
  /// 失败不阻断写入：备份是兜底手段，不能因为它把正常保存也拦下来。
  static Future<String?> _backup(String path) async {
    try {
      final Directory dir = await AppPaths.tagBackupDir();
      final File src = File(path);
      if (!await src.exists()) return null;
      final String hash =
          md5.convert(utf8.encode(path)).toString().substring(0, 16);
      final String stamp = DateTime.now().millisecondsSinceEpoch.toString();
      final File dest =
          File(p.join(dir.path, '$hash' '_$stamp${p.extension(path)}'));
      await src.copy(dest.path);
      await _prune(dir);
      return dest.path;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _prune(Directory dir) async {
    try {
      final List<File> files = <File>[];
      await for (final FileSystemEntity entity in dir.list()) {
        if (entity is File) files.add(entity);
      }
      if (files.length <= _maxBackups) return;
      files.sort(
        (File a, File b) => a.statSync().modified.compareTo(b.statSync().modified),
      );
      for (final File file in files.take(files.length - _maxBackups)) {
        try {
          await file.delete();
        } catch (_) {
          // 删不掉就留着，下次再清。
        }
      }
    } catch (_) {
      // 修剪失败不影响写入。
    }
  }
}
