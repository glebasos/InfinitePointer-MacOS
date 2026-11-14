# InfinitePointer — build, bundle, sign, install.
# Requires only Command Line Tools (no Xcode).

APP      := InfinitePointer
BUNDLE   := $(APP).app
BUILDDIR := .build/release
DEST     := /Applications
DISTDIR  := dist
STAGE    := $(DISTDIR)/stage
VERSION  := $(shell /usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)
ARM_BIN  := .build/arm64-apple-macosx/release/$(APP)
X86_BIN  := .build/x86_64-apple-macosx/release/$(APP)
# Signing identity. Defaults to the self-signed certificate created by
# ./setup-signing.sh if it exists, falling back to ad-hoc.
#
# This matters more than it looks: an ad-hoc signature's designated requirement
# is a bare hash of the binary, so every rebuild looks like a different app to
# macOS and the Accessibility grant is lost. A certificate-backed signature
# keeps the same designated requirement across rebuilds, so the grant sticks.
CERT_CN  := InfinitePointer Code Signing
SIGN_ID  ?= $(shell security find-identity -v -p codesigning 2>/dev/null | grep -qF "$(CERT_CN)" && echo "$(CERT_CN)" || echo "-")

.PHONY: all build bundle sign install uninstall run clean spike dist-app dist dmg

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

# The bundle both of the share-with-somebody-else targets wrap.
#
# Signed ad-hoc rather than with the local certificate, which matters: that
# certificate is trusted on this machine only, so anywhere else its chain fails
# to validate and macOS reports the app as damaged with no way to open it at
# all. An ad-hoc signature is merely *unidentified*, which the recipient can
# allow in System Settings. Worse-looking, actually openable.
#
# Universal, because `swift build --arch` needs full Xcode but two --triple
# builds and lipo do not.
dist-app:
	swift build -c release --triple arm64-apple-macosx13.0
	swift build -c release --triple x86_64-apple-macosx13.0
	rm -rf $(BUNDLE) $(DISTDIR)
	mkdir -p $(BUNDLE)/Contents/MacOS $(BUNDLE)/Contents/Resources $(DISTDIR)
	lipo -create -output $(BUNDLE)/Contents/MacOS/$(APP) $(ARM_BIN) $(X86_BIN)
	cp Resources/Info.plist $(BUNDLE)/Contents/Info.plist
	printf 'APPL????' > $(BUNDLE)/Contents/PkgInfo
	codesign --force --sign - --options runtime $(BUNDLE)
	@lipo -info $(BUNDLE)/Contents/MacOS/$(APP)
	@codesign -dv $(BUNDLE) 2>&1 | grep -E 'Signature|Format'

# A zip to hand to somebody else.
dist: dist-app
	ditto -c -k --keepParent $(BUNDLE) $(DISTDIR)/$(APP).zip
	@echo
	@echo "ready to send: $(DISTDIR)/$(APP).zip"

# The same build as a disk image: mount, drag onto the Applications alias, done.
#
# Ships with the Gatekeeper instructions inside the image rather than in the
# covering message, because the covering message is what gets lost. Without a
# Developer ID certificate the app cannot be notarised, so every recipient sees
# the unidentified-developer refusal on first launch and needs the way past it.
dmg: dist-app
	rm -rf $(STAGE)
	mkdir -p $(STAGE)
	cp -R $(BUNDLE) $(STAGE)/
	ln -s /Applications $(STAGE)/Applications
	cp Resources/dmg-readme.txt "$(STAGE)/Read Me First.txt"
	hdiutil create -volname "$(APP) $(VERSION)" -srcfolder $(STAGE) \
		-ov -format UDZO -quiet "$(DISTDIR)/$(APP)-$(VERSION).dmg"
	rm -rf $(STAGE)
	@echo
	@echo "ready to send: $(DISTDIR)/$(APP)-$(VERSION).dmg"

spike:
	swiftc -O spike/mtspike.swift  -o spike/mtspike
	swiftc -O spike/mtcalib.swift  -o spike/mtcalib
	swiftc -O spike/mtdims.swift   -o spike/mtdims
	swiftc -O spike/taplist.swift  -o spike/taplist
	swiftc -O spike/dragtrace.swift -o spike/dragtrace
	swiftc -O spike/dragflood.swift -o spike/dragflood
	swiftc -O spike/mtids.swift    -o spike/mtids

clean:
	rm -rf .build $(BUNDLE) $(DISTDIR) spike/mtspike spike/mtcalib spike/mtdims spike/taplist spike/dragtrace spike/dragflood spike/mtids spike/*.log
