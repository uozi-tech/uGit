#!/bin/sh
# 宣传片合成：编译合成器（Swift，AVFoundation）→ 编出正式版图标 → 每种外观合成一支 30 秒 MP4 + 抽帧拼图，
# 拷一份到 ~/Movies/uGit 宣传片/。先跑 render-frames.sh 出帧。
# 用法（仓库根目录）：scripts/promo/make-video.sh [外观…]   默认 dark light
# 环境：PROMO_COPY_TO（默认 ~/Movies/uGit 宣传片，设成空串不拷）。
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT="$ROOT/build/promo"
TOOL="$ROOT/build/tools/promo-composer"
APPEARANCES=${*:-dark light}
COPY_TO=${PROMO_COPY_TO-"$HOME/Movies/uGit 宣传片"}

mkdir -p "$(dirname "$TOOL")"
if [ ! -x "$TOOL" ] || [ -n "$(find "$ROOT/scripts/promo/composer" -newer "$TOOL" -name '*.swift')" ]; then
  echo "编译合成器…"
  swiftc -O -target arm64-apple-macos26.0 -o "$TOOL" "$ROOT"/scripts/promo/composer/*.swift
fi

# App 图标（Assets.xcassets 的 AppIcon，沿用 Electron 版的香蕉图标）编进一个只有图标的小 bundle，合成器按系统方式渲染它。
ICON_APP="$OUT/icon/uGit.app"
rm -rf "$OUT/icon"; mkdir -p "$ICON_APP/Contents/Resources"
xcrun actool "$ROOT/uGit/Assets.xcassets" --compile "$ICON_APP/Contents/Resources" --app-icon AppIcon \
  --platform macosx --minimum-deployment-target 26.0 --target-device mac \
  --output-partial-info-plist "$OUT/icon/partial.plist" > "$OUT/icon/actool.log" 2>&1 || { cat "$OUT/icon/actool.log"; exit 1; }
# 要有可执行文件，否则系统把它当成损坏的 App，图标上叠「禁止」标记。
mkdir -p "$ICON_APP/Contents/MacOS"; cp /usr/bin/true "$ICON_APP/Contents/MacOS/uGit"
cat > "$ICON_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleExecutable</key><string>uGit</string>
  <key>CFBundleIdentifier</key><string>com.uozi.uGit.promo-icon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
</dict></plist>
PLIST

for appearance in $APPEARANCES; do
  FRAMES="$OUT/frames/$appearance"
  [ -f "$FRAMES/manifest.json" ] || { echo "缺 $FRAMES/manifest.json，先跑 scripts/promo/render-frames.sh $appearance"; exit 1; }
  "$TOOL" --frames "$FRAMES" --icon "$ICON_APP" --out "$OUT/ugit-promo-30s-$appearance.mp4" \
    --contact-sheet "$OUT/contact-sheet-$appearance.png"
done
ls -lh "$OUT"/*.mp4 "$OUT"/contact-sheet-*.png
if [ -n "$COPY_TO" ]; then
  mkdir -p "$COPY_TO"
  for appearance in $APPEARANCES; do cp "$OUT/ugit-promo-30s-$appearance.mp4" "$COPY_TO/"; done
  echo "已拷到 $COPY_TO"
fi
