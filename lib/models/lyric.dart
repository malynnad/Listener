/// 歌词来源。UI 上直接用 [label] 展示，切换来源时按 [priority] 排序。
enum LyricOrigin {
  localFile('本地歌词', 0),
  embedded('文件内嵌', 1),
  bilibili('B站字幕', 2),
  lrclib('LRCLIB', 3),
  manual('自选版本', 4),
  none('无', 99);

  const LyricOrigin(this.label, this.priority);

  final String label;
  final int priority;
}

/// 一行歌词：时间点 + 文本。
///
/// 纯文本歌词（无时间轴）的 [time] 一律为 [Duration.zero]，
/// 由 [LyricDoc.synced] 区分，不靠时间戳猜。
class LyricLine {
  const LyricLine(this.time, this.text);

  final Duration time;
  final String text;
}

/// 解析后的歌词文档。
class LyricDoc {
  const LyricDoc({
    required this.lines,
    required this.synced,
    required this.origin,
    this.title,
    this.artist,
    this.album,
  });

  /// 按时间升序（[synced] 为 true 时），或按原始顺序（纯文本）。
  final List<LyricLine> lines;

  /// 是否带时间轴。false 表示只能整段静态展示，不做逐行跟随。
  final bool synced;

  final LyricOrigin origin;
  final String? title;
  final String? artist;
  final String? album;

  bool get isEmpty => lines.isEmpty;

  /// 当前播放位置对应的行号；无时间轴或位置在首行之前返回 -1。
  ///
  /// 用二分而不是线性扫描：长歌词上百行、每 500ms 调一次，
  /// 线性查找在低端设备上是可测量的开销。
  int indexAt(Duration position) {
    if (!synced || lines.isEmpty) return -1;
    int low = 0;
    int high = lines.length - 1;
    int answer = -1;
    while (low <= high) {
      final int mid = (low + high) >> 1;
      if (lines[mid].time <= position) {
        answer = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return answer;
  }

  // ---------------------------------------------------------------- 解析

  /// 时间戳：`[mm:ss]`、`[mm:ss.xx]`、`[mm:ss.xxx]`、`[hh:mm:ss.xx]`。
  static final RegExp _timestampPattern =
      RegExp(r'^(\d{1,3}):(\d{1,2})(?::(\d{1,2}))?(?:[.:](\d{1,3}))?$');

  /// 解析 LRC 或纯文本歌词。没有任何有效内容时返回 null。
  ///
  /// 支持：一行多个时间戳、`[ti:] [ar:] [al:] [offset:]` 元信息、
  /// 无时间轴时按行降级为静态歌词。
  static LyricDoc? parse(
    String? raw, {
    LyricOrigin origin = LyricOrigin.none,
  }) {
    if (raw == null) return null;
    final String text = raw.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    if (text.trim().isEmpty) return null;

    final List<LyricLine> timed = <LyricLine>[];
    final List<String> plain = <String>[];
    String? title;
    String? artist;
    String? album;
    Duration offset = Duration.zero;

    for (final String line in text.split('\n')) {
      final List<Duration> stamps = <Duration>[];
      int cursor = 0;
      // 行首连续的 [..] 才当作标签；一旦遇到无法识别的方括号就停下，
      // 把它留给正文（纯文本歌词里常见 "[副歌]" 这类写法）。
      while (cursor < line.length && line.codeUnitAt(cursor) == 0x5B /* [ */) {
        final int close = line.indexOf(']', cursor + 1);
        if (close < 0) break;
        final String inner = line.substring(cursor + 1, close).trim();
        final Duration? stamp = _parseTimestamp(inner);
        if (stamp != null) {
          stamps.add(stamp);
          cursor = close + 1;
          continue;
        }
        final int colon = inner.indexOf(':');
        if (colon > 0) {
          final String key = inner.substring(0, colon).trim().toLowerCase();
          final String value = inner.substring(colon + 1).trim();
          bool recognised = true;
          switch (key) {
            case 'ti':
              title = value;
              break;
            case 'ar':
              artist = value;
              break;
            case 'al':
              album = value;
              break;
            case 'by':
            case 're':
            case 've':
            case 'length':
              break;
            case 'offset':
              final int? ms = int.tryParse(value);
              if (ms != null) offset = Duration(milliseconds: ms);
              break;
            default:
              recognised = false;
          }
          if (recognised) {
            cursor = close + 1;
            continue;
          }
        }
        break;
      }

      final String content = line.substring(cursor).trim();
      if (content.isEmpty) continue;
      if (stamps.isEmpty) {
        plain.add(content);
      } else {
        for (final Duration stamp in stamps) {
          timed.add(LyricLine(stamp, content));
        }
      }
    }

    if (timed.isNotEmpty) {
      // LRC 规范：offset 为正表示歌词整体提前，因此时间点要减去偏移。
      final List<LyricLine> adjusted = <LyricLine>[
        for (final LyricLine line in timed)
          LyricLine(line.time - offset, line.text),
      ]..sort((LyricLine a, LyricLine b) => a.time.compareTo(b.time));
      return LyricDoc(
        lines: List<LyricLine>.unmodifiable(adjusted),
        synced: true,
        origin: origin,
        title: title,
        artist: artist,
        album: album,
      );
    }

    if (plain.isEmpty) return null;
    return LyricDoc(
      lines: List<LyricLine>.unmodifiable(<LyricLine>[
        for (final String line in plain) LyricLine(Duration.zero, line),
      ]),
      synced: false,
      origin: origin,
      title: title,
      artist: artist,
      album: album,
    );
  }

  static Duration? _parseTimestamp(String inner) {
    final RegExpMatch? match = _timestampPattern.firstMatch(inner);
    if (match == null) return null;
    final int first = int.parse(match.group(1)!);
    final int second = int.parse(match.group(2)!);
    final String? third = match.group(3);
    final String? fraction = match.group(4);

    int minutes;
    int seconds;
    int millis = 0;
    if (third != null) {
      // hh:mm:ss 形式
      minutes = first * 60 + second;
      seconds = int.parse(third);
    } else {
      minutes = first;
      seconds = second;
    }
    if (fraction != null) {
      // 一位是十分之一秒，两位是百分之一秒，三位是毫秒。
      millis = switch (fraction.length) {
        1 => int.parse(fraction) * 100,
        2 => int.parse(fraction) * 10,
        _ => int.parse(fraction.padRight(3, '0').substring(0, 3)),
      };
    }
    return Duration(minutes: minutes, seconds: seconds, milliseconds: millis);
  }

  // ---------------------------------------------------------------- 生成

  /// 把结构化歌词写回 LRC 文本，用于缓存与导出。
  static String toLrc(List<LyricLine> lines) {
    final StringBuffer buffer = StringBuffer();
    for (final LyricLine line in lines) {
      // 一行一条是 LRC 的硬约束：正文里的换行会把时间戳结构冲散。
      final String text = line.text.replaceAll(RegExp(r'\s*\n\s*'), ' ').trim();
      if (text.isEmpty) continue;
      buffer.writeln('${_formatTimestamp(line.time)}$text');
    }
    return buffer.toString();
  }

  static String _formatTimestamp(Duration time) {
    final int totalMs = time.inMilliseconds < 0 ? 0 : time.inMilliseconds;
    final int minutes = totalMs ~/ 60000;
    final int seconds = (totalMs % 60000) ~/ 1000;
    final int hundredths = (totalMs % 1000) ~/ 10;
    return '[${minutes.toString().padLeft(2, '0')}:'
        '${seconds.toString().padLeft(2, '0')}.'
        '${hundredths.toString().padLeft(2, '0')}]';
  }
}
