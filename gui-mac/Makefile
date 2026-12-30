# Packages JAndMac.app: SwiftUI GUI + bundled JAndMacHost.app, JAndMac.apk and adb.
# Use ../scripts/build-all.sh for the full pipeline; this Makefile only packages already-built inputs.

APP      := build/JAndMac.app
BIN      := .build/release/JAndMacGUI
HOST_APP := ../host-mac/build/JAndMacHost.app
APK      := ../client-android/app/build/outputs/apk/release/app-release.apk
ADB      ?= $(shell if [ -n "$$ANDROID_HOME" ] && [ -x "$$ANDROID_HOME/platform-tools/adb" ]; then echo "$$ANDROID_HOME/platform-tools/adb"; elif [ -x "$(HOME)/Library/Android/sdk/platform-tools/adb" ]; then echo "$(HOME)/Library/Android/sdk/platform-tools/adb"; else command -v adb; fi)
ICON     := ../assets/AppIcon.icns
SIGN_ID  ?= $(shell security find-identity -p codesigning | grep -q '"JAndMac Local"' && echo "JAndMac Local" || \
              security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development[^"]*\)".*/\1/p' | head -1)

.PHONY: all clean check-inputs
all: $(APP)

check-inputs:
	@test -d "$(HOST_APP)" || { echo "error: missing $(HOST_APP); run ../scripts/build-all.sh"; exit 1; }
	@test -f "$(APK)" || { echo "error: missing $(APK); run ../scripts/build-all.sh"; exit 1; }
	@test -n "$(ADB)" && test -x "$(ADB)" || { echo "error: adb not found; set ANDROID_HOME or install platform-tools"; exit 1; }

$(BIN): Package.swift $(shell find Sources -type f)
	swift build -c release

$(APP): check-inputs $(BIN) $(APK) Resources/Info.plist $(ICON) $(shell find "$(HOST_APP)" -type f 2>/dev/null)
	rm -rf "$(APP)"
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources/host" "$(APP)/Contents/Resources/adb"
	cp "$(BIN)" "$(APP)/Contents/MacOS/JAndMacGUI"
	cp Resources/Info.plist "$(APP)/Contents/Info.plist"
	cp "$(ICON)" "$(APP)/Contents/Resources/AppIcon.icns"
	cp -R "$(HOST_APP)" "$(APP)/Contents/Resources/host/"
	cp "$(APK)" "$(APP)/Contents/Resources/JAndMac.apk"
	cp "$(ADB)" "$(APP)/Contents/Resources/adb/adb"
	chmod +x "$(APP)/Contents/MacOS/JAndMacGUI" "$(APP)/Contents/Resources/adb/adb"
	@if [ -n "$(SIGN_ID)" ]; then \
		echo "signing with: $(SIGN_ID)"; \
		codesign --force --sign "$(SIGN_ID)" "$(APP)"; \
	else \
		echo "WARNING: no signing certificate, signing ad hoc. macOS will forget permissions on every rebuild; run ../scripts/make-signing-cert.sh to fix."; \
		codesign --force --sign - "$(APP)"; \
	fi
	@echo "built $(APP)"

clean:
	rm -rf .build build
