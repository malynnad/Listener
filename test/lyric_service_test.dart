import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:listener/models/lyric.dart';
import 'package:listener/models/track.dart';
import 'package:listener/services/lyric_providers.dart';
import 'package:listener/services/lyric_service.dart';

/// 可编排的假来源：按脚本返回固定文本，并记录被调用次数。
class FakeProvider extends LyricProvider {
  FakeProvider(
    this.origin, {
    required this.orders,
    this.body,
    this.cacheNegative = true,
    this.failWith,
  });

  @override
  final LyricOrigin origin;

  /// 按曲目来源给顺序，模拟「本地无歌词就退到在线库」这类真实配置。
  final Map<TrackSource, int> orders;

  final String? body;

  /// 非 null 时每次 fetch 都抛出，用来模拟断网 / 超时 / 限流。
  final String? failWith;

  @override
  final bool cacheNegative;

  int calls = 0;

  @override
  bool supports(Track track) => orders.containsKey(track.source);

  @override
  int? order(Track track) => orders[track.source];

  @override
  Future<String?> fetch(Track track) async {
    calls++;
    if (failWith != null) throw LyricFetchError(failWith!);
    return body;
  }
}

Track _track({TrackSource source = TrackSource.local}) => Track(
      id: 'test:${source.name}',
      title: '某首歌',
      artist: '某歌手',
      uri: '/tmp/does-not-matter.mp3',
      source: source,
    );

void main() {
  late Directory cacheDir;

  setUp(() async {
    cacheDir = await Directory.systemTemp.createTemp('listener_lyric_cache');
  });

  tearDown(() async {
    if (await cacheDir.exists()) await cacheDir.delete(recursive: true);
  });

  LyricService serviceWith(List<LyricProvider> providers) =>
      LyricService(providers: providers, cacheDir: cacheDir);

  test('按 order 升序尝试，命中后不再问后面的来源', () async {
    final FakeProvider local = FakeProvider(
      LyricOrigin.localFile,
      orders: <TrackSource, int>{TrackSource.local: 0},
    );
    final FakeProvider online = FakeProvider(
      LyricOrigin.lrclib,
      orders: <TrackSource, int>{TrackSource.local: 9},
      body: '[00:01.00]在线歌词',
    );

    final LyricLookup result =
        await serviceWith(<LyricProvider>[online, local]).resolve(_track());

    expect(result.found, isTrue);
    expect(result.doc!.origin, LyricOrigin.lrclib);
    expect(local.calls, 1);
    expect(online.calls, 1);
  });

  test('靠前的来源命中时不会去请求后面的', () async {
    final FakeProvider local = FakeProvider(
      LyricOrigin.localFile,
      orders: <TrackSource, int>{TrackSource.local: 0},
      body: '[00:01.00]本地歌词',
    );
    final FakeProvider online = FakeProvider(
      LyricOrigin.lrclib,
      orders: <TrackSource, int>{TrackSource.local: 9},
      body: '[00:01.00]在线歌词',
    );

    final LyricLookup result =
        await serviceWith(<LyricProvider>[local, online]).resolve(_track());

    expect(result.doc!.origin, LyricOrigin.localFile);
    expect(online.calls, 0);
  });

  test('所有来源都没有时返回未命中，并记录尝试过的顺序', () async {
    final FakeProvider local = FakeProvider(
      LyricOrigin.localFile,
      orders: <TrackSource, int>{TrackSource.local: 0},
    );
    final FakeProvider online = FakeProvider(
      LyricOrigin.lrclib,
      orders: <TrackSource, int>{TrackSource.local: 9},
    );

    final LyricLookup result =
        await serviceWith(<LyricProvider>[local, online]).resolve(_track());

    expect(result.found, isFalse);
    expect(result.tried, <LyricOrigin>[LyricOrigin.localFile, LyricOrigin.lrclib]);
  });

  test('命中结果落盘，第二次直接读缓存不再请求', () async {
    final FakeProvider online = FakeProvider(
      LyricOrigin.lrclib,
      orders: <TrackSource, int>{TrackSource.local: 9},
      body: '[00:01.00]缓存歌词',
    );
    final LyricService service = serviceWith(<LyricProvider>[online]);

    await service.resolve(_track());
    final LyricLookup second = await service.resolve(_track());

    expect(second.found, isTrue);
    expect(second.fromCache, isTrue);
    expect(online.calls, 1);
  });

  test('负缓存生效：确认没有之后不再重复联网', () async {
    final FakeProvider online = FakeProvider(
      LyricOrigin.lrclib,
      orders: <TrackSource, int>{TrackSource.local: 9},
    );
    final LyricService service = serviceWith(<LyricProvider>[online]);

    await service.resolve(_track());
    await service.resolve(_track());

    expect(online.calls, 1);
  });

  test('不记负缓存的来源每次都会重新检查（本地 lrc 随时可能被补上）', () async {
    final FakeProvider local = FakeProvider(
      LyricOrigin.localFile,
      orders: <TrackSource, int>{TrackSource.local: 0},
      cacheNegative: false,
    );
    final LyricService service = serviceWith(<LyricProvider>[local]);

    await service.resolve(_track());
    await service.resolve(_track());

    expect(local.calls, 2);
  });

  test('invalidate 后重新请求', () async {
    final FakeProvider online = FakeProvider(
      LyricOrigin.lrclib,
      orders: <TrackSource, int>{TrackSource.local: 9},
      body: '[00:01.00]歌词',
    );
    final LyricService service = serviceWith(<LyricProvider>[online]);
    final Track track = _track();

    await service.resolve(track);
    await service.invalidate(track);
    await service.resolve(track);

    expect(online.calls, 2);
  });

  test('prefer 指定的来源被提到最前', () async {
    final FakeProvider local = FakeProvider(
      LyricOrigin.localFile,
      orders: <TrackSource, int>{TrackSource.local: 0},
      body: '[00:01.00]本地',
    );
    final FakeProvider online = FakeProvider(
      LyricOrigin.lrclib,
      orders: <TrackSource, int>{TrackSource.local: 9},
      body: '[00:02.00]在线',
    );

    final LyricLookup result = await serviceWith(<LyricProvider>[local, online])
        .resolve(_track(), prefer: LyricOrigin.lrclib);

    expect(result.doc!.origin, LyricOrigin.lrclib);
    expect(local.calls, 0);
  });

  test('fromOrigin 只查指定来源，不降级', () async {
    final FakeProvider local = FakeProvider(
      LyricOrigin.localFile,
      orders: <TrackSource, int>{TrackSource.local: 0},
    );
    final FakeProvider online = FakeProvider(
      LyricOrigin.lrclib,
      orders: <TrackSource, int>{TrackSource.local: 9},
      body: '[00:01.00]在线',
    );

    final LyricLookup result = await serviceWith(<LyricProvider>[local, online])
        .fromOrigin(_track(), LyricOrigin.localFile);

    expect(result.found, isFalse);
    expect(online.calls, 0);
  });

  test('纯文本歌词也能落盘并被重新解析', () async {
    final FakeProvider online = FakeProvider(
      LyricOrigin.lrclib,
      orders: <TrackSource, int>{TrackSource.local: 9},
      body: '第一句\n第二句',
    );
    final LyricService service = serviceWith(<LyricProvider>[online]);

    final LyricLookup first = await service.resolve(_track());
    expect(first.doc!.synced, isFalse);

    final LyricLookup second = await service.resolve(_track());
    expect(second.fromCache, isTrue);
    expect(second.doc!.lines.length, 2);
  });

  // ── 网络失败与负缓存的分界 ──────────────────────────────────────────
  // 这一组是「LRCLIB 完全搜不到」的回归用例：任何一次超时如果把负缓存写下去，
  // 这个来源就永久失效，用户点什么都没反应。

  test('请求失败不写负缓存，下次还会重试', () async {
    final FakeProvider online = FakeProvider(
      LyricOrigin.lrclib,
      orders: <TrackSource, int>{TrackSource.local: 9},
      failWith: '连不上 LRCLIB',
    );
    final LyricService service = serviceWith(<LyricProvider>[online]);

    final LyricLookup first = await service.resolve(_track());
    expect(first.found, isFalse);
    expect(first.failed, isTrue);
    expect(first.error, contains('连不上'));

    await service.resolve(_track());
    expect(online.calls, 2, reason: '失败不该被记成「确实没有」');
  });

  test('一个来源临时失败会继续尝试后面的来源', () async {
    final FakeProvider broken = FakeProvider(
      LyricOrigin.bilibili,
      orders: <TrackSource, int>{TrackSource.local: 2},
      failWith: 'B站字幕：网络错误',
    );
    final FakeProvider online = FakeProvider(
      LyricOrigin.lrclib,
      orders: <TrackSource, int>{TrackSource.local: 3},
      body: '[00:01.00]在线兜底',
    );

    final LyricLookup result =
        await serviceWith(<LyricProvider>[broken, online]).resolve(_track());

    expect(result.found, isTrue);
    expect(result.doc!.origin, LyricOrigin.lrclib);
    expect(online.calls, 1);
  });

  test('手动切来源（forceRefresh）能越过此前的负缓存', () async {
    final FakeProvider online = FakeProvider(
      LyricOrigin.lrclib,
      orders: <TrackSource, int>{TrackSource.local: 9},
    );
    final LyricService service = serviceWith(<LyricProvider>[online]);
    final Track track = _track();

    // 第一次：确认没有，落负缓存
    await service.resolve(track);
    expect(online.calls, 1);

    // 用户在界面上点「LRCLIB」——必须重新请求，不能吃负缓存
    final LyricLookup forced = await service.fromOrigin(
      track,
      LyricOrigin.lrclib,
      forceRefresh: true,
    );
    expect(online.calls, 2);
    expect(forced.found, isFalse);
  });

  // ── 手动选择版本 ────────────────────────────────────────────────────

  test('固定的版本优先于自动选择，取消固定后回到自动结果', () async {
    final FakeProvider online = FakeProvider(
      LyricOrigin.lrclib,
      orders: <TrackSource, int>{TrackSource.local: 9},
      body: '[00:01.00]自动歌词',
    );
    final LyricService service = serviceWith(<LyricProvider>[online]);
    final Track track = _track();

    await service.pin(
      track,
      LyricCandidate(
        origin: LyricOrigin.lrclib,
        doc: LyricDoc.parse('[00:05.00]手选歌词', origin: LyricOrigin.lrclib)!,
        title: '手选版本',
      ),
    );

    final LyricLookup pinned = await service.resolve(track);
    expect(pinned.doc!.lines.first.text, '手选歌词');
    expect(pinned.doc!.origin, LyricOrigin.manual);
    expect(online.calls, 0, reason: '固定之后不该再去联网');

    await service.unpin(track);
    final LyricLookup after = await service.resolve(track);
    expect(after.doc!.lines.first.text, '自动歌词');
  });

  test('重新获取（forceRefresh）不会覆盖用户固定的版本', () async {
    final FakeProvider online = FakeProvider(
      LyricOrigin.lrclib,
      orders: <TrackSource, int>{TrackSource.local: 9},
      body: '[00:01.00]自动歌词',
    );
    final LyricService service = serviceWith(<LyricProvider>[online]);
    final Track track = _track();
    await service.pin(
      track,
      LyricCandidate(
        origin: LyricOrigin.lrclib,
        doc: LyricDoc.parse('[00:05.00]手选歌词', origin: LyricOrigin.lrclib)!,
      ),
    );

    await service.invalidate(track);
    final LyricLookup result = await service.resolve(track);
    expect(result.doc!.origin, LyricOrigin.manual);
  });

  test('选择版本时按时间轴与来源排序，并去掉重复项', () async {
    final LyricDoc syncedBili =
        LyricDoc.parse('[00:01.00]B站人工', origin: LyricOrigin.bilibili)!;
    final LyricDoc plainBili =
        LyricDoc.parse('B站AI 纯文本', origin: LyricOrigin.bilibili)!;
    final LyricDoc syncedLrclib =
        LyricDoc.parse('[00:01.00]LRCLIB 版本', origin: LyricOrigin.lrclib)!;

    final FakeCandidateProvider bili = FakeCandidateProvider(
      LyricOrigin.bilibili,
      <LyricCandidate>[
        LyricCandidate(
          origin: LyricOrigin.bilibili,
          doc: plainBili,
          title: '同曲',
          preference: 1,
        ),
        LyricCandidate(
          origin: LyricOrigin.bilibili,
          doc: syncedBili,
          title: '同曲',
        ),
      ],
    );
    final FakeCandidateProvider lrclib = FakeCandidateProvider(
      LyricOrigin.lrclib,
      <LyricCandidate>[
        LyricCandidate(
          origin: LyricOrigin.lrclib,
          doc: syncedLrclib,
          title: '同曲',
        ),
        // 与上面完全重复的一条，应该被合并掉
        LyricCandidate(
          origin: LyricOrigin.lrclib,
          doc: syncedLrclib,
          title: '同曲',
        ),
      ],
    );

    final List<LyricCandidate> list =
        await serviceWith(<LyricProvider>[lrclib, bili]).candidates(_track());

    expect(list.length, 3);
    expect(list.first.origin, LyricOrigin.bilibili);
    expect(list.first.doc.synced, isTrue);
    expect(list.last.doc.synced, isFalse, reason: '纯文本永远排最后');
  });
}

/// 能返回多个候选的假来源。
class FakeCandidateProvider extends LyricProvider
    implements LyricCandidateSource {
  FakeCandidateProvider(this.origin, this.items);

  @override
  final LyricOrigin origin;

  final List<LyricCandidate> items;

  @override
  bool supports(Track track) => true;

  @override
  Future<String?> fetch(Track track) async => null;

  @override
  Future<List<LyricCandidate>> candidates(Track track) async => items;
}
