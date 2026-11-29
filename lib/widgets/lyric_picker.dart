import 'package:flutter/material.dart';

import '../controllers/lyric_controller.dart';
import '../core/format.dart';
import '../core/theme.dart';
import '../services/lyric_providers.dart';

/// 「选择歌词版本」：把各来源搜到的候选全列出来，让用户自己定。
///
/// 自动匹配在《倒數》/《倒数》、原版/Live/伴奏这些情况下必然会挑错，
/// 而且一旦落进缓存就不会自己纠正——手动选择是唯一的出口。
/// 选中后会写一份固定文件，以后进这首歌直接用这个版本，除非点「自动选择」。
Future<void> showLyricPicker(
  BuildContext context,
  LyricController lyric,
) async {
  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: AppColors.surface,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (_) => _LyricPickerSheet(lyric: lyric),
  );
}

class _LyricPickerSheet extends StatefulWidget {
  const _LyricPickerSheet({required this.lyric});

  final LyricController lyric;

  @override
  State<_LyricPickerSheet> createState() => _LyricPickerSheetState();
}

class _LyricPickerSheetState extends State<_LyricPickerSheet> {
  late Future<List<LyricCandidate>> _future = _load();
  String? _applying;

  Future<List<LyricCandidate>> _load() => widget.lyric.searchAlternatives();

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
                    '选择歌词版本',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 3),
                  const Text(
                    '选中的版本会固定下来，下次进这首歌直接用它',
                    style: TextStyle(
                      fontSize: 11.5,
                      color: AppColors.textSecondary,
                    ),
                  ),
                  if (widget.lyric.pinned)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        onPressed: _resetAuto,
                        icon: const Icon(Icons.auto_awesome_rounded, size: 15),
                        label: const Text('恢复自动选择'),
                        style: TextButton.styleFrom(
                          padding: EdgeInsets.zero,
                          minimumSize: const Size(0, 28),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Flexible(
              child: FutureBuilder<List<LyricCandidate>>(
                future: _future,
                builder: (
                  BuildContext context,
                  AsyncSnapshot<List<LyricCandidate>> snapshot,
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
                      text: '${snapshot.error}\n可以稍后再试，或换一个歌词来源。',
                      action: '重试',
                      onAction: () => setState(() => _future = _load()),
                    );
                  }
                  final List<LyricCandidate> items =
                      snapshot.data ?? const <LyricCandidate>[];
                  if (items.isEmpty) {
                    return _Hint(
                      icon: Icons.lyrics_outlined,
                      text: '这次没有搜到任何版本。\n可以把歌名改成更标准的写法再试。',
                      action: '重新搜索',
                      onAction: () => setState(() => _future = _load()),
                    );
                  }
                  return ListView.builder(
                    shrinkWrap: true,
                    padding: const EdgeInsets.only(bottom: 12),
                    itemCount: items.length,
                    itemBuilder: (BuildContext context, int index) {
                      final LyricCandidate item = items[index];
                      return _CandidateRow(
                        index: index + 1,
                        candidate: item,
                        busy: _applying == item.dedupeKey,
                        dimmed: _applying != null && _applying != item.dedupeKey,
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

  Future<void> _apply(LyricCandidate candidate) async {
    if (_applying != null) return;
    setState(() => _applying = candidate.dedupeKey);
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    await widget.lyric.applyCandidate(candidate);
    if (!mounted) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text('已固定：${candidate.origin.label} · ${candidate.headline}'),
      ));
    Navigator.of(context).pop();
  }

  Future<void> _resetAuto() async {
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    await widget.lyric.useAuto();
    if (!mounted) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(const SnackBar(content: Text('已恢复自动选择')));
    Navigator.of(context).pop();
  }
}

class _CandidateRow extends StatelessWidget {
  const _CandidateRow({
    required this.index,
    required this.candidate,
    required this.onTap,
    required this.busy,
    required this.dimmed,
  });

  final int index;
  final LyricCandidate candidate;
  final VoidCallback onTap;
  final bool busy;
  final bool dimmed;

  @override
  Widget build(BuildContext context) {
    final List<String> meta = <String>[
      candidate.origin.label,
      if ((candidate.artist ?? '').trim().isNotEmpty) candidate.artist!.trim(),
      if ((candidate.album ?? '').trim().isNotEmpty) candidate.album!.trim(),
      if (candidate.duration != null) formatDuration(candidate.duration),
      candidate.doc.synced ? '有时间轴' : '纯文本',
      if (candidate.note != null) candidate.note!,
    ];

    return Opacity(
      opacity: dimmed ? 0.4 : 1,
      child: InkWell(
        onTap: busy ? null : onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              SizedBox(
                width: 24,
                child: Text(
                  '$index',
                  style: const TextStyle(
                    fontSize: 12,
                    color: AppColors.textSecondary,
                  ),
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      candidate.headline,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      meta.join(' · '),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        height: 1.4,
                        color: candidate.doc.synced
                            ? AppColors.textSecondary
                            : const Color(0xFFB98A5A),
                      ),
                    ),
                    if (candidate.firstLine != null) ...<Widget>[
                      const SizedBox(height: 3),
                      Text(
                        candidate.firstLine!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 11,
                          color: AppColors.textSecondary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 10),
              if (busy)
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                const Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: AppColors.textSecondary,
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
          Icon(
            icon,
            size: 34,
            color: AppColors.textSecondary.withValues(alpha: 0.5),
          ),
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
