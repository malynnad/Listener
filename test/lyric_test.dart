import 'package:flutter_test/flutter_test.dart';
import 'package:listener/models/lyric.dart';

void main() {
  group('LRC 解析', () {
    test('基本时间轴按时间升序排列', () {
      final LyricDoc? doc = LyricDoc.parse('''
[00:12.30]第二句
[00:05.00]第一句
[00:20.00]第三句
''');
      expect(doc, isNotNull);
      expect(doc!.synced, isTrue);
      expect(doc.lines.length, 3);
      expect(doc.lines.first.text, '第一句');
      expect(doc.lines.first.time, const Duration(milliseconds: 5000));
      expect(doc.lines[1].time, const Duration(milliseconds: 12300));
    });

    test('一行多个时间戳会展开成多行', () {
      final LyricDoc? doc = LyricDoc.parse('[00:10.00][01:20.00]副歌');
      expect(doc!.lines.length, 2);
      expect(doc.lines[0].time, const Duration(seconds: 10));
      expect(doc.lines[1].time, const Duration(seconds: 80));
      expect(doc.lines[1].text, '副歌');
    });

    test('毫秒位数按语义换算', () {
      final LyricDoc doc = LyricDoc.parse('''
[00:01.5]十分之一秒
[00:02.25]百分之一秒
[00:03.125]毫秒
''')!;
      expect(doc.lines[0].time, const Duration(milliseconds: 1500));
      expect(doc.lines[1].time, const Duration(milliseconds: 2250));
      expect(doc.lines[2].time, const Duration(milliseconds: 3125));
    });

    test('offset 为正表示歌词提前，时间点整体前移', () {
      final LyricDoc doc = LyricDoc.parse('''
[offset:500]
[00:10.00]歌词
''')!;
      expect(doc.lines.single.time, const Duration(milliseconds: 9500));
    });

    test('元信息被提取且不混入歌词正文', () {
      final LyricDoc doc = LyricDoc.parse('''
[ti:测试曲]
[ar:某歌手]
[al:某专辑]
[00:01.00]正文
''')!;
      expect(doc.title, '测试曲');
      expect(doc.artist, '某歌手');
      expect(doc.album, '某专辑');
      expect(doc.lines.length, 1);
      expect(doc.lines.single.text, '正文');
    });

    test('无时间戳的纯文本降级为静态歌词', () {
      final LyricDoc doc = LyricDoc.parse('第一行\n\n第二行\n')!;
      expect(doc.synced, isFalse);
      expect(doc.lines.map((LyricLine l) => l.text), <String>['第一行', '第二行']);
    });

    test('纯文本里的方括号标记原样保留', () {
      final LyricDoc doc = LyricDoc.parse('[副歌]\n唱这一段')!;
      expect(doc.synced, isFalse);
      expect(
        doc.lines.map((LyricLine l) => l.text).toList(),
        <String>['[副歌]', '唱这一段'],
      );
    });

    test('存在时间轴时，无时间戳的标记行不混进歌词', () {
      // LRC 里 `[副歌]` 这类段落标记没有时间点，塞进时间轴会变成一条永远
      // 高亮的假歌词，直接忽略更符合播放器惯例。
      final LyricDoc doc = LyricDoc.parse('[副歌]\n[00:01.00]正文')!;
      expect(doc.synced, isTrue);
      expect(doc.lines.map((LyricLine l) => l.text).toList(), <String>['正文']);
    });

    test('空内容返回 null', () {
      expect(LyricDoc.parse('   \n\n  '), isNull);
      expect(LyricDoc.parse(null), isNull);
      expect(LyricDoc.parse('[ti:只有标题]'), isNull);
    });
  });

  group('定位当前行', () {
    final LyricDoc doc = LyricDoc.parse('''
[00:01.00]一
[00:05.00]二
[00:09.00]三
''')!;

    test('落在区间内取最近已开始的一行', () {
      expect(doc.indexAt(const Duration(milliseconds: 500)), -1);
      expect(doc.indexAt(const Duration(seconds: 1)), 0);
      expect(doc.indexAt(const Duration(milliseconds: 4999)), 0);
      expect(doc.indexAt(const Duration(seconds: 5)), 1);
      expect(doc.indexAt(const Duration(seconds: 30)), 2);
    });

    test('静态歌词不返回行号', () {
      final LyricDoc plain = LyricDoc.parse('只有一行')!;
      expect(plain.indexAt(const Duration(seconds: 5)), -1);
    });
  });

  test('toLrc 与 parse 互为逆运算', () {
    final LyricDoc doc = LyricDoc.parse('''
[00:01.00]一
[00:65.30]二
''')!;
    final LyricDoc again = LyricDoc.parse(LyricDoc.toLrc(doc.lines))!;
    expect(
      again.lines.map((LyricLine l) => '${l.time.inMilliseconds}:${l.text}'),
      doc.lines.map((LyricLine l) => '${l.time.inMilliseconds}:${l.text}'),
    );
  });
}
