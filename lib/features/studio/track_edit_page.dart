import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../controllers/lyric_controller.dart';
import '../../controllers/player_controller.dart';
import '../../core/theme.dart';
import '../../models/lyric.dart';
import '../../models/track.dart';
import '../../services/cover_service.dart';
import '../../services/lyric_providers.dart';
import '../../services/metadata_service.dart';
import '../../services/tag_editor.dart';
import '../../widgets/cover_art.dart';
import '../../widgets/cover_picker.dart';
import '../library/library_controller.dart';

/// 曲目编辑页：封面、歌名、歌手、专辑、年份、曲目号、歌词。
///
/// 这是「下载」与「本地扫描」共用的落点：用户从搜索页下载完自动进来，
/// 从本地列表点进来也是这里。保存时一次性写回文件标签（+ 同名 `.lrc`），
/// 写不进去才退到应用内覆盖层，并在页面底部如实说明改动落在哪。
class TrackEditPage extends StatefulWidget {
  const TrackEditPage({
    super.key,
    required this.track,
    this.autoFill = false,
  });

  final Track track;

  /// 刚下载完的曲目：直接查一次 iTunes / LRCLIB 把能补的补上。
  final bool autoFill;

  @override
  State<TrackEditPage> createState() => _TrackEditPageState();
}

class _TrackEditPageState extends State<TrackEditPage> {
  late Track _track = widget.track;

  late final TextEditingController _title =
      TextEditingController(text: widget.track.title);
  late final TextEditingController _artist =
      TextEditingController(text: widget.track.artist ?? '');
  late final TextEditingController _album =
      TextEditingController(text: widget.track.album ?? '');
  late final TextEditingController _year = TextEditingController(
    text: (widget.track.year ?? 0) > 0 ? '${widget.track.year}' : '',
  );
  late final TextEditingController _trackNo = TextEditingController(
    text: (widget.track.trackNumber ?? 0) > 0
        ? '${widget.track.trackNumber}'
        : '',
  );
  final TextEditingController _lyrics = TextEditingController();

  String? _coverPreview;
  String? _coverPath;
  String? _lyricsOrigin;
  String? _hint;
  bool _lyricsDirty = false;
  bool _filling = false;
  bool _fetchingLyrics = false;
  bool _saving = false;
  bool _loadingLyrics = true;

  bool get _local => _track.source == TrackSource.local;

  @override
  void initState() {
    super.initState();
    _coverPreview = _track.artwork;
    _coverPath = _track.artworkIsLocal ? _track.artwork : null;
    // 头部那块「封面 + 歌名 + 歌手·专辑·年份」是输入框的回显，
    // 不监听的话打字时上面永远停在打开页面那一刻的旧值。
    for (final TextEditingController controller in <TextEditingController>[
      _title,
      _artist,
      _album,
      _year,
    ]) {
      controller.addListener(_onFieldChanged);
    }
    _loadExistingLyrics();
    if (widget.autoFill) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _autoFill(initial: true));
    }
  }

  void _onFieldChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    for (final TextEditingController controller in <TextEditingController>[
      _title,
      _artist,
      _album,
      _year,
    ]) {
      controller.removeListener(_onFieldChanged);
    }
    _title.dispose();
    _artist.dispose();
    _album.dispose();
    _year.dispose();
    _trackNo.dispose();
    _lyrics.dispose();
    super.dispose();
  }

  /// 当前表单内容对应的曲目（查歌词、补全都要用「用户正在改的名字」）。
  Track _draft() => _track.copyWith(
        title: _title.text.trim().isEmpty ? _track.title : _title.text.trim(),
        artist: _artist.text.trim(),
        album: _album.text.trim(),
      );

  /// 把已经存在的歌词读出来：正在播放的那首直接用歌词控制器的结果，
  /// 否则读同名 `.lrc`。
  Future<void> _loadExistingLyrics() async {
    String? text;
    LyricOrigin? origin;
    try {
      final LyricController lyric = context.read<LyricController>();
      final LyricDoc? doc = lyric.track?.id == _track.id ? lyric.doc : null;
      if (doc != null && doc.lines.isNotEmpty) {
        text = _docToText(doc);
        origin = doc.origin;
      } else if (_local) {
        final String path = p.setExtension(_track.uri, '.lrc');
        final File file = File(path);
        if (await file.exists()) {
          final String raw = decodeLyricBytes(await file.readAsBytes());
          if (raw.trim().isNotEmpty) {
            text = raw.trim();
            origin = LyricOrigin.localFile;
          }
        }
      }
    } catch (_) {
      // 读不到就当没有歌词，不用打扰用户。
    }
    if (!mounted) return;
    setState(() {
      _loadingLyrics = false;
      if (text != null && text.trim().isNotEmpty) {
        _lyrics.text = text.trim();
        _lyricsOrigin = origin?.label;
        _lyricsDirty = false;
      }
    });
  }

  String _docToText(LyricDoc doc) {
    final StringBuffer buffer = StringBuffer();
    for (final LyricLine line in doc.lines) {
      if (line.text.trim().isEmpty) continue;
      buffer.writeln(line.text);
    }
    return buffer.toString().trim();
  }

  /// 一键补全：iTunes 给专辑/年份/曲目号/封面，LRCLIB 给歌词与专辑名。
  ///
  /// 只填**空着的**字段。用户手写过的值不能被自动结果盖掉——那种「我刚改完
  /// 又被改回去」的体验比补不到信息糟糕得多。
  Future<void> _autoFill({bool initial = false}) async {
    if (_filling) return;
    setState(() => _filling = true);
    final TrackSuggestion suggestion = await MetadataService().suggest(_draft());
    if (!mounted) return;
    int filled = 0;
    setState(() {
      _filling = false;
      if (_album.text.trim().isEmpty && suggestion.album != null) {
        _album.text = suggestion.album!;
        filled++;
      }
      if (_year.text.trim().isEmpty && suggestion.year != null) {
        _year.text = '${suggestion.year}';
        filled++;
      }
      if (_trackNo.text.trim().isEmpty && suggestion.trackNumber != null) {
        _trackNo.text = '${suggestion.trackNumber}';
        filled++;
      }
      if (_coverPath == null && suggestion.coverPath != null) {
        _coverPath = suggestion.coverPath;
        _coverPreview = suggestion.coverPath;
        filled++;
      }
      if (_lyrics.text.trim().isEmpty && suggestion.lyrics != null) {
        _lyrics.text = suggestion.lyrics!;
        _lyricsOrigin = suggestion.lyricsSynced
            ? 'LRCLIB（带时间轴）'
            : 'LRCLIB（纯文本）';
        _lyricsDirty = true;
        filled++;
      }
    });
    final String message = filled == 0
        ? (suggestion.notes.isEmpty
            ? '没有查到新的信息，可以手动填写或改个更标准的歌名再试'
            : suggestion.notes.join('；'))
        : '${suggestion.summary}（共 $filled 项）';
    _toast(message, seconds: filled == 0 ? 6 : 3);
    if (initial && filled > 0) {
      _hint = '已自动补全，确认无误后点右下角「保存」写回文件';
      setState(() {});
    }
  }

  Future<void> _fetchLyrics() async {
    if (_fetchingLyrics) return;
    setState(() => _fetchingLyrics = true);
    final LrclibProvider provider = LrclibProvider();
    String? raw;
    String? error;
    try {
      raw = await provider.fetch(_draft());
    } on LyricFetchError catch (failure) {
      error = failure.message;
    } catch (failure) {
      error = '$failure';
    }
    if (!mounted) return;
    setState(() {
      _fetchingLyrics = false;
      if (raw != null && raw.trim().isNotEmpty) {
        _lyrics.text = raw.trim();
        _lyricsOrigin = 'LRCLIB';
        _lyricsDirty = true;
      }
    });
    if (raw == null || raw.trim().isEmpty) {
      _toast(error ?? 'LRCLIB 没有这首的歌词，可以改个更标准的歌名再试');
    } else {
      _toast('已取到歌词，保存时一起写回');
    }
  }

  Future<void> _pickCover() async {
    final CoverCandidate? candidate =
        await pickCoverCandidate(context, _draft());
    if (candidate == null || !mounted) return;
    setState(() {
      _coverPreview = candidate.artworkUrl;
      // 保存时统一下载落盘：现在下载了但用户点取消，缓存里就多一张没用的图。
      _coverPath = null;
      _pendingCover = candidate;
    });
  }

  CoverCandidate? _pendingCover;

  Future<void> _save() async {
    if (_saving) return;
    final String title = _title.text.trim();
    if (title.isEmpty) {
      _toast('歌曲名不能为空');
      return;
    }
    setState(() => _saving = true);
    final LibraryController library = context.read<LibraryController>();
    final PlayerController player = context.read<PlayerController>();

    // 用户这次挑了封面：先下载到本地，再和其它字段一起写。
    String? coverPath = _coverPath;
    final CoverCandidate? pending = _pendingCover;
    if (pending != null) {
      try {
        coverPath = await library.downloadCover(pending);
        if (coverPath == null) {
          _toast('封面下载失败，其它信息照常保存');
        }
      } catch (error) {
        _toast('封面下载失败：$error');
      }
    }

    final int? yearValue = int.tryParse(_year.text.trim());
    final int? trackNoValue = int.tryParse(_trackNo.text.trim());

    final TagEditOutcome outcome = await library.updateTags(
      _track,
      title: title,
      artist: _artist.text.trim(),
      album: _album.text.trim(),
      year: yearValue ?? (_track.year != null ? 0 : null),
      trackNumber: trackNoValue ?? (_track.trackNumber != null ? 0 : null),
      coverPath: coverPath,
      lyrics: _lyrics.text.trim().isEmpty ? null : _lyrics.text,
    );
    if (!mounted) return;

    final Track latest = outcome.track ?? _track;
    if (latest.id == _track.id) {
      player.patchTrack(
        _track.id,
        title: title,
        artist: _artist.text.trim(),
        album: _album.text.trim(),
      );
    }

    // 歌词写成同名 .lrc：「本地歌词」来源就是按这个文件找的，
    // 只嵌进标签的话，切到「本地歌词」仍然是「没有」。
    String lyricsNote = '';
    if (_lyricsDirty && _lyrics.text.trim().isNotEmpty) {
      final ({bool ok, String message}) saved =
          await library.saveLyrics(latest, _lyrics.text);
      lyricsNote = saved.ok ? '，${saved.message}' : '，歌词没能落盘（${saved.message}）';
    }

    if (!mounted) return;
    setState(() {
      _saving = false;
      _track = latest;
      _coverPath = coverPath;
      _pendingCover = null;
      _lyricsDirty = false;
      _hint = null;
    });
    _toast('${outcome.message}$lyricsNote', seconds: 6);
    if (outcome.needsPermission) {
      final bool granted = await library.requestWriteAccess();
      if (granted && mounted) _toast('已授权，重新点一次保存即可写入文件');
    }
  }

  void _toast(String message, {int seconds = 4}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(message), duration: Duration(seconds: seconds)),
      );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.surface,
        title: Text(
          _local ? '编辑本地曲目' : '编辑曲目信息',
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        ),
        actions: <Widget>[
          TextButton.icon(
            onPressed: _filling ? null : () => _autoFill(),
            icon: _filling
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.auto_fix_high_rounded, size: 16),
            label: const Text('自动补全'),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 120),
          children: <Widget>[
            _buildHead(),
            const SizedBox(height: 20),
            _Field(
              label: '歌曲名',
              controller: _title,
              hint: '必填',
            ),
            _Field(
              label: '歌手',
              controller: _artist,
              hint: '用于匹配封面与歌词',
            ),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  flex: 3,
                  child: _Field(label: '专辑', controller: _album),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: _Field(
                    label: '年份',
                    controller: _year,
                    keyboardType: TextInputType.number,
                    hint: '如 2005',
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 2,
                  child: _Field(
                    label: '曲目号',
                    controller: _trackNo,
                    keyboardType: TextInputType.number,
                    hint: '可选',
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            _buildLyrics(),
            if (_hint != null) ...<Widget>[
              const SizedBox(height: 16),
              Text(
                _hint!,
                style: const TextStyle(
                  fontSize: 11.5,
                  height: 1.5,
                  color: AppColors.accent,
                ),
              ),
            ],
            const SizedBox(height: 18),
            _buildFootNote(),
          ],
        ),
      ),
      bottomNavigationBar: SafeArea(
        child: Container(
          padding: const EdgeInsets.fromLTRB(20, 10, 20, 10),
          decoration: const BoxDecoration(
            color: AppColors.surface,
            border: Border(top: BorderSide(color: AppColors.border)),
          ),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  _local ? p.basename(_track.uri) : '网络曲目（无本地文件）',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11,
                    height: 1.4,
                    color: AppColors.textSecondary,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              FilledButton.icon(
                onPressed: _saving ? null : _save,
                icon: _saving
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.save_rounded, size: 16),
                label: const Text('保存'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildHead() {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        GestureDetector(
          onTap: _pickCover,
          child: Stack(
            children: <Widget>[
              CoverArt(
                source: _coverPreview,
                size: 104,
                radius: 12,
                fallbackSeed: _title.text,
              ),
              Positioned(
                right: 4,
                bottom: 4,
                child: Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.55),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: const Icon(
                    Icons.photo_camera_outlined,
                    size: 14,
                    color: Colors.white,
                  ),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 16),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              const SizedBox(height: 4),
              Text(
                _title.text.trim().isEmpty ? '（未命名）' : _title.text.trim(),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  height: 1.35,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                <String>[
                  if (_artist.text.trim().isNotEmpty) _artist.text.trim(),
                  if (_album.text.trim().isNotEmpty) _album.text.trim(),
                  if (_year.text.trim().isNotEmpty) _year.text.trim(),
                ].join(' · '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 11.5,
                  height: 1.5,
                  color: AppColors.textSecondary,
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  OutlinedButton.icon(
                    onPressed: _pickCover,
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                    icon: const Icon(Icons.image_search_rounded, size: 15),
                    label: const Text('搜索封面'),
                  ),
                  if (_local)
                    OutlinedButton.icon(
                      onPressed: () =>
                          context.read<PlayerController>().playSingle(_track),
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                      icon: const Icon(Icons.play_arrow_rounded, size: 15),
                      label: const Text('试听'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildLyrics() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Row(
          children: <Widget>[
            const Text(
              '歌词',
              style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
            ),
            const SizedBox(width: 8),
            if (_lyricsOrigin != null)
              Expanded(
                child: Text(
                  '来源：$_lyricsOrigin',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 10.5,
                    color: AppColors.textSecondary,
                  ),
                ),
              )
            else
              const Spacer(),
            TextButton.icon(
              onPressed: _fetchingLyrics ? null : _fetchLyrics,
              style: TextButton.styleFrom(visualDensity: VisualDensity.compact),
              icon: _fetchingLyrics
                  ? const SizedBox(
                      width: 13,
                      height: 13,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.download_rounded, size: 15),
              label: const Text('从 LRCLIB 获取'),
            ),
            if (_lyrics.text.trim().isNotEmpty)
              IconButton(
                tooltip: '清空',
                visualDensity: VisualDensity.compact,
                onPressed: () => setState(() {
                  _lyrics.clear();
                  _lyricsOrigin = null;
                  _lyricsDirty = true;
                }),
                icon: const Icon(Icons.backspace_outlined, size: 16),
              ),
          ],
        ),
        const SizedBox(height: 6),
        TextField(
          controller: _lyrics,
          minLines: 8,
          maxLines: 18,
          onChanged: (_) => setState(() => _lyricsDirty = true),
          style: const TextStyle(fontSize: 12.5, height: 1.55),
          decoration: InputDecoration(
            hintText: _loadingLyrics
                ? '正在读取已有歌词…'
                : '[00:12.00] 可以直接粘贴 LRC，或点右上角从 LRCLIB 取\n'
                    '保存时写成同名 .lrc，媒体库的「本地歌词」就能读到',
          ),
        ),
        if (_local)
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Text(
              '保存后会同时写入文件内嵌歌词，并生成同名 .lrc。',
              style: TextStyle(fontSize: 10.5, color: AppColors.textSecondary),
            ),
          ),
      ],
    );
  }

  Widget _buildFootNote() {
    final String note = _local
        ? '保存会写回音频文件（歌名/歌手/专辑/年份/曲目号/歌词/封面），'
            '文件名跟着改成「歌手 - 歌名」。写不进去时改动只保存在 Listener 内。'
        : '网络曲目没有本地文件，改动只保存在 Listener 内，'
            '影响显示与搜索，不改动任何文件。';
    return Text(
      note,
      style: const TextStyle(
        fontSize: 11,
        height: 1.6,
        color: AppColors.textSecondary,
      ),
    );
  }
}

class _Field extends StatelessWidget {
  const _Field({
    required this.label,
    required this.controller,
    this.hint,
    this.keyboardType,
  });

  final String label;
  final TextEditingController controller;
  final String? hint;
  final TextInputType? keyboardType;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: TextField(
        controller: controller,
        keyboardType: keyboardType,
        style: const TextStyle(fontSize: 13.5),
        decoration: InputDecoration(labelText: label, hintText: hint),
      ),
    );
  }
}
