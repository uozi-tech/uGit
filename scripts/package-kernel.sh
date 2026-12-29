#!/bin/sh
# 把 build-kernel.sh 的产物压缩成发布附件，并打印 tolo 的 tools/git-kernel.lock 要写的内容：
#
#   scripts/package-kernel.sh <产物目录> <输出目录> <发布版本>
#
# 版本就是发布用的 tag。六个平台里没有产物的写 none，tolo 在那个平台直接用 git。
set -eu
[ $# -eq 3 ] || { echo "用法：$0 <产物目录> <输出目录> <发布版本>" >&2; exit 2; }
mkdir -p "$2"
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
# 静态链接进来的组件要求随程序附上许可证。
cp "$root/LICENSE" "$root/NOTICE" "$root/Packages/GitKit/ThirdPartyNotices-ugit-core.md" "$2/"
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d ' ' -f 1; }
echo "version $3"
for name in darwin-arm64 darwin-amd64 linux-arm64 linux-amd64 windows-arm64.exe windows-amd64.exe; do
  file="ugit-core-$name"
  if [ -f "$1/$file" ]; then
    gzip -9nc "$1/$file" > "$2/$file.gz"
    echo "$(sha256 "$2/$file.gz")  $file.gz"
  else
    echo "none  $file.gz"
  fi
done
