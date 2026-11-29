import 'package:flutter/material.dart';

import '../../core/format.dart';
import '../../core/theme.dart';
import '../../widgets/cover_art.dart';
import 'bili_controller.dart';
import 'bili_models.dart';
import 'login_sheet.dart';

/// 账号区：未登录时是「扫码登录」，登录后是头像 + 名字 + 退出。
class BiliAccountChip extends StatelessWidget {
  const BiliAccountChip({super.key, required this.bili});

  final BiliController bili;

  @override
  Widget build(BuildContext context) {
    if (!bili.isLoggedIn) {
      return FilledButton.tonalIcon(
        onPressed: () async {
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
        },
        icon: const Icon(Icons.qr_code_2_rounded, size: 16),
        label: const Text('扫码登录'),
      );
    }

    final BiliUser? user = bili.user;
    final String? face = user?.face;
    return PopupMenuButton<String>(
      tooltip: '账号',
      color: AppColors.surfaceHigh,
      onSelected: (String value) {
        if (value == 'logout') bili.logout();
      },
      itemBuilder: (BuildContext context) => const <PopupMenuEntry<String>>[
        PopupMenuItem<String>(value: 'logout', child: Text('退出登录')),
      ],
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: AppColors.surfaceHigh,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: AppColors.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            CircleAvatar(
              radius: 12,
              backgroundColor: AppColors.border,
              backgroundImage: (face != null && face.startsWith('http'))
                  ? NetworkImage(face)
                  : null,
              child: face == null ? const Icon(Icons.person, size: 14) : null,
            ),
            const SizedBox(width: 8),
            Text(
              user?.name.isNotEmpty == true ? user!.name : '已登录',
              style: const TextStyle(fontSize: 12.5),
            ),
            const Icon(Icons.expand_more_rounded, size: 16),
          ],
        ),
      ),
    );
  }
}

/// 下载音质选择。
///
/// 这里要回答两件事：账号本身能给到哪一档、以及为什么选了还可能拿不到。
Future<void> showBiliQualitySheet(
  BuildContext context,
  BiliController bili,
) {
  return showModalBottomSheet<void>(
    context: context,
    backgroundColor: AppColors.surface,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (BuildContext sheetContext) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const Text(
              '下载音质',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Text(
              bili.user == null
                  ? '未登录 · 登录后才能判断账号上限'
                  : '${bili.user!.name} · ${bili.user!.tierText}',
              style: const TextStyle(
                fontSize: 11.5,
                height: 1.5,
                color: AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 8),
            for (final BiliQuality quality in BiliQuality.values)
              _QualityTile(
                quality: quality,
                selected: bili.quality == quality,
                // 账号没大会员时这两档选了也拿不到，干脆不让选，
                // 免得用户以为「选了就有了」。
                locked: !bili.canUse(quality),
                onTap: () async {
                  Navigator.of(sheetContext).pop();
                  await bili.setQuality(quality);
                  if (!context.mounted) return;
                  ScaffoldMessenger.of(context)
                    ..hideCurrentSnackBar()
                    ..showSnackBar(SnackBar(
                      content: Text('下载音质：${quality.label}'),
                    ));
                },
              ),
            const SizedBox(height: 10),
            const Text(
              '账号权限只是上限，还得看视频本身有没有这一档（很多歌最高只有 192K）。'
              '所选的档位缺失或直链失效时，会自动降到下一档，'
              '下载完成的提示里会写明实际用的是哪一档。',
              style: TextStyle(
                fontSize: 11,
                height: 1.55,
                color: AppColors.textSecondary,
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class _QualityTile extends StatelessWidget {
  const _QualityTile({
    required this.quality,
    required this.selected,
    required this.locked,
    required this.onTap,
  });

  final BiliQuality quality;
  final bool selected;
  final bool locked;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: locked ? null : onTap,
      borderRadius: BorderRadius.circular(10),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 9),
        child: Row(
          children: <Widget>[
            Icon(
              selected
                  ? Icons.radio_button_checked_rounded
                  : Icons.radio_button_off_rounded,
              size: 18,
              color: locked
                  ? AppColors.textSecondary.withValues(alpha: 0.5)
                  : (selected ? AppColors.accent : AppColors.textSecondary),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Text(
                        quality.label,
                        style: TextStyle(
                          fontSize: 13.5,
                          color: locked
                              ? AppColors.textSecondary
                              : AppColors.textPrimary,
                        ),
                      ),
                      if (locked) ...<Widget>[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 5,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: AppColors.accent.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: const Text(
                            '需大会员',
                            style: TextStyle(
                              fontSize: 9.5,
                              color: AppColors.accent,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    quality.hint,
                    style: const TextStyle(
                      fontSize: 11,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 搜索结果的一行。点行是「试听」，右侧是「下载」与「加入队列」。
class BiliResultRow extends StatefulWidget {
  const BiliResultRow({
    super.key,
    required this.item,
    required this.progress,
    required this.downloaded,
    required this.qualityLabel,
    required this.onPlay,
    required this.onDownload,
    required this.onEnqueue,
  });

  final BiliSearchResult item;
  final double? progress;
  final bool downloaded;
  final String qualityLabel;
  final VoidCallback onPlay;
  final VoidCallback onDownload;
  final VoidCallback onEnqueue;

  @override
  State<BiliResultRow> createState() => _BiliResultRowState();
}

class _BiliResultRowState extends State<BiliResultRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final BiliSearchResult item = widget.item;
    final double? progress = widget.progress;

    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: InkWell(
        onTap: widget.onPlay,
        child: Container(
          color: _hover
              ? AppColors.surfaceHigh.withValues(alpha: 0.6)
              : Colors.transparent,
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
          child: Row(
            children: <Widget>[
              Stack(
                alignment: Alignment.center,
                children: <Widget>[
                  CoverArt(
                    source: item.cover,
                    size: 52,
                    fallbackSeed: item.title,
                  ),
                  if (_hover)
                    Container(
                      width: 52,
                      height: 52,
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.45),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: const Icon(
                        Icons.play_arrow_rounded,
                        color: Colors.white,
                      ),
                    ),
                ],
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      item.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13.5,
                        height: 1.35,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      <String>[
                        item.author,
                        item.durationText,
                        if (item.playCount > 0)
                          '${formatCount(item.playCount)}播放',
                      ].join(' · '),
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
              const SizedBox(width: 8),
              if (progress != null)
                SizedBox(
                  width: 34,
                  height: 34,
                  child: Padding(
                    padding: const EdgeInsets.all(7),
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      value: progress < 0 ? null : progress.clamp(0.0, 1.0),
                    ),
                  ),
                )
              else if (widget.downloaded)
                IconButton(
                  tooltip: '已下载，点开可再下载一份',
                  visualDensity: VisualDensity.compact,
                  onPressed: widget.onDownload,
                  icon: const Icon(
                    Icons.download_done_rounded,
                    size: 20,
                    color: AppColors.accent,
                  ),
                )
              else
                IconButton(
                  tooltip: '下载并编辑（${widget.qualityLabel}）',
                  visualDensity: VisualDensity.compact,
                  onPressed: widget.onDownload,
                  icon: const Icon(Icons.download_rounded, size: 20),
                ),
              IconButton(
                tooltip: '加入播放队列',
                visualDensity: VisualDensity.compact,
                onPressed: widget.onEnqueue,
                icon: const Icon(Icons.playlist_add_rounded, size: 20),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
