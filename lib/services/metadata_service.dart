import 'dart:io';

import '../core/json_store.dart';
import '../models/track.dart';
import 'cover_service.dart';
import 'lyric_providers.dart';

/// 一次「补全信息」能拿到的全部字段。
///
/// 全部允许为空：iTunes 可能只给了封面，LRCLIB 可能只给了歌词。调用方按
/// 「非空才填」的方式使用，不做合并判断——用户手动填过的东西不该被覆盖。
class TrackSuggestion {
  const TrackSuggestion({
    this.title,
    this.artist,
    this.album,
    this.year,
    this.trackNumber,
    this.coverUrl,
    this.coverPath,
    this.lyrics,
    this.lyricsSynced = false,
    this.sources = const <String>[],
    this.notes = const <String>[],
  });

  final String? title;
  final String? artist;
  final String? album;
  final int? year;
  final int? trackNumber;

  /// 封面网络地址（用于界面预览）。
  final String? coverUrl;

  /// 已下载到本地的封面路径；写回文件时用这个。
  final String? coverPath;

  /// LRC 或纯文本歌词。
  final String? lyrics;
  final bool lyricsSynced;

  /// 命中的来源，例如 `['iTunes', 'LRCLIB']`。
  final List<String> sources;

  /// 过程中遇到的失败说明（不影响其它字段），供界面提示。
  final List<String> notes;

  bool get isEmpty =>
      album == null &&
      year == null &&
      trackNumber == null &&
      coverPath == null &&
      lyrics == null;

  /// 一句话总结补到了什么，没有就返回 null。
  String? get summary {
    final List<String> parts = <String>[
      if (coverPath != null) '封面',
      if (album != null) '专辑',
      if (year != null) '年份',
      if (trackNumber != null) '曲目号',
      if (lyrics != null) lyricsSynced ? '歌词（带时间轴）' : '歌词（无时间轴）',
    ];
    if (parts.isEmpty) return null;
    return '从 ${sources.join(' + ')} 补到：${parts.join('、')}';
  }
}

/// 元数据补全：iTunes 负责专辑/年份/曲目号/封面，LRCLIB 负责歌词与专辑名。
///
/// 两家都不需要 key。分开查、分别容错：iTunes 限流时歌词照样能拿到，
/// 反过来也一样。任何一个来源失败都不该让整个「补全」变成一句「失败了」。
class MetadataService {
  MetadataService({
    CoverService? covers,
    LrclibProvider? lrclib,
  })  : _covers = covers ?? CoverService(),
        _lrclib = lrclib ?? LrclibProvider();

  final CoverService _covers;
  final LrclibProvider _lrclib;

  /// 查询并（可选）把封面下载到本地。
  Future<TrackSuggestion> suggest(
    Track track, {
    bool withLyrics = true,
    bool withCover = true,
  }) async {
    final List<String> sources = <String>[];
    final List<String> notes = <String>[];

    String? title;
    String? artist;
    String? album;
    int? year;
    int? trackNumber;
    String? coverUrl;
    String? coverPath;
    String? lyrics;
    bool synced = false;

    // ---- iTunes ----
    try {
      final CoverProbe probe = await _covers.probe(track);
      final Map<String, dynamic>? hit = probe.hit;
      if (hit != null) {
        sources.add('iTunes');
        title = _text(hit['trackName']);
        artist = _text(hit['artistName']);
        album = _text(hit['collectionName']);
        year = _yearOf(hit['releaseDate']);
        final num? no = hit['trackNumber'] as num?;
        if (no != null && no > 0) trackNumber = no.toInt();
        coverUrl = CoverService.artworkUrl(hit);
        if (withCover && coverUrl != null) {
          try {
            final Directory dir = await AppPaths.coverCacheDir();
            coverPath = await _covers.downloadHit(hit, dir);
          } on CoverFetchError catch (error) {
            notes.add('封面下载失败：${error.message}');
          }
        }
      } else if (probe.candidates > 0) {
        // 搜到了东西却没匹配上：九成是歌名还带着「【无损】」「MV」这类噪声，
        // 这条提示比「没有查到」有用得多。
        final String diff = probe.nearestDiffSeconds >= 0
            ? '，最接近的一条时长差 ${probe.nearestDiffSeconds} 秒'
            : '';
        notes.add(
          'iTunes 搜到 ${probe.candidates} 条结果，但没有一条和这首对得上'
          '$diff。把歌名、歌手改成正式写法再试一次',
        );
      } else {
        notes.add('iTunes 没搜到这首歌');
      }
    } on CoverFetchError catch (error) {
      notes.add('iTunes：${error.message}');
    } catch (error) {
      notes.add('iTunes：$error');
    }

    // ---- LRCLIB ----
    if (withLyrics || album == null) {
      try {
        final List<Map<String, dynamic>> hits = await _lrclib.searchHits(
          cleanSongTitle(title ?? track.title),
          cleanSongTitle(artist ?? track.artist ?? ''),
        );
        if (hits.isNotEmpty) {
          final Map<String, dynamic>? best = _pickLrclib(hits, track);
          if (best != null) {
            if (album == null) {
              final String? name = _text(best['albumName']);
              if (name != null) {
                album = name;
                if (!sources.contains('LRCLIB')) sources.add('LRCLIB');
              }
            }
            if (withLyrics) {
              final String? text = _lyricText(best);
              if (text != null) {
                lyrics = text;
                synced = (best['syncedLyrics'] as String?)?.trim().isNotEmpty ??
                    false;
                if (!sources.contains('LRCLIB')) sources.add('LRCLIB');
              }
            }
          }
        }
      } on LyricFetchError catch (error) {
        notes.add('LRCLIB：${error.message}');
      } catch (error) {
        notes.add('LRCLIB：$error');
      }
    }

    return TrackSuggestion(
      title: title,
      artist: artist,
      album: album,
      year: year,
      trackNumber: trackNumber,
      coverUrl: coverUrl,
      coverPath: coverPath,
      lyrics: lyrics,
      lyricsSynced: synced,
      sources: sources,
      notes: notes,
    );
  }

  /// 从 LRCLIB 的搜索结果里挑一条最像的。
  ///
  /// 优先「时长接近 + 带时间轴」；没有本地时长时只能按是否有时间轴排。
  static Map<String, dynamic>? _pickLrclib(
    List<Map<String, dynamic>> hits,
    Track track,
  ) {
    final int own = track.duration?.inSeconds ?? 0;
    Map<String, dynamic>? best;
    double bestScore = double.negativeInfinity;
    for (final Map<String, dynamic> hit in hits) {
      if (_lyricText(hit) == null) continue;
      final num seconds = (hit['duration'] as num?) ?? 0;
      final bool synced =
          (hit['syncedLyrics'] as String?)?.trim().isNotEmpty ?? false;
      double score = synced ? 2 : 0;
      if (own > 0 && seconds > 0) {
        final double diff = (seconds.toDouble() - own).abs();
        // 差 25 秒以上基本不是同一首，直接不算候选。
        if (diff > 25) continue;
        score += (25 - diff) / 25;
      }
      if (score > bestScore) {
        bestScore = score;
        best = hit;
      }
    }
    return best;
  }

  static String? _lyricText(Map<String, dynamic> hit) {
    final String? synced = (hit['syncedLyrics'] as String?)?.trim();
    if (synced != null && synced.isNotEmpty) return synced;
    final String? plain = (hit['plainLyrics'] as String?)?.trim();
    if (plain != null && plain.isNotEmpty) return plain;
    return null;
  }

  static String? _text(Object? value) {
    final String text = (value ?? '').toString().trim();
    return text.isEmpty ? null : text;
  }

  static int? _yearOf(Object? releaseDate) {
    final String raw = (releaseDate ?? '').toString();
    if (raw.length < 4) return null;
    final int? year = int.tryParse(raw.substring(0, 4));
    return (year != null && year > 1000) ? year : null;
  }
}
