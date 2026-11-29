# Listener

本地音乐、B 站音源、网络电台放在同一个播放器里。Flutter + mpv，**仅 Android**。

- **媒体库**：只管播放。歌曲 / 专辑 / 艺人 / 播放列表四类，可新建歌单，本地与 B 站曲目混排
- **下载编辑**：搜 B 站下歌、扫本机音乐；下完直接进编辑页补歌名、专辑、年份、封面、歌词（iTunes / LRCLIB 自动补全）
- **电台**：热门榜 / 关键词 / 按国家筛选，可收藏

## 安装

Android 7.0+，**仅 arm64**，约 28 MB。安装包发布在 [Gitee Releases](https://gitee.com/dannylam/listener/releases) 与 [GitCode Releases](https://gitcode.com/DannyLam/Listener/releases)；[GitHub](https://github.com/malynnad/Listener) 只托管源码。

## 使用

1. 「下载编辑」→ 扫描手机音乐；B 站下载需先扫码登录
2. 下载完成自动进编辑页，确认信息后点保存；文件落在 `Music/Listener/`
3. 「媒体库」按分类播放，底部播放栏切页不中断

支持 MP3 / FLAC / M4A / AAC / WAV / OGG / OPUS / WMA / APE / ALAC / AIFF。标签尽量写回文件，写不进去时只存应用内并明确提示。

## 构建

```bash
flutter pub get
flutter test
bash tool/build_release.sh    # arm64 release APK，约 28 MB
```

签名读 `android/key.properties`（不入库），缺失时回退 debug 签名。

## 版本记录

| 版本 | 日期 | 主要内容 |
|---|---|---|
| v0.2.10 | 2026-11-29 | 下载编辑页、媒体库四分类；修复扫描 / 改名 / 落盘 / 歌词 / 自动补全；新图标；arm64 包 28 MB |
| v0.1.2 | 2026-11-27 | 播放列表与媒体库改版，下载改落公共 Music |
| v0.1.1 | 2026-11-27 | 首个版本：本地播放 / B 站 / 电台三合一 |

完整更新日志见 [CHANGELOG.md](CHANGELOG.md)。

## 关于

- 曲库、歌单、队列、B 站登录态全部存在本机；应用不内置、不分发任何受版权保护的内容
- B 站部分使用非官方 Web 接口，仅供个人学习与本地收听，请勿分发或商用
- 许可：MIT，见 [LICENSE](LICENSE)
