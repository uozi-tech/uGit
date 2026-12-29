#!/bin/sh
# 宣传片素材：生成演示工作区 → 构建测试 → 进程内渲染真实界面成 PNG（build/promo/frames/<外观>/）。
# 用法（仓库根目录）：scripts/promo/render-frames.sh [外观…]   默认 dark light
# 环境：PROMO_ACCENT（默认 blue）、PROMO_ANCHOR（演示仓库的时间锚，默认现在取整到小时）。
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT="$ROOT/build/promo"
# 假家目录放 /tmp（用 /tmp 而不是 /private/tmp 的写法：NSHomeDirectory() 会解析掉 /private，路径写法要一致，
# 界面上才缩写成 ~/…）。不放在仓库下面：工作树详情等处会显示绝对路径，不该带出本机用户名。
HOME_DIR=${PROMO_HOME:-/tmp/ugit-promo-home}
DERIVED="$ROOT/build/DerivedData"
ANCHOR=${PROMO_ANCHOR:-$(( $(date +%s) / 3600 * 3600 ))}
APPEARANCES=${*:-dark light}
mkdir -p "$OUT/logs"

XB="xcodebuild -project $ROOT/uGit.xcodeproj -scheme uGit -destination platform=macOS,arch=arm64 \
  -derivedDataPath $DERIVED CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY=-"
echo "构建测试…"
$XB build-for-testing > "$OUT/logs/build.log" 2>&1 || { tail -30 "$OUT/logs/build.log"; exit 1; }

for appearance in $APPEARANCES; do
  echo "渲染 ${appearance}…"
  # 每种外观都从同一份初始状态开始（镜头里会暂存、提交）。
  EXTRAS=$("$ROOT/scripts/promo/make-demo-workspace.sh" "$HOME_DIR" "$ANCHOR")
  FRAMES="$OUT/frames/$appearance"
  rm -rf "$FRAMES"
  TEST_RUNNER_PROMO_OUT="$FRAMES" TEST_RUNNER_PROMO_HOME="$HOME_DIR" TEST_RUNNER_PROMO_EXTRA_REPOS="$EXTRAS" \
  TEST_RUNNER_CFFIXED_USER_HOME="$HOME_DIR" TEST_RUNNER_PROMO_APPEARANCE="$appearance" \
  TEST_RUNNER_PROMO_ACCENT="${PROMO_ACCENT:-blue}" \
    $XB test-without-building -only-testing:uGitTests/PromoRender > "$OUT/logs/render-$appearance.log" 2>&1 \
    || { grep -E "Fatal|error:|✘|failed|Issue" "$OUT/logs/render-$appearance.log" | head -30; exit 1; }
  echo "  $(find "$FRAMES/frames" -name '*.png' | wc -l | tr -d ' ') 帧 → $FRAMES"
done
