import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../controllers/player_controller.dart';
import '../../core/config.dart';
import '../../core/json_store.dart';
import '../../core/media_store.dart';
import '../../models/track.dart';
import '../../services/cover_service.dart';
import '../../services/tag_editor.dart';
import '../../services/tag_override_store.dart';
import 'bili_auth.dart';
import 'bili_client.dart';
import 'bili_downloader.dart';
import 'bili_models.dart';

/// 串起 B 站的登录、搜索、取流、下载与播放。
class BiliController extends ChangeNotifier {
  BiliController({
    required PlayerController player,
    BiliAuthService? auth,
    BiliClient? client,
    BiliDownloader? downloader,
    TagOverrideStore? overrides,
    this.onDownloaded,
  })  : _player = player,
        auth = auth ?? BiliAuthService(),
        _downloader = downloader ?? BiliDownloader(),
        _clientOverride = client,
        _overrides = overrides ?? TagOverrideStore() {
    unawaited(init());
  }

  final PlayerController _player;
  final BiliAuthService auth;
  final BiliDownloader _downloader;
  final BiliClient? _clientOverride;
  final TagOverrideStore _overrides;
  final CoverService _covers = CoverService();

  /// 歌词抓取要借这条已经带好 Cookie 与设备指纹的客户端，
  /// 单独再造一个会丢 SESSDATA，CC 字幕接口会直接返回空列表。
  BiliClient get client => _client;

  /// 下载完成后回调，用于让媒体库重扫一次。
  ///
  /// 可变是因为接线顺序受限：曲库必须最后注册（它要反过来通知播放列表与歌词），
  /// 所以在它自己的 create 里拿不到自己，只能在 app.dart 的
  /// ChangeNotifierProxyProvider 里回头挂上来。
  Future<void> Function()? onDownloaded;
  late final BiliClient _client =
      _clientOverride ?? BiliClient(cookieProvider: () => auth.cookies);

  final StreamController<String> _messages = StreamController<String>.broadcast();
  Stream<String> get messages => _messages.stream;

  BiliUser? _user;
  List<BiliSearchResult> _results = <BiliSearchResult>[];
  bool _searching = false;
  String? _error;
  String _keyword = '';
  BiliQuality _quality = BiliQuality.auto;

  final Map<String, double> _progress = <String, double>{};
  final Map<String, File> _downloads = <String, File>{};
  final Map<String, Track> _trackCache = <String, Track>{};
  final Map<String, DateTime> _cacheAt = <String, DateTime>{};

  /// 音质偏好存这里：换启动、换设备都要记得。
  final JsonStore _prefs = JsonStore('bili_prefs.json');

  BiliUser? get user => _user;
  List<BiliSearchResult> get results => List<BiliSearchResult>.unmodifiable(_results);
  bool get searching => _searching;
  String? get error => _error;
  String get keyword => _keyword;
  bool get isLoggedIn => auth.isLoggedIn;
  Map<String, double> get progress => Map<String, double>.unmodifiable(_progress);
  Map<String, File> get downloads => Map<String, File>.unmodifiable(_downloads);

  /// 用户选的音质偏好。
  BiliQuality get quality => _quality;

  /// 账号权限够不够这一档。注意够权限也不代表视频本身有。
  bool canUse(BiliQuality quality) =>
      !quality.vipOnly || (_user?.vip ?? false);

  /// 账号这一层能下到的最高音质，用于界面提示。
  String get accountCeiling => (_user?.vip ?? false)
      ? 'Hi-Res 无损 / 杜比全景声（视频提供时）'
      : '192K';

  Future<void> setQuality(BiliQuality quality) async {
    if (_quality == quality) return;
    _quality = quality;
    // 缓存里的 Track 是按旧档位取好直链的，不清就还是老样子。
    _trackCache.clear();
    _cacheAt.clear();
    notifyListeners();
    await _prefs.write(<String, dynamic>{'quality': quality.name});
  }

  Future<void> _loadQuality() async {
    try {
      final Map<String, dynamic> data = await _prefs.read();
      _quality = BiliQuality.fromName(data['quality'] as String?);
    } catch (_) {
      // 读不到就用自动，不值得打扰用户。
    }
    notifyListeners();
  }

  Future<void> init() async {
    await Future.wait<void>(<Future<void>>[_loadQuality(), auth.restore()]);
    if (auth.isLoggedIn) await refreshUser();
    notifyListeners();
  }

  Future<void> refreshUser() async {
    if (!auth.isLoggedIn) {
      _user = null;
      notifyListeners();
      return;
    }
    try {
      final BiliUser? user = await _client.fetchUser();
      if (user == null) {
        // nav 明确回了未登录：本地这份 SESSDATA 已经过期或被服务端吊销。
        // 继续带着它请求，所有接口都会回 -101，界面表现就是“明明没登录却搜不了”。
        await auth.logout();
        _user = null;
      } else {
        _user = user;
      }
    } on BiliException catch (e) {
      _error = e.friendly;
    } catch (_) {
      // 网络异常时保留登录态，仅用户信息为空。
    }
    notifyListeners();
  }

  /// 搜索；命中 -101 时清掉失效 Cookie 后重试一次。
  ///
  /// 用户视角的“不登录就搜不了”，多半是本地还留着过期的 SESSDATA：
  /// 服务端直接拒绝，而界面又因为拿不到用户信息显示成未登录。
  Future<List<BiliSearchResult>> _searchWithRecover(
    String keyword, {
    int page = 1,
  }) async {
    try {
      return await _client.search(keyword, page: page);
    } on BiliException catch (e) {
      if (e.code != -101 || !auth.isLoggedIn) rethrow;
      await auth.logout();
      _user = null;
      return _client.search(keyword, page: page);
    }
  }

  Future<void> search(String keyword, {int page = 1}) async {
    final String kw = keyword.trim();
    if (kw.isEmpty) return;
    _keyword = kw;
    _searching = true;
    _error = null;
    notifyListeners();
    try {
      _results = await _searchWithRecover(kw, page: page);
      if (_results.isEmpty) _error = '没有搜到结果，换个关键词试试';
    } on BiliException catch (e) {
      _error = e.friendly;
      _results = <BiliSearchResult>[];
    } catch (e) {
      _error = '搜索失败：$e';
      _results = <BiliSearchResult>[];
    } finally {
      _searching = false;
      notifyListeners();
    }
  }

  /// 解析音轨并做 20 分钟缓存：直链有效期约 2 小时，缓存过久会拿到 403。
  Future<Track> resolve(BiliSearchResult item) async {
    final Track? cached = _trackCache[item.bvid];
    final DateTime? at = _cacheAt[item.bvid];
    if (cached != null &&
        at != null &&
        DateTime.now().difference(at) < const Duration(minutes: 20)) {
      return cached;
    }
    final BiliVideoInfo info = await _client.resolveAudio(item.bvid);
    final BiliAudioStream? best = info.pick(_quality);
    if (best == null) {
      throw BiliException(-404, '未取到音轨，可能是付费/大会员专享内容');
    }
    final Track track = Track(
      id: 'bili:${item.bvid}',
      title: info.title.isEmpty ? item.title : info.title,
      artist: info.owner.isEmpty ? item.author : info.owner,
      uri: best.url,
      headers: AppConfig.biliMediaHeaders,
      artwork: info.cover ?? item.cover,
      duration: info.duration.inSeconds > 0 ? info.duration : item.duration,
      source: TrackSource.bilibili,
      downloadUrl: best.url,
      extra: best.describe,
      // 顺手带上 cid：取 CC 字幕要用，省掉一次 view 请求。
      lyricRef: '${info.cid}',
    );
    _trackCache[item.bvid] = _overrides.apply(track);
    _cacheAt[item.bvid] = DateTime.now();
    return _trackCache[item.bvid]!;
  }

  /// 播放列表里保存的占位曲目：只带元数据，直链留空。
  ///
  /// B 站音轨直链两小时就过期，存进播放列表第二天必然放不了，
  /// 因此统一用 `bili:<bvid>` 作为 id，播放时再解析。
  Track stubOf(BiliSearchResult item) => _overrides.apply(Track(
        id: 'bili:${item.bvid}',
        title: item.title,
        artist: item.author,
        uri: '',
        source: TrackSource.bilibili,
        artwork: item.cover,
        duration: item.duration,
        extra: 'B站',
      ));

  /// 按 bvid 重新取流，供播放列表回放使用。失败返回 null（单曲跳过，不影响整单）。
  Future<Track?> resolveBvid(String bvid) async {
    try {
      final BiliVideoInfo info = await _client.resolveAudio(bvid);
      final BiliAudioStream? best = info.pick(_quality);
      if (best == null) return null;
      final Track track = Track(
        id: 'bili:$bvid',
        title: info.title,
        artist: info.owner,
        uri: best.url,
        headers: AppConfig.biliMediaHeaders,
        artwork: info.cover,
        duration: info.duration,
        source: TrackSource.bilibili,
        downloadUrl: best.url,
        extra: best.describe,
        lyricRef: '${info.cid}',
      );
      _trackCache[bvid] = _overrides.apply(track);
      _cacheAt[bvid] = DateTime.now();
      return _trackCache[bvid];
    } catch (_) {
      return null;
    }
  }

  Future<void> play(BiliSearchResult item) async {
    try {
      _messages.add('正在解析音轨…');
      final Track track = await resolve(item);
      await _player.playAll(<Track>[track]);
    } on BiliException catch (e) {
      _messages.add(e.friendly);
    } catch (e) {
      _messages.add('播放失败：$e');
    }
  }

  Future<void> enqueue(BiliSearchResult item) async {
    try {
      final Track track = await resolve(item);
      _player.enqueue(track);
      _messages.add('已加入队列：${track.title}');
    } on BiliException catch (e) {
      _messages.add(e.friendly);
    } catch (e) {
      _messages.add('加入队列失败：$e');
    }
  }

  /// 下载一首到本地。
  ///
  /// 返回落盘的音频文件（失败为 null，原因写进 [messages]）。界面拿到文件后
  /// 直接进「曲目编辑」页——下载下来的分片 MP4 本身没有歌名、歌手、封面，
  /// 必须补一次标签，否则媒体库里就是一串「xxxx - xxxx」的文件名。
  Future<File?> download(BiliSearchResult item) async {
    if (_progress.containsKey(item.bvid)) return null;
    _progress[item.bvid] = 0;
    notifyListeners();
    BiliDownloadException? lastError;
    BiliAudioStream? first;
    try {
      // 下载不复用播放缓存：那份是按当时的音质偏好挑的，
      // 用户可能刚在菜单里改过档位。
      final BiliVideoInfo info = await _client.resolveAudio(item.bvid);
      final List<BiliAudioStream> candidates = info.orderedFor(_quality);
      if (candidates.isEmpty) {
        throw BiliException(-404, '未取到音轨，可能是付费/大会员专享内容');
      }
      first = candidates.first;
      final String baseName =
          '${info.title.isEmpty ? item.title : info.title} - ${info.owner.isEmpty ? item.author : info.owner}';
      final Duration? length = info.duration.inSeconds > 0
          ? info.duration
          : (item.duration.inSeconds > 0 ? item.duration : null);

      for (final BiliAudioStream stream in candidates) {
        try {
          final File file = await _downloader.download(
            url: stream.url,
            backupUrls: stream.backupUrls,
            baseName: baseName,
            qualityLabel: stream.label,
            duration: length,
            onProgress: (double progress) {
              _progress[item.bvid] = progress;
              notifyListeners();
            },
          );
          _downloads[item.bvid] = file;
          final String stamp = await _stampMetadata(file, info, item);
          // 只有真正落进公共目录才说「到 Music/Listener」。降级到私有目录时
          // 必须讲清楚，否则用户会按 README 去文件夹里找，却怎么也找不到。
          final String where = MediaSaver.isInPublicMusic(file.path)
              ? ' · 位置：Music/Listener'
              : ' · 位置：应用私有目录（文件管理器里看不到，卸载会一起删掉）';
          _messages.add('${_savedMessage(info, stream, first)}$where$stamp');
          // 保存后顺手重扫一次，让下载的曲子立刻出现在媒体库里。
          // 重扫失败只影响「列表立刻出现」，文件已经在手机里了，
          // 不能因此报成「下载失败」——这正是之前那个假失败提示的来源。
          try {
            await onDownloaded?.call();
          } catch (_) {
            // 忽略：下次启动或手动扫描一样会看到。
          }
          return file;
        } on BiliDownloadException catch (error) {
          lastError = error;
          // 「这一档拿不到」才降档重试；存不进媒体库换几档都一样。
          if (!error.retryable) rethrow;
          _progress[item.bvid] = 0;
          notifyListeners();
        }
      }
      _messages.add(
        '下载失败：从 ${first.label} 起逐档重试都没成功'
        '（${lastError?.message ?? '未知原因'}）',
      );
    } on BiliDownloadException catch (error) {
      _messages.add('下载失败：${error.message}');
    } on BiliException catch (e) {
      _messages.add(e.friendly);
    } catch (e) {
      _messages.add('下载失败：$e');
    } finally {
      _progress.remove(item.bvid);
      notifyListeners();
    }
    return null;
  }

  /// 给刚落盘的音频补上歌名、歌手与封面。
  ///
  /// 失败不改变「下载成功」的结论：文件已经在手机里了，标签可以在编辑页再补。
  /// 返回一段要拼在成功提示后面的话，没做任何事就返回空串。
  Future<String> _stampMetadata(
    File file,
    BiliVideoInfo info,
    BiliSearchResult item,
  ) async {
    String? coverPath;
    final String? cover = info.cover ?? item.cover;
    if (cover != null && cover.startsWith('http')) {
      try {
        final Directory dir = await AppPaths.coverCacheDir();
        coverPath = await _covers.downloadUrl(cover, dir);
      } catch (_) {
        // 补不到封面不影响标签的其它字段。
      }
    }
    final String title = (info.title.isEmpty ? item.title : info.title).trim();
    final String artist =
        (info.owner.trim().isEmpty ? item.author : info.owner).trim();
    if (title.isEmpty) return '';
    final TagWriteResult result = await TagEditor.write(
      file.path,
      title: title,
      artist: artist.isEmpty ? null : artist,
      coverPath: coverPath,
    );
    if (result.ok) return '，已写入歌名与封面';
    if (result.rolledBack) return '，标签没写进去（文件已还原）';
    return '';
  }

  /// 保存成功的提示：降过档要说清楚，否则用户以为自己拿到了 Hi-Res。
  String _savedMessage(
    BiliVideoInfo info,
    BiliAudioStream used,
    BiliAudioStream first,
  ) {
    if (_quality != BiliQuality.auto && !info.has(_quality)) {
      // 视频本身就没这一档，跟「有但拿不到」是两回事，分开说。
      return '已保存（${used.label}）· 这个视频最高只有 ${used.label}';
    }
    if (used.qualityId == first.qualityId) {
      return '已保存（${used.label}）';
    }
    return '已保存（${used.label}）· ${first.label} 拿不到，已自动降档';
  }

  Future<void> openDownloadFolder() async {
    if (Platform.isAndroid) {
      _messages.add('下载保存在 手机存储/Music/Listener，用系统文件管理器或音乐 App 都能看到');
      return;
    }
    final Directory dir = await _downloader.targetDir();
    if (Platform.isMacOS) {
      await Process.run('open', <String>[dir.path]);
    } else if (Platform.isWindows) {
      await Process.run('explorer', <String>[dir.path]);
    } else if (Platform.isLinux) {
      await Process.run('xdg-open', <String>[dir.path]);
    } else {
      _messages.add('下载目录：${dir.path}');
    }
  }

  Future<void> logout() async {
    await auth.logout();
    _user = null;
    notifyListeners();
  }

  @override
  void dispose() {
    unawaited(_messages.close());
    super.dispose();
  }
}
