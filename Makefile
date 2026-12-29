SHELL := /bin/sh
.DEFAULT_GOAL := help

NODE ?= node
SWIFT ?= swift
XCODEBUILD ?= xcodebuild
FILTER ?=
TSAN_FILTER ?= DeviceCoreTests
TSAN_SCRATCH_PATH ?= Packages/FlynKit/.build-tsan
SWIFT_TEST_BUILD_SYSTEM_FLAG := $(shell $(SWIFT) test --help 2>/dev/null | grep -q "default: swiftbuild" && printf '%s' "--build-system native" || true)

.PHONY: help check check-prototype check-docs test-flynkit test-flynkit-tsan build-native check-native

help:
	@printf '%s\n' \
		'Flyn 统一本地与 CI 检查入口（全程离线，不连接真机、不唤起桌面窗口）' \
		'' \
		'用法:' \
		'  make check              运行全部离线检查（原型校验 + 文档链接 + FlynKit 单测 + 原生无签名构建，对齐 CI）' \
		'  make check-prototype    校验离线原型单文件构建一致性（支持传入 FLYN_HEADLESS_SHELL 运行离屏 QA）' \
		'  make check-docs         校验根目录与 docs/ 下全部本地 Markdown 相对链接' \
		'  make test-flynkit       运行 FlynKit 全部 Swift 6 离线单元测试（支持 FILTER=<测试名> 过滤）' \
		'  make test-flynkit-tsan  在 ThreadSanitizer 下运行 FlynKit 离线并发单测（默认 DeviceCoreTests，支持 FILTER=<测试名> 或 TSAN_FILTER= 跑全量）' \
		'  make build-native       无签名构建 macOS 原生 App（Debug / arm64）' \
		'  make check-native       运行原生 CI 全部步骤（test-flynkit + build-native）'

check: check-prototype check-docs test-flynkit build-native

check-prototype:
	$(NODE) scripts/check-prototype.cjs --prototype-only

check-docs:
	$(NODE) scripts/check-docs.cjs

test-flynkit:
	env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
		-u FLYN_LIVE_DESKTOP_METAL_VALIDATION -u FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE \
		-u FLYN_LIVE_ANDROID_CONTROL_AUTHORIZED -u FLYN_LIVE_ANDROID_TEST_PAGE_COLLECTOR -u FLYN_LIVE_ANDROID_TARGET_FINGERPRINT -u FLYN_LIVE_ANDROID_RUN_FULL_SUITE \
		FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
		FLYN_LIVE_DESKTOP_METAL_VALIDATION=0 FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE=0 \
		$(SWIFT) test --package-path Packages/FlynKit $(SWIFT_TEST_BUILD_SYSTEM_FLAG) $(if $(FILTER),--filter "$(FILTER)",)

test-flynkit-tsan:
	$(eval _ACTIVE_TSAN_FILTER := $(if $(FILTER),$(FILTER),$(TSAN_FILTER)))
	env -u FLYN_LIVE_ANDROID_SMOKE -u FLYN_LIVE_IPHONE_SMOKE \
		-u FLYN_LIVE_DESKTOP_METAL_VALIDATION -u FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE \
		-u FLYN_LIVE_ANDROID_CONTROL_AUTHORIZED -u FLYN_LIVE_ANDROID_TEST_PAGE_COLLECTOR -u FLYN_LIVE_ANDROID_TARGET_FINGERPRINT -u FLYN_LIVE_ANDROID_RUN_FULL_SUITE \
		FLYN_LIVE_ANDROID_SMOKE=0 FLYN_LIVE_IPHONE_SMOKE=0 \
		FLYN_LIVE_DESKTOP_METAL_VALIDATION=0 FLYN_LIVE_ANDROID_FORMAL_ACCEPTANCE=0 \
		$(SWIFT) test --package-path Packages/FlynKit $(SWIFT_TEST_BUILD_SYSTEM_FLAG) --scratch-path "$(TSAN_SCRATCH_PATH)" --sanitize=thread $(if $(_ACTIVE_TSAN_FILTER),--filter "$(_ACTIVE_TSAN_FILTER)",)

build-native:
	$(XCODEBUILD) \
		-project Flyn.xcodeproj \
		-scheme Flyn \
		-configuration Debug \
		-destination 'platform=macOS,arch=arm64' \
		CODE_SIGNING_ALLOWED=NO \
		CODE_SIGNING_REQUIRED=NO \
		build

check-native: test-flynkit build-native
