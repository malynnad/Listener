import 'package:flutter_test/flutter_test.dart';
import 'package:listener/models/track.dart';
import 'package:listener/services/lyric_providers.dart';

void main() {
  Track track({
    required String title,
    required String artist,
    required String album,
    required int seconds,
  }) =>
      Track(
        id: 'file:/x/$title.mp3',
        title: title,
        artist: artist,
        album: album,
        uri: '/x/$title.mp3',
        source: TrackSource.local,
        duration: Duration(seconds: seconds),
      );

  test('LRCLIB 真实联网：精确匹配（倒数）', () async {
    final String? raw = await LrclibProvider().fetch(track(
      title: '倒数',
      artist: 'G.E.M.邓紫棋',
      album: '另一个童话',
      seconds: 229,
    ));
    // ignore: avoid_print
    print('精确匹配 长度=${raw?.length}');
    expect(raw, isNotNull);
    expect(raw, contains('[00:'));
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('LRCLIB 真实联网：专辑/艺人写法不同时靠搜索兜底', () async {
    final String? raw = await LrclibProvider().fetch(track(
      title: '倒数',
      artist: '邓紫棋',
      album: '随便写错的专辑',
      seconds: 229,
    ));
    // ignore: avoid_print
    print('搜索兜底 长度=${raw?.length}');
    expect(raw, isNotNull);
  }, timeout: const Timeout(Duration(seconds: 60)));
}
