import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:dio/dio.dart';
import 'package:gbk_codec/gbk_codec.dart';
import 'package:path/path.dart' as p;

import '../core/config.dart';
import '../features/bilibili/bili_client.dart';
import '../features/bilibili/bili_models.dart';
import '../models/lyric.dart';
import '../models/track.dart';

/// 取歌词时的临时性失败（网络不通、超时、被限流）。
///
/// 与「返回 null」的区别很关键：null 表示**确认这个来源没有这首歌词**，
/// 会被写成负缓存；而这个异常表示「这次没拿到」，必须原样抛给上层，
/// 绝不能落成「没有歌词」，否则一次超时就永久查不到了。
class LyricFetchError implements Exception {
  const LyricFetchError(this.message, {this.transient = true});

  final String message;

  /// 是否属于可重试的临时性失败（断网、超时、5xx、429）。
  final bool transient;

  @override
  String toString() => message;
}

/// 一个可选的歌词版本。
///
/// 歌名相同、版本不同的情况太多了（原版 / Live / 伴奏 / 粤语版），
/// 光按来源自动挑一个必然出错，所以把候选摊开让用户点。
class LyricCandidate {
  const LyricCandidate({
    required this.origin,
    required this.doc,
    this.title,
    this.artist,
    this.album,
    this.duration,
    this.note,
    this.preference = 0,
  });

  final LyricOrigin origin;
  final LyricDoc doc;
  final String? title;
  final String? artist;
  final String? album;
  final Duration? duration;

  /// 附加说明，例如「中文（自动生成）」「无时间轴」。
  final String? note;

  /// 同来源内的优先次序，小的排前面（B 站人工字幕 0、AI 字幕 1）。
  final int preference;

  String get headline =>
      (title ?? '').trim().isEmpty ? '（未命名版本）' : title!.trim();

  /// 用来提示最长的一句，判断是不是同一首歌。
  String? get firstLine {
    for (final LyricLine line in doc.lines) {
      final String text = line.text.trim();
      if (text.isNotEmpty) return text;
    }
    return null;
  }

  /// 去重键：同一来源里同名的两条也可能内容不同（人工字幕 / AI 字幕），
  /// 所以要把「有无时间轴」和首句内容一起算进去，不能只看标题。
  String get dedupeKey => '${origin.name}|${title ?? ''}|'
      '${doc.synced}|${firstLine ?? ''}|${doc.lines.length}';
}

/// 能给出多个候选的来源。实现了它，界面上就能在「选择歌词版本」里出现多条。
abstract class LyricCandidateSource {
  Future<List<LyricCandidate>> candidates(Track track);
}

/// 歌词来源的统一接口。
///
/// 新增来源只需实现这个接口并注册到 [LyricService]，UI 会自动出现该选项。
abstract class LyricProvider {
  const LyricProvider();

  LyricOrigin get origin;

  /// 该来源是否能处理这个曲目。
  bool supports(Track track);

  /// 同一条曲目在多个来源里的尝试顺序，数字小的先试。null 表示不参与。
  int? order(Track track) => supports(track) ? origin.priority : null;

  /// 缓存键。默认按键曲目 id；会随标签变化的结果（例如按名匹配的在线库）
  /// 必须覆盖它，否则改了歌名还会命中旧缓存。
  String cacheKey(Track track) => track.id;

  /// 没找到时是否要记下「这个来源没有」。
  ///
  /// 联网来源必须记，否则每进一次没歌词的歌都要重新请求；
  /// 读本地文件的来源不该记——用户随时可能补一份 lrc 进来，
  /// 记成负缓存就再也读不到了。
  bool get cacheNegative => true;

  /// 抓取原始文本（LRC 或纯文本）。没有歌词返回 null。
  Future<String?> fetch(Track track);
}

/// 解码歌词文件的字节流。
///
/// 国内 `.lrc` 大量是 GBK/GB18030，在 Android 与 Windows 上尤其普遍；
/// 直接 `utf8.decode` 会抛 FormatException，静默吞掉就等于「永远没歌词」。
String decodeLyricBytes(List<int> bytes) {
  if (bytes.isEmpty) return '';
  // UTF-8 BOM
  if (bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF) {
    return utf8.decode(bytes.sublist(3), allowMalformed: true);
  }
  // UTF-16 LE / BE BOM：Windows 记事本「Unicode」另存的常见产物
  if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
    return _decodeUtf16(bytes.sublist(2), littleEndian: true);
  }
  if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
    return _decodeUtf16(bytes.sublist(2), littleEndian: false);
  }
  try {
    return utf8.decode(bytes);
  } on FormatException {
    // 落到 GBK
  }
  try {
    return gbk.decode(bytes);
  } catch (_) {
    // GBK 也解不了，至少别丢内容：坏字节替换成占位符。
    return utf8.decode(bytes, allowMalformed: true);
  }
}

String _decodeUtf16(List<int> bytes, {required bool littleEndian}) {
  final List<int> units = <int>[];
  for (int i = 0; i + 1 < bytes.length; i += 2) {
    units.add(littleEndian
        ? bytes[i] | (bytes[i + 1] << 8)
        : (bytes[i] << 8) | bytes[i + 1]);
  }
  return String.fromCharCodes(units);
}

/// 本地同名 `.lrc`。
///
/// 优先用扫描阶段就记录好的路径（[Track.lyricRef]），没有则现场探测：
/// 用户常常是先扫描、后补一份 lrc 进去，不回退探测就永远看不到。
class LocalLyricProvider extends LyricProvider {
  const LocalLyricProvider();

  @override
  LyricOrigin get origin => LyricOrigin.localFile;

  @override
  bool supports(Track track) => track.source == TrackSource.local;

  @override
  String cacheKey(Track track) => '${track.id}|${track.lyricRef ?? ''}';

  @override
  bool get cacheNegative => false;

  @override
  Future<String?> fetch(Track track) async {
    final String? path = track.lyricRef ?? _probe(track.uri);
    if (path == null) return null;
    final File file = File(path);
    if (!await file.exists()) return null;
    try {
      return decodeLyricBytes(await file.readAsBytes());
    } catch (_) {
      return null;
    }
  }

  /// 在音频同目录找同名 lrc，大小写不敏感（Android 上 `.LRC` 很常见）。
  static String? _probe(String audioPath) {
    final String dir = p.dirname(audioPath);
    final String base = p.basenameWithoutExtension(audioPath).toLowerCase();
    final String direct = p.join(dir, '${p.basenameWithoutExtension(audioPath)}.lrc');
    if (File(direct).existsSync()) return direct;
    try {
      for (final FileSystemEntity entity in Directory(dir).listSync()) {
        if (entity is! File) continue;
        if (p.extension(entity.path).toLowerCase() != '.lrc') continue;
        if (p.basenameWithoutExtension(entity.path).toLowerCase() == base) {
          return entity.path;
        }
      }
    } catch (_) {
      // 目录不可读（多数是 Android 分区存储限制），当作没有。
    }
    return null;
  }
}

/// 音频文件内嵌歌词（ID3 USLT / APE LYRICS / Vorbis LYRICS / MP4 ©lyr）。
class EmbeddedLyricProvider extends LyricProvider {
  const EmbeddedLyricProvider();

  @override
  LyricOrigin get origin => LyricOrigin.embedded;

  @override
  bool supports(Track track) => track.source == TrackSource.local;

  @override
  bool get cacheNegative => false;

  @override
  Future<String?> fetch(Track track) async {
    if (!File(track.uri).existsSync()) return null;
    try {
      // 读标签是同步 IO，放大文件时主 isolate 会有可感知的停顿。
      return await Isolate.run(() => _readLyric(track.uri));
    } catch (_) {
      return null;
    }
  }

  static String? _readLyric(String path) {
    try {
      final AudioMetadata meta =
          readMetadata(File(path), getImage: false);
      final String? lyric = meta.lyrics?.trim();
      return (lyric == null || lyric.isEmpty) ? null : lyric;
    } catch (_) {
      return null;
    }
  }
}

/// B 站 CC 字幕。音乐区稿件通常把歌词做成字幕，这是 B 站曲目的首选来源。
class BiliSubtitleProvider extends LyricProvider
    implements LyricCandidateSource {
  BiliSubtitleProvider(this.client);

  final BiliClient client;

  @override
  LyricOrigin get origin => LyricOrigin.bilibili;

  @override
  bool supports(Track track) =>
      track.source == TrackSource.bilibili && track.id.startsWith('bili:');

  @override
  String cacheKey(Track track) => '${track.id}|${track.lyricRef ?? ''}';

  @override
  Future<String?> fetch(Track track) async {
    final List<LyricCandidate> list = await candidates(track);
    if (list.isEmpty) return null;
    return LyricDoc.toLrc(list.first.doc.lines);
  }

  /// 一个视频可能挂了多条字幕（人工中文 + 多语言 + AI），全部列出来。
  @override
  Future<List<LyricCandidate>> candidates(Track track) async {
    if (!track.id.startsWith('bili:')) return const <LyricCandidate>[];
    final String bvid = track.id.substring(5);
    if (bvid.isEmpty) return const <LyricCandidate>[];
    try {
      final List<BiliSubtitle> subtitles =
          await client.fetchSubtitles(bvid, cid: track.biliCid);
      if (subtitles.isEmpty) return const <LyricCandidate>[];
      // 人工中文优先：ASR 字幕断句碎，句子之间还常带口语停顿，做歌词很难看。
      subtitles.sort((BiliSubtitle a, BiliSubtitle b) {
        final int aiA = a.isAi ? 1 : 0;
        final int aiB = b.isAi ? 1 : 0;
        if (aiA != aiB) return aiA - aiB;
        final int cnA = a.lan.toLowerCase().startsWith('zh') ? 0 : 1;
        final int cnB = b.lan.toLowerCase().startsWith('zh') ? 0 : 1;
        return cnA - cnB;
      });
      final List<LyricCandidate> out = <LyricCandidate>[];
      for (final BiliSubtitle subtitle in subtitles) {
        List<BiliSubtitleLine> lines;
        try {
          lines = await client.fetchSubtitleBody(subtitle.url);
        } catch (_) {
          continue;
        }
        if (lines.isEmpty) continue;
        final LyricDoc? doc = LyricDoc.parse(
          LyricDoc.toLrc(<LyricLine>[
            for (final BiliSubtitleLine line in lines)
              LyricLine(line.from, line.content),
          ]),
          origin: LyricOrigin.bilibili,
        );
        if (doc == null) continue;
        out.add(LyricCandidate(
          origin: LyricOrigin.bilibili,
          doc: doc,
          title: track.title,
          artist: track.artist,
          note: subtitle.isAi
              ? '${subtitle.label}（自动生成）'
              : subtitle.label,
          preference: subtitle.isAi ? 1 : 0,
        ));
        // 一个视频的字幕列表偶尔有几十条，全抓太慢，留前 6 条够选了。
        if (out.length >= 6) break;
      }
      return out;
    } on BiliException catch (error) {
      // -1 是网络错误、-412 是风控拦截：都属于「这次没拿到」，
      // 不能落成「这个视频没有字幕」，否则以后再也不查了。
      if (error.code == -1 || error.code == -412) {
        throw LyricFetchError('B站字幕：${error.message}');
      }
      return const <LyricCandidate>[];
    } catch (_) {
      throw const LyricFetchError('B站字幕请求失败');
    }
  }
}

/// LRCLIB（lrclib.net）—— 开放歌词库，无需 key，按名+时长匹配。
class LrclibProvider extends LyricProvider implements LyricCandidateSource {
  LrclibProvider({Dio? dio})
      : _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 10),
                receiveTimeout: const Duration(seconds: 15),
                headers: <String, String>{
                  // lrclib 要求可识别 UA，匿名默认 UA 容易被限流。
                  'User-Agent': AppConfig.userAgent,
                  'Accept': 'application/json',
                },
              ),
            );

  final Dio _dio;

  @override
  LyricOrigin get origin => LyricOrigin.lrclib;

  @override
  bool supports(Track track) => track.source != TrackSource.radio;

  /// 按名匹配的结果依赖标题与歌手，标签改过就必须重新查。
  @override
  String cacheKey(Track track) =>
      '${track.id}|${track.title}|${track.artist ?? ''}|'
      '${track.album ?? ''}|${track.duration?.inSeconds ?? 0}';

  @override
  Future<String?> fetch(Track track) async {
    // B 站标题常带【】、|、无损之类的后缀，直接拿去匹配基本查不到，
    // 先按原样试一次，失败再用清洗后的名字。
    final List<String> titles = <String>{
      track.title.trim(),
      cleanSongTitle(track.title),
    }.where((String t) => t.isNotEmpty).toList();

    for (final String title in titles) {
      // 第一轮带时长（最精确）。B 站视频时长含片头片尾，和歌曲真实时长
      // 差十几秒是常态，精确匹配失败后必须再不带时长试一次，否则覆盖率很低。
      final String? exact = await _query(track, title, withDuration: true);
      if (exact != null) return exact;
      final String? loose = await _query(track, title, withDuration: false);
      if (loose != null) return loose;
      // /api/get 要求艺人、专辑、时长**全部**对得上，中文歌常因专辑名不同
      // 直接 404。搜索接口只按名字模糊匹配，是覆盖率的关键兜底。
      final String? searched = await _search(track, title);
      if (searched != null) return searched;
    }
    return null;
  }

  Future<String?> _query(
    Track track,
    String title, {
    required bool withDuration,
  }) async {
    final String artist = cleanSongTitle(track.artist ?? '');
    try {
      final Response<dynamic> response = await _dio.get<dynamic>(
        'https://lrclib.net/api/get',
        queryParameters: <String, String>{
          'track_name': title,
          if (artist.isNotEmpty) 'artist_name': artist,
          if ((track.album ?? '').trim().isNotEmpty)
            'album_name': track.album!.trim(),
          if (withDuration && (track.duration?.inSeconds ?? 0) > 0)
            'duration': '${track.duration!.inSeconds}',
        },
      );
      return _pick(response.data);
    } on DioException catch (error) {
      // 404 / 400 是「库里没有」，属于正常结果，继续试下一种参数组合。
      if (_isMiss(error)) return null;
      throw LyricFetchError(_describe(error));
    }
  }

  /// 按名字模糊搜索，从结果里挑时长最接近、且带时间轴的那一条。
  Future<String?> _search(Track track, String title) async {
    final String artist = cleanSongTitle(track.artist ?? '');
    final List<Map<String, dynamic>> hits = await searchHits(title, artist);
    if (hits.isEmpty) return null;
    final List<Map<String, dynamic>> sorted =
        List<Map<String, dynamic>>.of(hits);

    final int own = track.duration?.inSeconds ?? 0;
    // 有本地时长就按差值排，差太远的多半是同名不同曲；没有时长则按
    // 「是否带时间轴」优先。
    sorted.sort((Map<String, dynamic> a, Map<String, dynamic> b) {
      final int syncA = _hasSynced(a) ? 0 : 1;
      final int syncB = _hasSynced(b) ? 0 : 1;
      if (own <= 0) return syncA - syncB;
      final num da = (a['duration'] as num?) ?? 0;
      final num db = (b['duration'] as num?) ?? 0;
      final double diffA = (da.toDouble() - own).abs();
      final double diffB = (db.toDouble() - own).abs();
      if (diffA != diffB) return diffA.compareTo(diffB);
      return syncA - syncB;
    });
    for (final Map<String, dynamic> hit in sorted) {
      final num seconds = (hit['duration'] as num?) ?? 0;
      // 差 25 秒以上基本不是同一首，宁可不给也别给错的。
      if (own > 0 && seconds > 0 && (seconds.toDouble() - own).abs() > 25) {
        continue;
      }
      final String? text = _pick(hit);
      if (text != null) return text;
    }
    return null;
  }

  /// 列出搜索到的全部版本，供用户自己挑。
  ///
  /// 与 [_search] 的差别：这里不替用户做「差 25 秒就丢弃」的决定，
  /// 只把明显不是同一首的（差 90 秒以上）滤掉，剩下的按匹配度排序展示。
  @override
  Future<List<LyricCandidate>> candidates(Track track) async {
    final List<String> titles = <String>{
      track.title.trim(),
      cleanSongTitle(track.title),
    }.where((String t) => t.isNotEmpty).toList();
    final String artist = cleanSongTitle(track.artist ?? '');
    final int own = track.duration?.inSeconds ?? 0;

    final List<LyricCandidate> out = <LyricCandidate>[];
    final Set<String> seen = <String>{};
    for (final String title in titles) {
      final List<Map<String, dynamic>> hits = await searchHits(title, artist);
      for (final Map<String, dynamic> hit in hits) {
        final String? raw = _pick(hit);
        if (raw == null) continue;
        final String name = (hit['trackName'] ?? '').toString();
        final String singer = (hit['artistName'] ?? '').toString();
        final num seconds = (hit['duration'] as num?) ?? 0;
        if (own > 0 && seconds > 0 && (seconds.toDouble() - own).abs() > 90) {
          continue;
        }
        if (!seen.add('$name|$singer|${seconds.round()}')) continue;
        final LyricDoc? doc = LyricDoc.parse(raw, origin: LyricOrigin.lrclib);
        if (doc == null) continue;
        out.add(LyricCandidate(
          origin: LyricOrigin.lrclib,
          doc: doc,
          title: name.isEmpty ? null : name,
          artist: singer.isEmpty ? null : singer,
          album: (hit['albumName'] as String?)?.trim(),
          duration: seconds > 0
              ? Duration(milliseconds: (seconds.toDouble() * 1000).round())
              : null,
          note: doc.synced ? null : '无时间轴',
          preference: doc.synced ? 0 : 1,
        ));
      }
      // 第一个名字组合已经有结果，就不用再试清洗后的名字了。
      if (out.isNotEmpty) break;
    }
    return out;
  }

  /// `/api/search` 的原始结果。
  Future<List<Map<String, dynamic>>> searchHits(
    String title,
    String artist,
  ) async {
    try {
      final Response<dynamic> response = await _dio.get<dynamic>(
        'https://lrclib.net/api/search',
        queryParameters: <String, String>{
          'track_name': title,
          if (artist.isNotEmpty) 'artist_name': artist,
        },
      );
      final dynamic data = response.data;
      if (data is! List || data.isEmpty) {
        return const <Map<String, dynamic>>[];
      }
      return <Map<String, dynamic>>[
        for (final dynamic item in data)
          if (item is Map) item.cast<String, dynamic>(),
      ];
    } on DioException catch (error) {
      if (_isMiss(error)) return const <Map<String, dynamic>>[];
      throw LyricFetchError(_describe(error));
    }
  }

  static bool _hasSynced(Map<dynamic, dynamic> hit) {
    final dynamic v = hit['syncedLyrics'];
    return v is String && v.trim().isNotEmpty;
  }

  /// 从一条记录里取歌词，优先带时间轴的。
  static String? _pick(dynamic data) {
    if (data is! Map) return null;
    final String? synced = (data['syncedLyrics'] as String?)?.trim();
    if (synced != null && synced.isNotEmpty) return synced;
    final String? plain = (data['plainLyrics'] as String?)?.trim();
    if (plain != null && plain.isNotEmpty) return plain;
    return null;
  }

  /// 这个错误是不是「确定没有」。
  static bool _isMiss(DioException error) {
    final int? code = error.response?.statusCode;
    return code == 400 || code == 404;
  }

  static String _describe(DioException error) {
    final int? code = error.response?.statusCode;
    if (code == 429) return 'LRCLIB 限流，稍后再试';
    if (code != null && code >= 500) return 'LRCLIB 服务异常（$code）';
    if (code != null) return 'LRCLIB 返回 $code';
    switch (error.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
        return 'LRCLIB 连接超时';
      case DioExceptionType.connectionError:
        return '连不上 LRCLIB（检查网络或代理）';
      case DioExceptionType.badCertificate:
        return 'LRCLIB 证书校验失败';
      case DioExceptionType.cancel:
        return '请求已取消';
      default:
        return 'LRCLIB 请求失败';
    }
  }
}

/// 清洗歌曲标题：去掉 B 站投稿常见的装饰，只留下能匹配曲库的部分。
///
/// 例：`【4K修复】某歌 - 某某 | 无损音质` → `某歌 - 某某`
String cleanSongTitle(String raw) {
  String text = raw;
  // 方括号装饰：全角【】、半角 []
  text = text.replaceAll(RegExp(r'【[^】]*】'), ' ');
  text = text.replaceAll(RegExp(r'\[[^\]]*\]'), ' ');
  // 「」和（）里常是推广语，但括号也可能属于歌名本身，只清明显是噪声的
  // Dart 的 RegExp 不支持内联 (?i)，大小写不敏感要单独给参数；
  // 也不加 \b 边界——对中文没有意义，反而会把「MV版」这类词漏掉。
  text = text.replaceAll(
    RegExp(
      r'mv|pv|hq|hd|4k|8k|无损|高音质|动态歌词|完整版|官方|字幕版|live版|纯音乐版',
      caseSensitive: false,
    ),
    ' ',
  );
  // 竖线之后一般是附加说明
  final int bar = text.indexOf('|');
  if (bar > 0) text = text.substring(0, bar);
  text = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  // 去掉尾部残留的连字符/破折号
  text = text.replaceAll(RegExp(r'[-–—~·\s]+$'), '').trim();
  return text;
}
