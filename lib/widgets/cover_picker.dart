import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../core/format.dart';
import '../core/theme.dart';
import '../features/library/library_controller.dart';
import '../models/track.dart';
import '../services/cover_service.dart';
import 'cover_art.dart';

/// 「搜索封面」：把 iTunes 的搜索结果全列出来，让用户自己挑。
///
/// 自动补图只挑一条，遇到《倒數》/《倒数》或一堆 Live 版本时难免挑错，
/// 而错的那张一旦落盘就不会再自动纠正——手动选择是唯一的出口。
Future<void> showCoverPicker(BuildContext context, Track track) async {
  final LibraryController library = context.read<LibraryController>();
  final CoverCandidate? candidate = await pickCoverCandidate(context, track);
  if (candidate == null || !context.mounted) return;
  final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar();
  messenger.showSnackBar(const SnackBar(content: Text('正在写入封面…')));
  final ({bool ok, String message, bool needsPermission}) result =
      await library.applyCover(track, candidate);
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        content: Text(result.message),
        duration: result.needsPermission
            ? const Duration(seconds: 10)
            : const Duration(seconds: 4),
        action: result.needsPermission
            ? SnackBarAction(
                label: '去授权',
                onPressed: () => library.requestWriteAccess(),
              )
            : null,
      ),
    );
}

/// 只挑不写：返回用户选中的候选，由调用方决定什么时候落盘。
///
/// 编辑页要用这个版本——在那个页面上，封面是「保存」时才一起写进文件的，
/// 当场写会让「取消」变成假动作。
Future<CoverCandidate?> pickCoverCandidate(
  BuildContext context,
  Track track,
) async {
  final LibraryController library = context.read<LibraryController>();
  return showModalBottomSheet<CoverCandidate>(
    context: context,
    backgroundColor: AppColors.surface,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (_) => _CoverPickerSheet(track: track, library: library),
  );
}

class _CoverPickerSheet extends StatefulWidget {
  const _CoverPickerSheet({required this.track, required this.library});

  final Track track;
  final LibraryController library;

  @override
  State<_CoverPickerSheet> createState() => _CoverPickerSheetState();
}

class _CoverPickerSheetState extends State<_CoverPickerSheet> {
  late Future<List<CoverCandidate>> _future = _load();
  String? _applying;

  Future<List<CoverCandidate>> _load() =>
      widget.library.coverCandidates(widget.track);

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.78,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  const Text(
                    '选择封面',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '${widget.track.title} · ${widget.track.artist ?? '未知歌手'}',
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
            Flexible(
              child: FutureBuilder<List<CoverCandidate>>(
                future: _future,
                builder: (
                  BuildContext context,
                  AsyncSnapshot<List<CoverCandidate>> snapshot,
                ) {
                  if (snapshot.connectionState == ConnectionState.waiting) {
                    return const Padding(
                      padding: EdgeInsets.symmetric(vertical: 44),
                      child: Center(
                        child: SizedBox(
                          width: 22,
                          height: 22,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                    );
                  }
                  if (snapshot.hasError) {
                    return _Hint(
                      icon: Icons.cloud_off_rounded,
                      text: '没查到：${widget.library.lastCoverError ?? '网络问题'}',
                      action: '重试',
                      onAction: () => setState(() => _future = _load()),
                    );
                  }
                  final List<CoverCandidate> items =
                      snapshot.data ?? const <CoverCandidate>[];
                  if (items.isEmpty) {
                    return _Hint(
                      icon: Icons.image_not_supported_outlined,
                      text: '图库里没有「${widget.track.title}」的候选封面。\n'
                          '可以先把歌名改成更标准的写法再试。',
                      action: '重新搜索',
                      onAction: () => setState(() => _future = _load()),
                    );
                  }
                  return ListView.builder(
                    shrinkWrap: true,
                    padding: const EdgeInsets.only(bottom: 12),
                    itemCount: items.length,
                    itemBuilder: (BuildContext context, int index) {
                      final CoverCandidate item = items[index];
                      return _CandidateRow(
                        candidate: item,
                        busy: _applying == item.artworkUrl,
                        dimmed: _applying != null && _applying != item.artworkUrl,
                        onTap: () => _apply(item),
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _apply(CoverCandidate candidate) async {
    if (_applying != null) return;
    Navigator.of(context).pop(candidate);
  }
}

class _CandidateRow extends StatelessWidget {
  const _CandidateRow({
    required this.candidate,
    required this.onTap,
    required this.busy,
    required this.dimmed,
  });

  final CoverCandidate candidate;
  final VoidCallback onTap;
  final bool busy;
  final bool dimmed;

  @override
  Widget build(BuildContext context) {
    return Opacity(
      opacity: dimmed ? 0.4 : 1,
      child: InkWell(
        onTap: busy ? null : onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 7),
          child: Row(
            children: <Widget>[
              Stack(
                alignment: Alignment.center,
                children: <Widget>[
                  CoverArt(
                    source: candidate.artworkUrl,
                    size: 56,
                    radius: 8,
                    fallbackSeed: candidate.trackName,
                  ),
                  if (busy)
                    const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                ],
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      candidate.trackName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      candidate.subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (candidate.duration != null)
                Text(
                  formatDuration(candidate.duration),
                  style: const TextStyle(
                    fontSize: 11,
                    color: AppColors.textSecondary,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Hint extends StatelessWidget {
  const _Hint({
    required this.icon,
    required this.text,
    required this.action,
    required this.onAction,
  });

  final IconData icon;
  final String text;
  final String action;
  final VoidCallback onAction;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(icon, size: 34, color: AppColors.textSecondary.withValues(alpha: 0.5)),
          const SizedBox(height: 12),
          Text(
            text,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 12.5,
              height: 1.5,
              color: AppColors.textSecondary,
            ),
          ),
          const SizedBox(height: 14),
          OutlinedButton(onPressed: onAction, child: Text(action)),
        ],
      ),
    );
  }
}
