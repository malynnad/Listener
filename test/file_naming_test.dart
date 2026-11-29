import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:listener/core/file_naming.dart';
import 'package:path/path.dart' as p;

void main() {
  group('文件名清洗', () {
    test('把路径分隔符和 Windows 非法字符换成下划线', () {
      expect(FileNaming.sanitize('AC/DC - Back'), 'AC_DC - Back');
      expect(FileNaming.sanitize('a\\b:c*d?e"f<g>h|i'), 'a_b_c_d_e_f_g_h_i');
    });

    test('合并多余空白并去掉首尾空格', () {
      expect(FileNaming.sanitize('  夜曲     live  '), '夜曲 live');
    });

    test('去掉结尾的点和空格', () {
      // Windows 与 SMB 共享会把结尾的点静默吃掉，导致「改完名字打不开」。
      expect(FileNaming.sanitize('歌名...'), '歌名');
      expect(FileNaming.sanitize('歌名   '), '歌名');
    });

    test('全是非法字符时退化成未命名，不产生空文件名', () {
      expect(FileNaming.sanitize('///'), '___');
      expect(FileNaming.sanitize(''), '未命名');
      expect(FileNaming.sanitize('   '), '未命名');
    });

    test('超长名字按字符截断，不把文件系统撑爆', () {
      final String long = '歌' * 200;
      final String result = FileNaming.sanitize(long);
      expect(result.length, lessThanOrEqualTo(60));
      expect(result.isNotEmpty, isTrue);
    });

    test('截断不会把 emoji 劈成半个代理对', () {
      // 回归：`substring` 按 UTF-16 码元切，第 60 个位置正好落在 emoji 中间时
      // 会得到孤立的高位代理。这个字符串能写进 JSON，却落不到文件系统上，
      // 表现就是「改完名字这首歌读不到了」。
      final String title = '${'歌' * 59}🎵${'曲' * 20}';
      final String result = FileNaming.sanitize(title);
      final List<int> runes = result.runes.toList();
      expect(runes.length, lessThanOrEqualTo(60));
      // 输出必须是合法的 Unicode：能重新编码成 UTF-8 而不抛异常。
      expect(() => result.runes.toList(), returnsNormally);
      expect(result.contains('\uFFFD'), isFalse);
      // 每一个码点都不是孤立的代理区字符。
      for (final int rune in runes) {
        expect(rune < 0xD800 || rune > 0xDFFF, isTrue,
            reason: '出现孤立代理 $rune');
      }
    });
  });

  group('拼基础名', () {
    test('有歌手时用「歌手 - 歌名」', () {
      expect(
        FileNaming.baseName(title: '夜曲', artist: '周杰伦'),
        '周杰伦 - 夜曲',
      );
    });

    test('歌手为空时只用歌名，不留一个孤零零的破折号', () {
      expect(FileNaming.baseName(title: '夜曲'), '夜曲');
      expect(FileNaming.baseName(title: '夜曲', artist: '  '), '夜曲');
    });
  });

  group('避免覆盖同名文件', () {
    late Directory temp;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('listener_naming');
    });

    tearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    test('没冲突时直接用原名', () {
      final String path = FileNaming.uniquePath(temp.path, '周杰伦 - 夜曲', '.m4a');
      expect(path, p.join(temp.path, '周杰伦 - 夜曲.m4a'));
    });

    test('撞名时追加序号，绝不覆盖已有文件', () {
      File(p.join(temp.path, '周杰伦 - 夜曲.m4a')).writeAsStringSync('a');
      expect(
        FileNaming.uniquePath(temp.path, '周杰伦 - 夜曲', '.m4a'),
        p.join(temp.path, '周杰伦 - 夜曲 (2).m4a'),
      );
      File(p.join(temp.path, '周杰伦 - 夜曲 (2).m4a')).writeAsStringSync('b');
      expect(
        FileNaming.uniquePath(temp.path, '周杰伦 - 夜曲', '.m4a'),
        p.join(temp.path, '周杰伦 - 夜曲 (3).m4a'),
      );
    });
  });
}
