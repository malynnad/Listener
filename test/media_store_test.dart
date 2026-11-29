import 'package:flutter_test/flutter_test.dart';
import 'package:listener/core/media_store.dart';

void main() {
  group('MediaSaver.isInPublicMusic', () {
    test('Android 公共 Music/Listener 下的文件', () {
      expect(
        MediaSaver.isInPublicMusic(
          '/storage/emulated/0/Music/Listener/周杰伦 - 晴天.m4a',
        ),
        isTrue,
      );
    });

    test('桌面 ~/Music/Listener 下的文件', () {
      expect(
        MediaSaver.isInPublicMusic('/Users/danny/Music/Listener/a.m4a'),
        isTrue,
      );
    });

    test('Windows 风格反斜杠也算公共目录', () {
      expect(
        MediaSaver.isInPublicMusic(r'C:\Users\danny\Music\Listener\a.m4a'),
        isTrue,
      );
    });

    test('应用私有 downloads 不算公共目录', () {
      expect(
        MediaSaver.isInPublicMusic(
          '/storage/emulated/0/Android/data/com.listener.player/'
          'files/downloads/周杰伦 - 晴天.m4a',
        ),
        isFalse,
      );
    });

    test('目录名前缀相似（Listener2）不误判', () {
      expect(
        MediaSaver.isInPublicMusic('/storage/emulated/0/Music/Listener2/a.m4a'),
        isFalse,
      );
    });

    test('其它 Music 子目录不误判', () {
      expect(
        MediaSaver.isInPublicMusic('/storage/emulated/0/Music/netease/a.mp3'),
        isFalse,
      );
    });
  });
}
