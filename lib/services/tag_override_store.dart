import 'dart:async';

import '../core/json_store.dart';
import '../models/track.dart';

/// 应用内的标签覆盖：只改显示，不动原文件。
class TagOverride {
  const TagOverride({
    this.title,
    this.artist,
    this.album,
    this.artwork,
    this.year,
    this.trackNumber,
  });

  final String? title;
  final String? artist;
  final String? album;

  /// 用户手动挑定的封面（本地文件路径）。
  ///
  /// 必须走覆盖层而不是直接写进曲目缓存：重新扫描会用文件本身的内嵌图
  /// 重算一次 artwork，辛苦挑的封面三秒钟就被打回占位图了。
  final String? artwork;

  final int? year;
  final int? trackNumber;

  bool get isEmpty =>
      title == null &&
      artist == null &&
      album == null &&
      artwork == null &&
      year == null &&
      trackNumber == null;

  Track apply(Track track) => track.copyWith(
        title: title,
        artist: artist,
        album: album,
        artwork: artwork,
        year: year,
        trackNumber: trackNumber,
      );

  TagOverride merge({
    String? title,
    String? artist,
    String? album,
    String? artwork,
    int? year,
    int? trackNumber,
  }) {
    return TagOverride(
      title: title ?? this.title,
      artist: artist ?? this.artist,
      album: album ?? this.album,
      artwork: artwork ?? this.artwork,
      year: year ?? this.year,
      trackNumber: trackNumber ?? this.trackNumber,
    );
  }

  /// 只保留封面、丢掉文字标签：标签成功写回文件后调用，
  /// 直接删整条覆盖会把用户挑的封面一起弄丢。
  TagOverride withoutTags() => TagOverride(artwork: artwork);

  Map<String, dynamic> toJson() => <String, dynamic>{
        if (title != null) 'title': title,
        if (artist != null) 'artist': artist,
        if (album != null) 'album': album,
        if (artwork != null) 'artwork': artwork,
        if (year != null) 'year': year,
        if (trackNumber != null) 'trackNumber': trackNumber,
      };

  static TagOverride fromJson(Map<String, dynamic> json) => TagOverride(
        title: json['title'] as String?,
        artist: json['artist'] as String?,
        album: json['album'] as String?,
        artwork: json['artwork'] as String?,
        year: json['year'] is int ? json['year'] as int : null,
        trackNumber:
            json['trackNumber'] is int ? json['trackNumber'] as int : null,
      );
}

/// 标签覆盖层。
///
/// 存在两个原因：
/// 1. B 站/电台曲目没有本地文件，改标签只能落在应用内；
/// 2. 本地文件可能没有可写的标签块（裸 mp3），或 Android 分区存储不允许改
///    别的应用创建的媒体文件——这时写回失败，覆盖层是唯一能记住改动的地方。
class TagOverrideStore {
  TagOverrideStore({JsonStore? store})
      : _store = store ?? JsonStore('tag_overrides.json');

  final JsonStore _store;
  final Map<String, TagOverride> _map = <String, TagOverride>{};
  final StreamController<void> _changes = StreamController<void>.broadcast();
  Future<void>? _loading;

  /// 覆盖发生变化时通知（曲库、播放器都需要刷新显示）。
  Stream<void> get changes => _changes.stream;

  /// 幂等加载：多个控制器在启动时都会要一份覆盖，并发读同一个文件没有必要。
  Future<void> load() => _loading ??= _read();

  Future<void> _read() async {
    final Map<String, dynamic> data = await _store.read();
    _map.clear();
    data.forEach((String key, dynamic value) {
      if (value is Map<String, dynamic>) {
        _map[key] = TagOverride.fromJson(value);
      } else if (value is Map) {
        _map[key] = TagOverride.fromJson(value.cast<String, dynamic>());
      }
    });
  }

  TagOverride? of(String trackId) => _map[trackId];

  /// 把覆盖应用到曲目上。没有覆盖时原样返回，避免无谓的对象创建。
  Track apply(Track track) {
    final TagOverride? override = _map[track.id];
    if (override == null || override.isEmpty) return track;
    return override.apply(track);
  }

  Future<void> put(String trackId, TagOverride override) async {
    if (override.isEmpty) {
      _map.remove(trackId);
    } else {
      _map[trackId] = override;
    }
    await _persist();
    _changes.add(null);
  }

  Future<void> remove(String trackId) async {
    if (_map.remove(trackId) == null) return;
    await _persist();
    _changes.add(null);
  }

  Future<void> _persist() async {
    await _store.write(<String, dynamic>{
      for (final MapEntry<String, TagOverride> entry in _map.entries)
        entry.key: entry.value.toJson(),
    });
  }

  void dispose() {
    unawaited(_changes.close());
  }
}
