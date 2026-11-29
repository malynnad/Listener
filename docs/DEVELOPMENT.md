# 开发与构建

面向要改代码、自己编译或排查接口问题的人。只想知道怎么用，看 [README](../README.md)。

## 技术选型要点

| 决策 | 原因 |
|---|---|
| `media_kit`（mpv）而非 `just_audio` | B 站音轨必须带 `Referer: https://www.bilibili.com` 才不返回 403，而 `<audio>` / 系统播放器无法为媒体请求单独注入请求头。`media_kit` 的 `Media(httpHeaders:)` 直接解决，无需自建本地代理 |
| 自研 WBI 签名 | 未复用任何 GPL 项目代码，仅依据公开接口文档实现；`test/wbi_test.dart` 用公开测试向量校验 mixinKey |
| JSON 文件存储而非 SQLite | 曲库索引与收藏在数万条量级下 JSON 足够，少一个原生依赖就少一类平台构建问题 |
| 扫描放进 isolate | 5000 首的标签读取约 3~6 秒，在主 isolate 会直接卡住界面 |

## 构建

环境要求：

- Flutter 3.50.0 / Dart 3.14.0
- Android：Android SDK 37（`permission_handler_android` 要求依赖方以 37 编译，故 `compileSdk` 显式写死 37）+ JDK（`flutter doctor` 通过即可）
- macOS：**需要完整安装 Xcode**。仅装 Command Line Tools 时 `xcodebuild` 不可用，无法编译桌面端

```bash
flutter pub get
flutter test          # 100 项离线用例：WBI 签名、标题清洗、LRC 解析、歌词来源、
                      # 封面匹配、JSON 原子写、标签写回、文件名与改名迁移
flutter analyze       # 当前 0 error / 0 warning（另有二十余条 SDK 弃用提示类 info）
flutter run -d macos  # 桌面端（需 Xcode）
flutter run -d <设备>  # Android
bash tool/build_release.sh   # 发布包：只编 arm64，约 28 MB
```

发布包**必须**用 `tool/build_release.sh`（等价于
`flutter build apk --release --target-platform android-arm64`）。不加 `--target-platform`
时 Flutter 会为 arm64 / armeabi-v7a / x86_64 各编一份 `libapp.so` + `libflutter.so`，
universal APK 直接涨到约 83 MB。当前的 28 MB 是两层收窄的结果：

1. `--target-platform android-arm64` 让 Dart AOT 只编一份 → 约 42 MB
2. `android/app/build.gradle.kts` 里的 `packaging.jniLibs.excludes` 再排掉
   `media_kit` 顺带带进来的另外两个 ABI 的 `libmpv.so` → 约 28 MB

`defaultConfig.ndk.abiFilters` 对从 AAR 带进来的 jniLibs **实测不生效**（加了照样三套 ABI
全进包），必须在最终打包阶段按路径排除。arm64 设备只读 `lib/arm64-v8a/` 下那 5 个 so，
被排掉的副本完全不影响播放。

**要恢复其它架构**：删掉 gradle 里那段 `packaging { jniLibs { excludes … } }`，再把
`--target-platform` 换成 `--split-per-abi`（或干脆不加），重新构建即可。这些 so 从来不在
仓库里——`media_kit_libs_android_audio` 会在构建期从 GitHub Releases 下载预编译包，
仓库只存这一条打包规则，所以是可随时撤销的开关，不是不可逆的删除。

### 构建排错

- **`gradlew assembleDebug` 报 `Operation not permitted`（写入 pub-cache 或 Flutter SDK 缓存）**：Gradle 守护进程若是在受限环境里启动的，会把该限制带给后续所有子进程。执行 `cd android && ./gradlew --stop && ./gradlew assembleDebug --no-daemon` 即可绕过，之后守护进程重建即恢复正常。
- **libmpv 下载失败**：`media_kit_libs_android_audio` 会从 GitHub Releases 拉 4 个 ABI 的预编译包，国内直连会超时。可先用镜像（如 `https://ghfast.top/https://github.com/...`）下载 `default-{arm64-v8a,armeabi-v7a,x86_64,x86}.jar` 到 `build/media_kit_libs_android_audio/v1.1.8/`，脚本校验 MD5 通过后会跳过下载。
- **Gradle wrapper 卡在 `-all.zip`**：`android/gradle/wrapper/gradle-wrapper.properties` 已改为本机缓存里已有的 `-bin` 发行包，避免拉取 200 MB 的全量包。

### 接口自检

B 站接口风控规则会变，签名链路出问题时先跑自检脚本，避免在 UI 里盲猜：

```bash
dart run tool/probe_bili.dart 周杰伦
```

脚本会依次打印 mixinKey、搜索结果、cid 与 playurl 返回的各档音轨码率。若这里通而应用不通，问题在播放器层；若这里就不通，问题在签名或 Cookie。

### 发布签名

`android/key.properties` 已被 `.gitignore` 排除（`android/.gitignore` 里声明的 `key.properties`、`**/*.jks`）。文件存在时 release 用其中的密钥签名，缺失则自动回退 debug 签名，保证别人 clone 下来就能构建。

```properties
storeFile=/绝对路径/listener.jks
storePassword=...
keyAlias=listener
keyPassword=...
```

当前密钥：`~/keystores/listener.jks`（RSA 4096，10000 天），证书 `CN=Listener`，
SHA-256 `FB:7C:78:A9:...:E3:F2`。**这把 key 丢了就无法升级已发布的包，务必离线备份。**

## 目录结构

```
lib/
├── main.dart                  # 入口，MediaKit 初始化
├── app.dart                   # Provider 装配 + 主题
├── controllers/
│   ├── player_controller.dart # 队列、播放状态、循环/随机
│   └── lyric_controller.dart  # 歌词状态、来源切换、当前行推送
├── core/                      # 配置、主题、JSON 存储（json_store）、凭据、格式化、
│                              # 文件名清洗（file_naming）、MediaStore 通道
├── models/                    # Track、LyricDoc/LyricLine、RadioStation、Playlist
├── services/
│   ├── playback_service.dart  # mpv 封装
│   ├── lyric_providers.dart   # 四个歌词来源 + 统一接口
│   ├── lyric_service.dart     # 来源编排与缓存
│   ├── cover_service.dart     # 在线补封面（iTunes Search API）
│   ├── metadata_service.dart  # 编辑页的自动补全（iTunes + LRCLIB 汇合）
│   ├── tag_editor.dart        # 标签写回（isolate）+ 备份/回读校验/回滚
│   └── tag_override_store.dart# 应用内标签覆盖层
├── features/
│   ├── library/               # 本地扫描（isolate）、媒体库页（歌曲/专辑/艺人/播放列表）、
│   │                          # 专辑与艺人详情页（collection_page）、播放列表控制与详情页
│   ├── studio/                # 「下载编辑」页 + 曲目编辑页（track_edit_page）
│   ├── bilibili/              # wbi 签名、接口、扫码登录、下载、
│   │                          # 结果行等组件（bili_widgets）
│   ├── radio/                 # radio-browser 客户端、页面
│   ├── now_playing/           # 全屏播放页（歌词）
│   └── shell/                 # 应用外壳与导航
└── widgets/                   # 播放栏、歌词视图、封面、通用曲目行（track_row）、页头、
                               # 爱心按钮、歌曲更多菜单（track_menu）、封面/歌词候选选择器

tool/
├── probe_bili.dart            # B 站接口自检脚本（纯 Dart，flutter 之外可直接跑）
├── make_icons.sh              # 从一张方图生成 Android / macOS 全套图标
└── build_release.sh           # 发布包：限定 arm64，产出 Listener-v<版本>.apk

assets/icon/app_icon.png       # 图标源图（1024 见方，不会被打进安装包），
                               # 换图后跑 tool/make_icons.sh assets/icon/app_icon.png，
                               # 并同步 values/colors.xml 的 ic_launcher_background
                               # 为源图四角底色，避免自适应图标出现色块边框

test/        # 离线用例，flutter test 默认跑这些
test_live/   # 需要真实联网的用例（iTunes / LRCLIB），手动执行：
             # flutter test test_live/
```

## 页面职责划分

**「下载编辑」（`features/studio/`）只负责把歌弄进来并收拾标签，不做播放列表管理；
「媒体库」（`features/library/`）只负责播放与组织，不出现扫描和下载入口。** 这条边界是本轮重构的核心，
违反它的直接后果是：扫描失败、下载落盘这类"录入侧"的错误提示会被塞进一个纯播放页面里，用户无从判断该去哪修。

- `studio_page.dart`：两个 Tab（B 站下载 / 本地文件）。下载成功后调用
  `library.trackByPath(path)` **轮询**等索引更新（最多 20 × 150ms，扫描是异步落盘的），
  拿到 `Track` 再 push 编辑页，`autoFill: true`
- `track_edit_page.dart`：唯一改标签的地方。全屏播放页、媒体库 `⋯` 菜单、下载完成三处都 push 这一个页面
- 页内本地搜索用页面自己的 `_localQuery`，**不能**动 `LibraryController.query`——
  那是媒体库的全局过滤条件，改了会让用户切回媒体库时发现列表莫名其妙只剩几首

## 扫描与改名的加固（本轮）

这两块此前是"偶发出问题、无提示"，现在按"失败必须能自解释"重写。

**JSON 存储必须原子写**（`core/json_store.dart`）：`library.json` 原来是直接 `writeAsString`，
写一半被杀进程就是一个空文件，表现为"曲库突然全空、得重新扫"。改成写入串行化
（`_pending` 链住每次写）+ 临时文件 rename 原子替换；rename 失败（跨文件系统）再退回直接写。

**扫描根目录不能写死**：`AppPaths.externalRoot()` 从 `getExternalStorageDirectory()`
截出 `/Android/` 之前的部分。写死 `/storage/emulated/0` 在多用户 / 分身空间下会指向错误目录，
症状是"权限都给了但一首也扫不到"。`AppConfig.androidMusicRoots({root})` 接收这个根再拼子目录。

**扫描必须有报告**：`scanInIsolate()` 返回 `{tracks, folders}`，`folders` 是逐目录的
`{path, files, error}`。`LibraryController._describeScan()` 把它翻成三种人话：
目录不存在 / 没有读权限 / 目录里确实没有音频。扫描失败时**不再清空索引**——
以前的写法是"扫到 0 首就当曲库是空的"，一次权限抖动就能把用户的曲库清干净。

**权限判定**：`hasMediaAccess` 先看 `Permission.manageExternalStorage.isGranted`（有全盘权限就够），
再看 audio / storage。即使判定为无权限也**照样尝试扫一遍**——判定逻辑本身可能不准，扫一遍的成本比误报低。

**改名后必须探测可读性**：`renameLocalFile()` 改名后调 `_probeReadable(target)` 真读一次；
读不出来就 `rename` 回原名并如实告知。Android 的 FUSE 层会拒绝某些文件名（emoji、超长、特殊字符），
`File.rename` 却返回成功，等到播放时才炸。

**改名后播放队列要重新 open**：`PlayerController.remapTrack()` 遇到当前曲目被改名时，
记下位置与播放状态，重新 `open` 再 seek 回去。已打开的 file handle 在改名后可能失效，
表现为"改名后正在放的那首直接卡住或没声"。

**`FileNaming._truncate` 按 runes 截断**：`substring` 会把 emoji 切成孤立代理对，
落盘时抛 `FileSystemException`，而错误信息完全看不出是"半个 emoji"导致的。

## 标签写回的安全网

写入链路是「读标签 → 改 → 整块重建写回」，天然有写坏文件的风险，所以 `TagEditor.write()` 现在四道关：

1. 记录写入前体积，把原文件**备份**到 `tag_backups/`（最多 12 份）
2. isolate 内写完，**回读校验** album / year / trackNumber；不一致 → `unsupported`（文件没有可写的标签块）
3. 回读时抛异常 → `broken`，用备份**覆盖还原**，返回 `rolledBack: true`
4. 体积从 >64KB 骤减到不足一半 → 也走还原（这种通常是写入中途被截断）

`TagWriteResult.rolledBack` 会一路透到 UI，提示从"保存失败"变成"已用备份还原"——
前者会让人以为文件废了，后者才说清"歌还能放，只是标签没写进去"。

写标签之前跑 `test/tag_editor_test.dart` 那组用例（年份/曲目号/歌词/全字段/清空），
以及用 ffmpeg 造的 mp3/m4a/flac/wav/分片m4a/dash.m4a 逐个实测过：写标签后 `ffprobe` 与
`ffmpeg -f null` 全部仍可解码，问题不在 `audio_metadata_reader` 本身。

## 元数据补全（编辑页的「自动补全」）

`MetadataService.suggest(track, {withLyrics, withCover})` 把两个来源汇成一个 `TrackSuggestion`：

| 字段 | 来源 | 兜底 |
|---|---|---|
| album / year / trackNumber / coverUrl | iTunes | 专辑名缺失时用 LRCLIB 的 `albumName` |
| lyrics / lyricsSynced | LRCLIB | 没有就留空 |

两个来源**各自 try/catch**，一个挂了另一个照样返回，失败只记进 `notes`（界面底部如实显示）。
`withCover: false` 时走 `CoverService.bestHit()`——只要最可信那条记录，不下载图，
因为编辑页只需要预览 URL + 用户点「保存」时才真下。

`_pickLrclib` 与 `CoverService.pickBest` 是两套判定，别混用：前者优先 `syncedLyrics`、
时长差超 25s 直接丢；后者是曲名兼容 + 时长 ≤6s（见下面「封面」一节）。

编辑页自动补全**只填空字段**，不覆盖用户已输入的内容；`initState` 里给
title / artist / album / year 四个 controller 挂了 `_onFieldChanged`，
否则改完字段头部的回显还是旧值。


## 下载落盘（Android 分区存储）

下载目标从应用私有目录改成了公共 `Music/Listener`，这是 Android 10+ 上唯一可行的做法：

- 直接 `File('/storage/emulated/0/Music/xxx').write()` 一律 `Permission denied`，分区存储不允许
- 首选 MediaStore：`resolver.insert(Audio.Media.getContentUri(VOLUME_EXTERNAL_PRIMARY),
  {DISPLAY_NAME, RELATIVE_PATH=Music/Listener, IS_PENDING=1})` → 写流 → `IS_PENDING=0`
- 因此下载是**两段式**：先下到 `getTemporaryDirectory()`，完成后经 MethodChannel 交给 Kotlin 落库，再删临时文件（落库内部另有三级兜底，见下节）
- 文件写入后是**公开可读**的，因此需要 `READ_MEDIA_AUDIO` 才能被 File API 遍历到；扫描根目录 `Music` 已覆盖它
- minSdk 24 覆盖了 Android 9 及以下，那些版本还需要 `WRITE_EXTERNAL_STORAGE`（manifest 里限 `maxSdkVersion="28"`）
- 落库时会把视频时长写进 `Audio.Media.DURATION`：DASH 是分片 MP4，头部 `mvhd` 的时长是 0，
  系统自己也解析不出来，不写这一列其他播放器看到的是「未知时长」

### 三段式兜底与「下载完找不到歌」

真机（PKR110 / ColorOS）踩过一次：一首 106MB 的曲子下载完能播，却不在 `Music/Listener` 里，
而是躺在 `Android/data/com.listener.player/files/downloads/`。原因是 `openOutputStream` 写大文件时
抛了 `Read-only file system`（系统日志里 `FileStrategy` 反复报），Kotlin 侧 `result.error` 后
Dart 把失败当「通道不可用」静默降级到私有目录；而 `_savedMessage` 仍无条件写「已保存到 Music/Listener」，
提示与事实相反。

现在 `saveAudio` 分三级，前两级都失败才允许降级：

1. **MediaStore**（`insertViaMediaStore`）：写流失败时 `contentResolver.delete(uri)` 清掉
   `IS_PENDING=1` 的半条记录，不留脏数据；异常用 `Log.w(ListenerMedia, ...)` 打出真实原因
2. **直写公共目录**（`writeDirectly`）：已授予 `MANAGE_EXTERNAL_STORAGE`（`Environment.isExternalStorageManager()`）
   或 Android 9 以下时，用 `File` 直接写 `Environment.DIRECTORY_MUSIC/Listener`，同名自动加 ` (n)`，
   写完 `MediaScannerConnection.scanFile` 通知系统入库
3. **应用私有 `downloads/`**：仅当连公共目录都写不了时兜底，保证文件不丢

`MediaSaver.saveAudio` 收到 `PlatformException` 时打 `debugPrint`，`BiliDownloader` 降级时也打日志；
`BiliController` 用 `MediaSaver.isInPublicMusic(path)` 判断真实落点，提示里明确写「位置：Music/Listener」
还是「位置：应用私有目录（文件管理器里看不到，卸载会一起删掉）」，不再撒谎。
`test/media_store_test.dart` 把这个落点判断钉成了回归用例。

注意第 2 级不产生 MediaStore 记录（Android 10+ 不允许为外部创建的文件 insert 带 `_data` 的记录），
依赖系统扫描登记，实测可能比写完晚几十秒；`adb shell content call --uri content://media/external
--method scan_volume --arg external_primary` 可立即补齐。文件管理器始终能看到（走文件系统），
其它音乐 App 要等扫描。

## 音质档位

playurl 的 `fnval` 是**按位或**的能力位，不是版本号：16 DASH、64 HDR、128 4K、256 杜比音频、
512 杜比视界、1024 8K、2048 AV1。早期只传 `fnval=16`，响应里根本没有 `flac` / `dolby` 字段，
所以永远只能拿到 192K。现在传 `4048`（全开）+ `dolby=5`。

`BiliQuality` 直接把 B 站的编号写进枚举（30251 Hi-Res、30250 杜比、30280/30232/30216 = 192K/132K/64K），
`BiliVideoInfo.orderedFor(preference)` 返回「偏好档在前、其余按档位降序」的候选表：

- 下载时按这个表逐个试，`BiliDownloadException.retryable` 为 true（403/404/超时/错误页）才降档，
  存不进媒体库这类本地失败直接抛，不会白试五遍
- 账号不是大会员时 UI 直接禁用 Hi-Res / 杜比两行——`vipStatus` 来自 nav
- playurl 对没权限的档位不是报错，而是**不给这条流**，所以「视频有没有这一档」只能看 `streams` 里有没有

## 分片 MP4 的时长

B 站下载回来的是 `moof` + `mvex` 的碎片化 MP4，`mvhd` 时长为 0，`audio_metadata_reader` 读出来是 `0:00:00`，
列表里就成了「----」。系统解码器能顺着片段算出来，所以：

- `MainActivity.probeDuration` 用 `MediaMetadataRetriever` 读时长，走 `listener/media` 通道
- `LibraryController._fillMissingDurations` 在扫描后只对「时长为空或 0」的本地曲目补一次，补齐后落盘
- 下载时已经知道时长，顺手写进 MediaStore，别的播放器也不会显示未知

歌单里的 B 站曲目只存元数据（`bili:<bvid>`），播放时经 `BiliClient.resolveAudio` 重新取流：
直链两小时就过期，存下来必然失效。取流失败的曲目会被跳过而不是中断整单。

## mpv 自动字幕会造成「假播放失败」

本地歌词存成与音频同名的 `.lrc`，而 **mpv 默认 `sub-auto` 开着**，会把同名 `.lrc` 当外挂字幕
自动加载。LRC 不是它认识的字幕格式，于是抛：

```
Can not open external file /storage/emulated/0/Android/data/com.listener.player/files/downloads/周杰伦 - 晴天.lrc
```

media_kit 把这个当成播放错误上报，`PlayerController` 设了 `_error`，播放栏就显示
**「播放失败：Can not open …」——可音频其实已经在正常出声**（AudioFlinger 那边 track 建好了）。
这个坑的隐蔽之处在于：**只有给这首库存过歌词才会触发**，之前一直好好的，
所以很容易被误判成「写入标签把文件写坏了」。

两层处理：

- `PlaybackService._tuneMpv()` 在创建 Player 后 `setProperty('sub-auto', 'no')`（仅 NativePlayer）
- `_openCurrent` 的 catch 兜底：错误信息里含 `.lrc` 就只记日志、不设 `_error`

歌词由应用自己的歌词模块解析，不需要 mpv 字幕，关掉不影响任何功能。

## 歌词

四个来源收敛到一个 `LyricProvider` 接口（`origin` / `supports` / `order` / `cacheKey` / `fetch`），
新增来源只要实现它并注册进 `LyricService`，界面的来源切换会自动多出一项。

**优先级**：`order()` 数字小的先试，`prefer` 参数（用户手动选的来源）会被提到最前。
默认顺序：本地 lrc(0) → 内嵌标签(1) → B 站字幕(2) → LRCLIB(3)。电台曲目没有任何来源。

**缓存**：`<support>/lyrics/<md5(cacheKey)[0:16]>.<origin>.lrc`，另有一个 `.none` 表示「该来源确认没有」。
负缓存是必须的——否则每进一首没歌词的歌都要把 B 站字幕和 LRCLIB 各请求一遍，切歌延迟肉眼可见。
但本地两个来源（`LocalLyricProvider` / `EmbeddedLyricProvider`）显式关掉了负缓存：
用户随时可能补一份 `.lrc` 进来，记成负缓存就再也读不到了。

**「失败」与「没有」必须分开，这条踩过一次大坑**：

- `fetch` 返回 `null` = 确认这个来源没有这首歌词 → 落 `.none`
- `fetch` 抛 `LyricFetchError` = 这次没拿到（断网、超时、429、5xx、B 站风控）→ **绝不写负缓存**，
  由 `LyricService` 记进 `LyricLookup.error`，界面显示可重试的提示

早期的写法把 `DioException` 一律当 `null`，结果一次超时就把 LRCLIB 永久标记成「没有」，
之后不管点多少次都只读那个 `.none`，表现为「LRCLIB 完全搜不到」。

同理，`LyricController.switchTo()` 必须带 `forceRefresh: true`：用户点来源的语义是
「现在就给我查一次」，吃缓存等于让这个来源永久失效。

**LRCLIB 的两级策略**：`/api/get` 要求艺人、专辑、时长全部对上，中文歌经常因为专辑名写法不同
直接 404；所以命中失败后再走 `/api/search` 按名字模糊搜，从结果里挑时长差 25 秒以内、
优先带 `syncedLyrics` 的一条。实测「专辑写错 + 艺人少了前缀」也能靠搜索救回来。

**cacheKey 不是 track.id**：LRCLIB 按名称匹配，改了歌名就应该重新查，所以它的 key 里带
`title|artist|album|duration`；本地来源带 `lyricRef`（lrc 路径）。`invalidate()` 也按同样的
key 逐个来源算文件名，不能用 id 前缀去扫目录。

**LRC 解析**（`LyricDoc.parse`）踩过的边界：

- 一行多时间戳 `[00:10.00][01:20.00]同上` 要展开成多行
- 毫秒位数按语义换算：1 位是十分之一秒、2 位是百分之一秒、3 位才是毫秒
- `[offset:]` 为正表示歌词提前，时间点要**减**偏移
- 有时间轴时，无时间戳的行（`[副歌]` 这类段落标记）直接忽略：塞进时间轴会变成一条永不消失的假歌词
- 没有时间轴时整段按行降级为静态歌词，`synced=false`，不做高亮跟随

**渲染性能**是这块最容易被写坏的地方。播放位置每 500ms 推一次，
如果歌词列表跟着它重建，每次都要对可见行做 text layout，低端机上持续掉帧。因此：

- 当前行号放在独立的 `ValueNotifier<int>`（`LyricController.activeIndex`），**只有行号变化才通知**
- 列表用固定 `itemExtent`，滚动偏移可以直接算 `index * lineHeight`，不用 `ensureVisible`
  （后者每帧查几何信息）
- 用户手动拖动歌词后 3 秒内不自动回位，否则想往回看根本拖不动
- 全屏页里进度条、控制按钮、歌词分别订阅不同的东西：`_ProgressBar` 吃位置更新，
  `_Controls` 只 `select` playing/buffering/repeat，切歌才重建页面骨架

**B 站字幕**：没有独立的歌词接口，音乐区稿件把歌词做成 CC 字幕。
`/x/player/v2?bvid=&cid=` 返回 `subtitle.subtitles[].subtitle_url`（`aisubtitle.hdslb.com` 上的 JSON，
`body[].from/to/content`）。**未登录时这个列表恒为空**，且接口不报错，只能靠「先登录」保证可用性。
`cid` 在取流时就已经拿到，随 `Track.lyricRef` 存下来，省一次 view 请求；缺失时 `fetchCid` 兜底。
选字幕时人工中文优先于 ASR——ASR 断句碎且带口语停顿，当歌词很难看。

**GBK**：国内 `.lrc` 大量是 GBK/GB18030，直接 `utf8.decode` 会抛 `FormatException`，
静默吞掉就等于「永远没歌词」。`decodeLyricBytes` 依次尝试 UTF-8 BOM → UTF-16 BOM → 严格 UTF-8 → GBK → 容错 UTF-8。
依赖是 `gbk_codec`（纯 Dart，无原生代码）。

## 标签编辑

用 `updateMetadata(File, updater)` 而不是 `replaceMetadata`：前者先读出完整标签、只改指定字段，
后者按库里认识的结构重建，不认识的标签会被丢掉（封面、自定义字段一起没）。
`setTitle/setArtist/setAlbum/setYear/setTrackNumber/setLyrics/setPictures`（`CommonMetadataSetters`
扩展）会按实际容器分发到对应字段（Mp3 写 `songName/leadPerformer/TDRC/TRCK/USLT`，
MP4 写 `©nam/©ART/©day/trkn/©lyr/covr`），直接改字段名只对一种格式有效。

**一个静默失败的坑**：`replaceMetadata` 在找不到 writer 时直接返回、不抛异常——
既没有 ID3v2 也没有 ID3v1 的裸 mp3 就是这种情况，表现为「保存成功但标签没变」。
所以写完必须**回读校验**，不一致就返回 `unsupported`，由上层降级到应用内覆盖并如实提示。

**封面走 `setPictures`，不要自己拼 `covr`**：`TagEditor` 会把待写入的封面先落到临时文件，
在 isolate 内按 `Picture` 结构塞进去；`updateMetadata` 完成后由 `library.updateTags` 把
这部分
覆盖层里的 artwork 清掉，否则会同时存在"文件里是新图、覆盖层里是旧图"两份而显示旧的那张。

**歌词有两处落点**：`TagEditor.write(lyrics:)` 写内嵌标签；`LibraryController.saveLyrics()`
另外写一份同目录同名 `.lrc` 并把 `lyricRef` 指过去。本地 `.lrc` 的优先级高于内嵌标签，
所以用户手动填的歌词会立刻盖过原来内嵌的那份；写完还要通过 `onLyricsWritten` 回调
`LyricController.invalidate(track)`，不然全屏页还显示着旧歌词（缓存命中）。

**双轨落点**：

- 本地文件写得进去 → 写文件；`library.json` 里存的是**未套覆盖层**的原始值，删掉覆盖才能还原真实标签
- 写不进去 / 安卓无权限 / 非本地曲目 → `tag_overrides.json`（`TagOverrideStore`），只影响显示与搜索

安卓分区存储：改**别的应用创建**的媒体文件会抛 `FileSystemException`，属于预期内，捕获后降级。
本应用自己经 MediaStore 写入的文件不受影响。

`TagEditor` 的写操作放在 `Isolate.run` 里：FLAC/APE 要重写整个标签块，大文件几百毫秒，主 isolate 会卡 UI。
**`Isolate.run` 必须包在同步的顶层函数里**（`_runWrite`）——写成闭包直接捕获
`TagEditor` 实例会连整个 Provider 对象图一起带进去，报 `object is unsendable`。

备份、回读校验、失败还原的三道关见上面「标签写回的安全网」。

## 封面

三个来源，扫描阶段解决前两个（纯本地 IO，放 isolate 里），第三个后台补：

1. **内嵌图**：`readMetadata(getImage: true).pictures`，按内容 md5 存 `<covers>/<hash>.img`
2. **同目录图**：`_probeLocalCover`，先找 `cover/folder/front/album/artwork/封面` 约定名，
   再找与音频同名的图片，最后大小写不敏感地扫一遍目录
3. **在线**：`CoverService` 调 iTunes Search API

### iTunes Search API 的两个坑

**坑一：它返回 `Content-Type: text/javascript`，不是 `application/json`。**
Dio 的默认 transformer 只按 content-type 判断是否解析，于是 `response.data` 是 **String**，
代码里 `data is! Map` 判空直接返回，表现为「所有歌都补不到封面」，而用 curl 手测却一切正常。
必须显式 `Options(responseType: ResponseType.json)`，并额外兼容 `data is String` 的情况。

**坑二：`country=cn` 对华语流行基本返回 0 条。**
同一首《倒数》：cn 区 0 条，tw / hk 区 9 条且时长、专辑全对。所以地区顺序是 `tw → hk → us`。
另外搜索对简繁有容错，本地是简体「倒数」也能搜到繁体的《倒數》，不需要做繁简转换。

### 匹配必须同时看时长和曲名

两个方向都踩过：

- 只看时长：搜「倒数」时第一条是 G.E.M. 的《Tik Tok》，同为 3:49，差 0 秒，但完全是另一首
- 只看曲名：台湾区返回的是繁体《倒數》，字面不等于简体的「倒数」，会把正确结果否掉

最终规则在 `CoverService.pickBest`：

- 曲名必须**兼容**：`titleSimilarity` ≥ 0.5。相似度按「规范化后相等 = 1，一方包含另一方 = 0.85，
  其余算逐字重合率」计算（`倒數` vs `倒数` 共享「倒」，2 字里 1 字相同恰好达标；`Tik Tok` vs `倒数` 一个不沾）
- **时长闸门分两档**：曲名相似度 ≥ 0.6 且艺人匹配 → 放宽到 30 秒；否则仍是 6 秒
- 同档里取时长最接近的

**为什么要分两档（真机上踩到的）**：Dear Jane《到底发生过什么事》本地 274s、iTunes 259s，差 15 秒，
曲名和艺人一个字都不差，却被 6 秒闸门否掉，界面上就是「点了自动补全什么都没变」，
而用 curl 手测明明搜得到。这类差异来自前后静音、母带版本或剪辑，名字全对就不该卡时长。

但阈值不能按「字面相等」判断——**iTunes 台湾区返回繁体，本地是简体，两者永远不相等**。
所以判据是相似度：`到底發生過什麼事` vs `到底发生过什么事`，8 个字里 3 个繁简不同 →
5/8 = 0.625，刚好过 0.6；而「晴天」/「雨天」这种同艺人近义歌名是 0.5，卡在门外。
艺人比对用 `artistCompatible`，只容忍规范化后相等或互相包含（艺人名短，用 0.5 重合率会误判）。

`pickBest` / `titleCompatible` / `titleSimilarity` 都是纯函数，`test/cover_service_test.dart`
用真实响应形状做夹具，把「Tik Tok 陷阱」和「繁简 + 差 15 秒」都钉成了回归用例；
真实联网的验证在 `test_live/cover_live_test.dart`。

### 补全失败要说清是哪一种

`CoverService.probe()` 返回 `(hit, candidates, nearestDiffSeconds)`，`MetadataService` 据此分三路：

| 情况 | 提示 |
|---|---|
| 命中 | 正常补专辑 / 年份 / 曲目号 / 封面 |
| `candidates > 0` 但没命中 | 「搜到 N 条结果，但没有一条和这首对得上，最接近的差 X 秒」——九成是歌名还带着「【无损】」「MV」这类噪声 |
| `candidates == 0` | 「iTunes 没搜到这首歌」 |

只回一句「没有查到新的信息」等于让用户去猜是网络问题、歌名问题还是没有这首歌。
真机上 B 站下载回来的 `【Dear Jane】好听的粤语歌` 就走第二/第三路，用户才知道该去改歌名。

### 失败与「没有」的分界

和歌词那边一样：

- `fetch` 返回 null = 三个地区都查过，确实没有 → 记 `_coverMiss`，7 天后自动过期重试
- 抛 `CoverFetchError` = 断网 / 超时 / 429 → **不记**，下次启动再试

早期版本把两者混在一起，一次冷启动超时就让那首歌永久显示占位图
（实测「自动补图没补上、手动点一下就有」）。另外单曲会重试一次：
iTunes 偶尔返回 200 但结果为空，一次空不代表没有。

### 限速与调度

Apple 大约限制 20 次/分钟，所以补图是**串行**的，两首之间间隔 1.1 秒，连续 3 首失败就停
（多半是断网，继续打只是把限流坐实）。补到一张就 `notifyListeners` + 回调
`onCover`，让播放队列里正在放的那首同步换图（`PlayerController.patchTrack(artwork:)`）。

只在 `covers/.miss.json` 里记「查过没有」，带版本号和毫秒时间戳：

```json
{"v": 3, "ids": {"<trackId>": 1764337000000}}
```

版本号是为了让**格式或判定逻辑变更时旧记录整体作废**——之前的错误结论（把超时记成没有）
就是靠升版本清掉的。

## 实现层面的已知限制

- 未接入 `audio_service`：Android 上没有通知栏控制与锁屏控制，退到后台仍可播放但操作需回到应用内
- Android 只能扫描 `AppConfig.androidMusicRoots()` 拼出的约定目录（系统媒体目录与主流播放器下载目录），不做全盘遍历；分区存储下无法枚举整块外部存储
- Android 上 `file_picker` 选中的文件是 SAF 内容 URI 的缓存副本，适合临时试听，不宜作为长期曲库
- Android 端不内置 ffmpeg，DASH 音轨以分片 MP4 直接存为 `.m4a`，个别系统播放器可能不识别（mpv / VLC / ExoPlayer 正常）
- macOS 端关闭了 App Sandbox，换取任意目录的曲库扫描能力；上架 App Store 需改为 security-scoped bookmark
- 无音频可视化（粒子效果未纳入本期范围）
- 安卓上读取音频同目录的 `.lrc` 受分区存储限制：`Music/` 属于媒体目录，其中的非媒体文件不在 `READ_MEDIA_AUDIO` 授权范围内，可能读不到；内嵌歌词与在线来源不受影响
- 专辑 / 艺人分类只按标签文本分组，没有真正的「专辑」实体：同一张专辑里某首歌缺 `album` 标签，就会单独落到「未知专辑」，不会自动并回主专辑
- 编辑页的自动补全依赖 iTunes 与 LRCLIB，两个都是公开接口、无 SLA；查不到时字段留空而不是猜，需要人工填
- 曲目编辑页一次只处理一首，没有批量改标签；库里几百首标签脏的数据只能逐首修
- Android 上应用能否看到某个文件，取决于它有没有 MediaStore 记录：`adb push` 进 `Music/` 的文件
  没有入库记录，应用遍历目录时读不到（实测），必须先让系统扫一遍。这是分区存储的固有行为，
  不是扫描逻辑的问题——排查「扫不到歌」时先确认文件是「系统知道的文件」
- 下载落盘的第 2 级（直写公共目录）不即时产生 MediaStore 记录，依赖系统扫描；其它音乐 App 可能晚几十秒才看到，文件管理器不受影响
- `packaging.jniLibs.excludes` 是全局的，debug 包同样只带 arm64 so，x86 模拟器 / Intel 设备跑不起来；要用这些设备时临时删掉那段 gradle 配置即可（见「构建与运行」里的恢复步骤）
- 极端情况下（无 MANAGE_EXTERNAL_STORAGE 且 MediaStore 也不可用）下载会落到应用私有 `downloads/`，文件管理器不可见、卸载即丢，提示会如实说明

## 真机验证记录

2026-11-29（同日四轮），PKR110（Android 16 / arm64），v0.2.10+14，排掉非 arm64 的 so：

| 场景 | 结果 |
|---|---|
| `ndk.abiFilters` | 加了照样三套 ABI 全进包（41.9 MB），对 AAR 带入的 jniLibs 不生效；改用 `packaging.jniLibs.excludes` 后才降到 28.4 MB |
| 包内 so | 只剩 `lib/arm64-v8a/` 下 5 个：`libapp.so` / `libflutter.so` / `libmpv.so` / `libmediakitandroidhelper.so` / `libdartjni.so` |
| 签名与版本 | 仍是 `CN=Listener` 正式证书（SHA-256 与旧包一致），`versionCode=14 / versionName=0.2.10` |
| 播放实测 | 装机后「播放全部」→ 全屏页 01:32 / 03:49，进度条推进、歌词高亮跟随、无「播放失败」；日志 `open #1 -> TrackSource.local 倒数` 后无 error |

2026-11-29（同日三轮），PKR110（Android 16 / arm64），v0.2.10+14，更换应用图标：

| 场景 | 结果 |
|---|---|
| 底色采样 | 新图四角都是 `#100B1F`，把 `values/colors.xml` 的 `ic_launcher_background` 从纯白改成同值；不改的话自适应图标前景四周会出现明显白框 |
| 圆形蒙版 | 前景按 0.72 缩到 432 画布后模拟圆形裁切，耳机头梁、左右光晕全部完整，背景无缝 |
| 桌面实机 | 安装后回到 ColorOS 桌面，Listener 显示为圆角方形深紫底霓虹耳机，无白边、无变形 |

> 换图流程：`tool/make_icons.sh assets/icon/app_icon.png` → 改 `ic_launcher_background`
> → 重新 `flutter build apk --release`。源图是 1024 见方 PNG，不会被打进安装包。

2026-11-29（同日二轮），PKR110（Android 16 / arm64），v0.2.10+14，修「下载完在文件夹里找不到歌」：

| 场景 | 结果 |
|---|---|
| 复现与定位 | `Music/Listener` 里 4 首（2~12MB）都正常，唯独 106MB 的「晴天」只在私有 `downloads/`；`MANAGE_EXTERNAL_STORAGE=allow`、`READ_MEDIA_AUDIO=granted`，系统日志反复报 `FileStrategy: Read-only file system`。确认是 MediaStore 大文件写流失败后被静默降级 |
| 新下载落点 | 重新下载一首 18.9MB：文件出现在 `Music/Listener/`；`scan_volume` 后 MediaStore 补出 `Music/Listener/`、`is_pending=0` 的记录，无残留 pending |
| 晴天归位 | 把私有目录的 `.m4a` 与 `.lrc` 移到 `Music/Listener/`，私有目录清空；重扫后曲库只有一条「晴天」，标签补全（葉惠美 / 2003）保留，试听正常、无「播放失败」 |
| 静态与单测 | `flutter analyze` 0 error / 0 warning，`flutter test` 100 项全过（新增 `test/media_store_test.dart` 6 条落点判断） |

> 注意：`adb shell` 传带空格的中文路径必须用整体引号包住整条命令
> （`adb shell "mv '/a/周杰伦 - 晴天.m4a' '/b/'"`，否则会被拆成多个参数报 `not directory`。

2026-11-29，PKR110（Android 16 / arm64），v0.2.8+12，本轮重构后的首次上机：

| 场景 | 结果 |
|---|---|
| 三页导航与媒体库四分类 | 正常：歌曲 / 专辑 / 艺人 / 播放列表四个 Tab，副标题统计「9 首 · 4 张专辑 · 6 位艺人 · 1 个播放列表」 |
| 本地扫描 | 扫到 Music / Download / Documents 三个目录，正常时不出提示（`_describeScan` 无问题时返回 null，刻意不打扰） |
| 改名 + 写标签 | 「到底发生过什么事」→「Test Rename 001」：文件重命名成功，`ffprobe` 读到 `title=Test Rename 001`，`ffmpeg -f null` 解码零错误，时长 274.4s 不变，列表与播放栏同步更新 |
| 下载 → 编辑页 | 点 `↓` 后自动进编辑页，歌名（视频标题）、歌手（UP 主）、封面（视频封面）已带入 |
| 自动补全 | 「晴天」补到专辑《葉惠美》、2003、曲目号 3、LRCLIB 时间轴歌词；写回文件后 `ffprobe` 读到 `album=葉惠美 date=2003 track=3`，内嵌封面在，106MB FLAC 解码零错误 |
| 歌词落盘 | 生成同名 `周杰伦 - 晴天.lrc`，内容带时间轴 |
| 播放已存歌词的曲目 | **首次失败**：播放栏显示「播放失败：Can not open external file …lrc」，但音频实际在播。见「mpv 自动字幕会造成假播放失败」，修复后 `open` 日志无 error、进度条正常推进 |

待办（本次未覆盖）：

- 改名成 emoji / 超长名时的自动回滚（只有离线用例，真机未构造）
- 写标签失败（无「所有文件访问权限」）时的降级提示
- 专辑 / 艺人详情页的完整播放流程

2026-11-28，同一台 PKR110，v0.2.1 ~ v0.2.4：

| 场景 | 结果 |
|---|---|
| 全屏播放页（点播放栏标题进入） | 正常，内嵌歌词带时间轴、高亮跟随、居中滚动 |
| 手动切歌词来源 | 切 LRCLIB 后标签变「LRCLIB」、歌词换成繁体版；切「本地歌词」如实报「没有找到」 |
| 编辑歌曲信息弹窗 | 三字段与提示文案正常，取消无副作用（未做真实写回）。**该弹窗已拆除，入口改跳曲目编辑页** |
| 在线补封面 | 6 首真实曲目全部补到（倒数 / 夜曲 / 珊瑚海 / 晴天 / DREAM / 到底发生过什么事），测试音无图属正常 |
| `adb` 路径 | 不在 PATH，实际在 `~/Library/Android/sdk/platform-tools/adb`；`flutter devices` 认不到这台机，但 adb 可用 |
| 取控件坐标 | 比例估算经常点偏，改用 `uiautomator dump` 读 `bounds` 更稳 |

截图右侧出现过一条白色竖条，一度怀疑是歌词列表滚动条画错位置；对比桌面截图后确认是
ColorOS 的**系统媒体音量浮层**，几秒自动消失，与应用无关。

2026-11-27，OPPO PKR110（Android 16 / arm64），`app-release.apk`：

| 场景 | 结果 |
|---|---|
| 启动与三页导航（本地 / B站 / 电台） | 正常 |
| 媒体权限申请（READ_MEDIA_AUDIO） | 授权后扫描 5 个目录，读到 1 首，标签、码率、时长正确 |
| 本地曲目播放与进度推进 | 正常 |
| 重启后曲库与队列恢复 | 保留曲库，播放栏恢复上次曲目且保持暂停（不自动出声） |
| B 站搜索 | 返回真实结果 |
| B 站音轨拉流播放 | 正常，封面与进度均正确（说明 Referer 注入在 Android 生效） |
| 电台列表与流播放 | 拉到 100 个台，选中后正常起播 |
| 换台 / 停止 / 电台→本地切换 | 无重叠播放，停止后 AudioTrack 正常归还 |

真机阶段修复的缺陷：

1. `Isolate.run` 的闭包直接引用了 `_folders`，捕获 `this` 把整个 Provider 对象图带进 isolate，扫描必然报 `object is unsendable`。改为先取本地副本再进闭包。
2. 未登录时 `nav` 接口返回 `code=-101`，`_mixin()` 把它当异常抛出，导致"没登录就搜不了 B 站"。`nav` 改为读 `data` 而不校验业务码。
3. 直播流 `completed` 事件误触发自动跳台、`open()` 前未 `stop()` 导致 AudioTrack 不归还，表现为换台重叠播放、关不停。改为 `stop() → （从直播流切走则重建实例）→ open()`，并用自增序号作废旧请求。
