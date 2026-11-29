import 'dart:async';

import 'package:flutter/foundation.dart';

import '../controllers/player_controller.dart';
import '../models/lyric.dart';
import '../models/track.dart';
import '../services/lyric_providers.dart';
import '../services/lyric_service.dart';

/// 歌词状态：当前曲目的歌词文档 + 用户手动选定的来源。
///
/// 性能要点：当前行号用独立的 [ValueNotifier] 推送，**不**走
/// [notifyListeners]。播放位置每 500ms 变一次，如果让它驱动整棵歌词列表
/// 重建，低端机上滚动会持续掉帧；行号不变时这里一次重建都不会发生。
class LyricController extends ChangeNotifier {
  LyricController({
    required PlayerController player,
    required LyricService service,
  })  : _player = player,
        _service = service;

  final PlayerController _player;
  final LyricService _service;

  /// 当前高亮的行号，-1 表示还没到第一行（或歌词没有时间轴）。
  final ValueNotifier<int> activeIndex = ValueNotifier<int>(-1);

  LyricDoc? _doc;
  Track? _track;
  bool _loading = false;
  bool _attached = false;
  bool _disposed = false;
  String? _message;
  LyricOrigin? _prefer;
  bool _pinned = false;
  List<LyricOrigin> _origins = <LyricOrigin>[];
  int _seq = 0;

  LyricDoc? get doc => _doc;
  Track? get track => _track;
  bool get loading => _loading;
  String? get message => _message;
  bool get hasLyric => _doc != null && !_doc!.isEmpty;

  /// 当前展示的是不是用户手动挑定并固定下来的版本。
  bool get pinned => _pinned;

  /// 手动选定的来源；null 表示按默认优先级自动选择。
  LyricOrigin? get prefer => _prefer;

  /// 当前曲目可用的来源列表，供界面做切换。
  List<LyricOrigin> get origins => List<LyricOrigin>.unmodifiable(_origins);

  /// 进入歌词页面时调用：开始跟随播放器并抓取当前曲目的歌词。
  void begin() {
    if (_attached || _disposed) return;
    _attached = true;
    _player.addListener(_onPlayerChanged);
    _syncTrack();
  }

  /// 离开歌词页面时调用，避免页面不在前台还持续比对行号。
  void end() {
    if (!_attached) return;
    _attached = false;
    _player.removeListener(_onPlayerChanged);
  }

  void _onPlayerChanged() {
    if (_disposed) return;
    final Track? current = _player.current;
    if (current?.id != _track?.id) {
      _syncTrack();
    }
    _updateActive(_player.position);
  }

  void _syncTrack() {
    final Track? current = _player.current;
    _track = current;
    _doc = null;
    _message = null;
    _prefer = null;
    _pinned = false;
    _origins = current == null ? <LyricOrigin>[] : _service.originsFor(current);
    _setActive(-1);
    if (current == null) {
      notifyListeners();
      return;
    }
    unawaited(_load(current));
  }

  /// 当前曲目被重命名：把固定的歌词版本搬到新路径，并重新解析一次。
  ///
  /// 必须重解析：本地歌词来源读的是「同目录同名 .lrc」，音频改了名，
  /// 缓存 key 也就变了，不重来会一直显示「没有歌词」。
  Future<void> remapTrack(Track before, Track after) async {
    await _service.remapTrack(before, after);
    if (_disposed || _track?.id != before.id) return;
    _track = after;
    _origins = _service.originsFor(after);
    notifyListeners();
    unawaited(_load(after));
  }

  Future<void> _load(Track track, {LyricOrigin? prefer, bool force = false}) async {
    final int seq = ++_seq;
    _loading = true;
    _message = null;
    _prefer = prefer;
    notifyListeners();

    LyricLookup result;
    if (prefer == null) {
      result = await _service.resolve(track, forceRefresh: force);
    } else {
      result = await _service.fromOrigin(track, prefer, forceRefresh: force);
    }
    if (seq != _seq || _disposed) return;

    _loading = false;
    _doc = result.doc;
    _pinned = result.doc?.origin == LyricOrigin.manual;
    if (result.doc == null) {
      _message = _missMessage(track, result);
    }
    notifyListeners();
    _updateActive(_player.position);
  }

  String _missMessage(Track track, LyricLookup result) {
    if (track.source == TrackSource.radio) {
      return '电台是直播流，没有歌词';
    }
    // 请求失败和「确实没有」必须分开说：前者重试有用，后者重试没用。
    final String? error = result.error;
    if (error != null) {
      final String names =
          result.tried.map((LyricOrigin o) => o.label).join(' / ');
      return '$error（已尝试 $names，可点「重新获取歌词」重试）';
    }
    if (result.tried.isEmpty) return '这首曲子没有可用的歌词来源';
    final String names = result.tried.map((LyricOrigin o) => o.label).join(' / ');
    return '没有找到歌词（已尝试 $names）';
  }

  /// 手动切换来源。
  ///
  /// **必须绕过缓存**：用户点来源就是「我要你现在去查一次」。如果沿用缓存，
  /// 之前任何一次失败留下的负缓存会让这个来源永远显示「没有歌词」，
  /// 用户点多少次都一样，看起来就像功能坏了。
  Future<void> switchTo(LyricOrigin origin) async {
    final Track? track = _track;
    if (track == null) return;
    await _load(track, prefer: origin, force: true);
  }

  /// 回到自动优先级。
  ///
  /// 会先解除手动固定：不然「自动选择」看上去点了没反应——每次 resolve
  /// 都还是读到那个固定文件。
  Future<void> useAuto() async {
    final Track? track = _track;
    if (track == null) return;
    await _service.unpin(track);
    await _load(track);
  }

  /// 曲目的歌词来源变了（用户刚保存了同名 `.lrc`、或换了一份歌词）。
  ///
  /// 只清缓存还不够：正在放的这首如果不重查，界面上仍然是旧结果，
  /// 用户会以为保存没生效。
  Future<void> invalidate(Track track) async {
    await _service.invalidate(track);
    if (_disposed) return;
    final Track? current = _track;
    if (current != null && current.id == track.id) {
      await _load(track);
    }
  }

  /// 搜出所有可选的歌词版本（用户点「选择歌词版本」时用）。
  Future<List<LyricCandidate>> searchAlternatives() async {
    final Track? track = _track;
    if (track == null) return const <LyricCandidate>[];
    return _service.candidates(track);
  }

  /// 采用用户挑中的版本，并固定下来。
  Future<void> applyCandidate(LyricCandidate candidate) async {
    final Track? track = _track;
    if (track == null) return;
    await _service.pin(track, candidate);
    // 让还在路上的自动查询作废，否则它回来会把刚选的版本顶掉。
    _seq++;
    _loading = false;
    _doc = candidate.doc;
    _message = null;
    _prefer = null;
    _pinned = true;
    notifyListeners();
    _updateActive(_player.position);
  }

  /// 清缓存重抓（用户点「重新获取」时用）。
  Future<void> refresh() async {
    final Track? track = _track;
    if (track == null) return;
    await _service.invalidate(track);
    await _load(track, prefer: _prefer, force: true);
  }

  void _updateActive(Duration position) {
    final LyricDoc? doc = _doc;
    if (doc == null || !doc.synced) {
      _setActive(-1);
      return;
    }
    _setActive(doc.indexAt(position));
  }

  void _setActive(int index) {
    if (_disposed) return;
    if (activeIndex.value != index) activeIndex.value = index;
  }

  @override
  void dispose() {
    _disposed = true;
    end();
    activeIndex.dispose();
    super.dispose();
  }
}
