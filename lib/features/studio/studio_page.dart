import 'dart:async';
import 'dart:io' show File, Platform;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../controllers/player_controller.dart';
import '../../core/format.dart';
import '../../core/theme.dart';
import '../../models/track.dart';
import '../../widgets/cover_art.dart';
import '../../widgets/page_header.dart';
import '../bilibili/bili_controller.dart';
import '../bilibili/bili_models.dart';
import '../bilibili/bili_widgets.dart';
import '../bilibili/login_sheet.dart';
import '../library/library_controller.dart';
import 'track_edit_page.dart';

/// 「下载与编辑」页。
///
/// 把原来分散在「搜索页」和「媒体库」的两件事收在一处：
/// - B 站搜索 → 下载 → **自动进编辑页**（下载下来的音轨本身没有标签）
/// - 本地扫描 → 点任意一首 → 同一个编辑页
///
/// 媒体库那边只管播放，不再出现扫描、改名、换封面这些入口。
class StudioPage extends StatefulWidget {
  const StudioPage({super.key});

  @override
  State<StudioPage> createState() => _StudioPageState();
}

class _StudioPageState extends State<StudioPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 2, vsync: this);
  final TextEditingController _search = TextEditingController();
  StreamSubscription<String>? _messages;

  /// 本地列表自己的过滤词（不碰 LibraryController.query）。
  String _localQuery = '';

  @override
  void initState() {
    super.initState();
    _messages = context.read<BiliController>().messages.listen((String text) {
      _toast(text);
    });
  }

  @override
  void dispose() {
    _messages?.cancel();
    _tabs.dispose();
    _search.dispose();
    super.dispose();
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final BiliController bili = context.watch<BiliController>();
    final LibraryController library = context.watch<LibraryController>();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        PageHeader(
          title: '下载与编辑',
          subtitle: 'B 站搜索下载 · 本地扫描 · 改歌名/歌词/封面与补全信息',
          actions: <Widget>[
            IconButton(
              tooltip: '下载音质：${bili.quality.label}',
              onPressed: () => showBiliQualitySheet(context, bili),
              icon: const Icon(Icons.graphic_eq_rounded),
            ),
            BiliAccountChip(bili: bili),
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
                Tab(height: 36, text: 'B 站下载'),
                Tab(height: 36, text: '本地文件'),
              ],
            ),
          ),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: TabBarView(
            controller: _tabs,
            children: <Widget>[
              _buildBiliPane(bili, library),
              _buildLocalPane(library),
            ],
          ),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------- B 站下载

  Widget _buildBiliPane(BiliController bili, LibraryController library) {
    final List<BiliSearchResult> results = bili.results;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 4, 24, 10),
          child: Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  controller: _search,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (String value) => _submitSearch(bili, value),
                  decoration: InputDecoration(
                    hintText: bili.isLoggedIn
                        ? '搜索歌曲、翻唱、现场、纯音乐…'
                        : '登录后可搜索',
                    prefixIcon: const Icon(Icons.search_rounded, size: 18),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              FilledButton(
                onPressed: () => _submitSearch(bili, _search.text),
                child: const Text('搜索'),
              ),
            ],
          ),
        ),
        if (bili.searching)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 24),
            child: LinearProgressIndicator(minHeight: 2),
          ),
        if (bili.error != null)
          NoticeBanner(message: bili.error!, icon: Icons.error_outline),
        Expanded(
          child: results.isEmpty
              ? EmptyHint(
                  icon: Icons.travel_explore_rounded,
                  title: bili.isLoggedIn ? '从 B 站找歌' : '先登录，再搜索',
                  description: bili.isLoggedIn
                      ? '搜索后点右边的下载按钮，下完会直接进入编辑页，\n'
                          '可以改歌名、补专辑年份、换封面、抓歌词。'
                      : '未登录的搜索请求会被 B 站风控拦截，只会返回空结果，\n'
                          '所以这里要求先扫码登录。',
                  actions: <Widget>[
                    if (!bili.isLoggedIn)
                      FilledButton.tonal(
                        onPressed: () => _openLogin(bili),
                        child: const Text('扫码登录'),
                      ),
                  ],
                )
              : ListView.builder(
                  padding: const EdgeInsets.only(bottom: 16),
                  itemCount: results.length,
                  itemBuilder: (BuildContext context, int index) {
                    final BiliSearchResult item = results[index];
                    return BiliResultRow(
                      item: item,
                      progress: bili.progress[item.bvid],
                      downloaded: bili.downloads.containsKey(item.bvid),
                      qualityLabel: bili.quality.label,
                      onPlay: () => bili.play(item),
                      onDownload: () => _download(bili, library, item),
                      onEnqueue: () => bili.enqueue(item),
                    );
                  },
                ),
        ),
      ],
    );
  }

  void _submitSearch(BiliController bili, String keyword) {
    final String text = keyword.trim();
    if (!bili.isLoggedIn) {
      unawaited(_openLogin(bili, pendingKeyword: text));
      return;
    }
    if (text.isEmpty) return;
    bili.search(text);
  }

  Future<void> _openLogin(
    BiliController bili, {
    String pendingKeyword = '',
  }) async {
    await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.surface,
      showDragHandle: true,
      builder: (BuildContext context) => LoginSheet(
        auth: bili.auth,
        onSuccess: bili.refreshUser,
      ),
    );
    if (bili.isLoggedIn && pendingKeyword.isNotEmpty) {
      await bili.search(pendingKeyword);
    }
  }

  /// 下载完成后直接进编辑页。
  ///
  /// 曲库重扫是异步的，刚下完的那一首可能还没进索引；这里等一小会儿再放弃，
  /// 不让用户遇到「下载成功了但编辑器打不开」。
  Future<void> _download(
    BiliController bili,
    LibraryController library,
    BiliSearchResult item,
  ) async {
    final File? file = await bili.download(item);
    if (file == null || !mounted) return;
    Track? track = library.trackByPath(file.path);
    for (int i = 0; i < 20 && track == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 150));
      track = library.trackByPath(file.path);
    }
    if (!mounted) return;
    if (track == null) {
      _toast('已保存到 ${file.path}，但曲库索引还没更新，下拉重扫一次即可看到');
      return;
    }
    await _openEditor(track, autoFill: true);
  }

  // ---------------------------------------------------------------- 本地文件

  Widget _buildLocalPane(LibraryController library) {
    final List<Track> tracks = _filterLocal(library.tracks);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 4, 24, 8),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              FilledButton.tonalIcon(
                onPressed: library.scanning ? null : library.addFolder,
                icon: Icon(
                  Platform.isAndroid
                      ? Icons.library_music_outlined
                      : Icons.create_new_folder_outlined,
                  size: 16,
                ),
                label: Text(Platform.isAndroid ? '扫描手机音乐' : '添加文件夹'),
              ),
              OutlinedButton.icon(
                onPressed: library.scanning ? null : library.addFiles,
                icon: const Icon(Icons.audio_file_outlined, size: 16),
                label: const Text('添加文件'),
              ),
              OutlinedButton.icon(
                onPressed: library.scanning ? null : library.rescan,
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: const Text('重新扫描'),
              ),
            ],
          ),
        ),
        if (library.folders.isNotEmpty)
          _FolderChips(library: library),
        if (library.scanning)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 24),
            child: LinearProgressIndicator(minHeight: 2),
          ),
        if (library.status != null)
          NoticeBanner(
            message: library.status!,
            icon: Icons.folder_open_outlined,
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 2, 24, 8),
          child: TextField(
            onChanged: (String value) =>
                setState(() => _localQuery = value),
            decoration: const InputDecoration(
              hintText: '在本地曲目里找（曲名 / 歌手 / 专辑）',
              prefixIcon: Icon(Icons.search_rounded, size: 18),
              isDense: true,
            ),
          ),
        ),
        Expanded(
          child: tracks.isEmpty
              ? EmptyHint(
                  icon: Icons.folder_open_outlined,
                  title: library.tracks.isEmpty ? '还没有本地音乐' : '没有匹配的曲目',
                  description: library.tracks.isEmpty
                      ? (Platform.isAndroid
                          ? '点「扫描手机音乐」授权后，Listener 会读取 Music、Download 等\n'
                              '目录里的 MP3 / FLAC / M4A，并在这里列出来给你逐个整理。'
                          : '添加一个音乐文件夹，Listener 会读取其中的音频文件，\n'
                              '在媒体库里播放、在这里整理标签。')
                      : '换个关键词试试。',
                )
              : ListView.builder(
                  padding: const EdgeInsets.only(bottom: 16),
                  itemCount: tracks.length,
                  itemBuilder: (BuildContext context, int index) {
                    final Track track = tracks[index];
                    return _EditableRow(
                      track: track,
                      onEdit: () => _openEditor(track),
                      onPlay: () => context
                          .read<PlayerController>()
                          .playAll(tracks, at: index),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Future<void> _openEditor(Track track, {bool autoFill = false}) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => TrackEditPage(track: track, autoFill: autoFill),
      ),
    );
  }

  /// 本地列表的搜索只作用于本页，不走 LibraryController.query——
  /// 那个 query 是媒体库的搜索框用的，两个页面共用一个值会互相干扰。
  List<Track> _filterLocal(List<Track> tracks) {
    final String q = _localQuery.trim().toLowerCase();
    if (q.isEmpty) return tracks;
    return tracks
        .where((Track t) =>
            t.title.toLowerCase().contains(q) ||
            (t.artist ?? '').toLowerCase().contains(q) ||
            (t.album ?? '').toLowerCase().contains(q))
        .toList();
  }
}

class _FolderChips extends StatelessWidget {
  const _FolderChips({required this.library});

  final LibraryController library;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 34,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 0),
        itemCount: library.folders.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (BuildContext context, int index) {
          final String path = library.folders[index];
          return InputChip(
            label: Text(
              _shortPath(path),
              style: const TextStyle(fontSize: 11),
            ),
            labelPadding: const EdgeInsets.symmetric(horizontal: 2),
            backgroundColor: AppColors.surfaceHigh,
            side: const BorderSide(color: AppColors.border),
            deleteIcon: const Icon(Icons.close_rounded, size: 14),
            onDeleted: () => library.removeFolder(path),
            visualDensity: VisualDensity.compact,
          );
        },
      ),
    );
  }

  static String _shortPath(String path) {
    final List<String> parts = path.split('/').where((String s) => s.isNotEmpty).toList();
    if (parts.length <= 2) return path;
    return '…/${parts.sublist(parts.length - 2).join('/')}';
  }
}

/// 本地曲目行：点行试听，右侧铅笔进编辑页。
class _EditableRow extends StatefulWidget {
  const _EditableRow({
    required this.track,
    required this.onEdit,
    required this.onPlay,
  });

  final Track track;
  final VoidCallback onEdit;
  final VoidCallback onPlay;

  @override
  State<_EditableRow> createState() => _EditableRowState();
}

class _EditableRowState extends State<_EditableRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final Track track = widget.track;
    final String meta = <String>[
      if ((track.artist ?? '').trim().isNotEmpty) track.artist!.trim(),
      if ((track.album ?? '').trim().isNotEmpty) track.album!.trim(),
      if ((track.year ?? 0) > 0) '${track.year}',
    ].join(' · ');

    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: InkWell(
        onTap: widget.onEdit,
        child: Container(
          color: _hover
              ? AppColors.surfaceHigh.withValues(alpha: 0.6)
              : Colors.transparent,
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 7),
          child: Row(
            children: <Widget>[
              CoverArt(
                source: track.artwork,
                size: 44,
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
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      meta.isEmpty ? '未填写歌手 / 专辑' : meta,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: meta.isEmpty
                            ? AppColors.accent.withValues(alpha: 0.8)
                            : AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              Text(
                formatDuration(track.duration),
                style: const TextStyle(
                  fontSize: 11.5,
                  color: AppColors.textSecondary,
                ),
              ),
              IconButton(
                tooltip: '试听',
                visualDensity: VisualDensity.compact,
                onPressed: widget.onPlay,
                icon: const Icon(Icons.play_arrow_rounded, size: 20),
              ),
              IconButton(
                tooltip: '编辑这首歌',
                visualDensity: VisualDensity.compact,
                onPressed: widget.onEdit,
                icon: const Icon(Icons.edit_outlined, size: 18),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
