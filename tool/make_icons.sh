#!/bin/bash
# 从一张 1024 见方的原图生成 Android / macOS 的整套图标。
#
# 用法：tool/make_icons.sh <源图> [前景缩放比例，默认 0.72]
#
# Android 8.0+ 用的是自适应图标：背景一层纯色 + 前景一层透明 PNG，
# 前景只在中间 72/108 的安全区里放内容，边缘由系统按各家厂商的蒙版裁切。
# 前景按 0.72 等比缩小、居中，不裁切内容；略大于安全区是因为四角本来就是
# 纯底色，被圆形蒙版切掉也看不出，换来图标更饱满。
#
# 换源图时必须同步改 android/app/src/main/res/values/colors.xml 里的
# ic_launcher_background：取原图四角的底色，否则自适应图标会有一圈色块边框。
set -euo pipefail

SRC="${1:?用法: tool/make_icons.sh <源图> [前景比例]}"
SCALE="${2:-0.72}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RES="$ROOT/android/app/src/main/res"

if [ ! -f "$SRC" ]; then
  echo "找不到源图：$SRC" >&2
  exit 1
fi

# 1) 传统图标：整张图铺满，交给启动器做圆角。
for pair in mdpi:48 hdpi:72 xhdpi:96 xxhdpi:144 xxxhdpi:192; do
  density="${pair%%:*}"
  size="${pair##*:}"
  mkdir -p "$RES/mipmap-$density"
  sips -s format png -z "$size" "$size" "$SRC" \
    --out "$RES/mipmap-$density/ic_launcher.png" >/dev/null
done

# 2) 自适应图标前景：透明画布 + 等比缩小的原图，居中，不裁切。
#    自适应图标的安全区是中间 72/108，内容超出就会被各家厂商的蒙版切掉，
#    所以整张图按 0.72 缩进去，四边都留白，圆形、方形、水滴形蒙版都不会裁到
#    耳机主体（四角是纯底色，被切掉也看不出来）。
SCALE="${SCALE:-0.72}"
for pair in mdpi:108 hdpi:162 xhdpi:216 xxhdpi:324 xxxhdpi:432; do
  density="${pair%%:*}"
  canvas="${pair##*:}"
  inner=$(awk -v c="$canvas" -v s="$SCALE" 'BEGIN { printf "%d", c*s }')
  tmp="$(mktemp -t listener_icon).png"
  sips -s format png -z "$inner" "$inner" "$SRC" --out "$tmp" >/dev/null
  ffmpeg -y -loglevel error \
    -f lavfi -i "color=c=black@0.0:s=${canvas}x${canvas},format=rgba" \
    -i "$tmp" \
    -filter_complex "[0][1]overlay=(W-w)/2:(H-h)/2:format=auto" \
    -frames:v 1 "$RES/mipmap-$density/ic_launcher_foreground.png"
  rm -f "$tmp"
done

# 3) macOS 图标（16/32/64/128/256/512/1024）。
MAC="$ROOT/macos/Runner/Assets.xcassets/AppIcon.appiconset"
for size in 16 32 64 128 256 512 1024; do
  sips -s format png -z "$size" "$size" "$SRC" \
    --out "$MAC/app_icon_$size.png" >/dev/null
done

echo "图标已生成：$RES/mipmap-* 与 $MAC"
