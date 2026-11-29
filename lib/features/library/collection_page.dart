import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../controllers/player_controller.dart';
import '../../core/theme.dart';
import '../../models/track.dart';
import '../../widgets/cover_art.dart';
import '../../widgets/track_menu.dart';
import '../../widgets/track_row.dart';

/// 一张专辑 / 一位艺人的详情页：大封面 + 曲目列表 + 播放全部。
///
/// 专辑与艺人在数据结构上是同一件事（一组曲目），所以共用一个页面，
/// 只是副标题和排序不同。
class CollectionPage extends StatelessWidget {
  const CollectionPage({
    super.key,
    required this.title,
    required this.tracks,
    this.subtitle,
    this.artwork,
  });

  final String title;
  final String? subtitle;
  final String? artwork;
  final List<Track> tracks;

  @override
  Widget build(BuildContext context) {
    final PlayerController player = context.watch<PlayerController>();
    final int totalSeconds = tracks.fold<int>(
      0,
      (int sum, Track t) => sum + (t.duration?.inSeconds ?? 0),
    );
    final String meta = <String>[
      if ((subtitle ?? '').trim().isNotEmpty) subtitle!.trim(),
      '${tracks.length} 首',
      if (totalSeconds > 0)
        '${(totalSeconds / 60).round()} 分钟',
    ].join(' · ');

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.surface,
        title: Text(title, style: const TextStyle(fontSize: 15.5)),
      ),
      body: SafeArea(
        child: CustomScrollView(
          slivers: <Widget>[
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(24, 18, 24, 12),
                child: Row(
                  children: <Widget>[
                    CoverArt(
                      source: artwork,
                      size: 116,
                      radius: 14,
                      fallbackSeed: title,
                    ),
                    const SizedBox(width: 18),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 19,
                              fontWeight: FontWeight.w700,
                              height: 1.3,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            meta,
                            style: const TextStyle(
                              fontSize: 11.5,
                              color: AppColors.textSecondary,
                            ),
                          ),
                          const SizedBox(height: 14),
                          FilledButton.icon(
                            onPressed: tracks.isEmpty
                                ? null
                                : () => player.playAll(tracks),
                            icon: const Icon(Icons.play_arrow_rounded, size: 18),
                            label: const Text('播放全部'),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            SliverList.builder(
              itemCount: tracks.length,
              itemBuilder: (BuildContext context, int index) {
                final Track track = tracks[index];
                return TrackRow(
                  index: index,
                  track: track,
                  active: player.current?.id == track.id,
                  onTap: () => player.playAll(tracks, at: index),
                  onMenu: () => showTrackMenu(
                    context,
                    track,
                    onEnqueue: () => player.enqueue(track),
                  ),
                );
              },
            ),
            const SliverToBoxAdapter(child: SizedBox(height: 24)),
          ],
        ),
      ),
    );
  }
}
