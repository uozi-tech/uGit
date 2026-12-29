#!/usr/bin/env bash
# 核对导出的 uGit.app 是可公证的 Developer ID 分发签名：
#   - codesign --verify --deep --strict 通过；
#   - 主程序与包内每一份嵌套代码都单独 codesign --verify --strict，并且是 Developer ID Application、
#     同一个 Team、开了 hardened runtime（flags 含 runtime）、带安全时间戳：
#       · 嵌套 bundle：Frameworks / PlugIns / XPCServices / Library / Helpers 等处的 .framework / .xpc / .appex / .app / .bundle；
#       · 所有独立 Mach-O 文件（不只是上面几个目录）：Contents/MacOS 里主程序以外的可执行（ugit-askpass）、
#         Helpers、Frameworks 里的 dylib、framework 里附带的可执行等；
#   - 必须嵌入的 helper（ugit-askpass）确实在包里；
#   - 登录项 uGitBackgroundLauncher 在 Contents/Library/LoginItems 下、bundle id 配套、开了沙盒
#     （scripts/verify-background-launcher.py：SMAppService 拒绝注册不带沙盒的 helper）；
#   - AI 技能与 ugitctl 在 Contents/Resources/Skills/ugit/ 下（技能链接直接指向这里）；
#   - 主程序带共享 AI provider 的 iCloud 容器 / 共享钥匙串组 entitlement，且嵌了描述文件（没有描述文件
#     这两项 entitlement 在 Developer ID 下不生效，app 启动即被拒）；
#   - bundle id 正确，且主程序和嵌套可执行都没带 com.apple.security.get-task-allow（公证会直接拒）。
#
#   scripts/verify-distribution-signing.sh <uGit.app> <TEAM_ID> <BUNDLE_ID>
set -euo pipefail

app="${1:?usage: verify-distribution-signing.sh <app> <TEAM_ID> <BUNDLE_ID>}"
team="${2:?usage: verify-distribution-signing.sh <app> <TEAM_ID> <BUNDLE_ID>}"
bundle_id="${3:?usage: verify-distribution-signing.sh <app> <TEAM_ID> <BUNDLE_ID>}"

test -d "$app" || { echo "ERROR: $app 不存在，先跑 make export-app" >&2; exit 1; }

fail=0
err() { echo "ERROR: $*" >&2; fail=1; }

codesign --verify --deep --strict --verbose=2 "$app"

# 单个代码对象的签名检查。$1 = 路径，$2 = 显示名。
check_code() {
	local path="$1" label="$2" info
	info="$(codesign -dv --verbose=4 "$path" 2>&1)" || { err "$label 读不出签名信息"; return; }
	printf '%s\n' "$info" | grep -q '^Authority=Developer ID Application' \
		|| err "$label 不是 Developer ID Application 签名（$(printf '%s\n' "$info" | grep -m1 '^Authority=' || echo '无 Authority')）"
	printf '%s\n' "$info" | grep -qx "TeamIdentifier=$team" \
		|| err "$label 的 TeamIdentifier 不是 ${team}（$(printf '%s\n' "$info" | grep -m1 '^TeamIdentifier=' || echo '无')）"
	printf '%s\n' "$info" | grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' \
		|| err "$label 没开 hardened runtime"
	printf '%s\n' "$info" | grep -q '^Timestamp=' \
		|| err "$label 没有安全时间戳（公证要求 --timestamp）"
}

check_code "$app" "uGit.app"

identifier="$(codesign -dv "$app" 2>&1 | sed -n 's/^Identifier=//p')"
[ "$identifier" = "$bundle_id" ] || err "主程序 Identifier 是 '$identifier'，应为 '$bundle_id'"

if codesign -d --entitlements - --xml "$app" 2>/dev/null | plutil -extract 'com\.apple\.security\.get-task-allow' raw -o - - 2>/dev/null | grep -qx true; then
	err "主程序带 com.apple.security.get-task-allow=true（调试签名混进来了，公证会拒）"
fi

# 单个嵌套代码对象：单独严格验签 + 签名属性检查。$1 = 路径。
check_nested() {
	local path="$1" label="${1#"$app"/}"
	local output
	output="$(codesign --verify --strict --verbose=2 "$path" 2>&1)" \
		|| err "$label codesign --verify --strict 未通过：$(printf '%s' "$output" | tail -n1)"
	check_code "$path" "$label"
	if [ -f "$path" ] && [[ "$(file -b "$path" 2>/dev/null)" == *Mach-O*executable* ]] \
		&& codesign -d --entitlements - --xml "$path" 2>/dev/null | plutil -extract 'com\.apple\.security\.get-task-allow' raw -o - - 2>/dev/null | grep -qx true; then
		err "$label 带 com.apple.security.get-task-allow=true"
	fi
	nested=$((nested + 1))
}

# 不用 `file | grep -q`：pipefail 下 grep 提前退出会让 file 收到 SIGPIPE，整条管道判成失败。
is_macho() {
	[[ "$(file -b "$1" 2>/dev/null)" == *Mach-O* ]]
}

main_executable="$app/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")"
nested=0

# 纯资源 bundle：SwiftPM 给带资源的包生成的 `<包>_<模块>.bundle`（uAppKit 1.24 起各模块都带文案目录）
# 只有 Info.plist 和资源，没有 CFBundleExecutable。它不是代码，codesign 不单独签它，
# 由主程序的 _CodeSignature/CodeResources 封进去（`codesign --verify --deep --strict` 照样能核到改动）。
# 里面万一混进 Mach-O，下面 2) 会逐个查到。
is_resource_bundle() {
	[[ "$1" == *.bundle ]] || return 1
	! /usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$1/Contents/Info.plist" >/dev/null 2>&1
}

# 1) 嵌套 bundle（不含 app 自己；纯资源 bundle 跳过，见上）。
while IFS= read -r -d '' bundle; do
	is_resource_bundle "$bundle" && continue
	check_nested "$bundle"
done < <(find "$app/Contents" -mindepth 1 -type d \
	\( -name '*.framework' -o -name '*.xpc' -o -name '*.appex' -o -name '*.app' -o -name '*.bundle' \) \
	-print0 2>/dev/null | sort -z)

# 2) 所有独立 Mach-O 文件（-type f 不跟符号链接，framework 的 Versions/Current 不会重复计数）。
#    bundle 的主可执行也逐个查：codesign 对它报告的是所在 bundle 的签名，结果与 1) 一致，多查无害。
while IFS= read -r -d '' item; do
	[ "$item" = "$main_executable" ] && continue
	is_macho "$item" || continue
	check_nested "$item"
done < <(find "$app/Contents" -type f -not -path '*/_CodeSignature/*' -not -name '*.plist' -not -name '*.car' \
	-not -name '*.strings' -not -name '*.stringsdata' -not -name '*.png' -not -name '*.icns' -not -name '*.json' \
	-print0 2>/dev/null | sort -z)

# 3) 必须嵌入的 helper：缺了说明嵌入步骤坏了（git 网络操作拿不到凭据）。
for required in "Contents/MacOS/ugit-askpass"; do
	if [ ! -f "$app/$required" ]; then
		err "$required 不在包里（ugit-askpass 嵌入步骤坏了）"
	elif ! is_macho "$app/$required"; then
		err "$required 不是 Mach-O"
	fi
done

# 4) 登录项：SMAppService.loginItem 只认 Contents/Library/LoginItems 下、签名完好、开了沙盒的 helper。
launcher_name="uGitBackgroundLauncher"
launcher="$app/Contents/Library/LoginItems/$launcher_name.app"
if [ ! -d "$launcher" ]; then
	err "Contents/Library/LoginItems/$launcher_name.app 不在包里（Embed Background Login Item 步骤坏了）"
else
	launcher_id="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$launcher/Contents/Info.plist" 2>/dev/null || true)"
	[ "$launcher_id" = "$bundle_id.BackgroundLauncher" ] \
		|| err "登录项 bundle id 是 '$launcher_id'，应为 '$bundle_id.BackgroundLauncher'（app 里 BackgroundServiceSettings 按它注册）"
	python3 "$(dirname "$0")/verify-background-launcher.py" "$app" "$launcher_name" || err "登录项校验未通过"
fi

# 5) AI 技能与命令行客户端（~/.<tool>/skills/ugit 链接到这里）。
skill_dir="$app/Contents/Resources/Skills/ugit"
[ -f "$skill_dir/SKILL.md" ] || err "Contents/Resources/Skills/ugit/SKILL.md 不在包里（Copy ugitctl CLI and Skills 步骤坏了）"
[ -x "$skill_dir/bin/ugitctl" ] || err "Contents/Resources/Skills/ugit/bin/ugitctl 不在包里或不可执行"

# 6) 共享 AI provider 的 entitlement + 描述文件。
entitlements="$(codesign -d --entitlements - --xml "$app" 2>/dev/null || true)"
if ! printf '%s' "$entitlements" | plutil -extract 'com\.apple\.developer\.icloud-container-identifiers' xml1 -o - - 2>/dev/null | grep -q 'iCloud.com.uozi.shared'; then
	err "主程序没签进 iCloud 容器 iCloud.com.uozi.shared（共享 AI provider 只能存本机）"
fi
if ! printf '%s' "$entitlements" | plutil -extract 'keychain-access-groups' xml1 -o - - 2>/dev/null | grep -q "$team.com.uozi.shared"; then
	err "主程序没签进共享钥匙串组 $team.com.uozi.shared"
fi
[ -f "$app/Contents/embedded.provisionprofile" ] \
	|| err "Contents/embedded.provisionprofile 不在包里：iCloud / 钥匙串组 entitlement 需要 Developer ID 描述文件"

if [ "$fail" -ne 0 ]; then
	cat >&2 <<EOF

发版签名不合格。发版产物由 archive + export(developer-id) 自动签名产生，需要：
  - Xcode 已登录能访问 TEAM_ID=$team 的 Apple ID；
  - 登录钥匙串里有该 Team 的「Developer ID Application」证书（security find-identity -v -p codesigning）。
修好后重跑 make export-app。不要用 ad-hoc 或开发证书绕过。
EOF
	exit 1
fi

echo "Distribution signing OK: Developer ID Application / Team $team / hardened runtime / timestamp（嵌套代码 $nested 个）"
