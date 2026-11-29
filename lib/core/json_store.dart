import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 轻量 JSON 文件存储。用于队列、收藏、音乐库索引这类结构化但不海量的数据。
///
/// 刻意不引入 SQLite：电台缓存与曲库索引在数万条量级下 JSON 足够，
/// 少一个原生依赖就少一类平台构建问题。
class JsonStore {
  /// [dir] 只给测试用：注入临时目录，避免依赖 path_provider 的平台通道。
  JsonStore(this.fileName, {Directory? dir}) : _cachedDir = dir;

  final String fileName;
  Directory? _cachedDir;

  Future<Directory> _dir() async {
    final Directory? cached = _cachedDir;
    if (cached != null) return cached;
    final Directory dir = await getApplicationSupportDirectory();
    final Directory target = Directory(p.join(dir.path, 'listener'));
    if (!await target.exists()) {
      await target.create(recursive: true);
    }
    _cachedDir = target;
    return target;
  }

  Future<File> file() async => File(p.join((await _dir()).path, fileName));

  /// 同一个文件的写入串成队列。
  ///
  /// 曲库、播放列表、覆盖层都会在多个异步回调里落盘（补图、补时长、改名、
  /// 下载完成重扫），两个 `writeAsString` 撞在一起时，后一个会把前一个
  /// 刚写了一半的文件截断——`jsonDecode` 解析失败，`read()` 返回空 Map，
  /// 用户看到的是「曲库突然全空 / 文件夹配置丢了」，而且没有任何报错。
  Future<void> _pending = Future<void>.value();

  Future<Map<String, dynamic>> read() async {
    try {
      final File f = await file();
      if (!await f.exists()) return <String, dynamic>{};
      final String raw = await f.readAsString();
      if (raw.trim().isEmpty) return <String, dynamic>{};
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return decoded;
      return <String, dynamic>{};
    } catch (_) {
      // 配置文件损坏时不能阻断启动。
      return <String, dynamic>{};
    }
  }

  /// 先写临时文件再改名，避免写到一半被杀进程留下半个 JSON。
  ///
  /// 改名在同一目录内是原子的（POSIX rename 语义），因此读到的永远是
  /// 「上一次完整的版本」或「这一次完整的版本」，不会是两者的拼接。
  Future<void> write(Map<String, dynamic> data) {
    final String payload = jsonEncode(data);
    final Future<void> next = _pending.then((_) => _writeAtomic(payload));
    // 单次失败不该让整个队列永久卡死：吞掉异常，只保证后续写入照常执行。
    _pending = next.catchError((Object _) {});
    return next;
  }

  Future<void> _writeAtomic(String payload) async {
    final File target = await file();
    final File temp = File('${target.path}.tmp');
    await temp.writeAsString(payload, flush: true);
    try {
      await temp.rename(target.path);
    } on FileSystemException {
      // 个别文件系统（部分 SMB / FUSE 挂载）不允许覆盖式 rename，
      // 退回到直接写，至少保证数据落下去。
      await target.writeAsString(payload, flush: true);
      try {
        await temp.delete();
      } catch (_) {
        // 临时文件删不掉不影响结果。
      }
    }
  }
}

/// 提供应用私有目录，供封面缓存、下载落盘使用。
class AppPaths {
  AppPaths._();

  static Future<Directory> supportDir() async {
    final Directory dir = await getApplicationSupportDirectory();
    final Directory target = Directory(p.join(dir.path, 'listener'));
    if (!await target.exists()) await target.create(recursive: true);
    return target;
  }

  static Future<Directory> coverCacheDir() async {
    final Directory target =
        Directory(p.join((await supportDir()).path, 'covers'));
    if (!await target.exists()) await target.create(recursive: true);
    return target;
  }

  /// 歌词缓存。按「曲目 id + 来源」落盘，命中就不再联网。
  static Future<Directory> lyricCacheDir() async {
    final Directory target =
        Directory(p.join((await supportDir()).path, 'lyrics'));
    if (!await target.exists()) await target.create(recursive: true);
    return target;
  }

  /// 改标签前的原文件备份。
  ///
  /// 写标签用的是「读出来 → 改 → 整个标签块重建写回」，库里不认识的字段
  /// （作曲、注释、专辑艺人等）会丢。备份放在应用私有目录，不污染用户的
  /// 音乐文件夹，也避免被扫描当成新曲目。
  static Future<Directory> tagBackupDir() async {
    final Directory target =
        Directory(p.join((await supportDir()).path, 'tag_backups'));
    if (!await target.exists()) await target.create(recursive: true);
    return target;
  }

  /// 下载落地点。
  ///
  /// 桌面端写 `~/Music/Listener`；Android 端真正的落地由 MediaStore 完成
  /// （见 [MediaSaver]），这里返回的仍是应用私有目录，只作为通道不可用时的兜底。
  static Future<Directory> downloadDir() async {
    if (Platform.isAndroid) {
      // Android 10+ 分区存储禁止直接写公共 Download，
      // 这里落在应用专属外部目录，无需任何存储权限。
      final Directory? ext = await getExternalStorageDirectory();
      final Directory base = ext ?? await supportDir();
      final Directory target = Directory(p.join(base.path, 'downloads'));
      if (!await target.exists()) await target.create(recursive: true);
      return target;
    }
    final String home = Platform.environment['HOME'] ?? '';
    final Directory target = Directory(
      home.isEmpty
          ? p.join((await supportDir()).path, 'downloads')
          : p.join(home, 'Music', 'Listener'),
    );
    if (!await target.exists()) await target.create(recursive: true);
    return target;
  }

  /// Android 外部存储根目录，例如 `/storage/emulated/0`。
  ///
  /// 直接从应用自己的外部目录（`.../emulated/0/Android/data/<包名>/files`）
  /// 截出 `/Android/` 之前的部分，比写死 `/storage/emulated/0` 稳：
  /// 多用户与分身空间下根目录会变，写死就扫不到任何东西。
  static Future<String?> externalRoot() async {
    if (!Platform.isAndroid) return null;
    try {
      final Directory? ext = await getExternalStorageDirectory();
      if (ext == null) return null;
      final int at = ext.path.indexOf('/Android/');
      if (at > 0) return ext.path.substring(0, at);
      final List<String> parts = p.split(ext.path);
      final int androidAt = parts.indexOf('Android');
      if (androidAt > 1) {
        return parts.take(androidAt).join('/');
      }
    } catch (_) {
      // 拿不到就由调用方退回兜底根目录。
    }
    return null;
  }
}
