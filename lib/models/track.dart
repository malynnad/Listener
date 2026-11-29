enum TrackSource { local, bilibili, radio }

/// 播放队列中的统一曲目模型。
///
/// 三个来源（本地文件 / B 站音轨 / 网络电台）都收敛成这一个结构，
/// 播放内核无需关心来源差异，只需把 [uri] 和 [headers] 交给 mpv。
class Track {
  const Track({
    required this.id,
    required this.title,
    required this.uri,
    required this.source,
    this.artist,
    this.album,
    this.headers,
    this.artwork,
    this.duration,
    this.downloadUrl,
    this.extra,
    this.lyricRef,
    this.year,
    this.trackNumber,
  });

  final String id;
  final String title;
  final String uri;
  final TrackSource source;
  final String? artist;
  final String? album;

  /// 发行年份。iTunes / 标签里能拿到，编辑页可以补全。
  final int? year;

  /// 专辑内曲目序号，决定专辑里歌的顺序。
  final int? trackNumber;

  /// 打开媒体时需要附带的 HTTP 头（B 站 Referer / 电台 UA）。
  final Map<String, String>? headers;

  /// 封面：本地路径或网络 URL，二者靠 [artworkIsLocal] 区分。
  final String? artwork;
  final Duration? duration;

  /// B 站音轨的原始直链，用于下载。
  final String? downloadUrl;

  /// 来源附加信息，例如清晰度、码率、up 主。
  final String? extra;

  /// 歌词定位线索，按来源解释：
  /// 本地曲目是同目录下同名 `.lrc` 的绝对路径；B 站曲目是分 P 的 `cid`。
  /// 存成字符串而不是加两个专用字段，是为了让队列/播放列表的 JSON 保持扁平。
  final String? lyricRef;

  /// B 站曲目的 cid（取 CC 字幕要用）；非 B 站来源或未带 cid 时为 null。
  int? get biliCid => int.tryParse(lyricRef ?? '');

  bool get artworkIsLocal =>
      artwork != null && artwork!.startsWith('/');

  Track copyWith({
    String? title,
    String? artist,
    String? album,
    String? artwork,
    Duration? duration,
    int? year,
    int? trackNumber,
    String? lyricRef,
  }) {
    return Track(
      id: id,
      title: title ?? this.title,
      uri: uri,
      source: source,
      artist: artist ?? this.artist,
      album: album ?? this.album,
      headers: headers,
      artwork: artwork ?? this.artwork,
      duration: duration ?? this.duration,
      downloadUrl: downloadUrl,
      extra: extra,
      lyricRef: lyricRef ?? this.lyricRef,
      year: year ?? this.year,
      trackNumber: trackNumber ?? this.trackNumber,
    );
  }

  /// 文件被重命名后的新曲目。
  ///
  /// [id] 与 [uri] 必须是同一个值：本地曲目的 id 就是绝对路径，只改一个
  /// 会让「按 id 索引」和「按路径打开」指向两个地方，重扫后对不上。
  Track movedTo(String newUri) {
    return Track(
      id: newUri,
      title: title,
      uri: newUri,
      source: source,
      artist: artist,
      album: album,
      headers: headers,
      artwork: artwork,
      duration: duration,
      downloadUrl: downloadUrl,
      extra: extra,
      lyricRef: lyricRef,
      year: year,
      trackNumber: trackNumber,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'title': title,
        'uri': uri,
        'source': source.name,
        'artist': artist,
        'album': album,
        'headers': headers,
        'artwork': artwork,
        'duration': duration?.inMilliseconds,
        'downloadUrl': downloadUrl,
        'extra': extra,
        'lyricRef': lyricRef,
        'year': year,
        'trackNumber': trackNumber,
      };

  static Track fromJson(Map<String, dynamic> json) {
    final rawHeaders = json['headers'];
    return Track(
      id: json['id'] as String,
      title: json['title'] as String,
      uri: json['uri'] as String,
      source: TrackSource.values.firstWhere(
        (TrackSource s) => s.name == json['source'],
        orElse: () => TrackSource.local,
      ),
      artist: json['artist'] as String?,
      album: json['album'] as String?,
      headers: rawHeaders is Map
          ? rawHeaders.map(
              (Object? k, Object? v) => MapEntry<String, String>(
                k.toString(),
                v.toString(),
              ),
            )
          : null,
      artwork: json['artwork'] as String?,
      duration: json['duration'] is int
          ? Duration(milliseconds: json['duration'] as int)
          : null,
      downloadUrl: json['downloadUrl'] as String?,
      extra: json['extra'] as String?,
      lyricRef: json['lyricRef'] as String?,
      year: json['year'] is int ? json['year'] as int : null,
      trackNumber:
          json['trackNumber'] is int ? json['trackNumber'] as int : null,
    );
  }
}
