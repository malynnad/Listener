import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:listener/models/track.dart';
import 'package:listener/services/cover_service.dart';
import 'package:listener/services/metadata_service.dart';

void main() {
  test('iTunes 真实联网：中文歌能取到封面', () async {
    final Directory dir = await Directory.systemTemp.createTemp('listener_cover');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });

    final CoverService service = CoverService();
    for (final (String title, String artist, int seconds) in <(String, String, int)>[
      ('倒数', 'G.E.M.邓紫棋', 229),
      ('夜曲', '周杰伦', 226),
      ('到底发生过什么事', 'Dear Jane', 259),
    ]) {
      final Track track = Track(
        id: 'file:/x/$title.mp3',
        title: title,
        artist: artist,
        uri: '/x/$title.mp3',
        source: TrackSource.local,
        duration: Duration(seconds: seconds),
      );
      final String? path = await service.fetch(track, dir: dir);
      // ignore: avoid_print
      print('$title → ${path == null ? '未命中' : '${File(path).lengthSync()} 字节'}');
      expect(path, isNotNull, reason: '$title 应该能取到封面');
      expect(File(path!).lengthSync(), greaterThan(1024));
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  // 真机上实际遇到的那一条：本地文件 274s，iTunes 259s，差 15 秒，
  // 曲名与艺人一字不差。6 秒硬闸门会把这条否掉，表现为「明明搜得到却补不上」。
  test('iTunes 真实联网：本地时长比曲库长 15 秒仍应命中', () async {
    const Track track = Track(
      id: 'file:/x/dee.m4a',
      title: '到底发生过什么事',
      artist: 'Dear Jane',
      uri: '/x/dee.m4a',
      source: TrackSource.local,
      duration: Duration(seconds: 274),
    );

    final CoverProbe probe = await CoverService().probe(track);
    // ignore: avoid_print
    print('candidates=${probe.candidates} 最近差=${probe.nearestDiffSeconds}s');
    expect(probe.hit, isNotNull, reason: '名称全对，差 15 秒应该命中');

    final TrackSuggestion suggestion = await MetadataService().suggest(
      track,
      withLyrics: false,
      withCover: false,
    );
    // ignore: avoid_print
    print('album=${suggestion.album} year=${suggestion.year} '
        'track=${suggestion.trackNumber} notes=${suggestion.notes}');
    expect(suggestion.album, isNotNull, reason: '应该补到专辑名');
    expect(suggestion.year, isNotNull, reason: '应该补到年份');
  }, timeout: const Timeout(Duration(minutes: 2)));
}
