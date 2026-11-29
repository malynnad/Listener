import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../controllers/player_controller.dart';
import '../core/theme.dart';
import '../features/library/library_controller.dart';
import '../features/library/playlist_controller.dart';
import '../features/studio/track_edit_page.dart';
import '../models/track.dart';
import 'cover_picker.dart';

/// 一首歌的「更多」菜单：加入队列、改标签、换封面、移除、删文件。
///
/// 媒体库列表和播放列表详情共用同一份，避免两边的操作集合慢慢长歪。
Future<void> showTrackMenu(
  BuildContext context,
  Track track, {
  VoidCallback? onEnqueue,
  bool showEnqueue = true,
}) async {
  final LibraryController library = context.read<LibraryController>();
  final PlaylistController playlists = context.read<PlaylistController>();
  final PlayerController player = context.read<PlayerController>();
  final bool local = track.source == TrackSource.local;

  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: AppColors.surface,
    showDragHandle: true,
    builder: (BuildContext sheetContext) {
      void close() => FocusManager.instance.primaryFocus?.unfocus();
      return SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    track.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    <String>[
                      if ((track.artist ?? '').trim().isNotEmpty)
                        track.artist!.trim(),
                      local ? '本地文件' : '网络曲目',
                    ].join(' · '),
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            if (showEnqueue && onEnqueue != null)
              _MenuTile(
                icon: Icons.playlist_add_rounded,
                label: '加入播放队列',
                onTap: () {
                  close();
                  Navigator.of(sheetContext).pop();
                  onEnqueue();
                },
              ),
            _MenuTile(
              icon: Icons.edit_outlined,
              label: '编辑歌曲信息',
              hint: '歌名、歌手、专辑、年份、歌词、封面都在编辑页',
              onTap: () {
                close();
                Navigator.of(sheetContext).pop();
                showTagEditor(context, track);
              },
            ),
            _MenuTile(
              icon: Icons.image_outlined,
              label: '搜索封面',
              hint: track.source == TrackSource.local
                  ? '列出多张候选封面，自己挑一张；选中的会写进音频文件'
                  : '列出多张候选封面，自己挑一张',
              onTap: () {
                close();
                Navigator.of(sheetContext).pop();
                showCoverPicker(context, track);
              },
            ),
            if (local)
              _MenuTile(
                icon: Icons.playlist_remove_rounded,
                label: '从媒体库移除',
                hint: '文件留在原处，只是不再出现在列表里',
                onTap: () async {
                  close();
                  Navigator.of(sheetContext).pop();
                  await _confirm(
                    context,
                    title: '从媒体库移除',
                    message: '只把「${track.title}」从 Listener 的列表里拿掉，'
                        '不会删除手机里的音频文件。',
                    confirmLabel: '移除',
                    danger: false,
                    onConfirm: () async {
                      player.removeFromQueue(track.id);
                      playlists.removeEverywhere(track.id);
                      await library.removeFromLibrary(track);
                    },
                    success: '已从媒体库移除',
                    // 误点了还能立刻找回：不需要用户去翻文件选择器。
                    onUndo: () => library.restoreTrack(track),
                  );
                },
              ),
            _MenuTile(
              icon: Icons.delete_outline_rounded,
              label: local ? '删除文件' : '删除这条记录',
              hint: local ? '会真的删掉手机里的音频文件，不可恢复' : '网络曲目没有本地文件，只删记录',
              danger: true,
              onTap: () async {
                close();
                Navigator.of(sheetContext).pop();
                await _confirm(
                  context,
                  title: local ? '删除文件' : '删除记录',
                  message: local
                      ? '「${track.title}」的音频文件会被永久删除，无法恢复。'
                          '如果只是不想看到它，请改用「从媒体库移除」。'
                      : '「${track.title}」会从媒体库和所有播放列表里移除。',
                  confirmLabel: '删除',
                  danger: true,
                  onConfirm: () async {
                    final ({bool ok, String message}) result =
                        await library.deleteTrack(track);
                    if (!result.ok) throw _MenuFailure(result.message);
                    player.removeFromQueue(track.id);
                    playlists.removeEverywhere(track.id);
                  },
                  success: local ? '文件已删除' : '已删除记录',
                );
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      );
    },
  );
}

/// 删除类操作的确认框 + 结果提示。
///
/// [onConfirm] 里抛 [_MenuFailure] 表示失败，界面直接把原因弹出来，
/// 不再叠加「已完成」的误导性提示。
Future<void> _confirm(
  BuildContext context, {
  required String title,
  required String message,
  required String confirmLabel,
  required bool danger,
  required Future<void> Function() onConfirm,
  required String success,
  VoidCallback? onUndo,
}) async {
  final bool? yes = await showDialog<bool>(
    context: context,
    builder: (BuildContext dialogContext) => AlertDialog(
      backgroundColor: AppColors.surfaceHigh,
      title: Text(title, style: const TextStyle(fontSize: 16)),
      content: Text(message, style: const TextStyle(fontSize: 13, height: 1.5)),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          style: danger
              ? FilledButton.styleFrom(backgroundColor: const Color(0xFFB3412F))
              : null,
          onPressed: () => Navigator.of(dialogContext).pop(true),
          child: Text(confirmLabel),
        ),
      ],
    ),
  );
  if (yes != true || !context.mounted) return;
  final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
  try {
    await onConfirm();
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(success),
        action: onUndo == null
            ? null
            : SnackBarAction(label: '撤销', onPressed: onUndo),
      ));
  } on _MenuFailure catch (failure) {
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(failure.message)));
  } catch (error) {
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('操作失败：$error')));
  }
}

class _MenuFailure implements Exception {
  const _MenuFailure(this.message);

  final String message;
}

class _MenuTile extends StatelessWidget {
  const _MenuTile({
    required this.icon,
    required this.label,
    required this.onTap,
    this.hint,
    this.danger = false,
  });

  final IconData icon;
  final String label;
  final String? hint;
  final bool danger;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final Color color =
        danger ? const Color(0xFFD0603F) : AppColors.textPrimary;
    return ListTile(
      dense: true,
      onTap: onTap,
      leading: Icon(icon, size: 20, color: color),
      title: Text(label, style: TextStyle(fontSize: 13.5, color: color)),
      subtitle: hint == null
          ? null
          : Text(hint!, style: const TextStyle(fontSize: 11)),
    );
  }
}

/// 打开曲目编辑页：歌名/歌手/专辑/年份/曲目号/歌词/封面都在那一页。
///
/// 早期版本是个只有三个输入框的弹窗，改封面、抓歌词各走各的入口；
/// 现在统一收进编辑页，避免「同一个信息在三个地方改」。
Future<void> showTagEditor(BuildContext context, Track track) async {
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => TrackEditPage(track: track),
    ),
  );
}
