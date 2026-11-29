import 'dart:async';

import 'package:media_kit/media_kit.dart';

/// mpv 内核的最小封装。
///
/// 选择 media_kit 而非 just_audio 的关键原因：`Media` 支持 `httpHeaders`，
/// B 站音轨必须带 `Referer: https://www.bilibili.com` 才不返回 403，
/// 而浏览器/系统播放器都无法为媒体请求单独注入请求头。
class PlaybackService {
  PlaybackService() : _player = _create();

  Player _player;

  /// 底层实例会被 [recreate] 替换，调用方每次都应重新读取该 getter。
  Player get player => _player;

  static Player _create() {
    final Player player = Player(
      configuration: const PlayerConfiguration(
        title: 'Listener',
      ),
    );
    unawaited(_tuneMpv(player));
    return player;
  }

  /// 关掉 mpv 的自动字幕加载。
  ///
  /// 本地歌词存成与音频同名的 `.lrc`，mpv 默认会把它当外挂字幕自动加载。
  /// LRC 不是它认识的字幕格式，于是抛 `Can not open external file xxx.lrc`；
  /// media_kit 把这个当成播放错误上报，界面上就成了
  /// 「播放失败：Can not open external file …/xxx.lrc」——**而音频其实在正常出声**。
  /// 这个误报只有在用户存过歌词之后才会出现，很容易被当成文件坏了。
  ///
  /// 歌词由应用自己的歌词模块解析，不需要 mpv 字幕，直接关掉最干净。
  static Future<void> _tuneMpv(Player player) async {
    final PlatformPlayer? platform = player.platform;
    if (platform is! NativePlayer) return;
    try {
      await platform.setProperty('sub-auto', 'no');
    } catch (_) {
      // 个别 mpv 构建没有这个属性，忽略即可，不影响播放。
    }
  }

  /// 硬停止：先清空播放列表再停播，确保直播流的上游连接被断开。
  ///
  /// 单纯 `pause()` 对 HTTP 直播流不可靠——mpv 仍会继续拉流，
  /// 部分设备上 AudioTrack 也不会被释放，表现就是"停不掉"或"换台后还有旧声音"。
  Future<void> stop() async {
    try {
      await _player.stop();
    } catch (_) {
      // 实例已 dispose 时忽略，交给上层重建。
    }
  }

  /// 重建底层 mpv 实例。
  ///
  /// 遇到 AudioTrack 迟迟不释放（换台后仍能听到上一个电台）时，
  /// 只有销毁 mpv 实例才能把音频输出彻底交还给系统。
  Future<void> recreate() async {
    final Player old = _player;
    _player = _create();
    try {
      await old.dispose();
    } catch (_) {
      // 旧实例可能已经处于异常状态，忽略销毁错误。
    }
  }

  Future<void> dispose() async {
    await _player.dispose();
  }
}
