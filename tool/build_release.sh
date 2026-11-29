#!/bin/bash
# 构建对外发布的 Android 安装包：只编 arm64，约 42 MB。
#
# flutter build apk --release 默认会为 arm64 / armeabi-v7a / x86_64 各编一份
# libapp.so + libflutter.so，universal APK 约 83 MB；本项目只发 arm64 包
# （见 README「安装」），所以必须带 --target-platform android-arm64。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

VERSION="$(sed -n 's/^version: \([0-9][^ +]*\)+.*/\1/p' pubspec.yaml | head -1)"
if [ -z "$VERSION" ]; then
  echo "读不到 pubspec.yaml 的 version" >&2
  exit 1
fi

flutter build apk --release --target-platform android-arm64

SRC="build/app/outputs/flutter-apk/app-release.apk"
OUT="build/app/outputs/flutter-apk/Listener-v${VERSION}.apk"
cp "$SRC" "$OUT"
echo "发布包：$OUT ($(du -h "$OUT" | cut -f1 | tr -d ' '))"
