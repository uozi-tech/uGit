SHELL := /bin/sh

APP_NAME := uGit
PROJECT := uGit.xcodeproj
SCHEME := uGit
CONFIGURATION ?= Debug
TEST_CONFIGURATION ?= Debug
DESTINATION ?= platform=macOS,arch=arm64

BUILD_DIR := build
DERIVED_DATA := $(BUILD_DIR)/DerivedData
GITKIT_DIR := Packages/GitKit

# 日常构建 / 测试不签名，不需要证书和描述文件。发版签名走下面「发版」一节的 archive / export 流程。
NO_SIGNING := CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY=-

XCODEBUILD := xcodebuild \
	-project "$(PROJECT)" \
	-scheme "$(SCHEME)" \
	-destination "$(DESTINATION)" \
	-derivedDataPath "$(DERIVED_DATA)"

.PHONY: help list print-version build cloudkit-schema test test-gitkit test-graphkit test-hostingkit test-commitmessagekit test-app clean \
	sync-strings sync-strings-build check-strings test-sync-strings promo promo-frames promo-video gallery gallery-diff

help:
	@printf '%s\n' 'uGit 常用命令：'
	@printf '%s\n' ''
	@printf '%s\n' '  make build          构建 App（默认 Debug，不签名；CONFIGURATION=Release 构建 Release）'
	@printf '%s\n' '  make test           跑全部测试：本地包（swift test）+ App（xcodebuild test）'
	@printf '%s\n' '  make test-gitkit    只跑 GitKit 包的测试'
	@printf '%s\n' '  make test-app       只跑 uGitTests'
	@printf '%s\n' '  make test-graphkit / test-hostingkit  只跑 GitGraphKit / HostingKit 包的测试'
	@printf '%s\n' '  make sync-strings   构建后把代码里的文案合进 uGit/Localizable.xcstrings'
	@printf '%s\n' '  make check-strings  同上但只核不写：目录落后于代码时非零退出（发版前自检）'
	@printf '%s\n' '  make print-version  打印 MARKETING_VERSION'
	@printf '%s\n' '  make clean          删除 build/ 与 GitKit 的 .build/'
	@printf '%s\n' '  make gallery [GALLERY_FILTER=子串]  界面画廊：每个界面 / 状态浅深各一张 → build/ui-gallery/latest/index.html'
	@printf '%s\n' '  make gallery-diff GALLERY_BEFORE=目录  对比两次出图，只列变了的界面'
	@printf '%s\n' '  make promo          宣传片：渲染真实界面帧 + 合成 30 秒 MP4（深 / 浅色），输出 build/promo/，见 docs/promo.md'
	@printf '%s\n' ''
	@printf '%s\n' '发版（产物都在 build/release/，见 .claude/skills/release/SKILL.md）：'
	@printf '%s\n' ''
	@printf '%s\n' '  make print-build                       打印 build 号（原生版提交数，排除 Electron 历史）'
	@printf '%s\n' '  make set-version VERSION=x.y.z         设定语义版本（只改 Config/Version.xcconfig）'
	@printf '%s\n' '  make bump-patch|bump-minor|bump-major  递增语义版本'
	@printf '%s\n' '  make archive                           Release archive（自动签名，arm64）'
	@printf '%s\n' '  make export-app                        从 archive 导出 Developer ID 签名的 uGit.app'
	@printf '%s\n' '  make dmg                               archive + export + 打包签名 DMG'
	@printf '%s\n' '  make verify-distribution-signing       核对导出 app 的 Developer ID / Team / hardened runtime / 时间戳'
	@printf '%s\n' '  make verify                            codesign + Gatekeeper 评估'
	@printf '%s\n' '  make notarize / staple                 公证 DMG / 装订票据（NOTARY_PROFILE 钥匙串配置）'
	@printf '%s\n' '  make release                           clean-release → dmg → 验签 → 公证 → 装订'
	@printf '%s\n' '  make sparkle-tools / sparkle-keys      下载 Sparkle CLI / 查看共用 EdDSA 密钥的公钥'
	@printf '%s\n' '  make appcast / publish                 生成 appcast（钥匙串私钥签名）/ 上传 OSS（需 .env）'
	@printf '%s\n' '  make notify                            企业微信发版通知（需 .env）'
	@printf '%s\n' '  make distribute                        release + appcast + publish + notify'
	@printf '%s\n' '  make cloudkit-schema                   一次性：把共享 provider 的 CloudKit schema 建到 Development（Q12）'
	@printf '%s\n' '  make dry-run                           真实产出签名 DMG 并验签；公证 / 上传 / 通知只打印不执行'
	@printf '%s\n' '  make tag                               手动打 v<VERSION> 标签（兜底，正常由 release skill 打）'

list:
	xcodebuild -list -project "$(PROJECT)"

# 版本号唯一真值源是 Config/Version.xcconfig，只用 set-version / bump-* 改，不要手改。
print-version:
	@scripts/bump-version.sh print

build:
	$(XCODEBUILD) -configuration "$(CONFIGURATION)" $(NO_SIGNING) build

# 一次性：把共享 provider store 的 CloudKit schema 建到 Development 环境（计划 §9 Q12），之后到 CloudKit Console
# 把 Development 部署到 Production。用 Apple Development 签名的 Debug 构建，entitlement 换成 Development 环境，
# 带 -UGitInitializeCloudKitSchema 直接跑可执行文件（不起界面、不碰真实 store）。需要本机已登录 iCloud。
CLOUDKIT_SCHEMA_DIR := $(BUILD_DIR)/cloudkit-schema
CLOUDKIT_SCHEMA_ENTITLEMENTS := $(CLOUDKIT_SCHEMA_DIR)/uGit-$(CLOUDKIT_ENV).entitlements
# CLOUDKIT_ENV=Production CLOUDKIT_ACTION=-UGitDiagnoseCloudKit 可以只对 Production 跑诊断（不建 schema）。
CLOUDKIT_ENV ?= Development
CLOUDKIT_ACTION ?= -UGitInitializeCloudKitSchema
cloudkit-schema:
	mkdir -p "$(CLOUDKIT_SCHEMA_DIR)"
	cp uGit/uGit.entitlements "$(CLOUDKIT_SCHEMA_ENTITLEMENTS)"
	/usr/libexec/PlistBuddy -c 'Set :com.apple.developer.icloud-container-environment $(CLOUDKIT_ENV)' "$(CLOUDKIT_SCHEMA_ENTITLEMENTS)"
	xcodebuild -project "$(PROJECT)" -scheme "$(SCHEME)" -configuration Debug -destination "$(DESTINATION)" \
		-derivedDataPath "$(CLOUDKIT_SCHEMA_DIR)/DerivedData-$(CLOUDKIT_ENV)" -allowProvisioningUpdates \
		CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=B4MSBHVSCA CODE_SIGN_IDENTITY="Apple Development" \
		CODE_SIGN_ENTITLEMENTS="$(abspath $(CLOUDKIT_SCHEMA_ENTITLEMENTS))" build
	codesign -d --entitlements - --xml "$(CLOUDKIT_SCHEMA_DIR)/DerivedData-$(CLOUDKIT_ENV)/Build/Products/Debug/uGit.app" | plutil -p - | grep -q '"$(CLOUDKIT_ENV)"'
	"$(CLOUDKIT_SCHEMA_DIR)/DerivedData-$(CLOUDKIT_ENV)/Build/Products/Debug/uGit.app/Contents/MacOS/uGit" $(CLOUDKIT_ACTION)

test: test-gitkit test-graphkit test-hostingkit test-commitmessagekit test-app

test-gitkit:
	cd "$(GITKIT_DIR)" && swift test

test-graphkit:
	cd Packages/GitGraphKit && swift test

test-hostingkit:
	cd Packages/HostingKit && swift test
	@# CI 批量查询的 TaskGroup 只在 -O 下被误编译（1.0.0 build 270 崩溃），Debug 测不出来，Release 再跑一遍这组。
	cd Packages/HostingKit && swift test -c release -Xswiftc -enable-testing --filter CommitStatusFanOutTests

test-commitmessagekit:
	cd Packages/CommitMessageKit && swift test

test-app:
	$(XCODEBUILD) -configuration "$(TEST_CONFIGURATION)" $(NO_SIGNING) test

clean:
	rm -rf "$(BUILD_DIR)" "$(GITKIT_DIR)/.build"

# 文案目录（U26，照 uTerm）：编译器按 SWIFT_EMIT_LOC_STRINGS 给每个源文件吐 .stringsdata，Xcode 的 IDE 在构建后
# 把它们合进 .xcstrings——这一步 xcodebuild 不做、xcstringstool sync 会删光未翻译的键，所以用
# scripts/sync-strings.swift 自己合（格式逐字节对齐 Xcode，自测 scripts/sync-strings.test.sh）。
# 和别的分支合并后目录冲突时，取任一边再跑一次 make sync-strings 即可。
STRINGS_CATALOG := uGit/Localizable.xcstrings
SYNC_STRINGS_TOOL := $(BUILD_DIR)/tools/sync-strings
STRINGSDATA_DIR := $(DERIVED_DATA)/Build/Intermediates.noindex/uGit.build/$(TEST_CONFIGURATION)/uGit.build/Objects-normal

$(SYNC_STRINGS_TOOL): scripts/sync-strings.swift
	mkdir -p "$(dir $@)"
	swiftc -O -o "$@" "$<"

sync-strings-build:
	$(XCODEBUILD) -configuration "$(TEST_CONFIGURATION)" $(NO_SIGNING) build -quiet

sync-strings: sync-strings-build $(SYNC_STRINGS_TOOL)
	"$(SYNC_STRINGS_TOOL)" --catalog "$(STRINGS_CATALOG)" --stringsdata-dir "$(STRINGSDATA_DIR)"

# 只核不写：目录落后于代码时非零退出（给发版前自检用）。
check-strings: sync-strings-build $(SYNC_STRINGS_TOOL)
	"$(SYNC_STRINGS_TOOL)" --catalog "$(STRINGS_CATALOG)" --check --stringsdata-dir "$(STRINGSDATA_DIR)"

test-sync-strings:
	bash scripts/sync-strings.test.sh

# 界面画廊（docs/ui-catalog.md，照 uTable）：uGitTests/Support/UICatalog 的每条记录浅 / 深各一张 PNG + manifest.json，
# 再拼成 index.html。演示仓库由 scripts/ui-gallery/make-workspace.sh 生成在假家目录（宿主的 CFFIXED_USER_HOME）。
# 只在这里跑，不进 make test。改动前后对比：先 `cp -R build/ui-gallery/latest build/ui-gallery/before`，改完再
# `make gallery && make gallery-diff GALLERY_BEFORE=build/ui-gallery/before`。
GALLERY_DIR ?= $(BUILD_DIR)/ui-gallery/latest
# 假家目录：不能经过软链（/tmp → /private/tmp 会让 git 报的路径和 NSHomeDirectory 对不上、缩写不成 ~），也别带本机用户名。
GALLERY_HOME ?= /Users/Shared/ugit-gallery-home
GALLERY_FILTER ?=

gallery:
	rm -rf "$(GALLERY_DIR)" && mkdir -p "$(GALLERY_DIR)"
	$(XCODEBUILD) -configuration "$(TEST_CONFIGURATION)" $(NO_SIGNING) build-for-testing -quiet
	scripts/ui-gallery/make-workspace.sh "$(GALLERY_HOME)"
	TEST_RUNNER_UI_GALLERY_OUT="$(abspath $(GALLERY_DIR))" TEST_RUNNER_UI_GALLERY_HOME="$(GALLERY_HOME)" \
	TEST_RUNNER_CFFIXED_USER_HOME="$(GALLERY_HOME)" TEST_RUNNER_UI_GALLERY_FILTER="$(GALLERY_FILTER)" \
	$(XCODEBUILD) -configuration "$(TEST_CONFIGURATION)" $(NO_SIGNING) test-without-building \
		-only-testing:uGitTests/UICatalogSnapshot \
		| grep -E '\[ui-gallery\]|error:|✘|Issue' || true
	python3 scripts/ui-gallery/ui-gallery.py build "$(GALLERY_DIR)"

gallery-diff:
	@[ -n "$(GALLERY_BEFORE)" ] || { echo 'Usage: make gallery-diff GALLERY_BEFORE=build/ui-gallery/before' >&2; exit 1; }
	python3 scripts/ui-gallery/ui-gallery.py diff "$(GALLERY_BEFORE)" "$(GALLERY_DIR)"

# 宣传片（docs/promo.md）：演示仓库生成在 /tmp 的假家目录 → 测试宿主里渲染真实界面 PNG（PromoRender，默认跳过，
# 这里设 PROMO_OUT 才跑）→ Swift/AVFoundation 合成 MP4。PROMO_APPEARANCES 选外观（默认 dark light）。
PROMO_APPEARANCES ?= dark light

promo: promo-frames promo-video

promo-frames:
	scripts/promo/render-frames.sh $(PROMO_APPEARANCES)

promo-video:
	scripts/promo/make-video.sh $(PROMO_APPEARANCES)


# ===========================================================================
# 发版（照搬 ../uTable/Makefile，按 uGit 的情况裁剪）
#
# - uGit 不开沙盒、没有 iCloud / keychain-group 之类需要描述文件的 entitlement，archive + export
#   (method=developer-id，自动签名 + -allowProvisioningUpdates) 就能拿到 Developer ID 签名、hardened
#   runtime、带安全时间戳的可公证产物。需要 Xcode 登录能访问 TEAM_ID 的 Apple ID，且登录钥匙串里有
#   该 Team 的「Developer ID Application」证书。
# - 发版产物全放在 build/release/（与 uTable 的 build/ 平铺不同）：make release 只清这一层，不动
#   make build / test 用的 build/DerivedData，日常开发和发版互不干扰。
# - 版本号：MARKETING_VERSION 只在 Config/Version.xcconfig，用 set-version / bump-* 改；build 号
#   (CFBundleVersion) 由工程里的「Set Build Number」Run Script 在构建时写成原生版的提交数（git rev-list --count HEAD ^<Electron 最后一个提交>），
#   下面 BUILD_NUMBER 用同一算法，DMG 文件名与 appcast 的 sparkle:version 都靠它对齐。
# - Sparkle 2 已接进 App（M7 / Q14：app target 钉死 SPARKLE_VERSION、Info.plist 的 SUFeedURL / SUPublicEDKey）。
#   appcast / publish 仍先过 scripts/require-sparkle.sh，导出产物缺了 Sparkle 就报错停下，不会把不能自动更新的版本推上 OSS。
# ===========================================================================

RELEASE_CONFIGURATION := Release
BUNDLE_ID := com.uozi.uGit
# macOS 只发 arm64（同 uTable）。uTable 写在 project 级 "ARCHS[sdk=macosx*]" = arm64；uGit 的 pbxproj
# 还没这项，先由 archive 的命令行传入（作用于所有 target 与 SwiftPM 依赖）。
RELEASE_ARCHS ?= arm64

TEAM_ID ?= B4MSBHVSCA
NOTARY_PROFILE ?= AC_PASSWORD

# 发布 archive 默认钉在 Package.resolved 上、不联网刷新依赖（同 uTable / uTerm：uAppKit 的清单用 git@github.com:
# 引用 swift-nio / swift-log，与 https 形式同名异址，Xcode 的 SwiftPM 在「Updating from …」阶段可能互锁挂死）。
# 想照常联网解析依赖就传空值：make release PACKAGE_ARGS=
PACKAGE_ARGS ?= -disableAutomaticPackageResolution -skipPackageUpdates

RELEASE_DIR := $(BUILD_DIR)/release
RELEASE_DERIVED_DATA := $(RELEASE_DIR)/DerivedData
ARCHIVE_PATH := $(RELEASE_DIR)/$(APP_NAME).xcarchive
ARCHIVED_APP := $(ARCHIVE_PATH)/Products/Applications/$(APP_NAME).app
EXPORT_DIR := $(RELEASE_DIR)/export
EXPORT_APP := $(EXPORT_DIR)/$(APP_NAME).app
# 受跟踪的导出选项（teamID 写死 B4MSBHVSCA，改 TEAM_ID 时一起改）。
EXPORT_OPTIONS := Config/ExportOptions.plist

DMG_PATH := $(RELEASE_DIR)/$(APP_NAME).dmg
DMG_RW := $(RELEASE_DIR)/rw.dmg
DMG_BG := $(RELEASE_DIR)/dmg-background@2x.png
DMG_MOUNT := /Volumes/$(APP_NAME)
NOTARY_RESULT := $(RELEASE_DIR)/notary-result.json

# Sparkle CLI 放在 build/ 下而不是 build/release/，clean-release 不会删掉重下。
# 与 app target 的 Sparkle 包同一版本（pbxproj 里 exactVersion；SourceGuardTests 核对两处一致），升级时一起改。
SPARKLE_VERSION ?= 2.9.6
SPARKLE_TARBALL := Sparkle-$(SPARKLE_VERSION).tar.xz
SPARKLE_URL := https://github.com/sparkle-project/Sparkle/releases/download/$(SPARKLE_VERSION)/$(SPARKLE_TARBALL)
SPARKLE_DIR := $(BUILD_DIR)/sparkle-tools
SPARKLE_BIN := $(SPARKLE_DIR)/bin
GENERATE_KEYS := $(SPARKLE_BIN)/generate_keys
GENERATE_APPCAST := $(SPARKLE_BIN)/generate_appcast
APPCAST_DIR := $(RELEASE_DIR)/appcast
ENV_FILE ?= .env

# 唯一真值源：从 xcconfig 读 MARKETING_VERSION；允许命令行 VERSION= 覆盖（set-version 用）。
VERSION ?= $(shell scripts/bump-version.sh print)
# build 号：与「Set Build Number」Run Script 同一算法——原生版的提交数，排除 Electron 版历史（还没有提交时为 1）。
ELECTRON_LAST_COMMIT := de8d0ab6bd026797c890b92b2f85cad45ea22c6a
BUILD_NUMBER ?= $(shell git rev-list --count HEAD ^$(ELECTRON_LAST_COMMIT) 2>/dev/null || echo 1)
APPCAST_DMG_NAME := $(APP_NAME)-$(VERSION)-$(BUILD_NUMBER).dmg
APPCAST_RELEASE_NOTES_NAME := $(APP_NAME)-$(VERSION)-$(BUILD_NUMBER).html
LEGACY_RELEASE_NOTES_NAME := $(APP_NAME)-$(VERSION).html

.PHONY: print-build set-version bump-patch bump-minor bump-major \
	clean-release archive export-app dmg-background dmg verify verify-distribution-signing \
	notarize staple release tag sparkle-tools sparkle-keys require-sparkle appcast publish notify \
	distribute dry-run

print-build:
	@echo $(BUILD_NUMBER)

set-version:
	@[ "$(origin VERSION)" = "command line" ] || { echo 'Usage: make set-version VERSION=x.y.z' >&2; exit 1; }
	@scripts/bump-version.sh set "$(VERSION)"

bump-patch:
	@scripts/bump-version.sh patch

bump-minor:
	@scripts/bump-version.sh minor

bump-major:
	@scripts/bump-version.sh major

clean-release:
	rm -rf "$(RELEASE_DIR)"

# Release archive，自动签名（开发证书）；Developer ID 重签在 export-app。分两步是为了 export 失败时不用重编。
archive:
	rm -rf "$(ARCHIVE_PATH)"
	xcodebuild archive \
		-project "$(PROJECT)" \
		-scheme "$(SCHEME)" \
		-configuration "$(RELEASE_CONFIGURATION)" \
		-destination "generic/platform=macOS" \
		-archivePath "$(ARCHIVE_PATH)" \
		-derivedDataPath "$(RELEASE_DERIVED_DATA)" \
		$(PACKAGE_ARGS) \
		-allowProvisioningUpdates \
		ARCHS="$(RELEASE_ARCHS)" \
		ONLY_ACTIVE_ARCH=NO \
		CODE_SIGN_STYLE=Automatic \
		DEVELOPMENT_TEAM=$(TEAM_ID) \
		ENABLE_HARDENED_RUNTIME=YES
	test -d "$(ARCHIVED_APP)"

# 导出 Developer ID 签名、hardened runtime、带时间戳的 app。先瘦掉 Sparkle 的 x86_64
#（改了 archive 里的二进制，必须在 -exportArchive 之前；export 会重签全部嵌套代码）。
export-app: archive
	rm -rf "$(EXPORT_DIR)"
	@if [ -d "$(ARCHIVED_APP)/Contents/Frameworks/Sparkle.framework" ]; then \
		scripts/thin-sparkle.sh "$(ARCHIVED_APP)"; \
	fi
	xcodebuild -exportArchive \
		-archivePath "$(ARCHIVE_PATH)" \
		-exportPath "$(EXPORT_DIR)" \
		-exportOptionsPlist "$(EXPORT_OPTIONS)" \
		-allowProvisioningUpdates
	test -d "$(EXPORT_APP)"
	@printf '%s\n' "Exported Developer ID app: $(EXPORT_APP)"

dmg-background:
	mkdir -p "$(RELEASE_DIR)"
	python3 scripts/generate-dmg-background.py "$(DMG_BG)"

# 布局同 uTable：Finder 写 .DS_Store（需要允许终端控制 Finder）、卷图标、ULMO 压缩，最后给 DMG 本身
# 签 Developer ID（带时间戳），公证 / Gatekeeper 评估的是这份签名。
dmg: export-app dmg-background
	test -d "$(EXPORT_APP)"
	rm -f "$(DMG_PATH)" "$(DMG_RW)"
	hdiutil detach "$(DMG_MOUNT)" 2>/dev/null || true
	hdiutil create -size 200m -fs HFS+ -volname "$(APP_NAME)" "$(DMG_RW)"
	hdiutil attach "$(DMG_RW)" -noautoopen -mountpoint "$(DMG_MOUNT)"
	cp -R "$(EXPORT_APP)" "$(DMG_MOUNT)/"
	ln -s /Applications "$(DMG_MOUNT)/Applications"
	mkdir -p "$(DMG_MOUNT)/.background"
	cp "$(DMG_BG)" "$(DMG_MOUNT)/.background/"
	osascript scripts/dmg-window.applescript "$(APP_NAME)" || { hdiutil detach "$(DMG_MOUNT)"; exit 1; }
	@icns="$(EXPORT_APP)/Contents/Resources/AppIcon.icns"; \
	if [ -f "$$icns" ]; then \
		swift scripts/set-volume-icon.swift "$$icns" "$(DMG_MOUNT)"; \
	else \
		printf '%s\n' "WARNING: $$icns 不存在（AppIcon 还没放图），DMG 不设卷图标。"; \
	fi
	sync
	hdiutil detach "$(DMG_MOUNT)"
	# ULMO（LZMA）比 UDZO（zlib）小约三成；macOS 10.15 起都能挂载。
	hdiutil convert "$(DMG_RW)" -format ULMO -o "$(DMG_PATH)"
	rm -f "$(DMG_RW)"
	@identity=$$(security find-identity -v -p codesigning | grep 'Developer ID Application' | grep "($(TEAM_ID))" | head -n1 | awk '{print $$2}'); \
	[ -n "$$identity" ] || { printf '%s\n' "ERROR: 钥匙串里没有 Team $(TEAM_ID) 的 Developer ID Application 证书，不能签 DMG。" >&2; exit 1; }; \
	codesign --force --sign "$$identity" --timestamp "$(DMG_PATH)"
	codesign --verify --verbose=2 "$(DMG_PATH)"
	@printf '%s\n' "Created DMG: $(DMG_PATH)"

verify:
	test -d "$(EXPORT_APP)"
	codesign --verify --deep --strict --verbose=2 "$(EXPORT_APP)"
	@spctl --assess --type execute --verbose "$(EXPORT_APP)" 2>&1 || \
		printf '%s\n' 'Gatekeeper 拒绝了 app（公证 + 装订之前对未公证的 Developer ID 产物这是预期的）。'
	@if [ -f "$(DMG_PATH)" ]; then \
		spctl --assess --type install --verbose "$(DMG_PATH)" 2>&1 || \
		printf '%s\n' 'DMG 的 Gatekeeper 评估未通过（公证 + 装订之前是预期的）。'; \
	fi

# 发版签名的真正门：导出 app 及全部嵌套代码（嵌套 bundle + 每个 Mach-O，含 Contents/MacOS/ugit-askpass
# 与登录项 uGitBackgroundLauncher）都单独 --verify --strict 通过，且是 Developer ID / 本 Team / hardened
# runtime / 时间戳；登录项开了沙盒；技能与 ugitctl 在包里；共享 AI provider 的 entitlement 与描述文件齐全。
verify-distribution-signing:
	scripts/verify-distribution-signing.sh "$(EXPORT_APP)" "$(TEAM_ID)" "$(BUNDLE_ID)"

notarize: verify-distribution-signing
	@if [ -z "$(NOTARY_PROFILE)" ]; then printf '%s\n' 'ERROR: NOTARY_PROFILE is required.'; exit 1; fi
	test -f "$(DMG_PATH)"
	xcrun notarytool submit "$(DMG_PATH)" \
		--keychain-profile "$(NOTARY_PROFILE)" \
		--wait \
		--output-format json > "$(NOTARY_RESULT)"
	@python3 -c 'import json, sys; data=json.load(open(sys.argv[1])); status=data.get("status"); sid=data.get("id"); print(f"Notary status: {status}"); print(f"Submission ID: {sid}") if sid else None; sys.exit(0 if status == "Accepted" else 1)' "$(NOTARY_RESULT)"

staple:
	test -f "$(DMG_PATH)"
	xcrun stapler staple "$(DMG_PATH)"
	xcrun stapler validate "$(DMG_PATH)"

# 手动兜底。正常发版由 release skill 在 release commit 之后打注释 tag 并推送。
tag:
	@v="$(VERSION)"; \
	if git rev-parse "v$$v" >/dev/null 2>&1; then \
		printf '%s\n' "Tag v$$v already exists, skipping."; \
	else \
		git tag -m "release v$$v" "v$$v"; \
		printf '%s\n' "Created tag v$$v. Push with: git push origin v$$v"; \
	fi

release: check-strings clean-release dmg verify-distribution-signing verify notarize staple

sparkle-tools:
	@if [ -x "$(GENERATE_APPCAST)" ]; then \
		printf '%s\n' "Sparkle tools already present: $(SPARKLE_DIR)"; \
	else \
		printf '%s\n' "Downloading Sparkle $(SPARKLE_VERSION)..."; \
		mkdir -p "$(SPARKLE_DIR)"; \
		curl -fL "$(SPARKLE_URL)" -o "$(BUILD_DIR)/$(SPARKLE_TARBALL)"; \
		tar -xJf "$(BUILD_DIR)/$(SPARKLE_TARBALL)" -C "$(SPARKLE_DIR)"; \
		rm -f "$(BUILD_DIR)/$(SPARKLE_TARBALL)"; \
		test -x "$(GENERATE_APPCAST)" || { printf '%s\n' 'ERROR: generate_appcast not found.'; exit 1; }; \
		printf '%s\n' "Sparkle tools installed: $(SPARKLE_BIN)"; \
	fi

# EdDSA 密钥与 uTable / uTerm / uService 共用（Q14 已定）：私钥在登录钥匙串的默认 account，公钥
# ZkS07iKmIlPCyTcEyY8jFluP/0HKIpy7vCpPZGeeIqI= 已写进 uGit/Info.plist 的 SUPublicEDKey。钥匙串里已有私钥时
# generate_keys 只打印对应公钥、不会覆盖——这里只用来核对，**不要另生成新密钥**（老版本只认这把公钥）。
sparkle-keys: sparkle-tools
	@printf '%s\n' 'Sparkle EdDSA 密钥（与 uTable / uTerm / uService 共用）：私钥在登录钥匙串，下面打印的公钥应等于 uGit/Info.plist 的 SUPublicEDKey。'
	"$(GENERATE_KEYS)"

require-sparkle:
	scripts/require-sparkle.sh "$(EXPORT_APP)"

appcast: require-sparkle sparkle-tools
	@if [ ! -f "$(ENV_FILE)" ]; then printf '%s\n' 'ERROR: .env not found. Copy .env.example to .env.'; exit 1; fi
	test -f "$(DMG_PATH)"
	mkdir -p "$(APPCAST_DIR)"
	rm -f "$(APPCAST_DIR)"/*.dmg "$(APPCAST_DIR)/appcast.xml"
	cp "$(DMG_PATH)" "$(APPCAST_DIR)/$(APPCAST_DMG_NAME)"
	@if [ -f "$(APPCAST_DIR)/$(LEGACY_RELEASE_NOTES_NAME)" ]; then \
		cp "$(APPCAST_DIR)/$(LEGACY_RELEASE_NOTES_NAME)" "$(APPCAST_DIR)/$(APPCAST_RELEASE_NOTES_NAME)"; \
	fi
	@set -a; . "./$(ENV_FILE)"; set +a; \
	prefix="$${OSS_PREFIX:-uGit}"; prefix="$${prefix#/}"; prefix="$${prefix%/}"; \
	endpoint="$${OSS_ENDPOINT#https://}"; endpoint="$${endpoint#http://}"; \
	"$(GENERATE_APPCAST)" "$(APPCAST_DIR)/" \
		--download-url-prefix "https://$$OSS_BUCKET.$$endpoint/$$prefix/"
	@printf '%s\n' "Generated appcast: $(APPCAST_DIR)/appcast.xml"

publish: require-sparkle
	APPCAST_DIR="$(abspath $(APPCAST_DIR))" ENV_FILE="$(abspath $(ENV_FILE))" scripts/upload-oss.sh

notify:
	@if [ ! -f "$(ENV_FILE)" ]; then printf '%s\n' 'ERROR: .env not found. Copy .env.example to .env.'; exit 1; fi
	@set -a; . "./$(ENV_FILE)"; set +a; \
	prefix="$${OSS_PREFIX:-uGit}"; prefix="$${prefix#/}"; prefix="$${prefix%/}"; \
	endpoint="$${OSS_ENDPOINT#https://}"; endpoint="$${endpoint#http://}"; \
	scripts/notify-wecom.sh \
		--version "$(VERSION)" \
		--build "$(BUILD_NUMBER)" \
		--url "https://$$OSS_BUCKET.$$endpoint/$$prefix/$(APPCAST_DMG_NAME)"

distribute: release appcast publish notify

# M0 验收：真实走 archive → export → 签名 DMG → 验签（会联系 Apple 拿描述文件 / 时间戳，但不公证、
# 不上传、不通知）；之后的 notarize / staple / appcast / publish / notify 只用 make -n 打印命令，
# OSS 上传用 .env.example 的占位值走 upload-oss.sh --dry-run。
dry-run: clean-release dmg verify-distribution-signing verify
	@printf '\n%s\n' '== 以下步骤只打印、不执行 =='
	$(MAKE) -n notarize staple
	$(MAKE) -n ENV_FILE=.env.example sparkle-tools appcast publish notify
	ENV_FILE=.env.example scripts/upload-oss.sh --dry-run
	@printf '\n%s\n' "dry-run 完成：$(DMG_PATH)（版本 $(VERSION)，build $(BUILD_NUMBER)；未公证）"

# TODO(D9) check-strings：校验 Localizable.xcstrings（无缺译 / 无陈旧键），发版前跑。
