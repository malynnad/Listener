import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../controllers/player_controller.dart';
import '../../core/theme.dart';
import '../../models/playlist.dart';
import '../../models/track.dart';
import '../../widgets/cover_art.dart';
import '../../widgets/page_header.dart';
import '../../widgets/track_menu.dart';
import '../../widgets/track_row.dart';
import 'collection_page.dart';
import 'library_controller.dart';
import 'playlist_controller.dart';
import 'playlist_page.dart';

/// 媒体库：只负责播放。
///
/// 扫描、改标签、换封面、下载都搬到了「下载与编辑」页；这里按
/// 歌曲 / 专辑 / 艺人 / 播放列表 四类组织已入库的内容。
class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key});

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 4, vsync: this);
  final TextEditingController _search = TextEditingController();

  @override
  void dispose() {
    _tabs.dispose();
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final LibraryController lib = context.watch<LibraryController>();
    final PlaylistController lists = context.watch<PlaylistController>();
    final PlayerController player = context.watch<PlayerController>();
    final List<Track> tracks = lib.visible;
    final int albumCount = _groupByAlbum(lib.tracks).length;
    final int artistCount = _groupByArtist(lib.tracks).length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        PageHeader(
          title: '媒体库',
          subtitle: lib.tracks.isEmpty
              ? '还没有曲目 · 到「下载与编辑」里扫描本地或下载 B 站音轨'
              : '${lib.tracks.length} 首 · $albumCount 张专辑 · $artistCount 位艺人 · '
                  '${lists.playlists.length} 个播放列表',
          actions: <Widget>[
            IconButton(
              tooltip: '播放全部',
              onPressed: tracks.isEmpty ? null : () => player.playAll(tracks),
              icon: const Icon(Icons.play_arrow_rounded),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24),
          child: Container(
            decoration: BoxDecoration(
              color: AppColors.surfaceHigh,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: AppColors.border),
            ),
            child: TabBar(
              controller: _tabs,
              indicatorSize: TabBarIndicatorSize.tab,
              dividerColor: Colors.transparent,
              indicator: BoxDecoration(
                color: AppColors.accent.withValues(alpha: 0.18),
                borderRadius: BorderRadius.circular(8),
              ),
              labelColor: AppColors.accent,
              unselectedLabelColor: AppColors.textSecondary,
              labelStyle: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
              unselectedLabelStyle: const TextStyle(fontSize: 12.5),
              tabs: const <Widget>[
                Tab(height: 36, text: '歌曲'),
                Tab(height: 36, text: '专辑'),
                Tab(height: 36, text: '艺人'),
                Tab(height: 36, text: '播放列表'),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: TabBarView(
            controller: _tabs,
            children: <Widget>[
              _buildSongs(lib, tracks),
              _buildCollections(
                groups: _groupByAlbum(lib.tracks),
                emptyTitle: '还没有专辑信息',
                emptyDescription: '曲目没有专辑标签时不会归到专辑里。\n'
                    '到「下载与编辑」里补一下专辑名，这里就会自动分组。',
                artworkOf: (List<Track> items) => _firstArtwork(items),
                subtitleOf: (List<Track> items) => _albumSubtitle(items),
              ),
              _buildCollections(
                groups: _groupByArtist(lib.tracks),
                emptyTitle: '还没有艺人信息',
                emptyDescription: '曲目没有歌手标签时不会归到艺人里。\n'
                    '到「下载与编辑」里补一下歌手，这里就会自动分组。',
                artworkOf: (List<Track> items) => _firstArtwork(items),
                subtitleOf: (List<Track> items) =>
                    '${items.length} 首 · ${_albumCountOf(items)} 张专辑',
              ),
              _buildPlaylists(lists),
            ],
          ),
        ),
      ],
    );
  }

  // ------------------------------------------------------------------ 歌曲

  Widget _buildSongs(LibraryController lib, List<Track> tracks) {
    final PlayerController player = context.read<PlayerController>();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 2, 24, 8),
          child: TextField(
            controller: _search,
            onChanged: (String value) => setState(() {
              lib.setQuery(value);
            }),
            decoration: InputDecoration(
              hintText: '搜索曲名、艺人、专辑',
              prefixIcon: const Icon(Icons.search_rounded, size: 18),
              isDense: true,
              suffixIcon: _search.text.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.close_rounded, size: 16),
                      onPressed: () {
                        _search.clear();
                        setState(() => lib.setQuery(''));
                      },
                    ),
            ),
          ),
        ),
        Expanded(
          child: tracks.isEmpty
              ? EmptyHint(
                  icon: Icons.library_music_outlined,
                  title: lib.tracks.isEmpty ? '还没有曲目' : '没有匹配的结果',
                  description: lib.tracks.isEmpty
                      ? '先去「下载与编辑」里扫描本地音乐，或从 B 站搜索下载。\n'
                          '曲目入库后，这里负责播放。'
                      : '换个关键词试试。',
                )
              : ListView.builder(
                  padding: const EdgeInsets.only(bottom: 16),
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
        ),
      ],
    );
  }

  // ------------------------------------------------------------ 专辑 / 艺人

  Widget _buildCollections({
    required List<_Group> groups,
    required String emptyTitle,
    required String emptyDescription,
    required String? Function(List<Track> items) artworkOf,
    required String Function(List<Track> items) subtitleOf,
  }) {
    if (groups.isEmpty) {
      return EmptyHint(
        icon: Icons.album_outlined,
        title: emptyTitle,
        description: emptyDescription,
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 16),
      itemCount: groups.length,
      itemBuilder: (BuildContext context, int index) {
        final _Group group = groups[index];
        return _CollectionTile(
          title: group.name,
          subtitle: subtitleOf(group.tracks),
          artwork: artworkOf(group.tracks),
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => CollectionPage(
                title: group.name,
                subtitle: subtitleOf(group.tracks),
                artwork: artworkOf(group.tracks),
                tracks: group.tracks,
              ),
            ),
          ),
        );
      },
    );
  }

  // ---------------------------------------------------------------- 播放列表

  Widget _buildPlaylists(PlaylistController lists) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 2, 24, 8),
          child: Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.tonalIcon(
              onPressed: () => _createPlaylist(lists),
              icon: const Icon(Icons.add_rounded, size: 16),
              label: const Text('新建播放列表'),
            ),
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.only(bottom: 16),
            itemCount: lists.playlists.length,
            itemBuilder: (BuildContext context, int index) {
              final Playlist playlist = lists.playlists[index];
              final String? artwork = _firstArtwork(playlist.tracks);
              return _CollectionTile(
                title: playlist.name,
                subtitle: '${playlist.tracks.length} 首',
                artwork: artwork,
                icon: artwork == null ? Icons.queue_music_rounded : null,
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => PlaylistPage(playlistId: playlist.id),
                  ),
                ),
                trailing: PopupMenuButton<String>(
                  tooltip: '更多',
                  color: AppColors.surfaceHigh,
                  onSelected: (String value) async {
                    if (value == 'rename') {
                      await _renamePlaylist(lists, playlist);
                    } else if (value == 'delete') {
                      await _deletePlaylist(lists, playlist);
                    }
                  },
                  itemBuilder: (_) => const <PopupMenuEntry<String>>[
                    PopupMenuItem<String>(value: 'rename', child: Text('重命名')),
                    PopupMenuItem<String>(value: 'delete', child: Text('删除')),
                  ],
                ),
              );
            },
          ),
        ),
      ],
    );
  }

  Future<void> _createPlaylist(PlaylistController lists) async {
    final String? name = await _askName(
      title: '新建播放列表',
      hint: '播放列表名称',
      confirmLabel: '创建',
    );
    if (name == null || name.trim().isEmpty) return;
    final Playlist created = await lists.create(name);
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PlaylistPage(playlistId: created.id),
      ),
    );
  }

  Future<void> _renamePlaylist(
    PlaylistController lists,
    Playlist playlist,
  ) async {
    final String? name = await _askName(
      title: '重命名播放列表',
      hint: '新名称',
      confirmLabel: '保存',
      initial: playlist.name,
    );
    if (name == null || name.trim().isEmpty) return;
    await lists.rename(playlist.id, name);
  }

  Future<void> _deletePlaylist(
    PlaylistController lists,
    Playlist playlist,
  ) async {
    final bool? yes = await showDialog<bool>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        backgroundColor: AppColors.surfaceHigh,
        title: const Text('删除播放列表', style: TextStyle(fontSize: 16)),
        content: Text(
          '「${playlist.name}」会被删除，里面的 ${playlist.tracks.length} 首曲目'
          '仍留在媒体库里。',
          style: const TextStyle(fontSize: 13, height: 1.5),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFB3412F),
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (yes == true) await lists.remove(playlist.id);
  }

  Future<String?> _askName({
    required String title,
    required String hint,
    required String confirmLabel,
    String initial = '',
  }) async {
    final TextEditingController input =
        TextEditingController(text: initial);
    final String? name = await showDialog<String>(
      context: context,
      builder: (BuildContext ctx) => AlertDialog(
        backgroundColor: AppColors.surfaceHigh,
        title: Text(title, style: const TextStyle(fontSize: 16)),
        content: TextField(
          controller: input,
          autofocus: true,
          decoration: InputDecoration(hintText: hint),
          onSubmitted: (String v) => Navigator.of(ctx).pop(v),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(input.text),
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
    input.dispose();
    return name;
  }
}

/// 一个分组（专辑或艺人）。
class _Group {
  _Group(this.name);

  final String name;
  final List<Track> tracks = <Track>[];
}

/// 专辑分组键：同名专辑可能属于不同歌手，必须把艺人算进去。
List<_Group> _groupByAlbum(List<Track> tracks) {
  final Map<String, _Group> map = <String, _Group>{};
  final _Group unknown = _Group('未知专辑');
  for (final Track track in tracks) {
    final String album = (track.album ?? '').trim();
    if (album.isEmpty) {
      unknown.tracks.add(track);
      continue;
    }
    final String key =
        '${album.toLowerCase()}\u0000${(track.artist ?? '').toLowerCase()}';
    map.putIfAbsent(key, () => _Group(album)).tracks.add(track);
  }
  return _sorted(map, unknown, (Track a, Track b) {
    // 有曲目号的按曲目号，没有的（或 0）排到后面再按名字。
    final int oa = (a.trackNumber ?? 0) > 0 ? a.trackNumber! : 1 << 20;
    final int ob = (b.trackNumber ?? 0) > 0 ? b.trackNumber! : 1 << 20;
    final int byOrder = oa.compareTo(ob);
    if (byOrder != 0) return byOrder;
    return a.title.toLowerCase().compareTo(b.title.toLowerCase());
  });
}

List<_Group> _groupByArtist(List<Track> tracks) {
  final Map<String, _Group> map = <String, _Group>{};
  final _Group unknown = _Group('未知艺人');
  for (final Track track in tracks) {
    final String artist = (track.artist ?? '').trim();
    if (artist.isEmpty) {
      unknown.tracks.add(track);
      continue;
    }
    map.putIfAbsent(artist.toLowerCase(), () => _Group(artist))
        .tracks
        .add(track);
  }
  return _sorted(
    map,
    unknown,
    (Track a, Track b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
  );
}

List<_Group> _sorted(
  Map<String, _Group> map,
  _Group unknown,
  int Function(Track a, Track b) compare,
) {
  final List<_Group> groups = map.values.toList()
    ..sort((_Group a, _Group b) =>
        a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  for (final _Group group in groups) {
    group.tracks.sort(compare);
  }
  if (unknown.tracks.isNotEmpty) groups.add(unknown);
  return groups;
}

int _albumCountOf(List<Track> tracks) {
  final Set<String> albums = <String>{
    for (final Track t in tracks)
      if ((t.album ?? '').trim().isNotEmpty) t.album!.trim().toLowerCase(),
  };
  return albums.length;
}

String? _firstArtwork(List<Track> tracks) {
  for (final Track track in tracks) {
    final String? art = track.artwork;
    if (art != null && art.isNotEmpty) return art;
  }
  return null;
}

String _albumSubtitle(List<Track> tracks) {
  final String artist = <String>{
    for (final Track t in tracks)
      if ((t.artist ?? '').trim().isNotEmpty) t.artist!.trim(),
  }.join('、');
  final int year = <int>{
    for (final Track t in tracks)
      if ((t.year ?? 0) > 0) t.year!,
  }.fold<int>(0, (int a, int b) => a == 0 ? b : (a < b ? a : b));
  return <String>[
    if (artist.isNotEmpty) artist,
    '${tracks.length} 首',
    if (year > 0) '$year',
  ].join(' · ');
}

/// 专辑 / 艺人 / 播放列表通用的行。
class _CollectionTile extends StatelessWidget {
  const _CollectionTile({
    required this.title,
    required this.subtitle,
    required this.artwork,
    required this.onTap,
    this.icon,
    this.trailing,
  });

  final String title;
  final String subtitle;
  final String? artwork;
  final VoidCallback onTap;
  final IconData? icon;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 7),
        child: Row(
          children: <Widget>[
            if (icon != null)
              Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  color: AppColors.surfaceHigh,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(icon, size: 22, color: AppColors.accent),
              )
            else
              CoverArt(source: artwork, size: 48, radius: 10, fallbackSeed: title),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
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
            if (trailing != null)
              trailing!
            else
              const Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: AppColors.textSecondary,
              ),
          ],
        ),
      ),
    );
  }
}
