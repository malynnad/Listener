import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../core/json_store.dart';
import '../features/bilibili/bili_client.dart';
import '../models/lyric.dart';
import '../models/track.dart';
import 'lyric_providers.dart';

/// 一次歌词查找的结果。
class LyricLookup {
  const LyricLookup({
    required this.track,
    required this.doc,
    required this.tried,
    required this.fromCache,
    this.error,
  });

  final Track track;
  final LyricDoc? doc;

  /// 依次尝试过的来源，用于「没找到」时告诉用户试过什么。
  final List<LyricOrigin> tried;
  final bool fromCache;

  /// 有来源**请求失败**（断网、超时、限流）时的说明。
  ///
  /// 与「没有歌词」必须分开：前者可以重试，后者重试也没用。
  final String? error;

  bool get found => doc != null;

  /// 失败且是临时性原因——界面该提示「重试」，而不是「没有歌词」。
  bool get failed => doc == null && error != null;
}

/// 歌词抓取编排：按来源优先级尝试、落盘缓存、支持指定来源重取。
///
/// 缓存分两个文件：命中写 `<key>.<origin>.lrc`，确认没有则写
/// `<key>.<origin>.none`。后者很重要——没有它，每进一首没歌词的歌
/// 都会重新联网查一遍，进歌的延迟会肉眼可见。
class LyricService {
  LyricService({
    BiliClient? bili,
    Dio? dio,
    List<LyricProvider>? providers,
    Directory? cacheDir,
  })  : _cacheDirOverride = cacheDir,
        _providers = providers ??
            <LyricProvider>[
              const LocalLyricProvider(),
              const EmbeddedLyricProvider(),
              if (bili != null) BiliSubtitleProvider(bili),
              LrclibProvider(dio: dio),
            ];

  final List<LyricProvider> _providers;

  /// 测试时注入临时目录；生产走 [AppPaths.lyricCacheDir]。
  final Directory? _cacheDirOverride;
  Directory? _cacheDir;

  /// 某个曲目在当前配置下可能用到的全部来源。
  List<LyricOrigin> originsFor(Track track) => <LyricOrigin>[
        for (final LyricProvider provider in _providers)
          if (provider.supports(track)) provider.origin,
      ];

  Future<Directory> _dir() async {
    final Directory? override = _cacheDirOverride;
    if (override != null) {
      if (!await override.exists()) await override.create(recursive: true);
      return override;
    }
    return _cacheDir ??= await AppPaths.lyricCacheDir();
  }

  /// 按优先级依次尝试，命中即返回。
  ///
  /// [prefer] 是用户在界面上手动选的来源，会被提到最前面。
  Future<LyricLookup> resolve(
    Track track, {
    LyricOrigin? prefer,
    bool forceRefresh = false,
  }) async {
    // 用户手动挑过的版本优先。他明确点过一次「用这个」，之后每次进歌都被
    // 自动匹配盖掉，那次选择就白做了。
    if (!forceRefresh && prefer == null) {
      final LyricDoc? pinned = await pinnedDoc(track);
      if (pinned != null && !pinned.isEmpty) {
        return LyricLookup(
          track: track,
          doc: pinned,
          tried: <LyricOrigin>[LyricOrigin.manual],
          fromCache: true,
        );
      }
    }
    final List<LyricProvider> candidates = <LyricProvider>[
      for (final LyricProvider provider in _providers)
        if (provider.supports(track)) provider,
    ];
    candidates.sort((LyricProvider a, LyricProvider b) {
      final int orderA = a.order(track) ?? 99;
      final int orderB = b.order(track) ?? 99;
      if (prefer != null && a.origin == prefer) return -1;
      if (prefer != null && b.origin == prefer) return 1;
      return orderA.compareTo(orderB);
    });

    final List<LyricOrigin> tried = <LyricOrigin>[];
    String? error;
    bool fromCache = false;
    for (final LyricProvider provider in candidates) {
      tried.add(provider.origin);
      final _Cached cached =
          await _read(track, provider, forceRefresh: forceRefresh);
      if (cached.doc != null) {
        fromCache = cached.hit;
        return LyricLookup(
          track: track,
          doc: cached.doc,
          tried: tried,
          fromCache: fromCache,
        );
      }
      if (cached.negative) continue;
      final String? raw;
      try {
        raw = await provider.fetch(track);
      } on LyricFetchError catch (failure) {
        // 临时性失败：不写负缓存，继续试下一个来源，最后如实报错。
        error ??= failure.message;
        continue;
      } catch (_) {
        error ??= '${provider.origin.label} 请求失败';
        continue;
      }
      final LyricDoc? doc = LyricDoc.parse(raw, origin: provider.origin);
      await _write(track, provider, doc);
      if (doc != null) {
        return LyricLookup(
          track: track,
          doc: doc,
          tried: tried,
          fromCache: false,
        );
      }
    }
    return LyricLookup(
      track: track,
      doc: null,
      tried: tried,
      fromCache: false,
      error: error,
    );
  }

  /// 只从一个来源取（用户手动切换来源时用），不命中不降级。
  Future<LyricLookup> fromOrigin(
    Track track,
    LyricOrigin origin, {
    bool forceRefresh = false,
  }) async {
    LyricProvider? provider;
    for (final LyricProvider item in _providers) {
      if (item.origin == origin) {
        provider = item;
        break;
      }
    }
    if (provider == null || !provider.supports(track)) {
      return LyricLookup(
        track: track,
        doc: null,
        tried: <LyricOrigin>[origin],
        fromCache: false,
      );
    }
    final _Cached cached =
        await _read(track, provider, forceRefresh: forceRefresh);
    if (cached.doc != null) {
      return LyricLookup(
        track: track,
        doc: cached.doc,
        tried: <LyricOrigin>[origin],
        fromCache: cached.hit,
      );
    }
    if (cached.negative) {
      return LyricLookup(
        track: track,
        doc: null,
        tried: <LyricOrigin>[origin],
        fromCache: false,
      );
    }
    final String? raw;
    try {
      raw = await provider.fetch(track);
    } on LyricFetchError catch (failure) {
      return LyricLookup(
        track: track,
        doc: null,
        tried: <LyricOrigin>[origin],
        fromCache: false,
        error: failure.message,
      );
    } catch (_) {
      return LyricLookup(
        track: track,
        doc: null,
        tried: <LyricOrigin>[origin],
        fromCache: false,
        error: '${origin.label} 请求失败',
      );
    }
    final LyricDoc? doc = LyricDoc.parse(raw, origin: origin);
    await _write(track, provider, doc);
    return LyricLookup(
      track: track,
      doc: doc,
      tried: <LyricOrigin>[origin],
      fromCache: false,
    );
  }

  /// 列出所有来源能给出的歌词版本，供用户手动挑。
  ///
  /// 与 [resolve] 的区别：不替用户决定「哪条是对的」，只排序。
  /// 某个来源失败不影响其它来源；全都失败且没有任何候选时才抛异常。
  Future<List<LyricCandidate>> candidates(Track track) async {
    final List<LyricCandidate> out = <LyricCandidate>[];
    String? error;
    for (final LyricProvider provider in _providers) {
      if (!provider.supports(track)) continue;
      try {
        if (provider is LyricCandidateSource) {
          out.addAll(await (provider as LyricCandidateSource).candidates(track));
        } else {
          final String? raw = await provider.fetch(track);
          final LyricDoc? doc = LyricDoc.parse(raw, origin: provider.origin);
          if (doc != null) {
            out.add(LyricCandidate(
              origin: provider.origin,
              doc: doc,
              title: track.title,
              artist: track.artist,
            ));
          }
        }
      } on LyricFetchError catch (failure) {
        error ??= failure.message;
      } catch (_) {
        error ??= '${provider.origin.label} 请求失败';
      }
    }
    final Set<String> seen = <String>{};
    out.retainWhere((LyricCandidate c) => seen.add(c.dedupeKey));
    final int own = track.duration?.inSeconds ?? 0;
    out.sort((LyricCandidate a, LyricCandidate b) {
      // 带时间轴的永远排在纯文本前面：后者只能整段看，体验差一档。
      if (a.doc.synced != b.doc.synced) return a.doc.synced ? -1 : 1;
      if (a.origin.priority != b.origin.priority) {
        return a.origin.priority - b.origin.priority;
      }
      if (a.preference != b.preference) return a.preference - b.preference;
      final int da = a.duration?.inSeconds ?? 0;
      final int db = b.duration?.inSeconds ?? 0;
      if (own > 0 && da > 0 && db > 0) {
        return (da - own).abs().compareTo((db - own).abs());
      }
      return 0;
    });
    if (out.isEmpty && error != null) throw LyricFetchError(error);
    return out;
  }

  /// 用户固定下来的版本文件名。
  ///
  /// 独立于各来源缓存：`invalidate` 只清来源缓存，不该把用户的选择一起清掉。
  Future<File> _pinnedFile(Track track) async {
    final Directory dir = await _dir();
    final String key = _hash(track.id).substring(0, 16);
    return File(p.join(dir.path, 'pinned_$key.lrc'));
  }

  /// 读用户固定的版本；没有则返回 null。
  Future<LyricDoc?> pinnedDoc(Track track) async {
    try {
      final File file = await _pinnedFile(track);
      if (!await file.exists()) return null;
      return LyricDoc.parse(
        await file.readAsString(),
        origin: LyricOrigin.manual,
      );
    } catch (_) {
      return null;
    }
  }

  /// 记住用户挑中的版本。
  Future<void> pin(Track track, LyricCandidate candidate) async {
    try {
      final File file = await _pinnedFile(track);
      final String text = candidate.doc.synced
          ? LyricDoc.toLrc(candidate.doc.lines)
          : _plainText(candidate.doc);
      await file.writeAsString(text, flush: true);
    } catch (_) {
      // 落盘失败最多是下次重选，不影响这次显示。
    }
  }

  /// 取消固定，回到自动选择。
  Future<void> unpin(Track track) async {
    try {
      final File file = await _pinnedFile(track);
      if (await file.exists()) await file.delete();
    } catch (_) {
      // 删不掉就当没固定过，下次仍会按自动流程走。
    }
  }

  /// 曲目换了 id（本地文件被重命名）：把用户固定下来的版本搬到新 key。
  ///
  /// 各来源的缓存不用搬：它们的 key 要么含路径、要么含歌名，改名后自然
  /// 失效，下次进歌重抓一份就行。但「固定版本」是用户明确点过「用这个」
  /// 的结果，丢了得重挑，必须跟着走。
  Future<void> remapTrack(Track before, Track after) async {
    if (before.id == after.id) return;
    try {
      final File oldPin = await _pinnedFile(before);
      if (!await oldPin.exists()) return;
      final File newPin = await _pinnedFile(after);
      if (await newPin.exists()) await newPin.delete();
      await oldPin.rename(newPin.path);
    } catch (_) {
      // 搬不动最多是重新选一次版本，不影响播放。
    }
  }

  /// 清掉某首曲目在所有来源上的缓存，下次 resolve 就会重新抓。
  Future<void> invalidate(Track track) async {
    for (final LyricProvider provider in _providers) {
      if (!provider.supports(track)) continue;
      for (final String ext in <String>['.lrc', '.none']) {
        final File file = await _cacheFile(track, provider, ext: ext);
        try {
          if (await file.exists()) await file.delete();
        } catch (_) {
          // 单个缓存删不掉不影响「重新获取」的主流程。
        }
      }
    }
  }

  Future<_Cached> _read(
    Track track,
    LyricProvider provider, {
    required bool forceRefresh,
  }) async {
    if (forceRefresh) return const _Cached();
    final File file = await _cacheFile(track, provider);
    try {
      if (await file.exists()) {
        final String raw = await file.readAsString();
        final LyricDoc? doc = LyricDoc.parse(raw, origin: provider.origin);
        if (doc != null) return _Cached(doc: doc, hit: true);
      }
      final File missFile = await _negativeFile(track, provider);
      if (await missFile.exists()) {
        return const _Cached(negative: true);
      }
    } catch (_) {
      // 缓存损坏：当作未命中，重新抓一次。
    }
    return const _Cached();
  }

  Future<void> _write(
    Track track,
    LyricProvider provider,
    LyricDoc? doc,
  ) async {
    try {
      final File file = await _cacheFile(track, provider);
      if (doc == null) {
        if (!provider.cacheNegative) return;
        final File missFile = await _negativeFile(track, provider);
        await missFile.writeAsString('');
        return;
      }
      final String text =
          doc.synced ? LyricDoc.toLrc(doc.lines) : _plainText(doc);
      await file.writeAsString(text, flush: true);
    } catch (_) {
      // 写缓存失败只影响下次是否重复联网，不阻断播放。
    }
  }

  /// 纯文本歌词落盘时补一行注释，便于用户直接打开缓存文件看懂这是什么。
  String _plainText(LyricDoc doc) {
    final StringBuffer buffer = StringBuffer();
    if (doc.title != null) buffer.writeln('[ti:${doc.title}]');
    if (doc.artist != null) buffer.writeln('[ar:${doc.artist}]');
    for (final LyricLine line in doc.lines) {
      buffer.writeln(line.text);
    }
    return buffer.toString();
  }

  Future<File> _cacheFile(
    Track track,
    LyricProvider provider, {
    String ext = '.lrc',
  }) async {
    final Directory dir = await _dir();
    final String key = _hash(provider.cacheKey(track)).substring(0, 16);
    return File(p.join(dir.path, '$key.${provider.origin.name}$ext'));
  }

  Future<File> _negativeFile(Track track, LyricProvider provider) =>
      _cacheFile(track, provider, ext: '.none');

  static String _hash(String input) =>
      md5.convert(utf8.encode(input)).toString();
}

class _Cached {
  const _Cached({this.doc, this.hit = false, this.negative = false});

  final LyricDoc? doc;

  /// 是否来自缓存（用于界面提示「已缓存」）。
  final bool hit;

  /// 已知该来源没有歌词，不必再联网。
  final bool negative;
}
