#!/bin/sh
# 在自己的机器上编译一版内核，打成发布附件：
#
#   UGIT_WINDOWS_HOST=<SSH 主机> scripts/release-kernel.sh <tag>
#
# 从当前提交编译，工作区必须干净。附件和 git-kernel.lock 放在 build/kernel/<tag>/release。只编译，不上传。
# 三个系统同时编译：
# - Mac 版在本机。要放到别的 Mac 上时，把命令前缀写进 UGIT_MAC_BUILD，它要能取回 build/kernel。
# - Linux 版经本机 Docker。
# - Windows 版在 UGIT_WINDOWS_HOST 的一次性虚拟机里，经那台机器上的 win-ci（位置用 UGIT_WIN_CI 改）。
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"
tag=${1:?用法：scripts/release-kernel.sh <tag>}
: "${UGIT_WINDOWS_HOST:?指向能编译 Windows 版的 SSH 主机}"
win_ci=${UGIT_WIN_CI:-/mnt/windows-ci/kit/win-ci}
case "$tag" in *[!A-Za-z0-9._-]*|[!A-Za-z0-9]*) echo "tag 只能用字母、数字、点、横线和下划线：$tag" >&2; exit 2 ;; esac
[ -z "$(git status --porcelain)" ] || { echo "工作区有没提交的改动，先提交再发布" >&2; exit 1; }
if git rev-parse -q --verify "refs/tags/$tag" >/dev/null && [ "$(git rev-parse "$tag^{commit}")" != "$(git rev-parse HEAD)" ]; then
  echo "tag $tag 已存在，但不是当前提交" >&2
  exit 1
fi

out="build/kernel/$tag"
rm -rf "$out"
mkdir -p "$out/mac" "$out/linux" "$out/windows" "$out/all"

# shellcheck disable=SC2086
${UGIT_MAC_BUILD:-} scripts/build-kernel.sh build/kernel/"$tag"/mac darwin > "$out/mac.log" 2>&1 & mac=$!
scripts/build-kernel.sh "$out/linux" linux > "$out/linux.log" 2>&1 & linux=$!
{
  git archive HEAD scripts Config Packages | ssh "$UGIT_WINDOWS_HOST" \
    "$win_ci run '& \"C:\\Program Files\\Git\\bin\\sh.exe\" scripts/build-kernel.sh /c/ci/out windows'" &&
    run=$(sed -n 's/^\[win-ci\] run-id //p' "$out/windows.log" | tr -d '\r') &&
    ssh "$UGIT_WINDOWS_HOST" "$win_ci fetch $run" | tar -xf - -C "$out/windows"
} > "$out/windows.log" 2>&1 & windows=$!

failed=''
wait "$mac" || failed="$failed mac"
wait "$linux" || failed="$failed linux"
wait "$windows" || failed="$failed windows"
for file in mac/ugit-core-darwin-arm64 mac/ugit-core-darwin-amd64 linux/ugit-core-linux-arm64 linux/ugit-core-linux-amd64 windows/ugit-core-windows-amd64.exe; do
  if [ -s "$out/$file" ]; then cp -p "$out/$file" "$out/all/"; else failed="$failed ${file#*/}"; fi
done
if [ -n "$failed" ]; then
  echo "没有编译成功：$failed。日志在 $out/*.log" >&2
  exit 1
fi
scripts/package-kernel.sh "$out/all" "$out/release" "$tag" > "$out/git-kernel.lock"
mv "$out/git-kernel.lock" "$out/release/"
cat "$out/release/git-kernel.lock"
echo "附件在 $out/release"
