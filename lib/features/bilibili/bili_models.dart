/// B 站相关的数据模型与异常。
class BiliUser {
  const BiliUser({
    required this.mid,
    required this.name,
    this.face,
    this.vip = false,
    this.vipLabel = '',
  });

  final int mid;
  final String name;
  final String? face;

  /// 大会员是否在有效期内（nav 的 `vipStatus`）。
  final bool vip;

  /// 大会员档位文案，例如「年度大会员」；非大会员为空串。
  final String vipLabel;

  /// 账号能拿到的最高音质。真正能不能用还要看视频本身有没有这一档。
  String get tierText => vip
      ? '${vipLabel.isEmpty ? '大会员' : vipLabel} · 可下载 Hi-Res / 杜比（视频提供时）'
      : '普通账号 · 最高 192K（Hi-Res / 杜比需大会员）';
}

/// B 站音质档位。
///
/// [id] 就是 playurl 响应里 `dash.audio[].id`：
/// 30251 Hi-Res FLAC、30250 杜比全景声、30280 192K、
/// 30232 132K、30216 64K。值是 B 站自己的编号，不能改。
enum BiliQuality {
  auto(0, '自动', '按账号权限取最高一档，没有就降级'),
  hiRes(30251, 'Hi-Res 无损', 'FLAC · 需大会员，且视频本身有 Hi-Res'),
  dolby(30250, '杜比全景声', 'E-AC-3 · 需大会员，且视频本身有杜比'),
  q192(30280, '192K', '免费账号能拿到的最高档'),
  q132(30232, '132K', '省流量'),
  q64(30216, '64K', '最省流量');

  const BiliQuality(this.id, this.label, this.hint);

  final int id;
  final String label;
  final String hint;

  /// 这两档要大会员才拿得到。
  bool get vipOnly => this == hiRes || this == dolby;

  /// 排序权重：越大越高。`auto` 本身不是一档，排在最后。
  int get rank => switch (this) {
        BiliQuality.hiRes => 5,
        BiliQuality.dolby => 4,
        BiliQuality.q192 => 3,
        BiliQuality.q132 => 2,
        BiliQuality.q64 => 1,
        BiliQuality.auto => 0,
      };

  static BiliQuality? fromId(int? id) {
    if (id == null) return null;
    for (final BiliQuality q in BiliQuality.values) {
      if (q != BiliQuality.auto && q.id == id) return q;
    }
    return null;
  }

  /// 按名字存偏好，枚举序号会随版本变动，存下标迟早错位。
  static BiliQuality fromName(String? name) {
    for (final BiliQuality q in BiliQuality.values) {
      if (q.name == name) return q;
    }
    return BiliQuality.auto;
  }
}

class BiliSearchResult {
  const BiliSearchResult({
    required this.bvid,
    required this.title,
    required this.author,
    required this.cover,
    required this.duration,
    required this.playCount,
    this.pubdate,
  });

  final String bvid;
  final String title;
  final String author;
  final String? cover;
  final Duration duration;
  final int playCount;
  final DateTime? pubdate;

  String get durationText {
    final int total = duration.inSeconds;
    final String mm = (total ~/ 60).toString().padLeft(2, '0');
    final String ss = (total % 60).toString().padLeft(2, '0');
    return '$mm:$ss';
  }
}

/// 一条可播放的音轨（DASH 音频流或 MP4 回退流）。
class BiliAudioStream {
  const BiliAudioStream({
    required this.url,
    required this.label,
    this.backupUrls = const <String>[],
    this.bandwidth,
    this.qualityId,
  });

  final String url;

  /// 展示用文案，例如「Hi-Res 无损」「192K」。
  final String label;

  /// 同一档音源往往给多个 CDN，前一个 403 时还能换第二个。
  final List<String> backupUrls;

  final int? bandwidth;

  /// playurl 的音轨 id，`null` 表示 MP4 回退流。
  final int? qualityId;

  BiliQuality? get quality => BiliQuality.fromId(qualityId);

  /// 排序权重，见 [BiliQuality.rank]。未知档位按最低处理。
  int get rank => quality?.rank ?? 0;

  /// 码率文案，例如 `"1.4 Mbps"`；未知时为空串。
  String get bitrateText {
    final int? bps = bandwidth;
    if (bps == null || bps <= 0) return '';
    if (bps >= 1000000) return '${(bps / 1000000).toStringAsFixed(1)} Mbps';
    return '${(bps / 1000).round()} kbps';
  }

  String get describe =>
      bitrateText.isEmpty ? label : '$label · $bitrateText';
}

class BiliVideoInfo {
  const BiliVideoInfo({
    required this.bvid,
    required this.cid,
    required this.title,
    required this.owner,
    required this.duration,
    required this.streams,
    this.cover,
  });

  final String bvid;
  final int cid;
  final String title;
  final String owner;
  final Duration duration;

  /// 已按「档位从高到低、同档内码率从高到低」排好序。
  final List<BiliAudioStream> streams;
  final String? cover;

  BiliAudioStream? get best => streams.isEmpty ? null : streams.first;

  /// 这一档是否真的有（账号没权限时 playurl 直接不给这条流）。
  bool has(BiliQuality quality) =>
      quality != BiliQuality.auto &&
      streams.any((BiliAudioStream s) => s.qualityId == quality.id);

  /// 当前视频实际提供的档位，按高到低。
  List<BiliQuality> get availableQualities => <BiliQuality>[
        for (final BiliAudioStream s in streams)
          if (s.quality != null) s.quality!,
      ];

  /// 偏好档位排最前，其余按「档位高→低、同档码率高→低」跟随。
  ///
  /// 下载就是靠这个顺序降档：第一个拿不到就试第二个，直到能下为止。
  /// 这里自带排序，调用方不需要先排一遍。
  List<BiliAudioStream> orderedFor(BiliQuality preference) {
    final List<BiliAudioStream> sorted = List<BiliAudioStream>.of(streams)
      ..sort((BiliAudioStream a, BiliAudioStream b) {
        if (a.rank != b.rank) return b.rank.compareTo(a.rank);
        return (b.bandwidth ?? 0).compareTo(a.bandwidth ?? 0);
      });
    if (preference == BiliQuality.auto) return sorted;
    final List<BiliAudioStream> preferred = <BiliAudioStream>[];
    final List<BiliAudioStream> rest = <BiliAudioStream>[];
    for (final BiliAudioStream s in sorted) {
      if (s.qualityId == preference.id) {
        preferred.add(s);
      } else {
        rest.add(s);
      }
    }
    return <BiliAudioStream>[...preferred, ...rest];
  }

  /// 按偏好挑一条，实际没有这一档时退回最高。
  BiliAudioStream? pick(BiliQuality preference) {
    final List<BiliAudioStream> ordered = orderedFor(preference);
    return ordered.isEmpty ? null : ordered.first;
  }
}

/// 一个分 P 上挂着的一条 CC 字幕。
///
/// B 站没有独立的歌词接口，音乐区稿件通常把歌词做成 CC 字幕，
/// 所以歌词和字幕共用这条通道。
class BiliSubtitle {
  const BiliSubtitle({
    required this.lan,
    required this.lanDoc,
    required this.url,
    this.isAi = false,
  });

  /// 语言代码，例如 `zh-CN`、`ai-zh`。
  final String lan;

  /// 展示名，例如「中文（中国）」「中文（自动生成）」。
  final String lanDoc;

  /// `aisubtitle.hdslb.com` 上的 JSON 地址（已补全 https）。
  final String url;

  /// 自动生成字幕：断句由 ASR 决定，做歌词时往往比人工字幕更碎。
  final bool isAi;

  String get label => lanDoc.isEmpty ? lan : lanDoc;
}

/// 字幕正文中的一句。
class BiliSubtitleLine {
  const BiliSubtitleLine({
    required this.from,
    required this.to,
    required this.content,
  });

  final Duration from;
  final Duration to;
  final String content;
}

class BiliException implements Exception {
  BiliException(this.code, this.message);

  final int code;
  final String message;

  String get friendly {
    switch (code) {
      case -101:
        return '登录状态已失效，请重新扫码登录';
      case -352:
        return '触发风控（-352），请稍后再试或降低请求频率';
      case -412:
        return '请求被拦截（-412），请稍后再试';
      case -400:
        return '请求参数有误（-400）';
      case -404:
        return '内容不存在或已下架';
      default:
        return '接口错误 $code：$message';
    }
  }

  @override
  String toString() => friendly;
}

class QrChallenge {
  const QrChallenge({required this.url, required this.key});

  final String url;
  final String key;
}

enum QrPollStatus { waiting, scanned, expired, success, failure }

class QrPollResult {
  const QrPollResult(this.status, {this.message});

  final QrPollStatus status;
  final String? message;
}
