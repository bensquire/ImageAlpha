PROJECT = ImageAlpha.xcodeproj
SCHEME = ImageAlpha
BUILD_DIR = build
PNGQUANT_DIR = pngquant
VERSION = $(shell /usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Info.plist)
DEVELOPMENT_TEAM ?=
APP_PATH = $(BUILD_DIR)/ImageAlpha.app
DMG_PATH = $(BUILD_DIR)/ImageAlpha-v$(VERSION).dmg
# This checkout's own app, Debug or Release. Globbing DerivedData for
# ImageAlpha-* matched every checkout's, and packaged another one's.
built_app = $(shell xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration $(1) \
	-showBuildSettings 2>/dev/null | sed -n 's/^ *BUILT_PRODUCTS_DIR = //p' | head -1)/ImageAlpha.app
# Debug as the tests and the run-imagealpha driver build it; debug.xcconfig has
# the reason for -Osize.
TRIAL_FLAGS = -configuration Debug SWIFT_OPTIMIZATION_LEVEL=-Osize CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=

.PHONY: build debug trial release archive clean pngquant sign notarize dmg publish test lint format

build: debug

# libimagequant's repository ignores its Cargo.lock, so each build took whatever
# crate versions were newest that day. Ours is copied in. To update it, run
# `cargo update` there and copy the result back.
pngquant:
	cmp -s pngquant.Cargo.lock $(PNGQUANT_DIR)/Cargo.lock || cp pngquant.Cargo.lock $(PNGQUANT_DIR)/Cargo.lock
	CARGO_PROFILE_RELEASE_LTO=thin CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1 \
		cargo build --locked --release --manifest-path $(PNGQUANT_DIR)/imagequant-sys/Cargo.toml

debug:
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Debug build

trial: pngquant
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) $(TRIAL_FLAGS) -quiet build

app-path-%:
	@echo "$(call built_app,$*)"

release:
ifdef DEVELOPMENT_TEAM
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Release \
		DEVELOPMENT_TEAM=$(DEVELOPMENT_TEAM) build
else
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Release \
		CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build
endif

archive:
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration Release \
		-archivePath $(BUILD_DIR)/ImageAlpha.xcarchive archive

sign:
	codesign --force --sign "Developer ID Application" \
		--entitlements ImageAlpha.entitlements \
		--options runtime \
		--timestamp \
		$(APP_PATH)

notarize:
	xcrun notarytool submit $(DMG_PATH) \
		--apple-id "$(NOTARY_APPLE_ID)" \
		--password "$(NOTARY_PASSWORD)" \
		--team-id "$(APPLE_TEAM_ID)" \
		--wait
	xcrun stapler staple $(DMG_PATH)

dmg: release
	mkdir -p $(BUILD_DIR)
	rm -rf $(APP_PATH)
	cp -R "$(call built_app,Release)" $(APP_PATH)
ifdef DEVELOPMENT_TEAM
	$(MAKE) sign
endif
	rm -f $(DMG_PATH)
	create-dmg \
		--volname "ImageAlpha" \
		--window-pos 200 120 \
		--window-size 600 400 \
		--icon "ImageAlpha.app" 150 200 \
		--app-drop-link 450 200 \
		--no-internet-enable \
		$(DMG_PATH) \
		$(APP_PATH)

publish: dmg notarize
	gh release create "v$(VERSION)" $(DMG_PATH) --generate-notes || \
	gh release upload "v$(VERSION)" $(DMG_PATH) --clobber

lint:
	swift format lint --strict --recursive *.swift Views ImageAlphaTests

format:
	swift format --in-place --recursive *.swift Views ImageAlphaTests

test: pngquant
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) $(TRIAL_FLAGS) test

clean:
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) clean
	-rm -rf $(BUILD_DIR)
