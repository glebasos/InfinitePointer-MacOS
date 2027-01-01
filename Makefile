# InfinitePointer — build, bundle, sign, install.
# Requires only Command Line Tools (no Xcode).

APP      := InfinitePointer
BUNDLE   := $(APP).app
BUILDDIR := .build/release
DEST     := /Applications
DISTDIR  := dist
STAGE    := $(DISTDIR)/stage
# Kept apart from $(BUNDLE): that one carries the local certificate, and an
# ad-hoc copy in its place would cost the Accessibility grant on the next run.
DISTAPP  := $(STAGE)/$(BUNDLE)
VERSION  := $(shell /usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" Resources/Info.plist)
# Through the `release` link, which every SwiftPM keeps pointing at what it just
# built. The folder behind it moves between versions, and a path into the old one
# goes on finding the old binary.
ARM_BIN  := .build/dist-arm64/release/$(APP)
X86_BIN  := .build/dist-x86_64/release/$(APP)
# Signing identity. Defaults to the self-signed certificate created by
# ./setup-signing.sh if it exists, falling back to ad-hoc.
#
# This matters more than it looks: an ad-hoc signature's designated requirement
# is a bare hash of the binary, so every rebuild looks like a different app to
# macOS and the Accessibility grant is lost. A certificate-backed signature
# keeps the same designated requirement across rebuilds, so the grant sticks.
CERT_CN  := InfinitePointer Code Signing
SIGN_ID  ?= $(shell security find-identity -v -p codesigning 2>/dev/null | grep -qF "$(CERT_CN)" && echo "$(CERT_CN)" || echo "-")

.PHONY: all build test bundle sign icon install uninstall run clean spike dist-app dist-arm64 dist-x86_64 dist dmg

all: bundle

build:
	swift build -c release

# Plays recorded-style frames through the gesture rules. Opens no trackpad and
# posts no events, so it is safe to run while the app itself is running.
test:
	swift test

bundle: build
	rm -rf $(BUNDLE)
	mkdir -p $(BUNDLE)/Contents/MacOS $(BUNDLE)/Contents/Resources
	cp $(BUILDDIR)/$(APP) $(BUNDLE)/Contents/MacOS/$(APP)
	cp Resources/Info.plist $(BUNDLE)/Contents/Info.plist
	cp Resources/AppIcon.icns $(BUNDLE)/Contents/Resources/
	printf 'APPL????' > $(BUNDLE)/Contents/PkgInfo
	$(MAKE) sign

# Redraw the icon after editing make-icon.swift. The .icns is tracked, so an
# ordinary build never needs this.
icon:
	swift Resources/make-icon.swift .build/AppIcon.iconset
	iconutil -c icns -o Resources/AppIcon.icns .build/AppIcon.iconset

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
#
# Separate build folders, so that the two and the tests can run side by side:
# SwiftPM locks the folder it is working in.
dist-app:
	$(MAKE) -j3 test dist-arm64 dist-x86_64
	rm -rf $(STAGE)
	mkdir -p $(DISTAPP)/Contents/MacOS $(DISTAPP)/Contents/Resources
	lipo -create -output $(DISTAPP)/Contents/MacOS/$(APP) $(ARM_BIN) $(X86_BIN)
	cp Resources/Info.plist $(DISTAPP)/Contents/Info.plist
	cp Resources/AppIcon.icns $(DISTAPP)/Contents/Resources/
	printf 'APPL????' > $(DISTAPP)/Contents/PkgInfo
	codesign --force --sign - --options runtime $(DISTAPP)
	codesign --verify --strict $(DISTAPP)
	@lipo -archs $(DISTAPP)/Contents/MacOS/$(APP) | grep -qw arm64
	@lipo -archs $(DISTAPP)/Contents/MacOS/$(APP) | grep -qw x86_64

dist-arm64 dist-x86_64: dist-%:
	swift build -c release --triple $*-apple-macosx13.0 --scratch-path .build/dist-$*

# A zip to hand to somebody else.
dist: dist-app
	rm -f "$(DISTDIR)/$(APP)-$(VERSION).zip"
	ditto -c -k --keepParent $(DISTAPP) "$(DISTDIR)/$(APP)-$(VERSION).zip"
	rm -rf $(STAGE)
	@echo
	@echo "ready to send:"
	@shasum -a 256 "$(DISTDIR)/$(APP)-$(VERSION).zip"

# The same build as a disk image: mount, drag onto the Applications alias, done.
#
# Ships with the Gatekeeper instructions inside the image rather than in the
# covering message, because the covering message is what gets lost. Without a
# Developer ID certificate the app cannot be notarised, so every recipient sees
# the unidentified-developer refusal on first launch and needs the way past it.
dmg: dist-app
	ln -s /Applications $(STAGE)/Applications
	cp Resources/dmg-readme.txt "$(STAGE)/Read Me First.txt"
	hdiutil create -volname "$(APP) $(VERSION)" -srcfolder $(STAGE) \
		-ov -format UDZO -quiet "$(DISTDIR)/$(APP)-$(VERSION).dmg"
	hdiutil verify -quiet "$(DISTDIR)/$(APP)-$(VERSION).dmg"
	rm -rf $(STAGE)
	@echo
	@echo "ready to send:"
	@shasum -a 256 "$(DISTDIR)/$(APP)-$(VERSION).dmg"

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
