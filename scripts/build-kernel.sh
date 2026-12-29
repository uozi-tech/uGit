#!/bin/sh
# 构建给 tolo 连接器用的内核命令行 ugit-core：
#
#   scripts/build-kernel.sh <输出目录> [darwin] [linux] [windows]
#
# 输出 ugit-core-<darwin|linux>-<arm64|amd64>（文件名用 Go 的叫法）和 VERSION。缺省构建 darwin 和 linux。
# - darwin：要 Xcode。
# - linux：要 Docker 和 Swift 静态 Linux SDK。`SWIFT_STATIC_SDK` 指向 swift.org 下载的 artifactbundle.tar.gz，
#   版本必须和镜像 `SWIFT_IMAGE`（缺省 swift:6.4.4）一致；产物不依赖系统库，Alpine 也能用。
# - windows：在 Windows x64 上用 Git 自带的 sh 运行，要 Swift 和 VS 的 C++ 工具；只构建 x64。产物是单个程序，
#   但要系统里有 VC++ 运行库（vcruntime140.dll、msvcp140.dll）。arm64 没有机器验证，不提供。
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
package="$root/Packages/GitKit"
[ $# -ge 1 ] || { echo "用法：$0 <输出目录> [darwin] [linux]" >&2; exit 2; }
mkdir -p "$1"
output=$(CDPATH= cd -- "$1" && pwd)
shift
[ $# -gt 0 ] || set -- darwin linux

for platform in "$@"; do
  case "$platform" in
    darwin)
      for pair in arm64:arm64 x86_64:amd64; do
        swift build --package-path "$package" --scratch-path "$package/.build/kernel-${pair%:*}" -c release --product ugit-core --arch "${pair%:*}"
        built=$(swift build --package-path "$package" --scratch-path "$package/.build/kernel-${pair%:*}" -c release --arch "${pair%:*}" --show-bin-path)
        cp "$built/ugit-core" "$output/ugit-core-darwin-${pair#*:}"
        strip -x "$output/ugit-core-darwin-${pair#*:}"
        # arm64 上没有签名的程序不能运行；strip 之后重新临时签名。
        codesign --force --sign - "$output/ugit-core-darwin-${pair#*:}"
      done
      ;;
    linux)
      : "${SWIFT_STATIC_SDK:?指向 swift.org 的静态 Linux SDK}"
      # 源码经标准输入传进容器，不挂载：虚拟机共享目录里刚改过的文件可能读到旧长度。
      COPYFILE_DISABLE=1 tar -C "$root/Packages" --exclude .build -cf - GitKit HostingKit | docker run --rm -i \
        -v "$SWIFT_STATIC_SDK:/sdk.tar.gz:ro" -v "$output:/out" "${SWIFT_IMAGE:-swift:6.4.4}" sh -euc '
          mkdir /work; cd /work; tar xf - 2>/dev/null; cd GitKit
          swift sdk install /sdk.tar.gz >/dev/null
          for pair in aarch64:arm64 x86_64:amd64; do
            swift build --scratch-path "/build-${pair%:*}" -c release --product ugit-core --swift-sdk "${pair%:*}-swift-linux-musl"
            built=$(swift build --scratch-path "/build-${pair%:*}" -c release --swift-sdk "${pair%:*}-swift-linux-musl" --show-bin-path)
            llvm-objcopy --strip-all "$built/ugit-core" "/out/ugit-core-linux-${pair#*:}"
            chmod 755 "/out/ugit-core-linux-${pair#*:}"
          done'
      ;;
    windows)
      swift build --package-path "$package" -c release --static-swift-stdlib --product ugit-core
      built=$(cygpath "$(swift build --package-path "$package" -c release --static-swift-stdlib --show-bin-path)")
      cp "$built/ugit-core.exe" "$output/ugit-core-windows-amd64.exe"
      ;;
    *) echo "不认识的平台：$platform" >&2; exit 2 ;;
  esac
done
{ sed -n 's/^MARKETING_VERSION *= *//p' "$root/Config/Version.xcconfig"; git -C "$root" rev-parse --short HEAD 2>/dev/null || true; } | paste -sd ' ' - > "$output/VERSION"
ls -l "$output"
