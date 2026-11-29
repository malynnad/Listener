import 'package:flutter_test/flutter_test.dart';
import 'package:listener/features/bilibili/bili_models.dart';

/// 音质档位是这版最容易搞错的地方：B 站给的 id、排序权重、
/// 「账号有权限但视频没有」这三种情况混在一起，只能用测试把行为钉住。
void main() {
  BiliAudioStream stream(int id, {int bandwidth = 0, String label = ''}) =>
      BiliAudioStream(
        url: 'https://example.com/$id.m4s',
        label: label.isEmpty ? (BiliQuality.fromId(id)?.label ?? '音轨') : label,
        bandwidth: bandwidth,
        qualityId: id,
      );

  BiliVideoInfo infoWith(List<BiliAudioStream> streams) => BiliVideoInfo(
        bvid: 'BV1xx',
        cid: 1,
        title: '测试',
        owner: '测试',
        duration: const Duration(minutes: 3),
        streams: streams,
      );

  test('档位 id 与名字互转，未知 id 返回 null', () {
    expect(BiliQuality.fromId(30251), BiliQuality.hiRes);
    expect(BiliQuality.fromId(30280), BiliQuality.q192);
    expect(BiliQuality.fromId(99999), isNull);
    expect(BiliQuality.fromId(null), isNull);
    // 偏好按名字存，改名会让老配置退回自动，不会错位成别的档。
    expect(BiliQuality.fromName('dolby'), BiliQuality.dolby);
    expect(BiliQuality.fromName('不存在'), BiliQuality.auto);
    expect(BiliQuality.fromName(null), BiliQuality.auto);
  });

  test('orderedFor 把偏好档提到最前，其余按高档到低档', () {
    final BiliVideoInfo info = infoWith(<BiliAudioStream>[
      stream(30280, bandwidth: 216000),
      stream(30251, bandwidth: 900000),
      stream(30216, bandwidth: 57000),
      stream(30232, bandwidth: 110000),
    ]);

    final List<int?> order = info
        .orderedFor(BiliQuality.q132)
        .map((BiliAudioStream s) => s.qualityId)
        .toList();
    expect(order, <int?>[30232, 30251, 30280, 30216]);
  });

  test('偏好档视频没提供时，退回最高而不是直接失败', () {
    final BiliVideoInfo info = infoWith(<BiliAudioStream>[
      stream(30280),
      stream(30232),
    ]);
    expect(info.has(BiliQuality.hiRes), isFalse);
    expect(info.pick(BiliQuality.hiRes)?.qualityId, 30280);
    expect(info.pick(BiliQuality.q132)?.qualityId, 30232);
  });

  test('自动档直接用排好序的第一条（已有 Hi-Res 就给你 Hi-Res）', () {
    final BiliVideoInfo info = infoWith(<BiliAudioStream>[
      stream(30280),
      stream(30251),
      stream(30250),
    ]);
    // 真实流列表由客户端按权重排好，这里模拟那个顺序。
    final List<BiliAudioStream> sorted = List<BiliAudioStream>.of(info.streams)
      ..sort((BiliAudioStream a, BiliAudioStream b) => b.rank.compareTo(a.rank));
    final BiliVideoInfo ordered = infoWith(sorted);
    expect(ordered.pick(BiliQuality.auto)?.qualityId, 30251);
    expect(ordered.availableQualities.first, BiliQuality.hiRes);
  });

  test('描述文本带档位与码率，码率未知时只留档位', () {
    expect(stream(30251, bandwidth: 1400000).describe, 'Hi-Res 无损 · 1.4 Mbps');
    expect(stream(30280, bandwidth: 216000).describe, '192K · 216 kbps');
    expect(stream(30216).describe, '64K');
  });

  test('大会员与普通账号的文案不同', () {
    const BiliUser vip = BiliUser(
      mid: 1,
      name: 'a',
      vip: true,
      vipLabel: '年度大会员',
    );
    const BiliUser free = BiliUser(mid: 1, name: 'b');
    expect(vip.tierText, contains('年度大会员'));
    expect(vip.tierText, contains('Hi-Res'));
    expect(free.tierText, contains('192K'));
  });
}
