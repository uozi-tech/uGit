#!/bin/sh
# 构建给 tolo 连接器用的内核命令行 ugit-core：
#
#   scripts/build-kernel.sh <输出目录> [darwin] [linux] [windows]
#
# 输出 ugit-core-<darwin|linux>-<arm64|amd64>（文件名用 Go 的叫法）和 VERSION。缺省构建 darwin 和 linux。
# - darwin：要 Xcode。
# - linux：在 Linux 上直接构建，要 Swift 6.4.4；在别的系统上经 Docker 用 `SWIFT_IMAGE`（缺省 swift:6.4.4）构建。
#   没装静态 Linux SDK 时从 swift.org 下载并核对校验值，Docker 里存在卷 ugit-core-sdk。产物不依赖系统库，Alpine 也能用。
# - windows：在 Windows x64 上用 Git 自带的 sh 运行，要 Swift 和 VS 的 C++ 工具；只构建 x64。产物是单个程序，
#   但要系统里有 VC++ 运行库（vcruntime140.dll、msvcp140.dll）。arm64 没有机器验证，不提供。
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
package="$root/Packages/GitKit"
scratch_root=${UGIT_KERNEL_SCRATCH:-"$package/.build"} # CI 的工作区是共享挂载时，把中间产物放到本地盘
[ $# -ge 1 ] || { echo "用法：$0 <输出目录> [darwin] [linux] [windows]" >&2; exit 2; }
mkdir -p "$1"
output=$(CDPATH= cd -- "$1" && pwd)
shift
[ $# -gt 0 ] || set -- darwin linux

for platform in "$@"; do
  case "$platform" in
    darwin)
      for pair in arm64:arm64 x86_64:amd64; do
        swift build --package-path "$package" --scratch-path "$scratch_root/kernel-${pair%:*}" -c release --product ugit-core --arch "${pair%:*}"
        built=$(swift build --package-path "$package" --scratch-path "$scratch_root/kernel-${pair%:*}" -c release --arch "${pair%:*}" --show-bin-path)
        cp "$built/ugit-core" "$output/ugit-core-darwin-${pair#*:}"
        strip -x "$output/ugit-core-darwin-${pair#*:}"
        # arm64 上没有签名的程序不能运行；strip 之后重新临时签名。
        codesign --force --sign - "$output/ugit-core-darwin-${pair#*:}"
      done
      ;;
    linux)
      if [ "$(uname -s)" != Linux ]; then
        # 源码经标准输入传进容器，不挂载：虚拟机共享目录里刚改过的文件可能读到旧长度。
        COPYFILE_DISABLE=1 tar -C "$root" --exclude .build -cf - scripts/build-kernel.sh Config/Version.xcconfig Packages/GitKit Packages/HostingKit |
          docker run --rm -i -v ugit-core-sdk:/root/.swiftpm -v "$output:/out" "${SWIFT_IMAGE:-swift:6.4.4}" \
            sh -euc 'mkdir /work; cd /work; tar xf - 2>/dev/null; sh scripts/build-kernel.sh /out linux'
        continue
      fi
      # SDK 的版本必须和 Swift 一致，升级时两行一起换，校验值见 swift.org 的安装页。
      sdk=https://download.swift.org/swift-6.4.4-release/static-sdk/swift-6.4.4-RELEASE/swift-6.4.4-RELEASE_static-linux-0.1.0.artifactbundle.tar.gz
      sdk_checksum=3360d7f1266fa76c74dd5ab91faab000486d536b3fcebea7166e36580c398e2c
      swift sdk list | grep -q static-linux || swift sdk install "$sdk" --checksum "$sdk_checksum"
      for pair in aarch64:arm64 x86_64:amd64; do
        scratch="$scratch_root/kernel-linux-${pair%:*}"
        swift build --package-path "$package" --scratch-path "$scratch" -c release --product ugit-core --swift-sdk "${pair%:*}-swift-linux-musl"
        built=$(swift build --package-path "$package" --scratch-path "$scratch" -c release --swift-sdk "${pair%:*}-swift-linux-musl" --show-bin-path)
        llvm-objcopy --strip-all "$built/ugit-core" "$output/ugit-core-linux-${pair#*:}"
        chmod 755 "$output/ugit-core-linux-${pair#*:}"
      done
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
