import 'dart:io';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:listener/core/json_store.dart';
import 'package:listener/features/library/library_controller.dart';
import 'package:listener/models/track.dart';
import 'package:listener/services/tag_editor.dart';
import 'package:listener/services/tag_override_store.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

/// 把 path_provider 指向临时目录。
///
/// 扫描流程会去拿封面缓存目录（`AppPaths.coverCacheDir`），测试环境里没有
/// 平台通道，不替换就整个扫描直接失败，测不到后面的事。
class _TempPathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _TempPathProvider(this.root);

  final Directory root;

  @override
  Future<String?> getApplicationSupportPath() async => root.path;

  @override
  Future<String?> getTemporaryPath() async => root.path;

  @override
  Future<String?> getApplicationDocumentsPath() async => root.path;

  @override
  Future<String?> getApplicationCachePath() async => root.path;

  @override
  Future<String?> getExternalStoragePath() async => root.path;
}

/// 重命名文件是这个版本最危险的操作：曲目 id 就是绝对路径，改名等于换 id，
/// 任何一处没跟着搬，用户就会看到「歌单里那首歌点不开了」。
void main() {
  // 扫描走 Isolate.run，控制器初始化里又可能碰到插件通道；先起 binding 更稳。
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('listener_rename');
    PathProviderPlatform.instance = _TempPathProvider(temp);
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  /// 用 ffmpeg 造一个带标签的 m4a。没有 ffmpeg 就返回 null，测试跳过。
  Future<File?> makeM4a(
    String path, {
    required String title,
    String? artist,
  }) async {
    final File file = File(path);
    file.parent.createSync(recursive: true);
    try {
      final ProcessResult result = await Process.run('ffmpeg', <String>[
        '-y',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=440:duration=1',
        '-c:a',
        'aac',
        '-b:a',
        '64k',
        '-metadata',
        'title=$title',
        if (artist != null) ...<String>['-metadata', 'artist=$artist'],
        path,
      ]);
      if (result.exitCode != 0) return null;
    } on ProcessException {
      return null;
    }
    return file.existsSync() ? file : null;
  }

  /// 用 ffmpeg 造一张纯色 jpg（封面写回用例要有真图片）。
  Future<File?> makeJpeg(String name, {int size = 64}) async {
    final File file = File(p.join(temp.path, name));
    try {
      final ProcessResult result = await Process.run('ffmpeg', <String>[
        '-y',
        '-f',
        'lavfi',
        '-i',
        'color=c=red:s=${size}x$size',
        '-frames:v',
        '1',
        file.path,
      ]);
      if (result.exitCode != 0) return null;
    } on ProcessException {
      return null;
    }
    return file.existsSync() ? file : null;
  }

  /// 预置一份 library.json，让控制器直接把文件当成「已扫描入库」。  ///
  /// 不走 rescan：扫描在 Isolate.run 里跑，flutter_test 的 zone 会让闭包
  /// 捕获到不可发送的 Future，报 "object is unsendable"。这里要验的是改名
  /// 迁移，不是扫描本身，直接喂索引更稳。
  Future<LibraryController> boot(
    Directory root,
    File audio, {
    required String title,
    String? artist,
    Future<void> Function(Track before, Track after)? onMoved,
  }) async {
    final Track seeded = Track(
      id: audio.path,
      title: title,
      uri: audio.path,
      source: TrackSource.local,
      artist: artist,
      // 预置一个封面路径：缺封面会触发后台联网补图，测试里没必要。
      artwork: '/tmp/placeholder.img',
    );
    final JsonStore store = JsonStore('library.json', dir: root);
    await store.write(<String, dynamic>{
      'folders': <String>[p.dirname(audio.path)],
      'files': <String>[],
      'tracks': <dynamic>[seeded.toJson()],
    });
    final LibraryController controller = LibraryController(
      store: store,
      overrides: TagOverrideStore(
        store: JsonStore('tag_overrides.json', dir: root),
      ),
      onTrackMoved: onMoved,
    );
    for (int i = 0; i < 100 && controller.tracks.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return controller;
  }

  test('重命名后文件改了名，曲目 id、覆盖层都迁到新路径', () async {
    final Directory music = Directory(p.join(temp.path, 'music'))
      ..createSync(recursive: true);
    final File? audio = await makeM4a(
      p.join(music.path, 'track01.m4a'),
      title: '夜曲',
      artist: '周杰伦',
    );
    if (audio == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }

    String? movedFrom;
    String? movedTo;
    final LibraryController library = await boot(
      temp,
      audio,
      title: '夜曲',
      artist: '周杰伦',
      onMoved: (Track before, Track after) async {
        movedFrom = before.id;
        movedTo = after.id;
      },
    );
    expect(library.tracks, hasLength(1), reason: library.status);
    final Track before = library.tracks.first;
    final String oldId = before.id;

    // 用户挑过一张封面（存在覆盖层里），改名后这条记录不能丢。
    await library.overrides.put(
      before.id,
      const TagOverride(artwork: '/tmp/picked.jpg'),
    );

    final ({bool ok, Track track, String message}) result =
        await library.renameLocalFile(before);
    expect(result.ok, isTrue, reason: result.message);

    final String expected = p.join(music.path, '周杰伦 - 夜曲.m4a');
    expect(result.track.uri, expected);
    expect(File(expected).existsSync(), isTrue);
    expect(File(before.uri).existsSync(), isFalse, reason: '旧文件应该已经不在了');

    // 列表里的那条也要换成新 id，否则点开会「文件不存在」。
    expect(library.tracks.single.id, expected);
    expect(library.overrides.of(oldId), isNull);
    expect(library.overrides.of(expected)?.artwork, '/tmp/picked.jpg');

    // 队列/歌单/歌词靠这个回调迁移，必须带着新旧两边被调用。
    expect(movedFrom, oldId);
    expect(movedTo, expected);
  });

  test('同名 .lrc 跟着音频一起改名，否则歌词会突然变成「没有」', () async {
    final Directory music = Directory(p.join(temp.path, 'music'))
      ..createSync(recursive: true);
    final File? audio = await makeM4a(
      p.join(music.path, 'track02.m4a'),
      title: '晴天',
      artist: '周杰伦',
    );
    if (audio == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }
    File(p.join(music.path, 'track02.lrc'))
        .writeAsStringSync('[00:01.00]故事的小黄花');

    final LibraryController library = await boot(
      temp,
      audio,
      title: '晴天',
      artist: '周杰伦',
    );
    expect(library.tracks, hasLength(1), reason: library.status);
    final Track before = library.tracks.single;
    final ({bool ok, Track track, String message}) result =
        await library.renameLocalFile(before);
    expect(result.ok, isTrue, reason: result.message);

    expect(
      File(p.join(music.path, '周杰伦 - 晴天.lrc')).existsSync(),
      isTrue,
      reason: '同名 lrc 必须一起搬，否则本地歌词来源就断了',
    );
    expect(File(p.join(music.path, 'track02.lrc')).existsSync(), isFalse);
  });

  test('目录里已有同名文件时加序号，不覆盖别人', () async {
    final Directory music = Directory(p.join(temp.path, 'music'))
      ..createSync(recursive: true);
    final File? audio = await makeM4a(
      p.join(music.path, 'a.m4a'),
      title: '夜曲',
      artist: '周杰伦',
    );
    if (audio == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }
    // 已经有一首同名的（比如用户自己放的原始文件）。
    File(p.join(music.path, '周杰伦 - 夜曲.m4a')).writeAsBytesSync(<int>[0]);

    final LibraryController library = await boot(
      temp,
      audio,
      title: '夜曲',
      artist: '周杰伦',
    );
    expect(library.tracks, hasLength(1), reason: library.status);
    final Track before = library.tracks.single;
    final ({bool ok, Track track, String message}) result =
        await library.renameLocalFile(before);
    expect(result.ok, isTrue, reason: result.message);
    expect(result.track.uri, p.join(music.path, '周杰伦 - 夜曲 (2).m4a'));
    // 原来的同名文件一个字节都不能动。
    expect(
      File(p.join(music.path, '周杰伦 - 夜曲.m4a')).readAsBytesSync(),
      <int>[0],
    );
  });

  test('保存标签时，只要文件名和标签对不上就改名（不只看输入变没变）', () async {
    final Directory music = Directory(p.join(temp.path, 'music'))
      ..createSync(recursive: true);
    // 下载来的文件往往叫这个名字，标签却是对的。
    final File? audio = await makeM4a(
      p.join(music.path, 'track03.m4a'),
      title: '夜曲',
      artist: '周杰伦',
    );
    if (audio == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }

    final LibraryController library = await boot(
      temp,
      audio,
      title: '夜曲',
      artist: '周杰伦',
    );
    final Track before = library.tracks.single;

    // 输入值和当前标签一模一样，用户只是点了「保存」。
    // 只比较新旧输入的话，这一步会判定「没改名」，文件名永远不动。
    final TagEditOutcome outcome = await library.updateTags(
      before,
      title: '夜曲',
      artist: '周杰伦',
      album: '',
    );
    expect(outcome.written, isTrue, reason: outcome.message);

    final String expected = p.join(music.path, '周杰伦 - 夜曲.m4a');
    expect(File(expected).existsSync(), isTrue, reason: outcome.message);
    expect(File(audio.path).existsSync(), isFalse);
    expect(library.tracks.single.id, expected);
  });

  test('扫描能真的跑完（isolate 入口的参数是干净的）', () async {
    // 回归测试：rescan 曾经在 async 里就地写 Isolate.run(() => ...)，
    // 闭包把栈帧里的 Future 一起带进 isolate，报 object is unsendable，
    // 界面上就是「扫描失败」。这里跑一次真实扫描守住它。
    final Directory music = Directory(p.join(temp.path, 'music'))
      ..createSync(recursive: true);
    final File? audio = await makeM4a(
      p.join(music.path, 'a.m4a'),
      title: '夜曲',
      artist: '周杰伦',
    );
    if (audio == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }
    final JsonStore store = JsonStore('library.json', dir: temp);
    await store.write(<String, dynamic>{
      'folders': <String>[music.path],
      'files': <String>[],
      'tracks': <dynamic>[],
    });
    final LibraryController controller = LibraryController(
      store: store,
      overrides: TagOverrideStore(
        store: JsonStore('tag_overrides.json', dir: temp),
      ),
    );
    for (int i = 0; i < 100 && controller.tracks.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(controller.status ?? '', isNot(contains('扫描失败')));
    expect(controller.tracks, hasLength(1), reason: controller.status);
  });

  test('网络曲目没有本地文件，改名直接拒绝', () async {
    final Directory music = Directory(p.join(temp.path, 'music'))
      ..createSync(recursive: true);
    final File placeholder = File(p.join(music.path, 'seed.m4a'))
      ..writeAsBytesSync(<int>[0, 1, 2]);
    final LibraryController library = await boot(
      temp,
      placeholder,
      title: '占位',
    );
    const Track online = Track(
      id: 'bili:BV1xx',
      title: '某首 B 站歌',
      uri: 'https://example.com/a.m4a',
      source: TrackSource.bilibili,
    );
    final ({bool ok, Track track, String message}) result =
        await library.renameLocalFile(online);
    expect(result.ok, isFalse);
    expect(result.message, contains('没有本地文件'));
  });

  // ---- 编辑页写回的字段 ----
  //
  // 编辑页会一并写专辑、年份、曲目号、歌词、封面。任何一个字段没进文件，
  // 用户下次重扫就会「刚改的东西又变回去了」。

  test('年份/曲目号/歌词写回文件，改名后仍能读出来', () async {
    final Directory music = Directory(p.join(temp.path, 'music'))
      ..createSync(recursive: true);
    final File? audio = await makeM4a(
      p.join(music.path, 'track04.m4a'),
      title: '夜曲',
      artist: '周杰伦',
    );
    if (audio == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }
    final LibraryController library = await boot(
      temp,
      audio,
      title: '夜曲',
      artist: '周杰伦',
    );
    final Track before = library.tracks.single;

    final TagEditOutcome outcome = await library.updateTags(
      before,
      title: '夜曲',
      artist: '周杰伦',
      album: '十一月的萧邦',
      year: 2005,
      trackNumber: 3,
      lyrics: '[00:01.00]一群嗜血的蚂蚁',
    );
    expect(outcome.written, isTrue, reason: outcome.message);

    final Track moved = outcome.track ?? before;
    expect(moved.uri, p.join(music.path, '周杰伦 - 夜曲.m4a'));
    final AudioMetadata meta = readMetadata(File(moved.uri), getImage: false);
    expect(meta.album, '十一月的萧邦');
    expect(meta.year?.year, 2005);
    expect(meta.trackNumber, 3);
    expect(meta.lyrics, contains('一群嗜血的蚂蚁'));

    // 内存里的曲目也要跟着改，否则列表还显示旧专辑。
    expect(library.tracks.single.album, '十一月的萧邦');
    expect(library.tracks.single.year, 2005);
  });

  test('保存歌词写成同名 lrc，并更新曲目的 lyricRef', () async {
    final Directory music = Directory(p.join(temp.path, 'music'))
      ..createSync(recursive: true);
    final File? audio = await makeM4a(
      p.join(music.path, 'track05.m4a'),
      title: '晴天',
      artist: '周杰伦',
    );
    if (audio == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }
    final LibraryController library = await boot(
      temp,
      audio,
      title: '晴天',
      artist: '周杰伦',
    );
    final Track before = library.tracks.single;

    final ({bool ok, String message}) saved = await library.saveLyrics(
      before,
      '[00:01.00]故事的小黄花\n[00:05.00]从出生那年就飘着',
    );
    expect(saved.ok, isTrue, reason: saved.message);

    final File lrc = File(p.setExtension(before.uri, '.lrc'));
    expect(lrc.existsSync(), isTrue, reason: '必须落在音频同名位置');
    expect(lrc.readAsStringSync(), contains('故事的小黄花'));
    // 「本地歌词」来源靠 lyricRef 找文件，不更新的话它还是「没有」。
    expect(library.tracks.single.lyricRef, lrc.path);
  });

  test('编辑页选的封面嵌进文件，覆盖层里的旧图一并清掉', () async {
    final Directory music = Directory(p.join(temp.path, 'music'))
      ..createSync(recursive: true);
    final File? audio = await makeM4a(
      p.join(music.path, 'track06.m4a'),
      title: '珊瑚海',
      artist: '周杰伦',
    );
    final File? cover = await makeJpeg('cover.jpg');
    if (audio == null || cover == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }
    final LibraryController library = await boot(
      temp,
      audio,
      title: '珊瑚海',
      artist: '周杰伦',
    );
    final Track before = library.tracks.single;
    // 之前用户手挑过一张封面（只存在覆盖层）。
    await library.overrides.put(
      before.id,
      const TagOverride(artwork: '/tmp/old.jpg'),
    );

    final TagEditOutcome outcome = await library.updateTags(
      before,
      title: '珊瑚海',
      artist: '周杰伦',
      coverPath: cover.path,
    );
    expect(outcome.written, isTrue, reason: outcome.message);

    final Track moved = outcome.track ?? before;
    final AudioMetadata meta = readMetadata(File(moved.uri), getImage: true);
    expect(meta.pictures, hasLength(1));
    expect(meta.pictures.first.bytes.length, cover.lengthSync());
    // 图已经进了文件，覆盖层那条过期记录会盖住以后的更换，必须清掉。
    expect(library.overrides.of(moved.uri), isNull);
  });
}
