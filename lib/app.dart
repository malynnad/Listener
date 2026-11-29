import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:provider/single_child_widget.dart';

import 'controllers/lyric_controller.dart';
import 'controllers/player_controller.dart';
import 'core/config.dart';
import 'core/theme.dart';
import 'features/bilibili/bili_controller.dart';
import 'features/library/library_controller.dart';
import 'features/library/playlist_controller.dart';
import 'features/radio/radio_controller.dart';
import 'features/shell/shell_page.dart';
import 'models/track.dart';
import 'services/lyric_service.dart';
import 'services/tag_override_store.dart';

class ListenerApp extends StatelessWidget {
  const ListenerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MultiProvider(
      providers: <SingleChildWidget>[
        // 标签覆盖层先建：曲库、B 站、播放队列都要把覆盖应用到自己的曲目上。
        Provider<TagOverrideStore>(
          create: (_) => TagOverrideStore()..load(),
        ),
        ChangeNotifierProvider<PlayerController>(
          create: (_) => PlayerController(),
        ),
        ChangeNotifierProvider<BiliController>(
          create: (BuildContext ctx) => BiliController(
            player: ctx.read<PlayerController>(),
            overrides: ctx.read<TagOverrideStore>(),
            // 下载完成后要重扫媒体库，但曲库是最后注册的（它得反过来通知
            // 播放列表和歌词），这里取不到它。接线放在下面曲库那一段的 update 里。
          ),
        ),
        ChangeNotifierProvider<RadioController>(
          create: (BuildContext ctx) =>
              RadioController(player: ctx.read<PlayerController>()),
        ),
        // 播放列表要能把 B 站曲目重新解析成可播直链，所以放在 BiliController 之后。
        ChangeNotifierProvider<PlaylistController>(
          create: (BuildContext ctx) => PlaylistController(
            player: ctx.read<PlayerController>(),
            resolveBili: (String bvid) =>
                ctx.read<BiliController>().resolveBvid(bvid),
          ),
        ),
        // 歌词要借 B 站的客户端拿 CC 字幕（带登录态与设备指纹）。
        ChangeNotifierProvider<LyricController>(
          create: (BuildContext ctx) => LyricController(
            player: ctx.read<PlayerController>(),
            service: LyricService(bili: ctx.read<BiliController>().client),
          ),
        ),
        // 曲库放最后：本地文件改名时要通知播放列表、播放队列、歌词三边，
        // 它们都按路径存了引用。MultiProvider 里前注册的 provider 是祖先，
        // 后面注册的取不到，所以「要通知别人」的那个必须排在最后。
        //
        // 代价是 BiliController 反过来看不到曲库，所以下载完成后的重扫
        // 只能在这里的 update 里挂过去——用 create 里的 ctx 去 read
        // 一个注册在自己后面的 provider 会直接抛「not found」，
        // 而这个异常又被下载流程吞成了「下载失败」（文件其实已经存好了）。
        ChangeNotifierProxyProvider<BiliController, LibraryController>(
          create: (BuildContext ctx) => LibraryController(
            overrides: ctx.read<TagOverrideStore>(),
            // 封面是后台补的，可能晚于播放开始；补到后要让正在播的那首也换上。
            onCover: (String id, String artwork) =>
                ctx.read<PlayerController>().patchTrack(id, artwork: artwork),
            onTrackMoved: (Track before, Track after) async {
              // 先取好引用再 await：跨 await 用 ctx 会触发 lint，而且这里
              // 拿到的就是同一批单例，早点取更清楚。
              final LyricController lyric = ctx.read<LyricController>();
              final PlaylistController playlists =
                  ctx.read<PlaylistController>();
              final PlayerController player = ctx.read<PlayerController>();
              // 顺序有讲究：先把固定的歌词版本搬走，最后再动播放队列——
              // 队列一变会触发歌词重载，那时 pin 必须已经在新位置上。
              await lyric.remapTrack(before, after);
              await playlists.remapTrack(before, after);
              player.remapTrack(before, after);
            },
            // 编辑页刚把歌词写成了同名 .lrc：歌词缓存作废重读，
            // 否则界面仍停在「本地歌词：没有」。
            onLyricsWritten: (Track track) =>
                ctx.read<LyricController>().invalidate(track),
          ),
          update: (
            BuildContext _,
            BiliController bili,
            LibraryController? library,
          ) {
            bili.onDownloaded = library?.rescan;
            return library!;
          },
        ),
      ],
      child: MaterialApp(
        title: AppConfig.appName,
        debugShowCheckedModeBanner: false,
        theme: buildTheme(),
        home: const ShellPage(),
      ),
    );
  }
}
