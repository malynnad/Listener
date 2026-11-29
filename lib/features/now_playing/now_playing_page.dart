import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../controllers/lyric_controller.dart';
import '../../controllers/player_controller.dart';
import '../../core/format.dart';
import '../../core/theme.dart';
import '../../models/lyric.dart';
import '../../models/track.dart';
import '../../widgets/cover_art.dart';
import '../../widgets/cover_picker.dart';
import '../../widgets/lyrics_view.dart';
import '../../widgets/lyric_picker.dart';
import '../../widgets/track_menu.dart';

/// 全屏「正在播放」页：大封面 + 滚动歌词，是歌词的主展示位。
///
/// 重建策略：页面骨架只跟随切歌（`context.select` 取 current），
/// 进度条单独用 [Consumer] 吃 500ms 的位置更新，歌词只吃行号变化。
/// 三层分开之后，播放过程中整页不会跟着进度条一起重建。
class NowPlayingPage extends StatefulWidget {
  const NowPlayingPage({super.key});

  static Route<void> route() {
    return PageRouteBuilder<void>(
      transitionDuration: const Duration(milliseconds: 260),
      reverseTransitionDuration: const Duration(milliseconds: 200),
      pageBuilder: (_, _, _) => const NowPlayingPage(),
      transitionsBuilder: (_, Animation<double> animation, _, Widget child) {
        final Animation<double> curved =
            CurvedAnimation(parent: animation, curve: Curves.easeOutCubic);
        return FadeTransition(
          opacity: curved,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, 0.035),
              end: Offset.zero,
            ).animate(curved),
            child: child,
          ),
        );
      },
    );
  }

  @override
  State<NowPlayingPage> createState() => _NowPlayingPageState();
}

class _NowPlayingPageState extends State<NowPlayingPage> {
  LyricController? _lyric;

  @override
  void initState() {
    super.initState();
    _lyric = context.read<LyricController>();
    // build 期间改 provider 状态会触发断言，推到首帧之后。
    WidgetsBinding.instance.addPostFrameCallback((_) => _lyric?.begin());
  }

  @override
  void dispose() {
    _lyric?.end();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Track? track = context.select<PlayerController, Track?>(
      (PlayerController p) => p.current,
    );

    return Scaffold(
      backgroundColor: AppColors.background,
      body: SafeArea(
        child: track == null
            ? const Center(child: Text('还没有在播放的曲目'))
            : Column(
                children: <Widget>[
                  _TopBar(track: track),
                  Expanded(child: _Body(track: track)),
                ],
              ),
      ),
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({required this.track});

  final Track track;

  @override
  Widget build(BuildContext context) {
    final LyricController lyric = context.watch<LyricController>();
    final String label = lyric.loading
        ? '加载中…'
        : (lyric.doc == null
            ? (track.source == TrackSource.radio ? '直播' : '无歌词')
            : (lyric.pinned
                ? '${lyric.doc!.origin.label}（已固定）'
                : lyric.doc!.origin.label));

    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 0),
      child: Row(
        children: <Widget>[
          IconButton(
            tooltip: '收起',
            onPressed: () => Navigator.of(context).maybePop(),
            icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 28),
          ),
          const Expanded(
            child: Text(
              '正在播放',
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12.5,
                color: AppColors.textSecondary,
                letterSpacing: 1.2,
              ),
            ),
          ),
          if (track.source != TrackSource.radio)
            TextButton.icon(
              onPressed: () => _showLyricsMenu(context, lyric),
              icon: const Icon(Icons.subtitles_outlined, size: 15),
              label: Text(
                label,
                style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
              ),
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
            ),
          IconButton(
            tooltip: '更多',
            onPressed: () => _showMore(context, track, lyric),
            icon: const Icon(Icons.more_horiz_rounded, size: 22),
          ),
        ],
      ),
    );
  }
}

class _Body extends StatelessWidget {
  const _Body({required this.track});

  final Track track;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final bool wide = constraints.maxWidth >= 860;
        return wide
            ? _buildWide(context, constraints)
            : _buildNarrow(context, constraints);
      },
    );
  }

  Widget _buildWide(BuildContext context, BoxConstraints constraints) {
    final double cover = (constraints.maxHeight * 0.46).clamp(180.0, 320.0);
    return Padding(
      padding: const EdgeInsets.fromLTRB(36, 12, 24, 24),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          SizedBox(
            width: 380,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Center(
                  child: CoverArt(
                    source: track.artwork,
                    size: cover,
                    radius: 18,
                    fallbackSeed: track.title,
                  ),
                ),
                const SizedBox(height: 26),
                _TrackHeadline(track: track),
                const SizedBox(height: 22),
                const _ProgressBar(),
                const SizedBox(height: 8),
                const _Controls(compact: false),
              ],
            ),
          ),
          const SizedBox(width: 24),
          Expanded(
            child: _LyricsArea(
              alignment: CrossAxisAlignment.start,
              lineHeight: 44,
              fontSize: 17,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildNarrow(BuildContext context, BoxConstraints constraints) {
    final double cover =
        (constraints.maxWidth * 0.56).clamp(120.0, constraints.maxHeight * 0.34);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: Column(
        children: <Widget>[
          const SizedBox(height: 8),
          CoverArt(
            source: track.artwork,
            size: cover,
            radius: 16,
            fallbackSeed: track.title,
          ),
          const SizedBox(height: 18),
          _TrackHeadline(track: track),
          const SizedBox(height: 6),
          Expanded(
            child: _LyricsArea(
              alignment: CrossAxisAlignment.center,
              lineHeight: 38,
              fontSize: 15,
            ),
          ),
          const _ProgressBar(),
          const _Controls(compact: true),
          const SizedBox(height: 10),
        ],
      ),
    );
  }
}

/// 标题 + 歌手/专辑，点击进入标签编辑。
class _TrackHeadline extends StatelessWidget {
  const _TrackHeadline({required this.track});

  final Track track;

  @override
  Widget build(BuildContext context) {
    final String subtitle = <String?>[
      track.artist,
      track.album,
    ].whereType<String>().where((String s) => s.trim().isNotEmpty).join(' · ');

    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: () => showTagEditor(context, track),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              track.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w700,
                height: 1.25,
              ),
            ),
            const SizedBox(height: 5),
            Row(
              children: <Widget>[
                Flexible(
                  child: Text(
                    subtitle.isEmpty ? _sourceLabel(track.source) : subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                const Icon(Icons.edit_outlined,
                    size: 13, color: AppColors.textSecondary),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _LyricsArea extends StatelessWidget {
  const _LyricsArea({
    required this.alignment,
    required this.lineHeight,
    required this.fontSize,
  });

  final CrossAxisAlignment alignment;
  final double lineHeight;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final LyricController lyric = context.watch<LyricController>();

    if (lyric.loading && lyric.doc == null) {
      return const Center(
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }

    final LyricDoc? doc = lyric.doc;
    if (doc == null || doc.isEmpty) {
      return _EmptyLyric(message: lyric.message);
    }

    final PlayerController player = context.read<PlayerController>();
    return LyricsView(
      doc: doc,
      activeIndex: lyric.activeIndex,
      lineHeight: lineHeight,
      fontSize: fontSize,
      alignment: alignment,
      // 点歌词跳转到那一句，省得拖进度条找位置。
      onSeek: doc.synced
          ? (Duration time) {
              final Duration target =
                  time > const Duration(milliseconds: 300)
                      ? time - const Duration(milliseconds: 300)
                      : Duration.zero;
              player.seek(target);
            }
          : null,
    );
  }
}

class _EmptyLyric extends StatelessWidget {
  const _EmptyLyric({this.message});

  final String? message;

  @override
  Widget build(BuildContext context) {
    final LyricController lyric = context.read<LyricController>();
    final Track? track = lyric.track;
    if (track?.source == TrackSource.radio) {
      return const Center(
        child: Text(
          '电台是直播流，没有歌词',
          style: TextStyle(fontSize: 13, color: AppColors.textSecondary),
        ),
      );
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              Icons.lyrics_outlined,
              size: 38,
              color: AppColors.textSecondary.withValues(alpha: 0.45),
            ),
            const SizedBox(height: 14),
            Text(
              message ?? '暂无歌词',
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 12.5,
                height: 1.5,
                color: AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 18),
            Wrap(
              spacing: 10,
              children: <Widget>[
                OutlinedButton(
                  onPressed: lyric.refresh,
                  child: const Text('重新获取'),
                ),
                OutlinedButton(
                  onPressed: () => _showLyricsMenu(context, lyric),
                  child: const Text('换来源'),
                ),
                OutlinedButton(
                  onPressed: () => showLyricPicker(context, lyric),
                  child: const Text('选版本'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 进度条。拖动时只重建自己，并把数值留在本地状态里。
class _ProgressBar extends StatefulWidget {
  const _ProgressBar();

  @override
  State<_ProgressBar> createState() => _ProgressBarState();
}

class _ProgressBarState extends State<_ProgressBar> {
  double? _dragMs;

  @override
  Widget build(BuildContext context) {
    final PlayerController player = context.watch<PlayerController>();
    if (player.isLive) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 10),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            _LiveDot(),
            SizedBox(width: 7),
            Text(
              '直播中',
              style: TextStyle(fontSize: 11.5, color: AppColors.textSecondary),
            ),
          ],
        ),
      );
    }

    final double maxMs = player.duration.inMilliseconds.toDouble();
    final double value =
        (_dragMs ?? player.position.inMilliseconds.toDouble())
            .clamp(0, maxMs <= 0 ? 1 : maxMs);

    return Column(
      children: <Widget>[
        Slider(
          min: 0,
          max: maxMs <= 0 ? 1 : maxMs,
          value: value,
          onChangeStart: (double v) => setState(() => _dragMs = v),
          onChanged:
              maxMs <= 0 ? null : (double v) => setState(() => _dragMs = v),
          onChangeEnd: (double v) {
            player.seek(Duration(milliseconds: v.round()));
            setState(() => _dragMs = null);
          },
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 22),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: <Widget>[
              Text(
                formatDuration(_dragMs == null
                    ? player.position
                    : Duration(milliseconds: _dragMs!.round())),
                style: _timeStyle,
              ),
              Text(formatDuration(player.duration), style: _timeStyle),
            ],
          ),
        ),
      ],
    );
  }

  static const TextStyle _timeStyle = TextStyle(
    fontSize: 11,
    color: AppColors.textSecondary,
    fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
  );
}

class _Controls extends StatelessWidget {
  const _Controls({required this.compact});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    // 只订阅会改变图标的那几个字段。直接 watch 整个 controller 会让
    // 这排按钮跟着 500ms 的位置更新一起重建，完全没必要。
    final bool playing =
        context.select<PlayerController, bool>((PlayerController p) => p.playing);
    final bool buffering = context
        .select<PlayerController, bool>((PlayerController p) => p.buffering);
    final LoopMode repeat =
        context.select<PlayerController, LoopMode>((PlayerController p) => p.repeat);
    final PlayerController player = context.read<PlayerController>();
    final double main = compact ? 58 : 52;

    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: <Widget>[
        IconButton(
          tooltip: repeat == LoopMode.one ? '单曲循环' : '循环',
          onPressed: player.cycleRepeat,
          iconSize: 19,
          color: repeat == LoopMode.off
              ? AppColors.textSecondary
              : AppColors.accent,
          icon: Icon(
            repeat == LoopMode.one
                ? Icons.repeat_one_rounded
                : Icons.repeat_rounded,
          ),
        ),
        IconButton(
          tooltip: '上一首',
          onPressed: player.previous,
          iconSize: 30,
          icon: const Icon(Icons.skip_previous_rounded),
        ),
        const SizedBox(width: 6),
        SizedBox(
          width: main,
          height: main,
          child: FloatingActionButton(
            heroTag: null,
            elevation: 0,
            backgroundColor: AppColors.accent,
            onPressed: buffering ? null : player.toggle,
            child: buffering
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Color(0xFF1A1510),
                    ),
                  )
                : Icon(
                    playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    size: main * 0.55,
                    color: const Color(0xFF1A1510),
                  ),
          ),
        ),
        const SizedBox(width: 6),
        IconButton(
          tooltip: '下一首',
          onPressed: player.next,
          iconSize: 30,
          icon: const Icon(Icons.skip_next_rounded),
        ),
        IconButton(
          tooltip: '停止',
          onPressed: player.stop,
          iconSize: 19,
          color: AppColors.textSecondary,
          icon: const Icon(Icons.stop_rounded),
        ),
      ],
    );
  }
}

class _LiveDot extends StatelessWidget {
  const _LiveDot();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 6,
      height: 6,
      decoration: const BoxDecoration(
        color: Color(0xFFE2725B),
        shape: BoxShape.circle,
      ),
    );
  }
}

String _sourceLabel(TrackSource source) {
  switch (source) {
    case TrackSource.local:
      return '本地';
    case TrackSource.bilibili:
      return 'B站';
    case TrackSource.radio:
      return '电台';
  }
}

// --------------------------------------------------------------- 弹层

void _showLyricsMenu(BuildContext context, LyricController lyric) {
  final Track? track = lyric.track;
  showModalBottomSheet<void>(
    context: context,
    backgroundColor: AppColors.surface,
    showDragHandle: true,
    builder: (BuildContext sheetContext) {
      return SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 0, 20, 6),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '歌词来源',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                ),
              ),
            ),
            Consumer<LyricController>(
              builder: (BuildContext context, LyricController value, _) {
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    _OriginTile(
                      label: '自动选择',
                      hint: '本地 → 内嵌 → B站字幕 → LRCLIB',
                      selected: value.prefer == null && !value.pinned,
                      onTap: () {
                        Navigator.of(sheetContext).pop();
                        value.useAuto();
                      },
                    ),
                    for (final LyricOrigin origin in value.origins)
                      _OriginTile(
                        label: origin.label,
                        selected: value.doc?.origin == origin,
                        onTap: () {
                          Navigator.of(sheetContext).pop();
                          value.switchTo(origin);
                        },
                      ),
                  ],
                );
              },
            ),
            const Divider(height: 8),
            ListTile(
              dense: true,
              leading: const Icon(Icons.checklist_rounded, size: 20),
              title: const Text('选择歌词版本', style: TextStyle(fontSize: 13.5)),
              subtitle: const Text(
                '搜出多个版本自己挑，选中后固定使用',
                style: TextStyle(fontSize: 11),
              ),
              onTap: () {
                Navigator.of(sheetContext).pop();
                showLyricPicker(context, lyric);
              },
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.refresh_rounded, size: 20),
              title: const Text('重新获取歌词', style: TextStyle(fontSize: 13.5)),
              subtitle: const Text(
                '清掉缓存重新抓取',
                style: TextStyle(fontSize: 11),
              ),
              onTap: () {
                Navigator.of(sheetContext).pop();
                lyric.refresh();
              },
            ),
            if (track != null)
              ListTile(
                dense: true,
                leading: const Icon(Icons.edit_outlined, size: 20),
                title: const Text('编辑歌曲信息', style: TextStyle(fontSize: 13.5)),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  showTagEditor(context, track);
                },
              ),
            const SizedBox(height: 8),
          ],
        ),
      );
    },
  );
}

/// 歌词来源的一项。用 ListTile + 勾选图标而不是 RadioListTile：
/// `groupValue`/`onChanged` 在 Flutter 3.32 起已弃用，换 RadioGroup 又要多一层，
/// 这里本来也不需要单选控件的语义。
class _OriginTile extends StatelessWidget {
  const _OriginTile({
    required this.label,
    required this.selected,
    required this.onTap,
    this.hint,
  });

  final String label;
  final String? hint;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ListTile(
      dense: true,
      onTap: onTap,
      title: Text(
        label,
        style: TextStyle(
          fontSize: 13.5,
          color: selected ? AppColors.accent : AppColors.textPrimary,
        ),
      ),
      subtitle: hint == null
          ? null
          : Text(hint!, style: const TextStyle(fontSize: 11)),
      trailing: selected
          ? const Icon(Icons.check_rounded, size: 18, color: AppColors.accent)
          : null,
    );
  }
}

/// 手动补一张封面。
///
/// 走 `LibraryController.refreshCover`，会先清掉这首的「已确认没有」记录，
/// 否则点多少次都是同一个「没找到」。
void _showMore(BuildContext context, Track track, LyricController lyric) {
  showModalBottomSheet<void>(
    context: context,
    backgroundColor: AppColors.surface,
    showDragHandle: true,
    builder: (BuildContext sheetContext) {
      return SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ListTile(
              dense: true,
              leading: const Icon(Icons.edit_outlined, size: 20),
              title: const Text('编辑歌曲信息', style: TextStyle(fontSize: 13.5)),
              onTap: () {
                Navigator.of(sheetContext).pop();
                showTagEditor(context, track);
              },
            ),
            ListTile(
              dense: true,
              leading: const Icon(Icons.subtitles_outlined, size: 20),
              title: const Text('歌词来源', style: TextStyle(fontSize: 13.5)),
              onTap: () {
                Navigator.of(sheetContext).pop();
                _showLyricsMenu(context, lyric);
              },
            ),
            if (track.source != TrackSource.radio)
              ListTile(
                dense: true,
                leading: const Icon(Icons.image_outlined, size: 20),
                title: const Text('搜索封面', style: TextStyle(fontSize: 13.5)),
                subtitle: const Text(
                  '列出多张候选封面，自己挑一张',
                  style: TextStyle(fontSize: 11),
                ),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  showCoverPicker(context, track);
                },
              ),
            if (track.source == TrackSource.local)
              ListTile(
                dense: true,
                leading: const Icon(Icons.delete_outline_rounded, size: 20),
                title: const Text('从媒体库移除 / 删除文件', style: TextStyle(fontSize: 13.5)),
                onTap: () {
                  Navigator.of(sheetContext).pop();
                  showTrackMenu(context, track, showEnqueue: false);
                },
              ),
            const SizedBox(height: 8),
          ],
        ),
      );
    },
  );
}
