import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../core/config.dart';
import '../models/track.dart';

/// 取封面时的临时性失败（断网、超时、被限流）。
///
/// 必须和「返回 null」分开：null 表示各地区的库里都没有这首，可以记下来
/// 不再重查；抛这个异常表示这次没拿到，**不能**记成「没有封面」，
/// 否则一次冷启动的 DNS 超时就让它永久显示占位图。
class CoverFetchError implements Exception {
  const CoverFetchError(this.message);

  final String message;

  @override
  String toString() => message;
}

/// iTunes 的一条候选封面。
///
/// 自动补图只挑一条，但同名不同版本（Live / 精选集 / 翻唱）实在太多，
/// 光靠打分难免挑错，所以手动「搜索封面」时把候选全列出来让用户自己定。
class CoverCandidate {
  const CoverCandidate({
    required this.artworkUrl,
    required this.trackName,
    required this.artistName,
    this.albumName,
    this.year,
    this.duration,
    this.country,
  });

  final String artworkUrl;
  final String trackName;
  final String artistName;
  final String? albumName;
  final int? year;
  final Duration? duration;
  final String? country;

  String get subtitle {
    final List<String> parts = <String>[
      if (artistName.trim().isNotEmpty) artistName.trim(),
      if ((albumName ?? '').trim().isNotEmpty) albumName!.trim(),
      if (year != null && year! > 0) '$year',
    ];
    return parts.join(' · ');
  }
}

/// [CoverService.probe] 的结果：命中的记录 + 诊断信息。
///
/// - `hit` 非空：匹配成功
/// - `hit` 为空但 `candidates > 0`：搜到了东西，但曲名或时长对不上
/// - `candidates == 0`：三个地区都没有这条
typedef CoverProbe = ({
  Map<String, dynamic>? hit,
  int candidates,
  int nearestDiffSeconds,
});

/// 在线封面补全。
///
/// LRCLIB 这类歌词库不提供封面（接口里只有曲名、艺人、专辑、时长、歌词），
/// 所以图源要独立找。这里用 Apple 的 iTunes Search API：
/// 公开、免 key、无风控，且**中文曲目必须查台湾区/香港区**——大陆区
/// （country=cn）对华语流行基本返回 0 条，这是实测踩过的坑。
///
/// 只下载图片存到本地缓存目录，不把封面写进音频文件：
/// 写标签要重写整个标签块，为了一张图不值得冒丢标签的风险。
class CoverService {
  CoverService({Dio? dio})
      : _dio = dio ??
            Dio(
              BaseOptions(
                connectTimeout: const Duration(seconds: 8),
                receiveTimeout: const Duration(seconds: 15),
                headers: <String, String>{
                  'User-Agent': AppConfig.userAgent,
                },
              ),
            );

  final Dio _dio;

  /// 依次尝试的地区。台湾区中文曲库最全，香港区补粤语，最后美国区兜底西文。
  static const List<String> _countries = <String>['tw', 'hk', 'us'];

  /// 时长允许的误差。iTunes 标的是整曲时长，和本地文件一般差 0~3 秒；
  /// 放到 6 秒还能挡住「同专辑另一首」这种时长接近的误配。
  static const double _durationSlack = 6;

  /// 曲名与艺人**都严格相等**时的时长容忍。
  ///
  /// 实测 Dear Jane《到底发生过什么事》本地 274s、iTunes 259s，差 15 秒，
  /// 曲名和艺人一个字都不差，却被 6 秒闸门否掉，表现为「明明搜得到却补不上」。
  /// 这种差异通常来自前后静音、母带版本或剪辑，名字全对就没必要卡时长；
  /// 名称只是部分重合时仍然只给 6 秒，避免「同专辑另一首」被误配。
  static const double _durationSlackLoose = 30;

  /// 找封面并下载到 [dir]，成功返回本地文件路径。
  ///
  /// 返回 null = 各区库里都没有；抛 [CoverFetchError] = 这次没查到（网络原因）。
  Future<String?> fetch(Track track, {required Directory dir}) async {
    final String title = _clean(track.title);
    if (title.isEmpty) return null;

    final String artist = _clean(track.artist ?? '');
    final String term = artist.isEmpty ? title : '$title $artist';

    for (final String country in _countries) {
      final Map<String, dynamic>? hit = await _search(term, track, country);
      if (hit == null) continue;
      final String? url = artworkUrl(hit);
      if (url == null) continue;
      final String? saved = await _download(url, dir);
      if (saved != null) return saved;
    }
    return null;
  }

  Future<Map<String, dynamic>?> _search(
    String term,
    Track track,
    String country,
  ) async {
    final List<Map<String, dynamic>> hits = await _searchRaw(term, country);
    return pickBest(hits, track);
  }

  /// 找一条最可信的原始记录（不下载图片）。
  ///
  /// 编辑页补全「专辑 / 年份 / 曲目号」要用整条记录，而不只是图。判定规则和
  /// 自动补图完全一致（曲名兼容 + 时长匹配），避免补全出来的是另一首歌。
  Future<Map<String, dynamic>?> bestHit(Track track) async =>
      (await probe(track)).hit;

  /// 同 [bestHit]，但把「为什么没匹配上」一并带回来。
  ///
  /// 编辑页点了「自动补全」却什么都没变时，只说「没查到」等于让用户去猜：
  /// 可能真的没有这首，也可能搜到了十几条但曲名/时长对不上。
  /// `candidates > 0 && hit == null` 就是后者，界面据此提示改歌名而不是换网络。
  Future<CoverProbe> probe(Track track) async {
    final String title = _clean(track.title);
    if (title.isEmpty) {
      return (hit: null, candidates: 0, nearestDiffSeconds: -1);
    }
    final String artist = _clean(track.artist ?? '');
    final String term = artist.isEmpty ? title : '$title $artist';
    final int wantMs = track.duration?.inMilliseconds ?? 0;

    int candidates = 0;
    int nearest = -1;
    for (final String country in _countries) {
      final List<Map<String, dynamic>> raw = await _searchRaw(term, country);
      candidates += raw.length;
      final Map<String, dynamic>? hit = pickBest(raw, track);
      if (hit != null) {
        return (hit: hit, candidates: candidates, nearestDiffSeconds: 0);
      }
      if (wantMs <= 0) continue;
      for (final Map<String, dynamic> item in raw) {
        final int ms = (item['trackTimeMillis'] as num?)?.toInt() ?? 0;
        if (ms <= 0) continue;
        final int diff = ((ms - wantMs).abs() / 1000).round();
        if (nearest < 0 || diff < nearest) nearest = diff;
      }
    }
    return (hit: null, candidates: candidates, nearestDiffSeconds: nearest);
  }

  /// 把一条记录的封面下载到 [dir]，返回本地路径。
  Future<String?> downloadHit(
    Map<String, dynamic> hit,
    Directory dir,
  ) async {
    final String? url = artworkUrl(hit);
    if (url == null) return null;
    return _download(url, dir);
  }

  /// 下载任意图片地址（B 站封面之类不是 iTunes 的图）。
  Future<String?> downloadUrl(String url, Directory dir) =>
      _download(url, dir);

  /// 列出若干条候选（不去重打分筛选，只做排序），供用户手动挑。
  ///
  /// 与 [fetch] 的区别：这里宁可多列几条不像的，也不让用户面对「什么都没找到」。
  /// 单个地区失败不终止——台湾区超时但香港区有结果时，仍应给出结果。
  Future<List<CoverCandidate>> candidates(
    Track track, {
    int limit = 15,
  }) async {
    final String title = _clean(track.title);
    if (title.isEmpty) return const <CoverCandidate>[];
    final String artist = _clean(track.artist ?? '');
    final String term = artist.isEmpty ? title : '$title $artist';

    final List<CoverCandidate> pooled = <CoverCandidate>[];
    final Set<String> seen = <String>{};
    String? lastError;
    for (final String country in _countries) {
      List<Map<String, dynamic>> hits;
      try {
        hits = await _searchRaw(term, country);
      } on CoverFetchError catch (error) {
        lastError = error.message;
        continue;
      }
      for (final Map<String, dynamic> hit in hits) {
        final String? url = artworkUrl(hit);
        if (url == null || !seen.add(url)) continue;
        final num seconds = (hit['trackTimeMillis'] as num?) ?? 0;
        pooled.add(CoverCandidate(
          artworkUrl: url,
          trackName: (hit['trackName'] ?? '').toString(),
          artistName: (hit['artistName'] ?? '').toString(),
          albumName: (hit['collectionName'] as String?)?.trim(),
          year: int.tryParse(
            ((hit['releaseDate'] as String?) ?? '').split('-').first,
          ),
          duration: seconds > 0
              ? Duration(milliseconds: seconds.toInt())
              : null,
          country: country,
        ));
      }
      if (pooled.length >= limit * 2) break;
    }
    if (pooled.isEmpty) {
      if (lastError != null) throw CoverFetchError(lastError);
      return const <CoverCandidate>[];
    }

    final int wantMs = track.duration?.inMilliseconds ?? 0;
    double scoreOf(CoverCandidate c) {
      double score = 0;
      if (titleCompatible(c.trackName, track.title)) score += 4;
      if (artist.isNotEmpty && _norm(c.artistName).contains(_norm(artist))) {
        score += 2;
      }
      final int ms = c.duration?.inMilliseconds ?? 0;
      if (wantMs > 0 && ms > 0) {
        final double diff = (ms - wantMs).abs() / 1000;
        score += diff <= _durationSlack ? 2 : -diff / 20;
      }
      return score;
    }

    pooled.sort((CoverCandidate a, CoverCandidate b) {
      final double diff = scoreOf(b) - scoreOf(a);
      if (diff.abs() > 0.001) return diff > 0 ? 1 : -1;
      return (a.artistName).compareTo(b.artistName);
    });
    return pooled.take(limit).toList();
  }

  /// 下载候选封面到 [dir]，返回本地路径。
  Future<String?> download(CoverCandidate candidate, Directory dir) =>
      _download(candidate.artworkUrl, dir);

  Future<List<Map<String, dynamic>>> _searchRaw(
    String term,
    String country,
  ) async {
    try {
      final Response<dynamic> response = await _dio.get<dynamic>(
        'https://itunes.apple.com/search',
        queryParameters: <String, Object>{
          'term': term,
          'entity': 'song',
          'limit': 25,
          'country': country,
        },
        // iTunes 返回的 Content-Type 是 `text/javascript`（不是 application/json），
        // Dio 默认不会解析，data 会是 String；这里强制按 JSON 解。
        options: Options(responseType: ResponseType.json),
      );
      dynamic data = response.data;
      // 双保险：即便强制了 json，个别情况下仍可能拿到字符串。
      if (data is String) {
        try {
          data = jsonDecode(data);
        } catch (_) {
          return const <Map<String, dynamic>>[];
        }
      }
      if (data is! Map) return const <Map<String, dynamic>>[];
      final dynamic results = data['results'];
      if (results is! List || results.isEmpty) {
        return const <Map<String, dynamic>>[];
      }
      return <Map<String, dynamic>>[
        for (final dynamic item in results)
          if (item is Map) item.cast<String, dynamic>(),
      ];
    } on DioException catch (error) {
      throw CoverFetchError(_describe(error));
    }
  }

  static String _describe(DioException error) {
    final int? code = error.response?.statusCode;
    if (code == 403 || code == 429) return 'iTunes 限流，稍后再试';
    if (code != null && code >= 500) return 'iTunes 服务异常（$code）';
    switch (error.type) {
      case DioExceptionType.connectionTimeout:
      case DioExceptionType.sendTimeout:
      case DioExceptionType.receiveTimeout:
        return '连 iTunes 超时';
      case DioExceptionType.connectionError:
        return '连不上 iTunes（检查网络）';
      default:
        return 'iTunes 请求失败';
    }
  }

  /// 从搜索结果里挑一条可信的。
  ///
  /// 判定必须**同时**看时长和曲名，只看其一会贴错封面，两个坑都踩过：
  /// - 只看时长：搜「倒数」时 iTunes 返回 G.E.M. 的《Tik Tok》，时长同为
  ///   3:49，差 0 秒，但根本不是同一首
  /// - 只看曲名：iTunes 台湾区返回的是繁体《倒數》，与简体的「倒数」字面不等，
  ///   直接比对会把正确结果也否掉
  ///
  /// 所以曲名改成「逐字重合率 ≥ 0.5」的兼容判断：`倒數` vs `倒数` 共享「倒」
  /// 恰好过半，`Tik Tok` vs `倒数` 一个都不沾。时长只作为附加闸门。
  static Map<String, dynamic>? pickBest(List<dynamic> results, Track track) {
    final int wantMs = track.duration?.inMilliseconds ?? 0;
    final String wantTitle = _norm(track.title);

    Map<String, dynamic>? best;
    double bestScore = double.negativeInfinity;
    for (final dynamic item in results) {
      if (item is! Map) continue;
      final Map<String, dynamic> hit = item.cast<String, dynamic>();
      if ((hit['artworkUrl100'] as String?)?.trim().isEmpty ?? true) continue;

      final int ms = (hit['trackTimeMillis'] as num?)?.toInt() ?? 0;
      final double diff =
          wantMs > 0 && ms > 0 ? (ms - wantMs).abs() / 1000 : double.infinity;
      // 曲名高度相似 + 艺人匹配时只把时长当参考，见 _durationSlackLoose。
      final String hitTitle = (hit['trackName'] ?? '').toString();
      final bool strong = wantTitle.isNotEmpty &&
          titleSimilarity(hitTitle, track.title) >= _strongTitleSimilarity &&
          artistCompatible((hit['artistName'] ?? '').toString(), track.artist);
      final double slack = strong ? _durationSlackLoose : _durationSlack;
      final bool durationHit = wantMs > 0 && ms > 0 && diff <= slack;
      final bool titleHit = titleCompatible(hitTitle, track.title);

      if (!titleHit) continue;
      // 本地有时长时必须时长也对得上：同名不同版本的时长差异通常大于阈值。
      if (wantMs > 0 && ms > 0 && !durationHit) continue;

      final double score = 2 +
          (durationHit ? 2 : 0) +
          (strong ? 1 : 0) -
          (diff.isFinite ? diff / 10 : 0);
      if (score > bestScore) {
        bestScore = score;
        best = hit;
      }
    }
    return best;
  }

  /// 艺人是否指向同一个人。
  ///
  /// 比曲名严格得多：只容忍规范化后相等或互相包含
  /// （`G.E.M.邓紫棋` / `G.E.M. 邓紫棋` 规范化后都是 `gem邓紫棋`）。
  /// 艺人名本来就很短，用曲名那种「重合率 ≥ 0.5」会被 `周杰伦` / `周杰` 这种误判。
  static bool artistCompatible(String candidate, String? want) {
    final String a = _norm(candidate);
    final String b = _norm(want ?? '');
    if (a.isEmpty || b.isEmpty) return false;
    return a == b || a.contains(b) || b.contains(a);
  }

  /// 曲名相似度达到这个值、且艺人匹配时，才算「同一首歌的另一种写法」，
  /// 时长按 [_durationSlackLoose] 放宽。
  ///
  /// 定 0.6 是因为实测的典型差异正好在这条线上：
  /// iTunes 台湾区返回繁体《到底發生過什麼事》，本地是简体「到底发生过什么事」，
  /// 8 个字里 3 个繁简不同 → 相似度 5/8 = 0.625，刚好过线；
  /// 而「晴天」/「雨天」这种同艺人近义歌名是 1/2 = 0.5，卡在门外。
  static const double _strongTitleSimilarity = 0.6;

  /// 曲名是否指向同一首歌（容忍繁简差异与版本后缀）。
  static bool titleCompatible(String candidate, String want) =>
      titleSimilarity(candidate, want) >= 0.5;

  /// 曲名相似度 0~1。
  ///
  /// 精确相等算 1；一方包含另一方算 0.85（`倒數 (Live)` 清洗后就是包含关系）；
  /// 其余按逐字重合率算——繁简差异只会让个别字对不上，不会整首对不上。
  static double titleSimilarity(String candidate, String want) {
    final String a = _norm(candidate);
    final String b = _norm(want);
    if (a.isEmpty || b.isEmpty) return 0;
    if (a == b) return 1;
    if (a.contains(b) || b.contains(a)) return 0.85;
    final Set<String> set = b.split('').toSet();
    final int common = a.split('').where(set.contains).length;
    final int longest = a.length > b.length ? a.length : b.length;
    return longest == 0 ? 0 : common / longest;
  }

  /// `100x100bb.jpg` 换成 `600x600bb.jpg`，同一张图只是分辨率不同。
  static String? artworkUrl(Map<String, dynamic> hit) {
    final String? base = (hit['artworkUrl100'] as String?)?.trim();
    if (base == null || base.isEmpty) return null;
    return base.replaceAll('100x100bb', '600x600bb');
  }

  Future<String?> _download(String url, Directory dir) async {    try {
      final String name = md5.convert(utf8.encode(url)).toString();
      final File file = File(p.join(dir.path, 'itunes_$name.img'));
      if (await file.exists() && await file.length() > 1024) {
        return file.path;
      }
      final Response<List<int>> response = await _dio.get<List<int>>(
        url,
        options: Options(responseType: ResponseType.bytes),
      );
      final List<int>? bytes = response.data;
      if (bytes == null || bytes.length < 1024) return null;
      await file.writeAsBytes(bytes, flush: true);
      return file.path;
    } on DioException catch (error) {
      // 图床也可能连不上，属于「这次没拿到」，同样不能记成没有。
      throw CoverFetchError(_describe(error));
    } catch (_) {
      // 写文件失败（空间、权限）只影响这次，不影响「有没有封面」的结论。
      return null;
    }
  }

  /// 去掉「(Live)」「feat. xxx」这类版本后缀，只留能匹配的主体。
  static String _clean(String raw) {
    String text = raw;
    text = text.replaceAll(RegExp(r'[\(（\[【][^\)）\]】]*[\)）\]】]'), ' ');
    text = text.replaceAll(
      RegExp(r'(feat|ft)\.?\s.*$', caseSensitive: false),
      ' ',
    );
    return text.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  /// 比对用的规范化：只保留字母和数字。
  static String _norm(String raw) {
    return _clean(raw)
        .toLowerCase()
        .replaceAll(RegExp(r'[^0-9a-z\u4e00-\u9fa5]'), '');
  }
}
