import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../models/lyric.dart';

/// 滚动歌词视图。
///
/// 只跟随 [activeIndex]（行号变化才推一次），不跟播放位置轮询，
/// 因此播放过程中这里几乎没有重建开销。行高固定，滚动偏移可以直接算，
/// 不需要 `ensureVisible` 那种每帧查几何信息的做法。
class LyricsView extends StatefulWidget {
  const LyricsView({
    super.key,
    required this.doc,
    required this.activeIndex,
    this.onSeek,
    this.lineHeight = 36,
    this.fontSize = 15,
    this.alignment = CrossAxisAlignment.center,
  });

  final LyricDoc doc;
  final ValueListenable<int> activeIndex;

  /// 点击某行跳转到该时间点。为 null 时不可点。
  final ValueChanged<Duration>? onSeek;

  final double lineHeight;
  final double fontSize;
  final CrossAxisAlignment alignment;

  @override
  State<LyricsView> createState() => _LyricsViewState();
}

class _LyricsViewState extends State<LyricsView> {
  final ScrollController _scroll = ScrollController();

  /// 用户手动拖动后短暂停止自动滚动，否则一边拖一边被拉回当前行，很难翻看。
  DateTime _holdUntil = DateTime.fromMillisecondsSinceEpoch(0);
  int _lastIndex = -1;

  @override
  void initState() {
    super.initState();
    widget.activeIndex.addListener(_onActiveChanged);
    _lastIndex = widget.activeIndex.value;
    // 进场就定位到当前行，避免从第一行一路滚下来。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollTo(widget.activeIndex.value, animate: false);
    });
  }

  @override
  void didUpdateWidget(covariant LyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.activeIndex != widget.activeIndex) {
      oldWidget.activeIndex.removeListener(_onActiveChanged);
      widget.activeIndex.addListener(_onActiveChanged);
      _lastIndex = widget.activeIndex.value;
    }
    if (oldWidget.doc != widget.doc) {
      _lastIndex = widget.activeIndex.value;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollTo(_lastIndex, animate: false);
      });
    }
  }

  @override
  void dispose() {
    widget.activeIndex.removeListener(_onActiveChanged);
    _scroll.dispose();
    super.dispose();
  }

  void _onActiveChanged() {
    final int index = widget.activeIndex.value;
    if (index == _lastIndex) return;
    _lastIndex = index;
    if (DateTime.now().isBefore(_holdUntil)) return;
    _scrollTo(index, animate: true);
  }

  void _scrollTo(int index, {required bool animate}) {
    if (!mounted || !_scroll.hasClients) return;
    if (!widget.doc.synced) return;
    final double viewport = _scroll.position.viewportDimension;
    // 上下各留半屏 padding，让首行和末行也能滚到正中。
    final double padding = (viewport - widget.lineHeight) / 2;
    final double raw = padding + index * widget.lineHeight - padding;
    final double max = _scroll.position.maxScrollExtent;
    final double target = raw.clamp(0.0, max <= 0 ? 0.0 : max);
    if (!animate) {
      _scroll.jumpTo(target);
      return;
    }
    unawaited(_scroll.animateTo(
      target,
      duration: const Duration(milliseconds: 340),
      curve: Curves.easeOutCubic,
    ));
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.doc.synced) {
      return _buildPlain();
    }
    return NotificationListener<ScrollNotification>(
      onNotification: (ScrollNotification notification) {
        if (notification is ScrollStartNotification &&
            notification.dragDetails != null) {
          // 手动拖动后给 3 秒缓冲，够用户看完一段再回到当前行。
          _holdUntil = DateTime.now().add(const Duration(seconds: 3));
        }
        return false;
      },
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final double padding =
              ((constraints.maxHeight - widget.lineHeight) / 2).clamp(0.0, 400.0);
          return ValueListenableBuilder<int>(
            valueListenable: widget.activeIndex,
            builder: (BuildContext context, int active, _) {
              return ListView.builder(
                controller: _scroll,
                itemExtent: widget.lineHeight,
                padding: EdgeInsets.symmetric(vertical: padding),
                itemCount: widget.doc.lines.length,
                physics: const BouncingScrollPhysics(),
                itemBuilder: (BuildContext context, int index) {
                  final LyricLine line = widget.doc.lines[index];
                  final bool current = index == active;
                  final bool passed = active >= 0 && index < active;
                  return _LyricLineTile(
                    text: line.text,
                    current: current,
                    passed: passed,
                    fontSize: widget.fontSize,
                    alignment: widget.alignment,
                    onTap: widget.onSeek == null
                        ? null
                        : () => widget.onSeek!(line.time),
                  );
                },
              );
            },
          );
        },
      ),
    );
  }

  /// 无时间轴的纯文本：整段静态展示，不做高亮跟随。
  Widget _buildPlain() {
    return ListView.builder(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
      itemCount: widget.doc.lines.length,
      itemBuilder: (BuildContext context, int index) {
        return Padding(
          padding: EdgeInsets.symmetric(vertical: widget.lineHeight / 4),
          child: Text(
            widget.doc.lines[index].text,
            textAlign: widget.alignment == CrossAxisAlignment.start
                ? TextAlign.start
                : TextAlign.center,
            style: TextStyle(
              fontSize: widget.fontSize,
              height: 1.5,
              color: AppColors.textSecondary,
            ),
          ),
        );
      },
    );
  }
}

class _LyricLineTile extends StatelessWidget {
  const _LyricLineTile({
    required this.text,
    required this.current,
    required this.passed,
    required this.fontSize,
    required this.alignment,
    this.onTap,
  });

  final String text;
  final bool current;
  final bool passed;
  final double fontSize;
  final CrossAxisAlignment alignment;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final Color color = current
        ? AppColors.accent
        : passed
            ? AppColors.textSecondary.withValues(alpha: 0.65)
            : AppColors.textSecondary;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
        alignment: alignment == CrossAxisAlignment.start
            ? Alignment.centerLeft
            : Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: AnimatedDefaultTextStyle(
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
          style: TextStyle(
            fontSize: current ? fontSize * 1.14 : fontSize,
            fontWeight: current ? FontWeight.w600 : FontWeight.w400,
            color: color,
            height: 1.25,
          ),
          child: Text(
            text,
            maxLines: 2,
            textAlign: alignment == CrossAxisAlignment.start
                ? TextAlign.start
                : TextAlign.center,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ),
    );
  }
}
