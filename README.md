# InfinitePointer

Windows-style edge-drag continuation for the macOS trackpad.

When you drag something and your finger runs out of trackpad, holding it against
the edge keeps the pointer travelling in that direction — instead of the drag
just stopping dead, which is what macOS does by default.

Menu bar only. No Dock icon, no preferences window, no background polling.

## How it works

The private `MultitouchSupport` framework reports raw finger positions on the
trackpad surface, normalized to 0…1. When a mouse button is held *and* a finger
sits in the outer band of the pad, the app synthesises `leftMouseDragged` events
to keep the pointer moving.

The trackpad's own frame callback is the clock: it fires at ~125 Hz while a
finger is in contact and goes completely silent otherwise. So there is no timer,
no polling loop, and no event tap anywhere in the app.

Measured: **0.0% CPU idle, ~19 MB memory footprint, 164 KB binary.**

## Requirements

- macOS 13+ (developed and verified on macOS 26.6, Apple Silicon)
- **Accessibility permission** — required to move the pointer. The app prompts on
  first launch; the menu shows a warning until it is granted.
- Command Line Tools only; Xcode is not needed to build.

## Build and install

```
make install        # build, bundle, ad-hoc sign, copy to /Applications
open /Applications/InfinitePointer.app
```

Other targets: `make bundle` (build without installing), `make run`,
`make uninstall`, `make spike` (build the calibration tools), `make clean`.

### Code signing — why it matters here

Run once, before the first build:

```
./setup-signing.sh
```

This creates a self-signed code-signing certificate in your login keychain and
marks it trusted **for code signing only**. macOS asks for your password, since
changing certificate trust settings is privileged.

It is not cosmetic. An ad-hoc signature's designated requirement is a bare hash
of the binary:

```
designated => cdhash H"111a1aa04f8a77977ec53b295c2840b150d947ec"
```

Every rebuild changes that hash, so macOS treats each build as a different app
and silently drops the Accessibility grant — you end up re-approving the app
after every single change, accumulating dead entries in the permissions list.
With the certificate, the requirement becomes stable:

```
designated => identifier "com.gleb.infinitepointer" and certificate leaf = H"461efbeb..."
```

Same across every future rebuild, so the grant is given once and sticks. The
Makefile picks the certificate up automatically when present and falls back to
ad-hoc when it is not.

If permissions ever do get into a confused state, clear them and re-grant:

```
tccutil reset Accessibility com.gleb.infinitepointer
```

## Settings

All in the menu bar dropdown:

| | |
|---|---|
| **Enabled** | Fully stops the app — the multitouch callback is unregistered, not just ignored |
| **Speed** | Slow 350 / Normal 600 / Fast 1100 / Extreme 1900 points per second at full edge penetration |
| **Edge Sensitivity** | Width of the trigger band: Narrow 4% / Normal 6% / Wide 10% of the pad |
| **Launch at Login** | Via `SMAppService`; requires the app to live in /Applications |

## Tuning notes

Constants live in `EdgeDragEngine.K`, and were derived from real measurements
(see `spike/`):

- `minContactSize = 0.30` — firm edge contacts measure ~0.83, grazes ~0.14, so
  this cleanly rejects a resting thumb.
- `dwellSeconds = 0.060` — a finger must sit in the band this long before
  panning starts, otherwise every fast flick ending near the rim causes a lurch.
- `responseCurve = 1.6` — gentle just inside the band, full speed at the rim.

## spike/

Throwaway validation tools, kept because they are useful when a macOS update
breaks something:

- `mtspike.swift` — dumps raw contact frames plus a hex dump of the first
  `MTTouch`, to re-verify the struct layout.
- `mtcalib.swift` — rolling summary of coordinate ranges, drag detection and
  contact sizes. Run it, use the trackpad, `pkill -x mtcalib`.

## Known limitations

- `MultitouchSupport` is a private framework. It has been stable for years and
  the app degrades to a clear "Unsupported" menu state rather than crashing, but
  a future macOS could break it.
- Not sandboxed, so it cannot ship on the Mac App Store. This is a personal tool.
- Apps that read raw HID motion (some games) will ignore the synthetic events.
- Left button only.
