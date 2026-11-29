import 'dart:io';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:listener/services/tag_editor.dart';

/// 写标签是唯一会改用户文件的路径，必须真刀真枪验一遍：
/// 库里「没有 writer 就静默跳过」的坑只能靠写后回读发现。
void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('listener_tag_test');
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  Future<File?> makeMp3({bool withTags = true}) async {
    final File file = File('${temp.path}/track.mp3');
    final List<String> args = <String>[
      '-y',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=440:duration=1',
      '-c:a',
      'libmp3lame',
      '-b:a',
      '128k',
      if (withTags) ...<String>[
        '-metadata',
        'title=原标题',
        '-metadata',
        'artist=原歌手',
        '-metadata',
        'album=原专辑',
      ],
      file.path,
    ];
    try {
      final ProcessResult result = await Process.run('ffmpeg', args);
      if (result.exitCode != 0) return null;
    } on ProcessException {
      return null;
    }
    return file.existsSync() ? file : null;
  }

  test('写回 mp3 的标题/歌手/专辑并回读一致', () async {
    final File? file = await makeMp3();
    if (file == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }

    final TagWriteResult result = await TagEditor.write(
      file.path,
      title: '新的标题',
      artist: '新的歌手',
      album: '新的专辑',
    );
    expect(result.status, TagWriteStatus.written, reason: result.message);

    final AudioMetadata meta = readMetadata(file, getImage: false);
    expect(meta.title, '新的标题');
    expect(meta.artist, '新的歌手');
    expect(meta.album, '新的专辑');
  });

  test('只改一个字段时其它字段保持不变', () async {
    final File? file = await makeMp3();
    if (file == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }

    await TagEditor.write(file.path, title: '只改标题');
    final AudioMetadata meta = readMetadata(file, getImage: false);
    expect(meta.title, '只改标题');
    // updateMetadata 而不是 replaceMetadata 的意义就在这里。
    expect(meta.artist, '原歌手');
    expect(meta.album, '原专辑');
  });

  test('文件不存在时返回 missing，不抛异常', () async {
    final TagWriteResult result =
        await TagEditor.write('${temp.path}/nope.mp3', title: 'x');
    expect(result.status, TagWriteStatus.missing);
  });

  // ---- 封面嵌入 ----
  //
  // 这一组是「封面是不是真进了文件」的守门测试。之前封面只存在应用内覆盖层，
  // 外部播放器看不到，用户以为改了其实没改。

  Future<File?> makeM4a() async {
    final File file = File('${temp.path}/track.m4a');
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
        '96k',
        '-metadata',
        'title=原标题',
        '-metadata',
        'artist=原歌手',
        file.path,
      ]);
      if (result.exitCode != 0) return null;
    } on ProcessException {
      return null;
    }
    return file.existsSync() ? file : null;
  }

  /// 造一张纯色 jpg，大小可控，方便验证「写进去的是不是这张」。
  Future<File?> makeJpeg(String name, {int size = 64}) async {
    final File file = File('${temp.path}/$name');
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

  test('封面真的写进 m4a（covr），回读能拿到同一张图', () async {
    final File? audio = await makeM4a();
    final File? cover = await makeJpeg('cover.jpg');
    if (audio == null || cover == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }

    final TagWriteResult result =
        await TagEditor.write(audio.path, coverPath: cover.path);
    expect(result.status, TagWriteStatus.written, reason: result.message);
    expect(result.coverWritten, isTrue, reason: result.message);

    final AudioMetadata meta = readMetadata(audio, getImage: true);
    expect(meta.pictures, hasLength(1));
    expect(meta.pictures.first.mimetype, 'image/jpeg');
    expect(meta.pictures.first.bytes.length, cover.lengthSync());
  });

  test('只改文字标签时，原有内嵌封面不会被抹掉', () async {
    final File? audio = await makeM4a();
    final File? cover = await makeJpeg('cover.jpg');
    if (audio == null || cover == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }
    await TagEditor.write(audio.path, coverPath: cover.path);
    final int coverSize = cover.lengthSync();

    // 第二次只改标题：底层是「读出来 → 改 → 整块写回」，
    // 如果读取时没带上图片，这一步就会把封面写没。
    final TagWriteResult result =
        await TagEditor.write(audio.path, title: '新标题');
    expect(result.status, TagWriteStatus.written, reason: result.message);

    final AudioMetadata meta = readMetadata(audio, getImage: true);
    expect(meta.title, '新标题');
    expect(meta.pictures, hasLength(1));
    expect(meta.pictures.first.bytes.length, coverSize);
  });

  test('换一张封面会替换掉旧的，而不是叠加', () async {
    final File? audio = await makeM4a();
    final File? small = await makeJpeg('small.jpg', size: 32);
    final File? big = await makeJpeg('big.jpg', size: 128);
    if (audio == null || small == null || big == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }

    await TagEditor.write(audio.path, coverPath: small.path);
    await TagEditor.write(audio.path, coverPath: big.path);

    final AudioMetadata meta = readMetadata(audio, getImage: true);
    // MP4 的 covr 只有一个槽位，叠加会让播放器显示第一张。
    expect(meta.pictures, hasLength(1));
    expect(meta.pictures.first.bytes.length, big.lengthSync());
  });

  test('图片读不出来时如实报失败，不假装写成功', () async {
    final File? audio = await makeM4a();
    if (audio == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }
    final File fake = File('${temp.path}/notimage.jpg')
      ..writeAsBytesSync(<int>[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]);

    final TagWriteResult result =
        await TagEditor.write(audio.path, coverPath: fake.path);
    expect(result.coverWritten, isFalse);
    expect(result.status, isNot(TagWriteStatus.written));
  });

  // ---- 年份 / 曲目号 / 歌词 ----
  //
  // 编辑页要把 iTunes 拉到的专辑年份、曲目号和 LRCLIB 的歌词一起写回文件。
  // 这几个字段走的是 ©day / trkn / ©lyr，写不进去就该报 unsupported，
  // 而不是「保存成功」但读出来还是空的。

  test('年份与曲目号写进 m4a 并能读回来', () async {
    final File? audio = await makeM4a();
    if (audio == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }
    final TagWriteResult result = await TagEditor.write(
      audio.path,
      year: 2005,
      trackNumber: 3,
    );
    expect(result.status, TagWriteStatus.written, reason: result.message);

    final AudioMetadata meta = readMetadata(audio, getImage: false);
    expect(meta.year?.year, 2005);
    expect(meta.trackNumber, 3);
  });

  test('歌词写进 m4a 的 ©lyr 并能读回来', () async {
    final File? audio = await makeM4a();
    if (audio == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }
    const String lrc = '[00:01.00]第一句\n[00:05.00]第二句';
    final TagWriteResult result =
        await TagEditor.write(audio.path, lyrics: lrc);
    expect(result.status, TagWriteStatus.written, reason: result.message);

    final AudioMetadata meta = readMetadata(audio, getImage: false);
    expect(meta.lyrics, contains('第一句'));
  });

  test('一次写入文字 + 封面 + 年份/曲目号，全部生效且文件仍可解析', () async {
    final File? audio = await makeM4a();
    final File? cover = await makeJpeg('cover.jpg');
    if (audio == null || cover == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }
    final int coverSize = cover.lengthSync();
    final TagWriteResult result = await TagEditor.write(
      audio.path,
      title: '夜曲',
      artist: '周杰伦',
      album: '十一月的萧邦',
      year: 2005,
      trackNumber: 3,
      lyrics: '[00:01.00]一群嗜血的蚂蚁',
      coverPath: cover.path,
    );
    expect(result.status, TagWriteStatus.written, reason: result.message);

    final AudioMetadata meta = readMetadata(audio, getImage: true);
    expect(meta.title, '夜曲');
    expect(meta.artist, '周杰伦');
    expect(meta.album, '十一月的萧邦');
    expect(meta.year?.year, 2005);
    expect(meta.trackNumber, 3);
    expect(meta.pictures.first.bytes.length, coverSize);
  });

  test('清空字段：传空串 / 0 会把旧值删掉，而不是保留', () async {
    final File? audio = await makeM4a();
    if (audio == null) {
      markTestSkipped('环境里没有 ffmpeg，跳过');
      return;
    }
    await TagEditor.write(audio.path, album: '旧专辑', year: 2001);
    final TagWriteResult result = await TagEditor.write(
      audio.path,
      album: '',
      year: 0,
    );
    expect(result.status, TagWriteStatus.written, reason: result.message);

    final AudioMetadata meta = readMetadata(audio, getImage: false);
    expect((meta.album ?? '').isEmpty, isTrue);
    expect(meta.year?.year ?? 0, 0);
  });
}
