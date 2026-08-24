# InfinitePointer — build, bundle, sign, install.
# Requires only Command Line Tools (no Xcode).

APP      := InfinitePointer
BUNDLE   := $(APP).app
BUILDDIR := .build/release
DEST     := /Applications
# Signing identity. Defaults to the self-signed certificate created by
# ./setup-signing.sh if it exists, falling back to ad-hoc.
#
# This matters more than it looks: an ad-hoc signature's designated requirement
# is a bare hash of the binary, so every rebuild looks like a different app to
# macOS and the Accessibility grant is lost. A certificate-backed signature
# keeps the same designated requirement across rebuilds, so the grant sticks.
CERT_CN  := InfinitePointer Code Signing
SIGN_ID  ?= $(shell security find-identity -v -p codesigning 2>/dev/null | grep -qF "$(CERT_CN)" && echo "$(CERT_CN)" || echo "-")

.PHONY: all build bundle sign install uninstall run clean spike

all: bundle

build:
	swift build -c release

bundle: build
	rm -rf $(BUNDLE)
	mkdir -p $(BUNDLE)/Contents/MacOS $(BUNDLE)/Contents/Resources
	cp $(BUILDDIR)/$(APP) $(BUNDLE)/Contents/MacOS/$(APP)
	cp Resources/Info.plist $(BUNDLE)/Contents/Info.plist
	printf 'APPL????' > $(BUNDLE)/Contents/PkgInfo
	$(MAKE) sign

sign:
	codesign --force --sign "$(SIGN_ID)" --options runtime --timestamp=none $(BUNDLE) 2>/dev/null \
		|| codesign --force --sign "$(SIGN_ID)" $(BUNDLE)
	@codesign -dv $(BUNDLE) 2>&1 | head -3

install: bundle
	@if pgrep -x $(APP) >/dev/null; then echo "stopping running instance"; pkill -x $(APP) || true; sleep 1; fi
	rm -rf $(DEST)/$(BUNDLE)
	cp -R $(BUNDLE) $(DEST)/
	@echo "installed to $(DEST)/$(BUNDLE)"
	@echo "launch with: open $(DEST)/$(BUNDLE)"

uninstall:
	-pkill -x $(APP)
	rm -rf $(DEST)/$(BUNDLE)

# Run the built bundle directly from the project dir (for dev).
run: bundle
	-pkill -x $(APP)
	open $(BUNDLE)

spike:
	swiftc -O spike/mtspike.swift  -o spike/mtspike
	swiftc -O spike/mtcalib.swift  -o spike/mtcalib
	swiftc -O spike/mtdims.swift   -o spike/mtdims
	swiftc -O spike/taplist.swift  -o spike/taplist
	swiftc -O spike/dragtrace.swift -o spike/dragtrace

clean:
	rm -rf .build $(BUNDLE) spike/mtspike spike/mtcalib spike/mtdims spike/taplist spike/dragtrace spike/*.log
