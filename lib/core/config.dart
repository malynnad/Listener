/// 应用级常量。集中放置，避免散落在各处。
class AppConfig {
  AppConfig._();

  static const String appName = 'Listener';

  /// 发版时与 pubspec.yaml 的 version 同步改。
  static const String version = '0.2.10';

  /// radio-browser.info 要求客户端带可识别的 UA，便于他们统计与联系。
  static const String userAgent =
      'Listener/$version (+https://github.com/malynnad/Listener)';

  /// B 站接口要求的浏览器 UA，缺省会被 403。
  static const String browserUserAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) '
      'AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/126.0.0.0 Safari/537.36';

  /// radio-browser.info 官方入口，用于发现当前可用镜像。
  static const String radioDiscoveryUrl =
      'https://all.api.radio-browser.info/json/servers';

  /// 镜像发现失败时的兜底列表，按顺序尝试。
  static const List<String> radioFallbackMirrors = <String>[
    'de1.api.radio-browser.info',
    'de2.api.radio-browser.info',
    'nl1.api.radio-browser.info',
    'at1.api.radio-browser.info',
    'fi1.api.radio-browser.info',
  ];

  /// 支持的本地音频扩展名。
  static const Set<String> audioExtensions = <String>{
    '.mp3',
    '.flac',
    '.m4a',
    '.aac',
    '.wav',
    '.ogg',
    '.opus',
    '.wma',
    '.ape',
    '.alac',
    '.aiff',
  };

  /// B 站音轨的请求头，缺 Referer 会 403。
  static const Map<String, String> biliMediaHeaders = <String, String>{
    'Referer': 'https://www.bilibili.com',
    'User-Agent': browserUserAgent,
    'Origin': 'https://www.bilibili.com',
  };

  /// Android 上待扫描的音乐子目录（相对外部存储根目录）。
  ///
  /// 根目录不能写死成 `/storage/emulated/0`：多用户、应用分身、部分 ROM 上
  /// 会是 `/storage/emulated/10` 之类，写死就等于「扫描永远是 0 首」。
  /// 真实根目录由 [AppPaths.externalRoot] 从应用自己的外部目录反推。
  static const List<String> androidMusicSubdirs = <String>[
    'Music',
    'Download',
    'Documents',
    'Podcasts',
    'Ringtones',
    // 网易云音乐
    'netease/cloudmusic/Music',
    // QQ 音乐
    'qqmusic/song',
    // 酷狗
    'kgmusic/download',
  ];

  /// 外部存储根目录推导失败时的兜底。
  static const String androidStorageFallback = '/storage/emulated/0';

  /// 拼出待扫描的绝对目录列表。[root] 为空时用兜底根目录。
  static List<String> androidMusicRoots({String? root}) {
    final String base =
        (root == null || root.isEmpty) ? androidStorageFallback : root;
    return <String>[
      for (final String sub in androidMusicSubdirs) '$base/$sub',
    ];
  }

  /// 扫描时跳过的路径片段：系统目录体积大且不含用户音乐。
  static const List<String> scanSkipSegments = <String>[
    '/Android/',
    '/.thumbnails/',
    '/MIUI/.cache/',
  ];

  /// 本应用自己的外部目录片段，与 `applicationId` 保持一致。
  ///
  /// B 站音轨下载落在 `/Android/data/<包名>/files/downloads`，会被上面的
  /// `/Android/` 规则误伤。这里单独放行，让下载完的曲子能出现在本地库里。
  static const String ownDataSegment = '/com.listener.player/';
}
