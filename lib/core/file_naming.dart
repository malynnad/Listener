import 'dart:io';

import 'package:path/path.dart' as p;

/// 文件名整理：重命名本地音频时用。
///
/// 只做纯字符串与存在性判断，不碰标签也不碰索引——调用方要负责迁移引用。
class FileNaming {
  FileNaming._();

  /// 文件系统不允许或容易出问题的字符。
  ///
  /// `/` 是分隔符；`\ : * ? " < > |` 在 Windows / SMB 共享上是非法字符；
  /// 控制字符什么都干得出来。统一换成下划线，宁可名字丑也别让 rename 失败。
  static final RegExp _illegal = RegExp(r'[\\/:*?"<>|\x00-\x1F]');
  static final RegExp _spaces = RegExp(r'\s+');
  static final RegExp _trailing = RegExp(r'[. ]+$');

  /// 单段文件名字节上限是 255。中文按 UTF-8 占 3 字节，所以这里限 60 个
  /// 字符——留出「 (12)」后缀和扩展名的余量，不至于把文件系统撑爆。
  static const int _maxChars = 60;

  /// 按「字符」而不是「UTF-16 码元」截断。
  ///
  /// `substring` 会从 emoji（代理对）中间切开，得到一个孤立的高位代理。
  /// 这个字符串写进 `library.json` 是合法的 JSON 转义（`\ud83d`），
  /// 但落不到文件系统上——`File(path).existsSync()` 恒为 false，
  /// 表现就是「改完名字这首歌就读不到了」，而且删不掉也改不回。
  static String _truncate(String text, int max) {
    if (text.length <= max) return text;
    final List<int> runes = text.runes.toList();
    if (runes.length <= max) return text;
    return String.fromCharCodes(runes.take(max)).trim();
  }

  /// 把「歌手 - 歌名」清洗成可用的文件名（不含扩展名）。
  ///
  /// 空结果会退化成「未命名」，避免出现只有一个扩展名的隐藏文件。
  static String sanitize(String raw) {
    final String cleaned = raw
        .replaceAll(_illegal, '_')
        .replaceAll(_spaces, ' ')
        .trim();
    // 结尾的点和空格在 Windows 与 SMB 共享上会被静默吃掉，导致
    // 「改完名字打不开」，顺手去掉。
    final String trimmed = cleaned.replaceAll(_trailing, '');
    if (trimmed.isEmpty) return '未命名';
    return _truncate(trimmed, _maxChars);
  }

  /// 按「歌手 - 歌名」拼一个基础名。歌手为空时只用歌名。
  static String baseName({required String title, String? artist}) {
    final String who = (artist ?? '').trim();
    if (who.isEmpty) return sanitize(title);
    return sanitize('$who - $title');
  }

  /// 在 [dir] 下找一个不冲突的路径。
  ///
  /// 冲突时追加「 (2)」「 (3)」……而不是覆盖——同名文件可能是另一首歌，
  /// 也可能是用户自己放进去的原始文件，默默盖掉是不可接受的。
  static String uniquePath(String dir, String base, String ext) {
    final String first = p.join(dir, '$base$ext');
    if (!File(first).existsSync()) return first;
    for (int i = 2; i < 100; i++) {
      final String candidate = p.join(dir, '$base ($i)$ext');
      if (!File(candidate).existsSync()) return candidate;
    }
    return p.join(
      dir,
      '$base (${DateTime.now().millisecondsSinceEpoch})$ext',
    );
  }
}
