import 'package:flutter_test/flutter_test.dart';
import 'package:listener/models/track.dart';
import 'package:listener/services/cover_service.dart';

/// 用真实 iTunes 响应里出现过的形状做夹具。
Map<String, dynamic> _hit(
  String name, {
  String artist = 'G.E.M.',
  int? ms,
  String art = 'https://is1-ssl.mzstatic.com/image/thumb/x/100x100bb.jpg',
}) =>
    <String, dynamic>{
      'trackName': name,
      'artistName': artist,
      'trackTimeMillis': ms,
      'artworkUrl100': art,
    };

Track _track(String title, {int? seconds, String artist = 'G.E.M.邓紫棋'}) =>
    Track(
      id: 'file:/x/$title.mp3',
      title: title,
      artist: artist,
      uri: '/x/$title.mp3',
      source: TrackSource.local,
      duration: seconds == null ? null : Duration(seconds: seconds),
    );

void main() {
  group('曲名兼容判断', () {
    test('繁简不同视为同一首', () {
      expect(CoverService.titleCompatible('倒數', '倒数'), isTrue);
      expect(
        CoverService.titleCompatible('到底發生過什麼事', '到底发生过什么事'),
        isTrue,
      );
    });

    test('版本后缀不影响匹配', () {
      expect(CoverService.titleCompatible('珊瑚海 (feat. 梁心頤)', '珊瑚海'), isTrue);
      expect(CoverService.titleCompatible('倒數 (Live)', '倒数'), isTrue);
    });

    test('完全不同的曲子判为不兼容', () {
      expect(CoverService.titleCompatible('Tik Tok', '倒数'), isFalse);
      expect(CoverService.titleCompatible('屋頂', '夜曲'), isFalse);
    });
  });

  group('搜索结果挑选', () {
    test('时长相同但曲名不同的结果不能被选中', () {
      // 真实踩过的坑：搜「倒数」时 iTunes 第一条是同时长的《Tik Tok》。
      final List<dynamic> results = <dynamic>[
        _hit('Tik Tok', ms: 229000),
        _hit('倒數', ms: 229000),
      ];
      final Map<String, dynamic>? picked =
          CoverService.pickBest(results, _track('倒数', seconds: 229));

      expect(picked, isNotNull);
      expect(picked!['trackName'], '倒數');
    });

    test('只有曲名对、时长差太多的结果同样拒绝', () {
      final List<dynamic> results = <dynamic>[
        _hit('倒數', ms: 260000), // 差 31 秒，多半是另一个版本
      ];
      expect(CoverService.pickBest(results, _track('倒数', seconds: 229)), isNull);
    });

    test('没有封面字段的结果跳过', () {
      final List<dynamic> results = <dynamic>[
        _hit('倒數', ms: 229000, art: ''),
        _hit('倒數', ms: 230000),
      ];
      final Map<String, dynamic>? picked =
          CoverService.pickBest(results, _track('倒数', seconds: 229));
      expect(picked!['trackTimeMillis'], 230000);
    });

    test('本地没有时长时只按曲名匹配', () {
      final List<dynamic> results = <dynamic>[
        _hit('Tik Tok', ms: 229000),
        _hit('倒數', ms: 999000),
      ];
      final Map<String, dynamic>? picked =
          CoverService.pickBest(results, _track('倒数'));
      expect(picked!['trackName'], '倒數');
    });

    test('多个候选取时长最接近的', () {
      final List<dynamic> results = <dynamic>[
        _hit('倒數', ms: 240000),
        _hit('倒數', ms: 229500),
        _hit('倒數', ms: 232000),
      ];
      final Map<String, dynamic>? picked =
          CoverService.pickBest(results, _track('倒数', seconds: 229));
      expect(picked!['trackTimeMillis'], 229500);
    });
  });

  // 实测踩到的：Dear Jane《到底发生过什么事》本地 274s、iTunes 259s，差 15 秒，
  // 曲名和艺人一个字都不差，却被 6 秒闸门否掉，表现成「明明搜得到却补不上」。
  group('名称全对时放宽时长容忍', () {
    test('曲名与艺人完全一致，时长差 15 秒仍然命中', () {
      final List<dynamic> results = <dynamic>[
        _hit('到底发生过什么事', artist: 'Dear Jane', ms: 259000),
      ];
      final Map<String, dynamic>? picked = CoverService.pickBest(
        results,
        _track('到底发生过什么事', seconds: 274, artist: 'Dear Jane'),
      );
      expect(picked, isNotNull);
      expect(picked!['trackTimeMillis'], 259000);
    });

    test('艺人不同就不放宽，时长差 15 秒仍然拒绝', () {
      final List<dynamic> results = <dynamic>[
        _hit('到底发生过什么事', artist: '奇怪翻唱歌手', ms: 259000),
      ];
      expect(
        CoverService.pickBest(
          results,
          _track('到底发生过什么事', seconds: 274, artist: 'Dear Jane'),
        ),
        isNull,
      );
    });

    test('名字只是繁简相通（相似度不足 0.6）时仍按 6 秒卡', () {
      final List<dynamic> results = <dynamic>[
        _hit('倒數', ms: 244000), // 与 229s 差 15 秒
      ];
      expect(
        CoverService.pickBest(results, _track('倒数', seconds: 229)),
        isNull,
      );
    });

    // 真机场景：iTunes 台湾区返回繁体、本地是简体，两者永远「不相等」，
    // 所以判定必须按相似度而不是字面相等，否则放宽永远不会触发。
    test('繁体曲名 + 简体本地（相似度 0.625）同样放宽', () {
      final List<dynamic> results = <dynamic>[
        _hit('到底發生過什麼事', artist: 'Dear Jane', ms: 259000),
      ];
      final Map<String, dynamic>? picked = CoverService.pickBest(
        results,
        _track('到底发生过什么事', seconds: 274, artist: 'Dear Jane'),
      );
      expect(picked, isNotNull);
    });

    test('严格相等但时长差超过 30 秒依然拒绝', () {
      final List<dynamic> results = <dynamic>[
        _hit('到底发生过什么事', artist: 'Dear Jane', ms: 200000), // 差 74 秒
      ];
      expect(
        CoverService.pickBest(
          results,
          _track('到底发生过什么事', seconds: 274, artist: 'Dear Jane'),
        ),
        isNull,
      );
    });
  });
}
