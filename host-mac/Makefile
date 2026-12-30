# Builds JAndMacHost.app: a windowless bundle so macOS permissions attach to a stable, signed app.
# Signing identity, first found: $(SIGN_ID) -> "JAndMac Local" -> any "Apple Development" -> ad-hoc.

APP      := build/JAndMacHost.app
BIN      := .build/release/jandmac
ICON     := ../assets/AppIcon.icns
SIGN_ID  ?= $(shell security find-identity -p codesigning | grep -q '"JAndMac Local"' && echo "JAndMac Local" || \
              security find-identity -v -p codesigning | sed -n 's/.*"\(Apple Development[^"]*\)".*/\1/p' | head -1)

.PHONY: all clean
all: $(APP)

$(BIN): Package.swift $(shell find Sources -type f)
	swift build -c release

$(APP): $(BIN) Resources/Info.plist $(ICON)
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp $(BIN) $(APP)/Contents/MacOS/jandmac
	cp Resources/Info.plist $(APP)/Contents/Info.plist
	cp $(ICON) $(APP)/Contents/Resources/AppIcon.icns
	@if [ -n "$(SIGN_ID)" ]; then \
		echo "signing with: $(SIGN_ID)"; \
		codesign --force --sign "$(SIGN_ID)" $(APP); \
	else \
		echo "WARNING: no signing certificate, signing ad hoc. macOS will forget permissions on every rebuild; run ../scripts/make-signing-cert.sh to fix."; \
		codesign --force --sign - $(APP); \
	fi
	@echo "built $(APP)"

clean:
	rm -rf .build build
