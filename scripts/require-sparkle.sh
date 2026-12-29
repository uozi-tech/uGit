#!/usr/bin/env bash
# Sparkle 门：appcast / publish 之前确认导出的 app 带着 Sparkle 2（计划 D8，M7 / Q14 已接入）。
# 缺了就停，避免把一个不会自动更新的版本推上 OSS 的 appcast（装了它的用户收不到后续更新）。
#
#   scripts/require-sparkle.sh <uGit.app>
#
# 需要同时满足：
#   - Contents/Frameworks/Sparkle.framework 存在（app target 链接了 Sparkle 包）；
#   - Info.plist 的 SUFeedURL 指向 OSS 上的 uGit/appcast.xml；
#   - Info.plist 的 SUPublicEDKey 非空（与 uTable / uTerm / uService 共用的公钥，私钥只在钥匙串）。
set -euo pipefail

app="${1:?usage: require-sparkle.sh <uGit.app>}"
plist="$app/Contents/Info.plist"

missing=""
[ -d "$app/Contents/Frameworks/Sparkle.framework" ] || missing="$missing\n  - 包内没有 Contents/Frameworks/Sparkle.framework"
feed="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$plist" 2>/dev/null || true)"
case "$feed" in
	*/uGit/appcast.xml) ;;
	'') missing="$missing\n  - Info.plist 没有 SUFeedURL" ;;
	*) missing="$missing\n  - SUFeedURL 是 '$feed'，应指向 https://uozi-apps.oss-cn-shenzhen.aliyuncs.com/uGit/appcast.xml" ;;
esac
key="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$plist" 2>/dev/null || true)"
[ -n "$key" ] || missing="$missing\n  - Info.plist 的 SUPublicEDKey 为空（应为共用公钥 ZkS07iKmIlPCyTcEyY8jFluP/0HKIpy7vCpPZGeeIqI=）"

if [ -n "$missing" ]; then
	printf 'ERROR: 导出的 uGit 缺 Sparkle 配置，不能生成 / 上传 appcast：%b\n' "$missing" >&2
	printf '%s\n' '检查：' \
		'  1. app target 链接了 Sparkle 包（pbxproj，版本与 Makefile 的 SPARKLE_VERSION 一致）；' \
		'  2. uGit/Info.plist 有 SUFeedURL / SUPublicEDKey；' \
		'  3. 重跑 make export-app（export 会给 Sparkle 的 XPC / Autoupdate 重签 Developer ID）。' >&2
	exit 1
fi

echo "Sparkle OK: $feed"
