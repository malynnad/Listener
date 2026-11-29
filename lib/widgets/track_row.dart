import 'package:flutter/material.dart';

import '../core/format.dart';
import '../core/theme.dart';
import '../models/track.dart';
import 'cover_art.dart';
import 'favorite_button.dart';

/// 曲目行：媒体库、专辑/艺人详情、播放列表详情共用。
///
/// 只负责「显示 + 点击」，不掺业务逻辑——编辑入口在「下载与编辑」页，
/// 这里的菜单只管播放相关的操作（加入队列、收藏、移除）。
class TrackRow extends StatefulWidget {
  const TrackRow({
    super.key,
    required this.track,
    required this.active,
    required this.onTap,
    this.index,
    this.onMenu,
    this.trailing,
  });

  final Track track;
  final bool active;
  final VoidCallback onTap;

  /// 传了就在最左边显示序号。
  final int? index;

  /// 行尾「更多」与长按共用。
  final VoidCallback? onMenu;

  /// 行尾自定义控件（默认是收藏 + 更多）。
  final Widget? trailing;

  @override
  State<TrackRow> createState() => _TrackRowState();
}

class _TrackRowState extends State<TrackRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final bool compact = MediaQuery.sizeOf(context).width < 760;
    final Track track = widget.track;
    final String subtitle = <String>[
      if ((track.artist ?? '').trim().isNotEmpty) track.artist!.trim(),
      if ((track.album ?? '').trim().isNotEmpty) track.album!.trim(),
    ].join(' · ');

    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: InkWell(
        onTap: widget.onTap,
        onLongPress: widget.onMenu,
        child: Container(
          color: _hover
              ? AppColors.surfaceHigh.withValues(alpha: 0.6)
              : Colors.transparent,
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
          child: Row(
            children: <Widget>[
              if (widget.index != null)
                SizedBox(
                  width: 28,
                  child: Text(
                    '${widget.index! + 1}',
                    style: TextStyle(
                      fontSize: 12,
                      color: widget.active
                          ? AppColors.accent
                          : AppColors.textSecondary,
                    ),
                  ),
                ),
              CoverArt(
                source: track.artwork,
                size: 42,
                fallbackSeed: track.title,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      track.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w500,
                        color: widget.active
                            ? AppColors.accent
                            : AppColors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11.5,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              if ((track.extra ?? '').isNotEmpty && !compact)
                Padding(
                  padding: const EdgeInsets.only(right: 12),
                  child: Text(
                    track.extra!,
                    style: const TextStyle(
                      fontSize: 10.5,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ),
              Text(
                formatDuration(track.duration),
                style: const TextStyle(
                  fontSize: 11.5,
                  color: AppColors.textSecondary,
                ),
              ),
              const SizedBox(width: 4),
              if (widget.trailing != null)
                widget.trailing!
              else ...<Widget>[
                FavoriteButton(track: track, size: 18),
                if (widget.onMenu != null)
                  IconButton(
                    tooltip: '更多',
                    visualDensity: VisualDensity.compact,
                    onPressed: widget.onMenu,
                    icon: const Icon(Icons.more_horiz_rounded, size: 20),
                  ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
