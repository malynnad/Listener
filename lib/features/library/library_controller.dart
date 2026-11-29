import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:permission_handler/permission_handler.dart';

import '../../core/config.dart';
import '../../core/file_naming.dart';
import '../../core/json_store.dart';
import '../../core/media_store.dart';
import '../../models/track.dart';
import '../../services/cover_service.dart';
import '../../services/tag_editor.dart';
import '../../services/tag_override_store.dart';

/// 手动补封面的结果。
///
/// 三态而不是布尔：网络失败可以立刻再试，库里确实没有就别让用户白点。
enum CoverRefreshOutcome { found, notFound, failed }

/// 本地音乐库。
///
/// 扫描放在独立 isolate 里跑：机械硬盘上 5000 首曲目的标签读取约 3~6 秒，
/// 放主 isolate 会直接卡死界面。索引结果按路径缓存，重启不重复解析。
class LibraryController extends ChangeNotifier {
  LibraryController({
    JsonStore? store,
    TagOverrideStore? overrides,
    CoverService? covers,
    this.onCover,
    this.onTrackMoved,
    this.onLyricsWritten,
  })  : _store = store ?? JsonStore('library.json'),
        overrides = overrides ?? TagOverrideStore(),
        _covers = covers ?? CoverService() {
    unawaited(_init());
  }

  final JsonStore _store;

  /// 标签覆盖层。本地文件写回失败时（无标签块 / 无权限）改动落在这里，
  /// B 站与电台曲目也只有这一条路。
  final TagOverrideStore overrides;

  /// 补到封面后的回调：播放队列里的同一首歌也可能正显示着占位图，
  /// 由外层接给 PlayerController 更新。
  final void Function(String id, String artwork)? onCover;

  /// 曲目换了路径（重命名文件）后的回调。
  ///
  /// 曲目 id 就是绝对路径，改名等于换 id。播放列表、播放队列、歌词缓存各自
  /// 都按 id 存了副本或文件名，不通知它们就等于把这些引用全打断。
  /// 旧曲目一并给出：歌词缓存要按旧路径反算文件名才能搬。
  ///
  /// 返回 Future 是为了让顺序可控：先把歌词固定版本搬走，最后再动播放队列
  /// （队列一变会触发歌词重载，那时 pin 必须已经在新位置上）。
  final FutureOr<void> Function(Track before, Track after)? onTrackMoved;

  /// 歌词被写成同名 `.lrc` 之后的回调：歌词服务要清掉旧缓存重新读，
  /// 否则界面还停在「本地歌词：没有」。
  final FutureOr<void> Function(Track track)? onLyricsWritten;

  final CoverService _covers;

  /// 查过但确实没有封面的曲目 → 记录时间（毫秒）。
  ///
  /// 在线查询有速率限制（Apple 大约 20 次/分钟），不记下来每次启动都会重查，
  /// 库大了就很难看。但记录**必须会过期**：iTunes 的曲库在变，一次
  /// 冷启动时的空响应不该让这首永远显示占位图，所以 7 天后自动重试。
  final Map<String, int> _coverMiss = <String, int>{};

  static const int _coverMissTtlMs = 7 * 24 * 60 * 60 * 1000;

  bool _backfilling = false;
  bool _disposed = false;

  List<String> _folders = <String>[];
  List<String> _files = <String>[];

  /// 用户手动从媒体库移除过的曲目（按 id，本地曲目即文件路径）。
  ///
  /// 光从内存里删掉不够：只要目录还在，下一次扫描又会把它扫回来，
  /// 用户看到的是「删了又活了」。所以必须持久化，扫描完再过滤一遍。
  Set<String> _hidden = <String>{};

  /// 未套覆盖层的原始曲目。
  List<Track> _base = <Track>[];
  List<Track> _tracks = <Track>[];
  bool _scanning = false;
  String _query = '';
  String? _status;

  Future<void> _init() async {
    await overrides.load();
    await _loadCoverMiss();
    await load();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  /// 与 `lyrics/` 并列放在封面缓存目录里，避免污染用户可见目录。
  Future<File> _coverMissFile() async {
    final Directory dir = await AppPaths.coverCacheDir();
    return File(p.join(dir.path, '.miss.json'));
  }

  Future<void> _loadCoverMiss() async {
    try {
      final File file = await _coverMissFile();
      if (!await file.exists()) return;
      final dynamic data = jsonDecode(await file.readAsString());
      if (data is Map && data['v'] == _coverMissVersion) {
        final dynamic ids = data['ids'];
        if (ids is Map) {
          final int now = DateTime.now().millisecondsSinceEpoch;
          _coverMiss.clear();
          ids.forEach((dynamic key, dynamic value) {
            final int at = value is int ? value : 0;
            // 过期记录直接丢掉，让下次补图重新试。
            if (now - at <= _coverMissTtlMs) {
              _coverMiss[key.toString()] = at;
            }
          });
        }
      }
    } catch (_) {
      // 记录损坏不影响功能，最多多查几次。
    }
  }

  Future<void> _saveCoverMiss() async {
    try {
      final File file = await _coverMissFile();
      await file.writeAsString(
        jsonEncode(<String, Object>{
          'v': _coverMissVersion,
          'ids': _coverMiss,
        }),
        flush: true,
      );
    } catch (_) {
      // 写不进去就退化成每次启动重查，不影响正确性。
    }
  }

  static const int _coverMissVersion = 3;

  void _applyOverrides() {
    _tracks = <Track>[
      for (final Track track in _base) overrides.apply(track),
    ];
  }

  /// 补上读不出来的时长。
  ///
  /// B 站下载回来的是分片 MP4（`moof` + `mvex`），时长只写在 `sidx` 和片段头里，
  /// `mvhd` 是 0；`audio_metadata_reader` 只认 `mvhd`，于是列表里就是「----」。
  /// 系统解码器能顺着片段算出来，逐条问一遍即可。桌面端没有这个通道，直接跳过。
  Future<void> _fillMissingDurations() async {
    final List<Track> pending = <Track>[
      for (final Track track in _base)
        if (track.source == TrackSource.local &&
            (track.duration == null || track.duration == Duration.zero))
          track,
    ];
    if (pending.isEmpty) return;
    bool changed = false;
    for (final Track track in pending) {
      if (_disposed) return;
      final Duration? duration = await MediaSaver.probeDuration(track.uri);
      if (duration == null) continue;
      final int at = _base.indexWhere((Track item) => item.id == track.id);
      if (at < 0) continue;
      _base[at] = _base[at].copyWith(duration: duration);
      changed = true;
    }
    if (!changed) return;
    _applyOverrides();
    notifyListeners();
    await _persist();
  }

  /// 扫描根目录与逐个目录的读取结果。
  ///
  /// 单独存一份是因为「扫描找不到歌」这类问题只看最终数字没法定位：
  /// 到底是目录没权限、路径不存在，还是里面真的没有音频，必须能一眼看到。
  List<({String path, int files, String? error})> _scanReport =
      <({String path, int files, String? error})>[];

  List<({String path, int files, String? error})> get scanReport =>
      List<({String path, int files, String? error})>.unmodifiable(_scanReport);

  List<String> get folders => List<String>.unmodifiable(_folders);
  List<Track> get tracks => List<Track>.unmodifiable(_tracks);
  bool get scanning => _scanning;
  String get query => _query;
  String? get status => _status;
  bool get isEmpty => _tracks.isEmpty;

  List<Track> get visible {
    if (_query.trim().isEmpty) return tracks;
    final String q = _query.trim().toLowerCase();
    return _tracks
        .where((Track t) =>
            t.title.toLowerCase().contains(q) ||
            (t.artist ?? '').toLowerCase().contains(q) ||
            (t.album ?? '').toLowerCase().contains(q))
        .toList();
  }

  void setQuery(String value) {
    _query = value;
    notifyListeners();
  }

  Future<void> load() async {
    final Map<String, dynamic> data = await _store.read();
    _folders = (data['folders'] as List<dynamic>? ?? <dynamic>[])
        .map((dynamic e) => e.toString())
        .toList();
    _files = (data['files'] as List<dynamic>? ?? <dynamic>[])
        .map((dynamic e) => e.toString())
        .toList();
    final List<dynamic> cached = data['tracks'] as List<dynamic>? ?? <dynamic>[];
    _hidden = (data['hidden'] as List<dynamic>? ?? <dynamic>[])
        .map((dynamic e) => e.toString())
        .toSet();
    _base = cached
        .whereType<Map<String, dynamic>>()
        .map(Track.fromJson)
        .where((Track t) => !_hidden.contains(t.id))
        .toList();
    // 缓存里可能包含已被删除的文件，启动后静默清一次。
    _base = _base.where((Track t) => File(t.uri).existsSync()).toList();
    _applyOverrides();
    notifyListeners();
    if (_tracks.isEmpty && (_folders.isNotEmpty || _files.isNotEmpty)) {
      unawaited(rescan());
    } else {
      // 缓存里已有的曲目也可能缺封面（早先版本扫的、或当时没网），
      // 启动后补一次，不必等用户重新扫描。
      unawaited(backfillCovers());
      unawaited(_fillMissingDurations());
    }
  }

  Future<void> addFolder() async {
    // Android 的分区存储把目录暴露成 content:// URI，dart:io 无法遍历，
    // 因此移动端走“授权 + 扫描约定目录”，桌面端才提供任意目录选择。
    if (Platform.isAndroid) {
      await scanDeviceMusic();
      return;
    }
    final Uri? uri = await FilePicker.pickDirectory(
      dialogTitle: '选择音乐文件夹',
    );
    if (uri == null) return;
    final String path =
        uri.scheme == 'file' ? uri.toFilePath() : uri.path;
    if (path.isEmpty) return;
    if (_folders.contains(path)) {
      _status = '该文件夹已在库中';
      notifyListeners();
      return;
    }
    _folders = <String>[..._folders, path];
    await _persist();
    await rescan();
  }

  /// Android：申请媒体权限后扫描约定的音乐目录。
  ///
  /// 分区存储下无法遍历整块外部存储，只能读系统媒体目录与各家播放器的下载目录。
  /// 权限在 Android 13+ 是 READ_MEDIA_AUDIO，12 及以下是 READ_EXTERNAL_STORAGE；
  /// 旧系统上请求 audio 会直接返回 denied，因此逐个尝试、任一通过即可。
  ///
  /// **「所有文件访问权限」也算有媒体权限**：上一版的判定只看 READ_MEDIA_AUDIO，
  /// 用户为了改标签去开了 MANAGE_EXTERNAL_STORAGE 之后，这里仍认为没有媒体权限，
  /// 于是把 Music 之类的根目录整个过滤掉，只扫应用私有目录——界面表现就是
  /// 「授权之后本地扫描反而一首歌都没有了」。
  Future<void> scanDeviceMusic() async {
    if (!Platform.isAndroid) return;
    _status = '正在申请媒体权限…';
    notifyListeners();

    final String ownDownloads = (await AppPaths.downloadDir()).path;

    bool hasMediaAccess = await Permission.manageExternalStorage.isGranted;
    if (!hasMediaAccess) {
      final PermissionStatus audio = await Permission.audio.request();
      hasMediaAccess = audio.isGranted;
    }
    if (!hasMediaAccess) {
      final PermissionStatus storage = await Permission.storage.request();
      hasMediaAccess = storage.isGranted;
    }

    // 根目录从应用自己的外部目录反推，不能写死 /storage/emulated/0。
    final String? root = await AppPaths.externalRoot();
    final List<String> candidates = <String>[
      ...AppConfig.androidMusicRoots(root: root),
      ownDownloads,
    ];
    // 即使判定「没有媒体权限」也照样尝试：权限判定在部分 ROM 上不准，
    // 而读取失败本身会在扫描报告里如实体现，比悄悄少扫几个目录好。
    final List<String> roots = candidates
        .where((String dir) {
          try {
            return Directory(dir).existsSync();
          } catch (_) {
            return false;
          }
        })
        .toList();
    if (roots.isEmpty) {
      _status = '没有找到可扫描的目录（根目录：${root ?? '未知'}），'
          '可改用「添加文件」手动选择';
      notifyListeners();
      return;
    }
    _folders = <String>{..._folders, ...roots}.toList();
    await _persist();
    await rescan();
    if (!hasMediaAccess) {
      _status = '未授予媒体权限，只读到应用内目录；'
          '到 设置 → 应用 → Listener → 权限 打开「音乐和音频」后重新扫描';
      notifyListeners();
    }
  }

  Future<void> addFiles() async {
    final List<PlatformFile> picked = await FilePicker.pickFiles(
      dialogTitle: '选择音频文件',
      type: FileType.custom,
      allowedExtensions: AppConfig.audioExtensions
          .map((String e) => e.replaceFirst('.', ''))
          .toList(),
    );
    final List<String> paths = picked
        .map((PlatformFile f) => f.path)
        .whereType<String>()
        .toList();
    if (paths.isEmpty) return;
    _files = <String>{..._files, ...paths}.toList();
    // 手动重新导入等于「我要它回来」，把忽略名单里的同路径条目清掉。
    _hidden.removeWhere(paths.contains);
    await _persist();
    await rescan();
  }

  Future<void> removeFolder(String path) async {
    _folders = _folders.where((String f) => f != path).toList();
    bool removed(String uri) => !p.isWithin(path, uri);
    _base = _base.where((Track t) => removed(t.uri)).toList();
    _applyOverrides();
    notifyListeners();
    await _persist();
  }

  /// 从媒体库移除一首（不删文件）。
  ///
  /// 会记进忽略名单，否则下次扫描 / 重启又原样出现。
  Future<void> removeFromLibrary(Track track) async {
    _hidden.add(track.id);
    _base = _base.where((Track t) => t.id != track.id).toList();
    _coverMiss.remove(track.id);
    // 覆盖层留着没有意义，还可能在重新导入同名文件时套错标签。
    await overrides.remove(track.id);
    _applyOverrides();
    notifyListeners();
    await _persist();
    await _saveCoverMiss();
  }

  /// 删除本地音频文件，成功后一并移出媒体库。
  ///
  /// Android 分区存储下，别的应用创建的媒体文件通常是不可删的（只有读权限），
  /// 这时不能假装删掉了：文件还在，索引也没了，用户会以为「删了但没删掉」。
  Future<({bool ok, String message})> deleteTrack(Track track) async {
    if (track.source != TrackSource.local) {
      await removeFromLibrary(track);
      return (ok: true, message: '已从媒体库移除');
    }
    final File file = File(track.uri);
    if (!await file.exists()) {
      await removeFromLibrary(track);
      return (ok: true, message: '文件已不存在，已移出媒体库');
    }
    try {
      await file.delete();
    } on FileSystemException catch (error) {
      final String reason = error.osError?.message ?? '系统限制';
      return (
        ok: false,
        message: '没有删除权限（$reason），可先「从媒体库移除」',
      );
    } catch (error) {
      return (ok: false, message: '删除失败：$error');
    }
    await removeFromLibrary(track);
    return (ok: true, message: '已删除「${track.title}」');
  }

  /// 撤销「从媒体库移除」：把曲目放回列表并解除忽略。
  Future<void> restoreTrack(Track track) async {
    if (!_hidden.remove(track.id)) return;
    if (_base.every((Track item) => item.id != track.id)) {
      _base = <Track>[..._base, track]
        ..sort((Track a, Track b) =>
            a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    }
    _applyOverrides();
    notifyListeners();
    await _persist();
  }

  /// 恢复被移除过的曲目：清空忽略名单后重扫。
  Future<void> restoreHidden() async {
    if (_hidden.isEmpty) return;
    _hidden.clear();
    await _persist();
    await rescan();
  }

  /// 忽略名单里还有多少首，供设置/提示展示。
  int get hiddenCount => _hidden.length;

  Future<void> rescan() async {
    if (_scanning) return;
    if (_folders.isEmpty && _files.isEmpty) {
      _status = '还没有添加音乐目录';
      notifyListeners();
      return;
    }
    _scanning = true;
    _status = null;
    notifyListeners();
    try {
      final Directory coverDir = await AppPaths.coverCacheDir();
      // 必须先把参数取成本地不可变副本再进闭包：
      // 闭包里直接访问 _folders 会捕获 this，把整个 Provider 对象图（含 Timer、
      // 其它控制器）带进 isolate，触发 “object is unsendable” 而扫描直接失败。
      final List<String> folders = List<String>.of(_folders);
      final List<String> files = List<String>.of(_files);
      final String coverPath = coverDir.path;
      // 真正起 isolate 的那一步放在同步的顶层函数里，见 _runScan 的注释。
      final Map<String, dynamic> raw =
          await _runScan(folders, files, coverPath);
      final List<dynamic> trackList =
          raw['tracks'] as List<dynamic>? ?? <dynamic>[];
      final List<dynamic> stats = raw['folders'] as List<dynamic>? ?? <dynamic>[];
      _scanReport = <({String path, int files, String? error})>[
        for (final dynamic item in stats)
          if (item is Map)
            (
              path: '${item['path']}',
              files: item['files'] is int ? item['files'] as int : 0,
              error: item['error'] is String ? item['error'] as String : null,
            ),
      ];
      _base = trackList
          .whereType<Map<String, dynamic>>()
          .map(Track.fromJson)
          .toList()
        ..sort((Track a, Track b) =>
            a.title.toLowerCase().compareTo(b.title.toLowerCase()));
      _base = _base.where((Track t) => !_hidden.contains(t.id)).toList();
      _applyOverrides();
      _status = _describeScan();
      await _persist();
      // 扫描只负责本地能拿到的（内嵌图、同目录图），剩下的联网补，
      // 放后台跑，不能让用户等。
      unawaited(backfillCovers());
      unawaited(_fillMissingDurations());
    } catch (e) {
      // 异常信息可能带整段调用栈，界面上只留第一行。
      final String brief = e.toString().split('\n').first;
      _status = '扫描失败：$brief';
      // 失败也不能把上次的索引清空，否则用户会以为歌全丢了。
      _applyOverrides();
    } finally {
      _scanning = false;
      notifyListeners();
    }
  }

  /// 把扫描结果翻成一句能定位问题的话。
  ///
  /// 「找到 0 首」这种提示等于什么都没说：可能是目录不存在、没权限、
  /// 或者目录里真的没有音频。这里把三种情况分开讲。
  String? _describeScan() {
    final int failed = _scanReport.where((({String path, int files, String? error}) r) => r.error != null).length;
    if (_tracks.isNotEmpty) {
      if (failed == 0) return null;
      return '读取到 ${_tracks.length} 首，另有 $failed 个目录打不开（多半是权限）';
    }
    final StringBuffer buffer = StringBuffer('找到 0 首');
    if (_scanReport.isNotEmpty) {
      buffer.write('：已扫描 ${_scanReport.length} 个目录');
      final List<({String path, int files, String? error})> errors = _scanReport
          .where((({String path, int files, String? error}) r) => r.error != null)
          .toList();
      if (errors.isNotEmpty) {
        buffer.write('，其中 ${errors.length} 个读取失败（${errors.first.error}）');
      } else {
        buffer.write('，里面没有 mp3 / flac / m4a 等音频文件');
      }
    }
    return buffer.toString();
  }

  Future<void> _persist() async {
    await _store.write(<String, dynamic>{
      'folders': _folders,
      'files': _files,
      'hidden': _hidden.toList(),
      // 存未套覆盖层的原始值：覆盖层单独落盘，删掉覆盖才能还原文件里的真实标签。
      'tracks': _base.map((Track t) => t.toJson()).toList(),
    });
  }

  /// 给缺封面的本地曲目联网补图。
  ///
  /// 串行 + 间隔，而不是并发打满：Apple 的搜索接口大约限 20 次/分钟，
  /// 并发请求会直接 403，然后一整批歌都被记成「没有封面」，用户看到的是
  /// 「补图功能坏了」。慢一点无所谓，这是后台任务。
  Future<void> backfillCovers({bool force = false}) async {
    if (_backfilling || _disposed) return;
    _backfilling = true;
    try {
      final Directory dir = await AppPaths.coverCacheDir();
      final List<Track> pending = <Track>[
        for (final Track track in _base)
          if (track.source == TrackSource.local &&
              (track.artwork == null || track.artwork!.isEmpty) &&
              // 用户已经手动挑过封面，别再用自动匹配的结果盖掉。
              overrides.of(track.id)?.artwork == null &&
              (force || !_coverMiss.containsKey(track.id)))
            track,
      ];
      bool changed = false;
      int failures = 0;
      for (final Track track in pending) {
        if (_disposed) return;
        final ({String? path, bool failed}) attempt =
            await _fetchCoverOnce(track, dir);
        if (_disposed) return;
        if (attempt.failed) {
          // 网络问题：不记「没有封面」，下次启动还会再试。
          failures++;
          // 连续失败多半是断网或限流，继续打只会更糟。
          if (failures >= 3) break;
          continue;
        }
        failures = 0;
        final String? path = attempt.path;
        if (path == null) {
          _coverMiss[track.id] = DateTime.now().millisecondsSinceEpoch;
          continue;
        }
        final int index = _base.indexWhere((Track t) => t.id == track.id);
        if (index < 0) continue;
        _base[index] = _base[index].copyWith(artwork: path);
        _coverMiss.remove(track.id);
        changed = true;
        _applyOverrides();
        notifyListeners();
        onCover?.call(track.id, path);
        await Future<void>.delayed(const Duration(milliseconds: 1100));
      }
      if (changed) await _persist();
    } finally {
      _backfilling = false;
      if (!_disposed) await _saveCoverMiss();
    }
  }

  /// 单曲最多试两次。
  ///
  /// iTunes 偶尔在冷启动时返回 200 但结果为空（限流边缘或 CDN 抖动），
  /// 一次空并不代表库里没有这首——真遇到过「自动补图没补上、手动点一下就有」。
  Future<({String? path, bool failed})> _fetchCoverOnce(
    Track track,
    Directory dir,
  ) async {
    for (int attempt = 0; attempt < 2; attempt++) {
      try {
        final String? path = await _covers.fetch(track, dir: dir);
        if (path != null) {
          debugPrint('[cover] ${track.title} 命中');
          return (path: path, failed: false);
        }
        debugPrint('[cover] ${track.title} 第 ${attempt + 1} 次无结果');
        if (attempt == 0) {
          await Future<void>.delayed(const Duration(seconds: 2));
        }
      } on CoverFetchError catch (error) {
        debugPrint('[cover] ${track.title} 第 ${attempt + 1} 次失败：${error.message}');
        if (attempt == 0) {
          await Future<void>.delayed(const Duration(seconds: 2));
        } else {
          return (path: null, failed: true);
        }
      }
    }
    return (path: null, failed: false);
  }

  /// 手动重取某一首的封面（「重新获取封面」用）。
  ///
  /// 会先清掉该曲目的「已确认没有」记录，否则点多少次都是同一个结果。
  Future<CoverRefreshOutcome> refreshCover(Track track) async {
    _coverMiss.remove(track.id);
    final Directory dir = await AppPaths.coverCacheDir();
    final String? path;
    try {
      path = await _covers.fetch(track, dir: dir);
    } on CoverFetchError catch (error) {
      // 网络失败不写记录，界面如实说「没查到」，用户可以直接再点一次。
      _lastCoverError = error.message;
      return CoverRefreshOutcome.failed;
    }
    _lastCoverError = null;
    if (path == null) {
      _coverMiss[track.id] = DateTime.now().millisecondsSinceEpoch;
      await _saveCoverMiss();
      return CoverRefreshOutcome.notFound;
    }
    final int index = _base.indexWhere((Track t) => t.id == track.id);
    if (index < 0) return CoverRefreshOutcome.notFound;
    _base[index] = _base[index].copyWith(artwork: path);
    _applyOverrides();
    notifyListeners();
    onCover?.call(track.id, path);
    await _persist();
    await _saveCoverMiss();
    return CoverRefreshOutcome.found;
  }

  String? _lastCoverError;

  /// 最近一次补图失败的原因，供界面提示用。
  String? get lastCoverError => _lastCoverError;

  /// 列出可选的封面候选（用户点「搜索封面」时用）。
  Future<List<CoverCandidate>> coverCandidates(Track track) async {
    // 电台是直播流，没有「这首歌的封面」这回事；其余来源都能按名字去图库找。
    if (track.source == TrackSource.radio) {
      return const <CoverCandidate>[];
    }
    try {
      final List<CoverCandidate> list = await _covers.candidates(track);
      _lastCoverError = null;
      return list;
    } on CoverFetchError catch (error) {
      _lastCoverError = error.message;
      rethrow;
    }
  }

  /// 只把候选封面下载到缓存，不写文件、不落覆盖层。
  ///
  /// 编辑页要的是「先选定，点保存时才写」，所以下载和落盘必须分开。
  Future<String?> downloadCover(CoverCandidate candidate) async {
    final Directory dir = await AppPaths.coverCacheDir();
    try {
      return await _covers.download(candidate, dir);
    } on CoverFetchError {
      return null;
    }
  }

  /// 把用户挑中的封面存下来。
  ///
  /// 本地曲目先尝试**真的写进音频文件**（m4a 的 covr / mp3 的 APIC），
  /// 这样网易云、系统音乐、电脑上的播放器也能看到。写不进去（分区存储没权限、
  /// 容器不支持、图片格式不对）才退回覆盖层，并如实告诉用户落在哪。
  Future<({bool ok, String message, bool needsPermission})> applyCover(
    Track track,
    CoverCandidate candidate,
  ) async {
    final Directory dir = await AppPaths.coverCacheDir();
    String? path;
    try {
      path = await _covers.download(candidate, dir);
    } on CoverFetchError catch (error) {
      return (
        ok: false,
        message: '封面下载失败：${error.message}',
        needsPermission: false,
      );
    }
    if (path == null) {
      return (
        ok: false,
        message: '封面下载失败，换一张试试',
        needsPermission: false,
      );
    }

    bool embedded = false;
    bool needsPermission = false;
    String? note;
    if (track.source == TrackSource.local) {
      final TagWriteResult result =
          await TagEditor.write(track.uri, coverPath: path);
      embedded = result.coverWritten;
      needsPermission = result.status == TagWriteStatus.noPermission;
      note = embedded
          ? '封面已写进文件'
          : '封面只存在 Listener 内（${result.message ?? '文件不支持嵌入封面'}）';
    } else {
      note = '封面已保存（网络曲目没有本地文件可写）';
    }

    if (embedded) {
      // 文件里已经有图了，覆盖层再留一份旧的就是负资产：以后换了文件内的
      // 封面，会被这条过期的覆盖值盖住。
      final TagOverride? existing = overrides.of(track.id);
      if (existing != null) {
        final TagOverride rest = TagOverride(
          title: existing.title,
          artist: existing.artist,
          album: existing.album,
        );
        if (rest.isEmpty) {
          await overrides.remove(track.id);
        } else {
          await overrides.put(track.id, rest);
        }
      }
    } else {
      await overrides.put(
        track.id,
        (overrides.of(track.id) ?? const TagOverride()).merge(artwork: path),
      );
    }

    // 不管嵌没嵌进文件，当前会话都得立刻显示这张图：把它记到曲目缓存上，
    // 重新扫描时会再用文件里的内嵌图覆盖一遍，那是正确的结果。
    final int index = _base.indexWhere((Track t) => t.id == track.id);
    if (index >= 0) _base[index] = _base[index].copyWith(artwork: path);

    _coverMiss.remove(track.id);
    _applyOverrides();
    notifyListeners();
    onCover?.call(track.id, path);
    await _persist();
    await _saveCoverMiss();
    return (ok: true, message: note, needsPermission: needsPermission);
  }

  /// 修改歌曲信息。
  ///
  /// 本地曲目优先写回文件标签（外部播放器也能看到）；写不进去或压根不是本地
  /// 曲目时退到应用内覆盖层，并如实告诉用户改动落在哪。
  ///
  /// [coverPath] 是已经下载到本地磁盘的图片；[lyrics] 会写进内嵌歌词字段。
  Future<TagEditOutcome> updateTags(
    Track track, {
    String? title,
    String? artist,
    String? album,
    int? year,
    int? trackNumber,
    String? coverPath,
    String? lyrics,
  }) async {
    final String? newTitle = title?.trim();
    final String? newArtist = artist?.trim();
    final String? newAlbum = album?.trim();

    // 歌名/歌手变了，之前「查过没有封面」的结论就不作数了，清掉记录，
    // 让下一次补图能用新名字重新匹配。
    if ((newTitle != null && newTitle != track.title) ||
        (newArtist != null && newArtist != track.artist)) {
      _coverMiss.remove(track.id);
      await _saveCoverMiss();
    }

    if (track.source != TrackSource.local) {
      await overrides.put(
        track.id,
        (overrides.of(track.id) ?? const TagOverride()).merge(
          title: newTitle,
          artist: newArtist,
          album: newAlbum,
          artwork: coverPath,
          year: year,
          trackNumber: trackNumber,
        ),
      );
      _applyOverrides();
      notifyListeners();
      return const TagEditOutcome(
        written: false,
        message: '已保存到应用内（网络曲目没有本地文件可写）',
      );
    }

    final TagWriteResult result = await TagEditor.write(
      track.uri,
      title: newTitle,
      artist: newArtist,
      album: newAlbum,
      year: year,
      trackNumber: trackNumber,
      lyrics: lyrics,
      coverPath: coverPath,
    );

    if (result.ok) {
      // 文件已改，覆盖层里的文字标签要清掉，避免下次显示用的是过期值；
      // 但用户手动挑的封面必须留着，它不是文件里有的东西。这次把封面嵌进
      // 文件了的话，那条覆盖反而会盖住文件里的新图，一起清掉。
      final TagOverride? existing = overrides.of(track.id);
      if (existing != null) {
        final bool keepArtwork = coverPath == null && existing.artwork != null;
        if (keepArtwork) {
          await overrides.put(track.id, existing.withoutTags());
        } else {
          await overrides.remove(track.id);
        }
      }
      _base = <Track>[
        for (final Track item in _base)
          if (item.uri == track.uri)
            item.copyWith(
              title: newTitle,
              artist: newArtist,
              album: newAlbum,
              year: year,
              trackNumber: trackNumber,
              artwork: coverPath,
            )
          else
            item,
      ];
      _applyOverrides();
      await _persist();

      // 文件名跟着标签走（专辑名不进文件名，这是通行做法）。
      //
      // 判断依据是「文件名与标签一致吗」，不是「这次输入有没有变」：
      // 用户可能上次已经改了标签、但当时没写权限，文件还叫
      // 「【无损音质】周杰伦精选100首.m4a」——再保存一次时输入值没变，
      // 只比较新旧输入就永远不会改名。renameLocalFile 内部会算目标路径，
      // 已经一致就直接返回「文件名没有变化」，所以这里无条件调用。
      String suffix = '';
      Track? moved;
      final int at = _base.indexWhere((Track item) => item.id == track.id);
      if (at >= 0) {
        final String beforeId = _base[at].id;
        final ({bool ok, Track track, String message}) renamed =
            await renameLocalFile(_base[at]);
        if (renamed.ok) {
          moved = renamed.track;
          if (renamed.track.id != beforeId) {
            suffix = '，文件已重命名为 ${p.basename(renamed.track.uri)}';
          }
        } else {
          suffix = '，但${renamed.message}';
        }
      }

      notifyListeners();
      return TagEditOutcome(
        written: true,
        track: moved ?? track,
        message: '已写入文件标签$suffix',
      );
    }

    await overrides.put(
      track.id,
      (overrides.of(track.id) ?? const TagOverride()).merge(
        title: newTitle,
        artist: newArtist,
        album: newAlbum,
        artwork: coverPath,
        year: year,
        trackNumber: trackNumber,
      ),
    );
    _applyOverrides();
    notifyListeners();
    final String reason = result.message ?? '未知原因';
    final String rollback = result.rolledBack
        ? '文件已还原为修改前的版本，'
        : '';
    return TagEditOutcome(
      written: false,
      needsPermission: result.status == TagWriteStatus.noPermission,
      message: switch (result.status) {
        TagWriteStatus.noPermission =>
          '没有文件写入权限，已改为保存在应用内',
        TagWriteStatus.unsupported => '该文件没有可写的标签块，已保存在应用内',
        TagWriteStatus.missing => '文件已不存在，已保存在应用内',
        _ => '$rollback 写入失败（$reason），已保存在应用内',
      },
    );
  }

  /// 把歌词写成与音频同名的 `.lrc`。
  ///
  /// 选这个落点而不是只存缓存，是因为「本地歌词」来源就是按同名文件找的：
  /// 写进去以后系统音乐、其它播放器也认，重新扫描也不丢。
  Future<({bool ok, String message})> saveLyrics(
    Track track,
    String text,
  ) async {
    if (track.source != TrackSource.local) {
      return (ok: false, message: '网络曲目没有本地文件，歌词无法落盘');
    }
    final String trimmed = text.trim();
    if (trimmed.isEmpty) {
      return (ok: false, message: '歌词是空的');
    }
    final File file = File(track.uri);
    if (!await file.exists()) {
      return (ok: false, message: '音频文件已不存在');
    }
    final String lrcPath = p.setExtension(track.uri, '.lrc');
    try {
      await File(lrcPath).writeAsString(trimmed, flush: true);
    } on FileSystemException catch (error) {
      final String reason = error.osError?.message ?? '系统限制';
      return (ok: false, message: '没有写入权限（$reason）');
    } catch (error) {
      return (ok: false, message: '写入失败：$error');
    }
    // 本地歌词来源读的是 lyricRef，改完要立刻生效，否则界面还会显示旧结果。
    final int at = _base.indexWhere((Track item) => item.id == track.id);
    if (at >= 0) {
      _base[at] = _base[at].copyWith(lyricRef: lrcPath);
      _applyOverrides();
      notifyListeners();
      await _persist();
    }
    await onLyricsWritten?.call(track);
    return (ok: true, message: '已保存为 ${p.basename(lrcPath)}');
  }

  /// 按绝对路径找曲目（下载完成后要拿到刚落盘的这首）。
  Track? trackByPath(String path) {
    for (final Track track in _tracks) {
      if (track.uri == path) return track;
    }
    for (final Track track in _base) {
      if (track.uri == path) return overrides.apply(track);
    }
    return null;
  }

  /// 当前是否有「所有文件访问权限」。
  ///
  /// 只有 Android 11+ 需要它：别的应用创建的音频文件在分区存储下只能读，
  /// 改标签、重命名都会被拒绝。桌面端随便写，直接算有权限。
  Future<bool> hasWriteAccess() async {
    if (!Platform.isAndroid) return true;
    return Permission.manageExternalStorage.isGranted;
  }

  /// 申请「所有文件访问权限」。
  ///
  /// 系统会跳到设置页让用户手动打开，返回时应用可能被重建——
  /// 所以调用方拿到 false 不要当成「用户拒绝」，让他再试一次即可。
  Future<bool> requestWriteAccess() async {
    if (!Platform.isAndroid) return true;
    final PermissionStatus status =
        await Permission.manageExternalStorage.request();
    return status.isGranted;
  }

  /// 按「歌手 - 歌名.扩展名」重命名本地音频文件，并迁移所有以路径为键的记录。
  ///
  /// 本地曲目的 id 就是绝对路径，改名等于换 id。媒体库、忽略名单、手动
  /// 添加的文件清单、封面/标签覆盖层、补图失败记录都在这个类里，可以一起搬；
  /// 播放列表、播放队列、歌词缓存拿不到这些内部状态，交给 [onTrackMoved]。
  Future<({bool ok, Track track, String message})> renameLocalFile(
    Track track,
  ) async {
    if (track.source != TrackSource.local) {
      return (ok: false, track: track, message: '网络曲目没有本地文件');
    }
    final File file = File(track.uri);
    if (!await file.exists()) {
      return (ok: false, track: track, message: '文件已不存在，无法改名');
    }
    // 以缓存里的原始曲目为准：外部传进来的可能是套过覆盖层的版本，
    // 用它会拼出「覆盖后的名字」，而文件名该跟着文件里的标签走。
    final Track base = _base.firstWhere(
      (Track item) => item.id == track.id,
      orElse: () => track,
    );
    final String ext = p.extension(track.uri);
    final String baseName = FileNaming.baseName(
      title: base.title,
      artist: base.artist,
    );
    final String target =
        FileNaming.uniquePath(p.dirname(track.uri), baseName, ext);
    if (target == track.uri) {
      return (ok: true, track: track, message: '文件名没有变化');
    }
    try {
      // 同一目录内 rename，不走复制，大文件也是毫秒级。
      await file.rename(target);
    } on FileSystemException catch (error) {
      final String reason = error.osError?.message ?? '系统限制';
      return (
        ok: false,
        track: track,
        message: '没有改名权限（$reason），需要「所有文件访问权限」',
      );
    } catch (error) {
      return (ok: false, track: track, message: '改名失败：$error');
    }
    // rename 返回成功不等于「新名字真的能打开」：分区存储（FUSE）上偶发
    // 出现改名后新路径不可见、或者系统媒体库把文件当成已删除。这里读一次
    // 元数据确认，读不到就把文件改回原名——宁可名字不漂亮，也不能让用户
    // 点开这首歌提示「无法读取」。
    final String? unreadable = _probeReadable(target);
    if (unreadable != null) {
      bool restored = false;
      try {
        await File(target).rename(track.uri);
        restored = true;
      } catch (_) {
        // 连改回去都失败了：至少如实说出来，别让用户以为改动生效了。
      }
      return (
        ok: false,
        track: track,
        message: restored
            ? '改名后文件读不出来（$unreadable），已改回原名'
            : '改名后文件读不出来（$unreadable），请重新扫描曲库',
      );
    }
    // 同名 .lrc 是「本地歌词」来源（cacheKey 里存的就是这个路径）。
    // 音频改了名、lrc 没跟着改，下次进歌就变成「没有歌词」。
    await _renamesSidecarLrc(track.uri, target);
    // 系统媒体库里的旧记录指向已消失的路径，扫一遍新文件名补上。
    await MediaSaver.scanFile(target);
    final Track moved = base.movedTo(target);
    await _remap(base, moved);
    return (ok: true, track: moved, message: '已重命名为 ${p.basename(target)}');
  }

  Future<void> _renamesSidecarLrc(String oldPath, String newPath) async {
    try {
      final File lrc = File(p.setExtension(oldPath, '.lrc'));
      if (!await lrc.exists()) return;
      final String target = p.setExtension(newPath, '.lrc');
      if (File(target).existsSync()) return;
      await lrc.rename(target);
    } catch (_) {
      // 搬不动歌词不该让改名整体失败，最多是这首歌重新抓一次歌词。
    }
  }

  /// 曲目换了 id：把所有按 id 存的东西一起搬到新 id 上。
  Future<void> _remap(Track before, Track moved) async {
    _base = <Track>[
      for (final Track item in _base)
        if (item.id == before.id) moved else item,
    ];
    if (_hidden.remove(before.id)) _hidden.add(moved.id);
    // 手动添加的文件清单存的就是路径，不换的话重扫会找不到这首歌。
    final int fileAt = _files.indexOf(before.id);
    if (fileAt >= 0) _files[fileAt] = moved.id;
    final TagOverride? override = overrides.of(before.id);
    if (override != null) {
      // 先写新 id 再删旧 id：中途出错最多留一条多余的，
      // 反过来就可能把用户挑的封面弄丢。
      await overrides.put(moved.id, override);
      await overrides.remove(before.id);
    }
    final int? miss = _coverMiss.remove(before.id);
    if (miss != null) _coverMiss[moved.id] = miss;
    _applyOverrides();
    notifyListeners();
    await _persist();
    await _saveCoverMiss();
    await onTrackMoved?.call(before, moved);
  }
}

/// 确认这份文件现在真的能打开。
///
/// 返回 null 表示没问题，否则返回一句能贴到界面上的原因。只做「能打开且非空」
/// 这种最基本的判断：容器解析失败（冷门格式）不该拦住改名，但「点不开」
/// 必须拦住——那正是用户看到的「改完名字文件就读不到了」。
String? _probeReadable(String path) {
  try {
    final File file = File(path);
    if (!file.existsSync()) return '文件不存在';
    if (file.lengthSync() == 0) return '文件为空';
    final RandomAccessFile handle = file.openSync();
    handle.closeSync();
    return null;
  } catch (error) {
    return error.toString().split('\n').first;
  }
}

/// 在后台 isolate 里跑一次扫描。
///
/// **必须是独立的（非 async）顶层函数，不能就地写 `Isolate.run(() => ...)`**。
/// Dart 的闭包会连同它所在的整个变量表一起被复制进 isolate，而 `rescan()`
/// 是 async 函数，那个变量表里躺着 await 出来的 Future 和 Directory——
/// 两者都不可发送，release 包上会直接报
/// `object is unsendable - _Future`，用户看到的是「扫描失败」。
/// 挪到这个同步函数里，闭包捕获的就只剩三个可发送的参数。
Future<Map<String, dynamic>> _runScan(
  List<String> folders,
  List<String> files,
  String coverDir,
) {
  return Isolate.run(() => scanInIsolate(folders, files, coverDir));
}

/// 在 isolate 中执行：遍历目录、读标签、抽取封面。
///
/// 必须是顶层/静态函数，且只接收可跨 isolate 传递的参数。
///
/// 返回 `{tracks: [...], folders: [{path, files, error}]}`：目录级的读取结果
/// 一起带出来，扫描「找到 0 首」时界面才能说清是没权限、没这个目录，
/// 还是目录里确实没有音频。
Map<String, dynamic> scanInIsolate(
  List<String> folders,
  List<String> files,
  String coverDir,
) {
  final Set<String> seen = <String>{};
  final List<Map<String, dynamic>> tracks = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> stats = <Map<String, dynamic>>[];

  void handle(String path) {
    if (!seen.add(path)) return;
    final String ext = p.extension(path).toLowerCase();
    if (!AppConfig.audioExtensions.contains(ext)) return;
    final File file = File(path);
    String title = p.basenameWithoutExtension(path);
    String? artist;
    String? album;
    Duration? duration;
    String? artwork;
    String? extra;
    int? year;
    int? trackNumber;
    // 同名 .lrc 在扫描阶段只记路径，内容等真正要看歌词时再读：
    // 把几百份歌词塞进 library.json 会让索引文件大出一截，启动解析也变慢。
    String? lyricRef;
    for (final String candidate in <String>[
      p.setExtension(path, '.lrc'),
      p.setExtension(path, '.LRC'),
    ]) {
      if (File(candidate).existsSync()) {
        lyricRef = candidate;
        break;
      }
    }
    try {
      final AudioMetadata meta = readMetadata(file, getImage: true);
      if ((meta.title ?? '').trim().isNotEmpty) title = meta.title!.trim();
      artist = (meta.artist ?? '').trim().isEmpty ? null : meta.artist!.trim();
      album = (meta.album ?? '').trim().isEmpty ? null : meta.album!.trim();
      duration = meta.duration;
      final int? metaYear = meta.year?.year;
      if (metaYear != null && metaYear > 0) year = metaYear;
      trackNumber = meta.trackNumber;
      if (meta.bitrate != null && meta.bitrate! > 0) {
        extra = '${(meta.bitrate! / 1000).round()}kbps';
      }
      if (meta.pictures.isNotEmpty) {
        final Picture pic = meta.pictures.first;
        final String hash = md5.convert(pic.bytes).toString();
        final String coverPath = p.join(coverDir, '$hash.img');
        final File cover = File(coverPath);
        if (!cover.existsSync()) {
          cover.writeAsBytesSync(pic.bytes, flush: true);
        }
        artwork = coverPath;
      }
    } catch (_) {
      // 损坏文件或不受支持的容器：退回文件名，不影响整库扫描。
    }
    // 内嵌封面缺失时，看看同目录有没有配图。下载来的专辑目录几乎都带，
    // 这是零网络成本的来源，优先级应高于在线补图。
    artwork ??= _probeLocalCover(path);
    tracks.add(<String, dynamic>{
      'id': path,
      'title': title,
      'uri': path,
      'source': TrackSource.local.name,
      'artist': artist,
      'album': album,
      'artwork': artwork,
      'duration': duration?.inMilliseconds,
      'extra': extra,
      'lyricRef': lyricRef,
      'year': year,
      'trackNumber': trackNumber,
    });
  }

  for (final String folder in folders) {
    int found = 0;
    String? error;
    try {
      final Directory dir = Directory(folder);
      if (!dir.existsSync()) {
        error = '目录不存在';
      } else {
        for (final FileSystemEntity entity
            in dir.listSync(recursive: true, followLinks: false)) {
          if (entity is! File) continue;
          // 手机上 Android/data 等目录体量大且不含用户音乐，直接跳过；
          // 但本应用自己的下载目录要放行，否则 B 站下载的曲子扫不到。
          final String path = entity.path;
          if (!path.contains(AppConfig.ownDataSegment) &&
              AppConfig.scanSkipSegments.any(path.contains)) {
            continue;
          }
          final int before = tracks.length;
          handle(path);
          if (tracks.length > before) found++;
        }
      }
    } on FileSystemException catch (e) {
      error = e.osError?.message ?? e.message;
    } catch (e) {
      error = e.toString().split('\n').first;
    }
    stats.add(<String, dynamic>{
      'path': folder,
      'files': found,
      'error': ?error,
    });
  }
  for (final String file in files) {
    handle(file);
  }
  return <String, dynamic>{'tracks': tracks, 'folders': stats};
}

/// 在音频同目录找封面图。
///
/// 顺序有讲究：先看约定文件名（cover/folder/front/album…），再看与音频
/// 同名的图片。很多下载站把封面存成 `folder.jpg`，也有存成 `歌名.jpg` 的。
///
/// 安卓上这段多半什么都找不到：`READ_MEDIA_AUDIO` 只授权音频文件，
/// `Music/` 里的图片不在范围内，`listSync` 会抛异常——捕获后当作没有，
/// 真正的兜底交给在线补图。
String? _probeLocalCover(String audioPath) {
  const List<String> stems = <String>[
    'cover',
    'folder',
    'front',
    'album',
    'artwork',
    '封面',
  ];
  const List<String> exts = <String>['.jpg', '.jpeg', '.png', '.webp'];

  final String dir = p.dirname(audioPath);
  final String base = p.basenameWithoutExtension(audioPath);

  bool exists(String path) {
    try {
      return File(path).existsSync();
    } catch (_) {
      return false;
    }
  }

  for (final String stem in stems) {
    for (final String ext in exts) {
      final String candidate = p.join(dir, '$stem$ext');
      if (exists(candidate)) return candidate;
    }
  }
  for (final String ext in exts) {
    final String candidate = p.join(dir, '$base$ext');
    if (exists(candidate)) return candidate;
  }
  // 大小写不一致的情况（`Cover.JPG`），只在直接命中失败后才扫一遍目录。
  try {
    final List<FileSystemEntity> entries =
        Directory(dir).listSync(followLinks: false);
    for (final FileSystemEntity entity in entries) {
      if (entity is! File) continue;
      final String name = p.basenameWithoutExtension(entity.path).toLowerCase();
      final String ext = p.extension(entity.path).toLowerCase();
      if (!exts.contains(ext)) continue;
      if (stems.contains(name) || name == base.toLowerCase()) {
        return entity.path;
      }
    }
  } catch (_) {
    // 目录不可读（分区存储），忽略。
  }
  return null;
}
