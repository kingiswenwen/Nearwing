# Keep compiler selection local to this build.
ifneq ($(wildcard /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild),)
export DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer
endif
export PATH := $(HOME)/.cargo/bin:$(PATH)
export MACOSX_DEPLOYMENT_TARGET := 14.0
CARGO := cargo
ARCHIVE := Core/target/release/liblingju_core.a
SMOKE := .build/lingju-release-smoke
VPX_ROOT := .build/media-sdk/vpx
AOM_ROOT := .build/media-sdk/aom
DECODER := .build/decoder.o
MEDIA_LIBS := $(DECODER) $(VPX_ROOT)/lib/libvpx.a $(AOM_ROOT)/lib/libaom.a .build/yuv/libyuv.a
TEST_MEDIA := -Xlinker "$(CURDIR)/$(DECODER)" -Xlinker "$(CURDIR)/$(VPX_ROOT)/lib/libvpx.a" -Xlinker "$(CURDIR)/$(AOM_ROOT)/lib/libaom.a" -Xlinker "$(CURDIR)/.build/yuv/libyuv.a" -Xlinker -lc++


.PHONY: check vendor lint test release memory
check: lint test release

vendor:
	cd Core/vendor/rustdesk && shasum -a 256 -c SHA256SUMS

lint: vendor
	cd Core && $(CARGO) fmt --check
	cd Core && $(CARGO) clippy --locked --all-targets --all-features -- -D warnings

.build/yuv/libyuv.a: Core/native/build_yuv.sh
	sh Core/native/build_yuv.sh

$(VPX_ROOT)/lib/libvpx.a: Core/native/build_media.sh
	sh Core/native/build_media.sh vpx

$(AOM_ROOT)/lib/libaom.a: Core/native/build_media.sh
	sh Core/native/build_media.sh aom

$(DECODER): Core/native/decoder.c Core/include/lingju.h .build/yuv/libyuv.a $(VPX_ROOT)/lib/libvpx.a $(AOM_ROOT)/lib/libaom.a
	xcrun clang -std=c11 -ICore/include -I.build/yuv/include -I$(VPX_ROOT)/include -I$(AOM_ROOT)/include \
		-Wall -Wextra -Werror -O2 -c $< -o $@

test: vendor $(MEDIA_LIBS)
	cd Core && $(CARGO) test --locked
	cd Core && $(CARGO) build --locked --features fixtures
	xcrun swift test -Xswiftc -warnings-as-errors -Xcc -DLINGJU_TESTS \
		-Xlinker "$(CURDIR)/Core/target/debug/liblingju_core.a" $(TEST_MEDIA)

release: vendor $(MEDIA_LIBS)
	cd Core && RUSTFLAGS="--remap-path-prefix=$(HOME)=/source" $(CARGO) build --locked --release
	mkdir -p .build
	xcrun swiftc -target $(shell uname -m)-apple-macosx$(MACOSX_DEPLOYMENT_TARGET) \
		-D LINGJU_SMOKE -swift-version 6 -warnings-as-errors -O -parse-as-library \
		-I Core/include Sources/LingjuNative/*.swift Tests/ReleaseSmoke.swift \
		$(ARCHIVE) $(MEDIA_LIBS) -lc++ -Xlinker -dead_strip -o $(SMOKE)
	xcrun nm-classic -gU $(ARCHIVE) > .build/lingju-symbols.txt
	grep -q ' T _lj_session_create$$' .build/lingju-symbols.txt
	! grep -Ei '(_lj_fixture_|flutter|sciter|dartvm|electron)' .build/lingju-symbols.txt
	xcrun vtool -show-build $(SMOKE) | grep -F 'minos $(MACOSX_DEPLOYMENT_TARGET)'
	$(SMOKE)

memory: test release
	xcrun swift test --sanitize address -Xswiftc -warnings-as-errors -Xcc -DLINGJU_TESTS \
		-Xlinker "$(CURDIR)/Core/target/debug/liblingju_core.a" $(TEST_MEDIA)
	leaks --quiet --noContent --atExit -- $(SMOKE) 100 --video

# Assemble outside dist. Publish a signed, verified build atomically so the
# last working version is available throughout compilation and on failure.
# Ordinary packages use the unnumbered artwork. Only a development build
# or the explicit local delivery workflow should select the numbered app.
NEARWING_PRIVATE_DEVELOPMENT ?= 0
ifeq ($(NEARWING_PRIVATE_DEVELOPMENT),1)
NEARWING_CHANNEL ?= development
else ifneq ($(NEARWING_PRIVATE_DEVELOPMENT),0)
$(error NEARWING_PRIVATE_DEVELOPMENT must be 0 or 1)
endif
ifneq ($(filter deliver,$(MAKECMDGOALS)),)
NEARWING_CHANNEL ?= development
endif
NEARWING_CHANNEL ?= release
BUILD_NUMBER := $(shell plutil -extract CFBundleVersion raw App/Info.plist)
APP_VERSION := $(shell plutil -extract CFBundleShortVersionString raw App/Info.plist)
ifeq ($(NEARWING_CHANNEL),development)
APP_NAME := Nearwing-B$(BUILD_NUMBER)-$(APP_VERSION).app
APP_RESOURCES := .build/development/Resources
APP_METADATA := .build/development/Info.plist
APP_IDENTITY := .build/development.ready
DIST_ROOT := dist
else ifeq ($(NEARWING_CHANNEL),release)
APP_NAME := Nearwing.app
APP_RESOURCES := .build/Nearwing.bundle/Contents/Resources
APP_METADATA := App/Info.plist
APP_IDENTITY := .build/nearwing-icon.ready
DIST_ROOT := dist/release
else
$(error NEARWING_CHANNEL must be development or release)
endif
# Never inherit an embedded framework from an earlier publication. Swapping
# a release can leave the previous app at the source path.
ifeq ($(NEARWING_CHANNEL),release)
APP := .build/verified/$(shell uuidgen)/$(APP_NAME)
else
APP := .build/verified/$(APP_NAME)
endif
PUBLISHED := $(DIST_ROOT)/$(APP_NAME)
# Choose a local signing identity at build time. No certificate or key in source.
NEARWING_SIGN_IDENTITY ?= -
# Explicit private two-Mac builds only. The public signing certificate
# identifies its owner. Never select it for normal builds or distribution.
ifeq ($(NEARWING_PRIVATE_DEVELOPMENT),1)
ifneq ($(NEARWING_CHANNEL),development)
$(error Apple Development signing is for private development builds only)
endif
SIGN_NEARWING = python3 -B Tests/PrivateSign.py
else
SIGN_NEARWING = codesign --force --sign "$(NEARWING_SIGN_IDENTITY)" --options runtime $(if $(filter -,$(NEARWING_SIGN_IDENTITY)),,--timestamp)
endif
# Developer ID releases carry the signed update channel. Ad hoc and
# numbered private builds never poll a public feed. The integration target
# uses a disposable verification key and cannot publish to dist.
SPARKLE_DIR := .build/sparkle/2.11.2
override ENABLE_UPDATER := 0
override UPDATE_TEST := $(filter update-check,$(MAKECMDGOALS))
ifneq ($(UPDATE_TEST),)
ifneq ($(MAKECMDGOALS),update-check)
$(error Run update-check alone)
endif
ifneq ($(NEARWING_CHANNEL):$(NEARWING_SIGN_IDENTITY),release:-)
$(error The update harness requires a local release build with no signing identity)
endif
override ENABLE_UPDATER := 1
else ifeq ($(NEARWING_CHANNEL),release)
ifneq ($(NEARWING_SIGN_IDENTITY),-)
override ENABLE_UPDATER := 1
endif
endif
ifeq ($(ENABLE_UPDATER),1)
UPDATE_FLAGS := -D NEARWING_SPARKLE -F $(SPARKLE_DIR) -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks
app: sparkle
endif

.PHONY: sparkle update-key update-check update-feed
sparkle:
	python3 -B Tests/UpdateDistribution.py prepare

update-key: sparkle
	$(SPARKLE_DIR)/bin/generate_keys --account com.nearwing.desktop.updates

update-check: app
	python3 -B Tests/UpdateSmoke.py

# Never rebuild here: only the exact signed, notarized and stapled app
# and its matching published ZIP are eligible to produce an appcast.
update-feed:
	python3 -B Tests/UpdateFeed.py

.PHONY: app settings server-test transport transport-test
settings: app
server-test:
	python3 Deploy/RustDesk/test_compose.py

ICON_BUNDLE := .build/Nearwing.bundle
ICON_ASSETS := $(ICON_BUNDLE)/Contents/Resources
ICON_SOURCE := App/Brand/Nearwing.icon
BRAND := .build/Nearwing-Brand

# Xcode's Icon Composer catalog includes layered, tinted and legacy renditions.
# Every PNG export comes from the same catalog and checked-in vector paths.
.build/nearwing-icon.ready: $(ICON_SOURCE)/icon.json $(wildcard $(ICON_SOURCE)/Assets/*.svg) App/Brand/Nearwing-Wordmark.svg App/Brand/Nearwing-Chinese.svg App/BuildIcon.swift App/Info.plist Makefile
	mkdir -p $(ICON_ASSETS) $(BRAND)
	cp App/Info.plist $(ICON_BUNDLE)/Contents/Info.plist
	plutil -replace CFBundlePackageType -string BNDL $(ICON_BUNDLE)/Contents/Info.plist
	xcrun actool --compile $(ICON_ASSETS) --platform macosx --target-device mac --app-icon Nearwing --minimum-deployment-target $(MACOSX_DEPLOYMENT_TARGET) --output-partial-info-plist .build/icon-info.plist --output-format human-readable-text --warnings --errors $(ICON_SOURCE)
	test "$$(plutil -extract CFBundleIconName raw .build/icon-info.plist)" = Nearwing
	xcrun swift -swift-version 6 -warnings-as-errors App/BuildIcon.swift "$(CURDIR)/$(ICON_BUNDLE)" "$(CURDIR)/App/Brand" "$(CURDIR)/$(BRAND)"
	touch $@

# Compile both the legacy ICNS and modern Assets.car from the numbered layer.
.build/development.ready: .build/nearwing-icon.ready App/BuildDevelopment.swift App/Info.plist Makefile
	mkdir -p .build/development/Resources
	xcrun swift -swift-version 6 -warnings-as-errors App/BuildDevelopment.swift "$(CURDIR)/.build/development"
	xcrun actool --compile .build/development/Resources --platform macosx --target-device mac --app-icon Nearwing --minimum-deployment-target $(MACOSX_DEPLOYMENT_TARGET) --output-partial-info-plist .build/development/icon-info.plist --output-format human-readable-text --warnings --errors .build/development/Nearwing.icon
	test "$$(plutil -extract CFBundleIconName raw .build/development/icon-info.plist)" = Nearwing
	! cmp -s .build/development/Resources/Nearwing.icns $(ICON_ASSETS)/Nearwing.icns
	! cmp -s .build/development/Resources/Assets.car $(ICON_ASSETS)/Assets.car
	touch $@

.PHONY: brand
brand: .build/nearwing-icon.ready
	python3 -B Tests/BrandKit.py $(BRAND) $(ICON_SOURCE)

SDK := .build/sdk-check
export CARGO_BUILD_JOBS ?= 3
export CARGO_NET_GIT_FETCH_WITH_CLI := true
ifneq ($(wildcard /opt/homebrew/opt/libsodium/lib/libsodium.a),)
export SODIUM_LIB_DIR ?= /opt/homebrew/opt/libsodium/lib
endif

$(SDK)/.prepared: Transport/prepare.py Transport/Cargo.toml.in Transport/Cargo.lock $(wildcard Transport/src/*.rs)
	python3 Transport/prepare.py
	touch $@

.PHONY: bridge-test host-check bridge-runner
bridge-runner: release $(SDK)/.prepared
	xcrun swiftc -target $(shell uname -m)-apple-macosx$(MACOSX_DEPLOYMENT_TARGET) \
		-swift-version 6 -warnings-as-errors -O -parse-as-library -I Core/include \
		Sources/LingjuNative/*.swift Tests/BridgeSmoke.swift Tests/HostBridgeSmoke.swift Tests/ScrollingFrames.swift Tests/LayerReadback.swift $(ARCHIVE) $(MEDIA_LIBS) -lc++ \
		-Xlinker -dead_strip -o .build/lingju-bridge-smoke

# Each case owns a pair of AppKit processes and hardware codecs. Run them
# separately so unrelated encoder startups cannot contend with the test.
bridge-test: bridge-runner
	cd $(SDK) && $(CARGO) test --locked -p lingju-transport --features bridge-test --lib ::bridge:: -- --test-threads=1

HOST_FRAMES ?= 600
HOST_FPS ?= 30
HOST_WIDTH ?= 1280
HOST_INPUT ?= native
# Match the released helper. PERF_PROFILE=test reproduces the unoptimized
# Rust diagnostics. Keep the functional test suite on its normal test profile.
PERF_PROFILE ?= release
PERF_TEST = $(if $(filter release,$(PERF_PROFILE)),RUSTFLAGS="--remap-path-prefix=$(HOME)=/source") $(CARGO) test --profile $(PERF_PROFILE) --locked -p lingju-transport --features bridge-test --lib
host-check: bridge-runner
	cd $(SDK) && LINGJU_HOST_FRAMES=$(HOST_FRAMES) LINGJU_HOST_FPS=$(HOST_FPS) LINGJU_HOST_WIDTH=$(HOST_WIDTH) LINGJU_HOST_INPUT=$(HOST_INPUT) \
		$(PERF_TEST) native_host_to_native_viewer_ -- --test-threads=1 --nocapture

transport-test: $(SDK)/.prepared
	cd $(SDK) && $(CARGO) test --locked -p lingju-transport

transport: $(SDK)/.prepared
	cd $(SDK) && RUSTFLAGS="--remap-path-prefix=$(HOME)=/source" $(CARGO) build --locked --release --bin lingju-transport
	! strings $(SDK)/target/release/lingju-transport | grep -Eiq 'rs-ny\.rustdesk\.com|stun:stun\.|\.nip\.io:|/Users/'

app: release transport $(APP_IDENTITY)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	mkdir -p $(APP)/Contents/Helpers
	cp $(SDK)/target/release/lingju-transport $(APP)/Contents/Helpers/
	$(SIGN_NEARWING) $(APP)/Contents/Helpers/lingju-transport
	xcrun swiftc -target $(shell uname -m)-apple-macosx$(MACOSX_DEPLOYMENT_TARGET) \
		-swift-version 6 -warnings-as-errors -O -parse-as-library -I Core/include \
		Sources/LingjuNative/*.swift App/LingjuApp.swift App/NearwingUpdater.swift $(UPDATE_FLAGS) $(ARCHIVE) $(MEDIA_LIBS) -lc++ \
		-Xlinker -dead_strip -Xlinker -no_adhoc_codesign -o $(APP)/Contents/MacOS/Nearwing
	xcrun strip -S $(APP)/Contents/MacOS/Nearwing
	plutil -lint $(APP_METADATA)
	cp $(APP_METADATA) $(APP)/Contents/Info.plist
	cp $(VPX_ROOT)/LICENSE $(APP)/Contents/Resources/LICENSE-libvpx
	cp $(AOM_ROOT)/LICENSE $(APP)/Contents/Resources/LICENSE-libaom
	cp $(VPX_ROOT)/PATENTS $(APP)/Contents/Resources/PATENTS-libvpx
	cp $(AOM_ROOT)/PATENTS $(APP)/Contents/Resources/PATENTS-libaom
	cp .build/yuv/LICENSE $(APP)/Contents/Resources/LICENSE-libyuv
	cp .build/yuv/PATENTS $(APP)/Contents/Resources/PATENTS-libyuv
	cp $(APP_RESOURCES)/Nearwing.icns $(APP_RESOURCES)/Assets.car App/Brand/Nearwing-Wordmark.svg $(APP)/Contents/Resources/
	cp $(BRAND)/Nearwing-Mark-Ink.svg $(APP)/Contents/Resources/Nearwing-Status.svg
	cp Sources/LingjuNative/Resources/Defaults.json Sources/LingjuNative/Resources/HostDefaults.json Sources/LingjuNative/Resources/PeerDefaults.json Core/vendor/rustdesk/LICENCE $(APP)/Contents/Resources/
ifneq ($(UPDATE_TEST),)
	python3 -B Tests/UpdateDistribution.py test-embed $(APP)
	codesign --force --sign - $(APP)
else
ifeq ($(ENABLE_UPDATER),1)
	NEARWING_SIGN_IDENTITY="$(NEARWING_SIGN_IDENTITY)" python3 -B Tests/UpdateDistribution.py embed $(APP)
endif
	$(SIGN_NEARWING) $(APP)
endif
	codesign --verify --deep --strict $(APP)
	! strings $(APP)/Contents/MacOS/Nearwing | grep -Eiq 'rs-ny\.rustdesk\.com|stun:stun\.|\.nip\.io:|/Users/|_lj_fixture_'

ifneq ($(UPDATE_TEST),)
	python3 -B Tests/UpdateDistribution.py test-package $(APP)
else
	python3 -B Tests/BundleArchive.py publish $(APP) $(PUBLISHED)
endif

.PHONY: package package-test deliver open-latest
package-test:
	python3 -B Tests/ArchiveTests.py
	python3 -B Tests/DeliveryTests.py
	python3 -B Tests/UpdateFeedTests.py

package: app package-test brand
	python3 -B Tests/BundleArchive.py $(PUBLISHED)

# Deliver the exact package already tested, without rebuilding or re-signing it.
deliver: package-test
	test "$(NEARWING_CHANNEL)" = development
	python3 -B Tests/Deliver.py deliver

open-latest:
	@target="$$(python3 -B Tests/Deliver.py latest)" && /usr/bin/open "$$target"

# Installer tools stay in the build tree. Nearwing itself has no Python runtime.
.build/dmg-env/.ready: App/dmg-requirements.txt
	python3 -m venv .build/dmg-env
	.build/dmg-env/bin/python3 -m pip --disable-pip-version-check install --require-hashes --only-binary=:all: -r $<
	touch $@

.build/Install.tiff: App/InstallerArt.swift
	mkdir -p .build
	xcrun swift -swift-version 6 -warnings-as-errors $< $@

.PHONY: dmg
dmg: package .build/dmg-env/.ready .build/Install.tiff
	.build/dmg-env/bin/python3 -B Tests/DiskImage.py $(PUBLISHED) .build/Install.tiff

WINDOW_PAIRS ?= 1000
.PHONY: window-check
window-check: release
	$(SMOKE) $(WINDOW_PAIRS)

.PHONY: media-check
media-check: release
	xcrun swiftc -target $(shell uname -m)-apple-macosx$(MACOSX_DEPLOYMENT_TARGET) \
		-swift-version 6 -warnings-as-errors -O -parse-as-library -I Core/include \
		Sources/LingjuNative/*.swift Tests/MediaSmoke.swift $(ARCHIVE) $(MEDIA_LIBS) -lc++ \
		-Xlinker -dead_strip -o .build/lingju-media-smoke
	.build/lingju-media-smoke $(FRAMES)

# Exercise the actual ⌘T window, including painting, pacing, decoding and
# submission. No real window, picker, input or network is used as a source.
PREVIEW_FRAMES ?= 900
.PHONY: preview-check
preview-check: release
	cp Sources/LingjuNative/Resources/Defaults.json .build/
	xcrun swiftc -target $(shell uname -m)-apple-macosx$(MACOSX_DEPLOYMENT_TARGET) \
		-D LINGJU_PREVIEW_CHECK -swift-version 6 -warnings-as-errors -O -parse-as-library -I Core/include \
		Sources/LingjuNative/*.swift Tests/PreviewSmoke.swift $(ARCHIVE) $(MEDIA_LIBS) -lc++ \
		-Xlinker -dead_strip -o .build/lingju-preview-smoke
	.build/lingju-preview-smoke $(PREVIEW_FRAMES)

# Read back only the generated pixels on our own AVFoundation display layer.
# This test requires macOS 14.4+ and a local window session.
.PHONY: render-check
render-check: release
	xcrun swiftc -target $(shell uname -m)-apple-macosx$(MACOSX_DEPLOYMENT_TARGET) \
		-swift-version 6 -warnings-as-errors -O -parse-as-library -I Core/include \
		Sources/LingjuNative/*.swift Tests/ScrollingFrames.swift Tests/RendererSmoke.swift \
		$(ARCHIVE) $(MEDIA_LIBS) -lc++ -Xlinker -dead_strip -o .build/lingju-render-smoke
	.build/lingju-render-smoke

# Reproducible comparison with a generated moving pattern, no capture or network.
AB_FRAMES ?= 90
.PHONY: encoder-check pixel-check avc-check comparison-runner
comparison-runner: release
	xcrun swiftc -target $(shell uname -m)-apple-macosx$(MACOSX_DEPLOYMENT_TARGET) \
		-swift-version 6 -warnings-as-errors -O -parse-as-library -I Core/include \
		-D LINGJU_ENCODER_COMPARISON Sources/LingjuNative/ClientSettings.swift \
		Sources/LingjuNative/DeskPacket.swift Sources/LingjuNative/VideoUnits.swift \
		Sources/LingjuNative/VideoPipe.swift Sources/LingjuNative/CalibrationBoard.swift \
		Tests/EncoderComparison.swift $(ARCHIVE) $(MEDIA_LIBS) -lc++ \
		-Xlinker -dead_strip -o .build/lingju-encoder-check

encoder-check: comparison-runner
	.build/lingju-encoder-check $(AB_FRAMES) >.build/encoder-comparison.csv

pixel-check: comparison-runner
	.build/lingju-encoder-check --pixels $(AB_FRAMES)

avc-check: comparison-runner
	.build/lingju-encoder-check --avc $(AB_FRAMES)

# Simulated standby lifecycle, including an unavailable dock or locked Keychain.
# This runner cannot start the real network or request system access.
STANDBY_CYCLES ?= 1000
.PHONY: standby-check
standby-check: release
	cp Sources/LingjuNative/Resources/Defaults.json Sources/LingjuNative/Resources/HostDefaults.json .build/
	xcrun swiftc -target $(shell uname -m)-apple-macosx$(MACOSX_DEPLOYMENT_TARGET) \
		-swift-version 6 -warnings-as-errors -O -parse-as-library -I Core/include \
		Sources/LingjuNative/*.swift Tests/StandbySmoke.swift $(ARCHIVE) $(MEDIA_LIBS) -lc++ \
		-Xlinker -dead_strip -o .build/lingju-standby-smoke
	.build/lingju-standby-smoke $(STANDBY_CYCLES)

SOUND_PACKETS ?= 30000
.PHONY: sound-check
sound-check:
	mkdir -p .build
	xcrun swiftc -target $(shell uname -m)-apple-macosx$(MACOSX_DEPLOYMENT_TARGET) \
		-swift-version 6 -warnings-as-errors -O -parse-as-library \
		Sources/LingjuNative/SystemSound.swift Sources/LingjuNative/MemoryReading.swift \
		Tests/SoundSmoke.swift -o .build/lingju-sound-smoke
	.build/lingju-sound-smoke $(SOUND_PACKETS)

# A still desktop must keep the channel alive without generating more pictures.
.PHONY: still-check
still-check: bridge-runner
	cd $(SDK) && LINGJU_STILL=1 LINGJU_HOST_FRAMES=2 $(CARGO) test --locked -p lingju-transport \
		--features bridge-test --lib native_host_to_native_viewer_ -- --test-threads=1 --nocapture

# Isolated synthetic 1080p60 runs. Check both on-demand chart generation and
# a source with its own 60 Hz clock. Keep each raw trace if a target is missed.
SMOOTH_FRAMES ?= 1800
.PHONY: smooth-check pacing-tests
pacing-tests:
	python3 -B Tests/PacingTests.py

smooth-check: bridge-runner pacing-tests
	mkdir -p .build/pacing
	@set -e; for source in clock pull; do \
		if test "$$source" = clock; then push=1; else push=0; fi; \
		log="$(CURDIR)/.build/pacing/$$source.log"; \
		(cd $(SDK) && LINGJU_SCROLL=0 LINGJU_DISPLAY_CLOCK=$$push LINGJU_HOST_FRAMES=$(SMOOTH_FRAMES) \
			LINGJU_HOST_FPS=60 LINGJU_HOST_WIDTH=1920 LINGJU_HOST_INPUT=native \
			$(PERF_TEST) native_host_to_native_viewer_ -- --test-threads=1 --nocapture) >"$$log" 2>&1 || \
			{ tail -16 "$$log"; exit 1; }; \
	done
	python3 -B Tests/Pacing.py .build/pacing $(SMOOTH_FRAMES)

# Optional macOS 14.4+ inspection of the actual display layer. Polling the
# layer adds work, so its timing is kept apart from the uninstrumented runs.
PLAYBACK_FRAMES ?= 1200
.PHONY: playback-check
playback-check: bridge-runner
	mkdir -p .build/playback
	@set -e; for mode in hidden 0 1; do \
		if test "$$mode" = hidden; then probe=0; enabled=1; else probe=1; enabled=$$mode; fi; \
		log="$(CURDIR)/.build/playback/renderer-$$mode.log"; \
		(cd $(SDK) && LINGJU_OUTPUT_PROBE=$$probe LINGJU_SMOOTH_PLAYBACK=$$enabled LINGJU_SCROLL=1 \
			LINGJU_DISPLAY_CLOCK=1 LINGJU_HOST_FRAMES=$(PLAYBACK_FRAMES) LINGJU_HOST_WIDTH=1920 \
			LINGJU_HOST_FPS=60 LINGJU_HOST_INPUT=native $(PERF_TEST) native_host_to_native_viewer_ \
			-- --test-threads=1 --nocapture) >"$$log" 2>&1 || { tail -18 "$$log"; exit 1; }; \
		echo "readback=$$probe smooth=$$enabled"; grep '^submission accepted' "$$log"; \
		test "$$(grep -c '^submission accepted=$(PLAYBACK_FRAMES) skipped=0 recovered=0 decoded=$(PLAYBACK_FRAMES)$$' "$$log")" = 2; \
		if test "$$probe" = 1; then \
			grep -E '^output (layer|timing|arrivals|cadence|latency)' "$$log"; \
			test "$$(grep -c '^output layer' "$$log")" = 2; \
		fi; \
	done

# Separate application-style scrolling from the two full redraw profiles.
.PHONY: scroll-check
scroll-check: bridge-runner
	mkdir -p .build/pacing
	cd $(SDK) && LINGJU_DISPLAY_CLOCK=1 LINGJU_SCROLL=1 LINGJU_HOST_FRAMES=$(SMOOTH_FRAMES) \
		LINGJU_HOST_WIDTH=1920 LINGJU_HOST_FPS=60 LINGJU_HOST_INPUT=native \
		$(PERF_TEST) native_host_to_native_viewer_ -- --test-threads=1 --nocapture >../pacing/scroll.log 2>&1
	python3 -B Tests/Pacing.py .build/pacing $(SMOOTH_FRAMES) --scroll

# Repeat a long H.264 session without changing either application's defaults.
.PHONY: h264-check
h264-check: bridge-runner pacing-tests
	mkdir -p .build/pacing
	cd $(SDK) && LINGJU_DISPLAY_CLOCK=1 LINGJU_SCROLL=1 LINGJU_HOST_FRAMES=$(SMOOTH_FRAMES) \
		LINGJU_HOST_WIDTH=1920 LINGJU_HOST_FPS=60 LINGJU_HOST_INPUT=native \
		$(PERF_TEST) manual_grant_native_host_to_native_viewer_h264 \
		-- --test-threads=1 --nocapture >../pacing/h264.log 2>&1
	python3 -B Tests/Pacing.py .build/pacing $(SMOOTH_FRAMES) --h264

# The Mac automatic preference is a separate negotiation test. Keep both
# manually selected codec paths in scroll-check, even if one of them fails.
.PHONY: auto-check
auto-check: bridge-runner pacing-tests
	mkdir -p .build/pacing
	cd $(SDK) && LINGJU_DISPLAY_CLOCK=1 LINGJU_SCROLL=1 LINGJU_HOST_FRAMES=$(SMOOTH_FRAMES) \
		LINGJU_HOST_INPUT=native $(PERF_TEST) automatic_mac_codec_negotiates_hevc_at_1080p60 \
		-- --test-threads=1 --nocapture >../pacing/automatic.log 2>&1
	python3 -B Tests/Pacing.py .build/pacing $(SMOOTH_FRAMES) --automatic

# Same production helpers; loopback-only generator. No listener is part of
# application startup or activation of a directory-based ID profile.
PEER_LAB := .build/NearwingPeerCheck.app/Contents
.PHONY: peer-check
peer-check: release transport
	mkdir -p $(PEER_LAB)/MacOS $(PEER_LAB)/Helpers $(PEER_LAB)/Resources
	cp $(SDK)/target/release/lingju-transport $(PEER_LAB)/Helpers/
	cp App/Info.plist $(PEER_LAB)/
	plutil -replace CFBundleIdentifier -string local.lingju.proof $(PEER_LAB)/Info.plist
	plutil -replace CFBundleExecutable -string NearwingPeerCheck $(PEER_LAB)/Info.plist
	cp Sources/LingjuNative/Resources/*.json $(PEER_LAB)/Resources/
	xcrun swiftc -j 4 -target $(shell uname -m)-apple-macosx$(MACOSX_DEPLOYMENT_TARGET) \
		-swift-version 6 -warnings-as-errors -O -parse-as-library -I Core/include \
		Sources/LingjuNative/*.swift Tests/PeerSmoke.swift $(ARCHIVE) $(MEDIA_LIBS) -lc++ \
		-Xlinker -dead_strip -o $(PEER_LAB)/MacOS/NearwingPeerCheck
	python3 -B Tests/CheckPeers.py $(PEER_LAB)/MacOS/NearwingPeerCheck
