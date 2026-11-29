import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:gbk_codec/gbk_codec.dart';
import 'package:listener/services/lyric_providers.dart';

void main() {
  group('歌词文件解码', () {
    test('UTF-8 正常解码', () {
      final List<int> bytes = utf8.encode('[00:01.00]中文歌词');
      expect(decodeLyricBytes(bytes), '[00:01.00]中文歌词');
    });

    test('UTF-8 BOM 被剥掉，不污染第一行时间戳', () {
      final List<int> bytes = <int>[
        0xEF,
        0xBB,
        0xBF,
        ...utf8.encode('[00:01.00]歌词'),
      ];
      expect(decodeLyricBytes(bytes), '[00:01.00]歌词');
    });

    test('GBK 编码的 lrc 能正确解码', () {
      // 国内下载的 lrc 大量是 GBK，纯 UTF-8 解码会直接抛异常。
      final List<int> bytes = gbk.encode('[00:01.00]中文歌词');
      expect(decodeLyricBytes(bytes), '[00:01.00]中文歌词');
    });

    test('UTF-16LE BOM（Windows 记事本另存）能解码', () {
      const String text = '[00:01.00]歌词';
      final List<int> bytes = <int>[0xFF, 0xFE];
      for (final int unit in text.codeUnits) {
        bytes.add(unit & 0xFF);
        bytes.add(unit >> 8);
      }
      expect(decodeLyricBytes(bytes), text);
    });
  });

  group('B 站标题清洗', () {
    test('去掉方括号装饰与竖线后缀', () {
      expect(
        cleanSongTitle('【4K修复】晴天 - 周杰伦 | 无损音质'),
        '晴天 - 周杰伦',
      );
    });

    test('去掉推广词', () {
      expect(cleanSongTitle('晴天 MV 官方'), '晴天');
      expect(cleanSongTitle('晴天 动态歌词'), '晴天');
    });

    test('普通歌名保持原样', () {
      expect(cleanSongTitle('夜曲'), '夜曲');
      expect(cleanSongTitle('  Shape of You  '), 'Shape of You');
    });

    test('清洗后为空时回退到原串由调用方处理', () {
      // 纯装饰标题会被清成空串，LrclibProvider 会跳过空标题只查原串。
      expect(cleanSongTitle('【纯音乐】'), '');
    });
  });
}
