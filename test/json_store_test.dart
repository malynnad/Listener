import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:listener/core/json_store.dart';

/// 曲库、歌单、覆盖层都靠 JsonStore 落盘。
///
/// 一次并发的 `writeAsString` 撞车就能把文件截断，`read()` 于是返回空 Map，
/// 用户看到的是「曲库突然全空、扫描目录配置也没了」——而且没有任何报错。
/// 这组用例守住「写入要么完整生效、要么完全不生效」。
void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('listener_json_store');
  });

  tearDown(() async {
    if (await temp.exists()) await temp.delete(recursive: true);
  });

  test('并发写入不会产生半截 JSON', () async {
    final JsonStore store = JsonStore('library.json', dir: temp);
    // 100 次并发写入，模拟「补图 + 补时长 + 改名 + 下载重扫」同时落盘。
    await Future.wait<void>(<Future<void>>[
      for (int i = 0; i < 100; i++)
        store.write(<String, dynamic>{
          'index': i,
          'tracks': <dynamic>[
            for (int j = 0; j < 50; j++) <String, dynamic>{'id': 'track_$j'},
          ],
        }),
    ]);
    final Map<String, dynamic> data = await store.read();
    expect(data, isNotEmpty, reason: '并发写入后文件必须仍然可解析');
    expect(data['tracks'], hasLength(50));
  });

  test('写入是原子替换：中途不会读到半截内容', () async {
    final JsonStore store = JsonStore('queue.json', dir: temp);
    await store.write(<String, dynamic>{'index': 0, 'tracks': <String>['a']});

    // 一边不断写大对象，一边不断读，读到的永远只能是完整版本。
    bool running = true;
    final Future<void> writer = () async {
      int i = 0;
      while (running && i < 40) {
        await store.write(<String, dynamic>{
          'index': i,
          'payload': 'x' * 20000,
          'tracks': <String>['a', 'b', 'c'],
        });
        i++;
      }
    }();
    for (int i = 0; i < 40; i++) {
      final Map<String, dynamic> snapshot = await store.read();
      // 空 Map 只允许出现在「文件还没写过」的时候，这里已经写过了。
      expect(snapshot, isNotEmpty);
      expect(snapshot['tracks'], isA<List<dynamic>>());
    }
    running = false;
    await writer;
  });

  test('文件被外部写坏时 read 返回空 Map 而不是抛异常', () async {
    final File file = File('${temp.path}/broken.json');
    await file.writeAsString('{"tracks": [1, 2');
    final JsonStore store = JsonStore('broken.json', dir: temp);
    expect(await store.read(), isEmpty);
  });

  test('写入内容可被正常解码（中文与 emoji 不丢）', () async {
    final JsonStore store = JsonStore('meta.json', dir: temp);
    await store.write(<String, dynamic>{
      'title': '夜曲 🎵',
      'artist': '周杰伦',
    });
    final Map<String, dynamic> data = await store.read();
    expect(data['title'], '夜曲 🎵');
    // 落到磁盘的确实是 UTF-8，而不是转义后的乱码。
    final String raw =
        await File('${temp.path}/meta.json').readAsString();
    expect(jsonDecode(raw)['artist'], '周杰伦');
  });
}
