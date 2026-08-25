# InfinitePointer

Two fixes for dragging on the macOS trackpad.

**Edge drag continuation** — when you drag something and your finger runs out of
trackpad, holding it against the edge keeps the pointer travelling in that
direction, instead of the drag just stopping dead. Run into the edge at an angle
and the pan continues at that angle, not squared off to the nearest axis.

**Trackpad dragging, done by the app** — tap, then hold, and drag. Releasing
ends the drag immediately and another one can start immediately, with none of
the ~700 ms cooldown macOS imposes between gesture drags. Requires macOS's own
dragging to be switched off; the app stands down automatically if it is on.

Menu bar only. No Dock icon, no preferences window, no background polling.

## How edge drag continuation works

The private `MultitouchSupport` framework reports raw finger positions on the
trackpad surface, normalized to 0…1. When a mouse button is held *and* a finger
sits in the outer band of the pad, the app synthesises `leftMouseDragged` events
to keep the pointer moving.

Direction comes from the gesture, not just from which edge was hit. Every
contact's velocity is smoothed continuously as it moves, so at the moment a
finger enters the edge band the app already knows the heading it arrived on, and
pans along that instead of along the edge normal. The heading is captured on
that first in-band frame and then held: a finger pressed against the rim has
stopped moving, so anything measured later is twitch, not intent.

Two guards keep it honest. A finger that crawled into the band below ~3 cm/s has
no meaningful direction, so the plain edge normal is used. And the heading may
only pull the pan up to 60° off that normal, since a reading taken nearly
parallel to the rim says little about where the drag was going. Speed is still
taken from how deep into the band the finger is, and is measured before aiming —
going diagonal changes the direction of the pan, never its rate.

The trackpad's own frame callback is the clock: it fires at ~125 Hz while a
finger is in contact and goes completely silent otherwise. So there is no timer
and no polling loop.

## How trackpad dragging works

The short version of a long measurement: **macOS will not start a second drag
for ~600–750 ms after your fingers leave the pad**, and nothing an app can post
changes that.

The trace is in `spike/` and the app's own log. Identical tap-and-hold
gestures — same tap duration, same gap, same hold — were accepted at 598 ms
after a lift and silently ignored at 412 ms. Plain tap-to-click kept working
throughout, so input was never blocked; only *drag recognition* was. The window
is timed from the physical lift and is indifferent to the state of the mouse
button, which is why the usual trick in this space — synthesising an early
`leftMouseUp` so the button is free sooner — does not help at all. The cooldown
belongs to the trackpad driver's gesture recogniser, upstream of every event API
there is.

So the app does not try to hurry that recogniser along. It replaces it.

With **Use trackpad for dragging** switched off in
System Settings ▸ Accessibility ▸ Pointer Control ▸ Trackpad Options, the same
contact stream that drives edge continuation is watched for tap → gap → hold:

- a contact under 0.30 s that travels less than 4% of the pad is the opening tap
- a new contact within the **drag window** of that tap becoming the hold
  (80–500 ms, 250 ms by default, set with the slider in the menu)
- the hold becomes a drag once it has lasted 0.18 s **or** moved 1% of the pad,
  whichever comes first — long enough that a quick double-tap stays a
  double-click instead of turning into a zero-length drag, and immediate once
  you actually start moving
- the pad clearing ends it, in the same frame

A contact is only eligible to open a tap if nothing else has been on the pad
since it was last empty. Fingers do not leave together at the end of a
two-finger scroll, so its tail — one finger remaining for a frame or two, then
gone — is indistinguishable from a short stationary tap by duration and travel
alone. Without that rule, scrolling and then moving the pointer starts a drag,
which in text or a terminal shows up as a selection you never asked for.

**The finger's own motion is never reimplemented.** macOS still moves the
cursor, with its own acceleration; what the app adds is the drag semantics over
the top — a `leftMouseDown` to begin, a `leftMouseUp` to finish, and in between
the system's own motion events relabelled as drags.

That relabelling is not optional. A synthetic press leaves the button logically
down but does *not* make the window server treat trackpad motion as dragging: it
goes on reporting the finger as `mouseMoved`, measured at ~126 Hz with not one
`leftMouseDragged` among them. Without something in between, a window being
moved sits still and only redraws when you let go.

The obvious fix is to post a `leftMouseDragged` of your own on every frame,
echoing the cursor. That is what the app used to do, and it is wrong in a way
that only shows up in one place. It leaves the system's `mouseMoved` events
untouched and adds a second stream alongside them — ~102 Hz of ours interleaved
one-for-one with the system's ~126 Hz — and AppKit only coalesces *adjacent*
motion events of the same type. Alternating between two types means nothing ever
collapses, and the receiving app has to dequeue all ~225 events a second.

A window move shrugs that off; it is one process doing cheap work per event. A
drag *session* does not. Dragging a file out of Finder or an image out of Photo
Booth costs a hit test and a cross-process `draggingUpdated:` per event, so the
session falls behind and the drag image retraces the pointer's path a second or
two late while the pointer itself stays perfectly responsive.

So the app posts nothing during a drag it drives. An active event tap flips the
system's `mouseMoved` to `leftMouseDragged` in place instead, for as long as the
drag lasts — one event per frame, one type, coalescable, which is what a real
drag looks like. The tap is switched on for the length of a drag and off again
after, runs on its own thread so nothing on the main run loop can stall the
pointer, and needs no permission beyond the Accessibility grant the app already
has. Only the edge pan is still posted, because no system event describes it.

There is no recogniser in the loop and no timer, so the next drag can begin as
soon as your finger lands.

## One writer, one event per frame

The two features have to compose: edge continuation is at its most useful during
a drag the app itself started. But both engines have an opinion about where the
pointer should be on the same frame, and letting each post its own event does
not merely duplicate work — it fights.

A `CGEvent` carries a cursor position, so posting one *moves* the pointer. The
cursor read back immediately afterwards has not caught up yet, so the second
writer measures its delta against a stale position, computes the exact inverse
of what the first writer just did, and drags the pointer back. Edge panning
looked completely dead during an app-driven drag for precisely this reason.

So neither engine posts. `EdgeDragEngine` contributes an offset with `panBy`,
`TapDragEngine` contributes only the fact that a drag is live, and
`TrackpadSource.afterFrame` fires once every observer has been through — at
which point `PointerWriter.flushDrag()` sends a single event carrying both. The
engines are order-independent as a result, which is one fewer thing to get wrong
later.

One subtlety worth knowing about, because it made the gesture unreliable until
it was handled: with tap-to-click on, the opening tap posts a real
`leftMouseDown`/`leftMouseUp` pair about 19 ms apart. At 125 Hz that gets
sampled often enough to matter, and a naive "don't interfere with a real click"
check reads it as the user pressing the button and abandons the gesture the tap
just started. So a foreign press only counts once it has lasted 50 ms.

A drag you are holding with a real click is left completely alone, and so is
everything else if macOS's dragging is switched back on: the app re-reads that
preference whenever a touch sequence begins, at most once a second, and stands
down. The menu says which of the two is in charge.

Measured: **0.0% CPU idle, 11 MB memory footprint, 206 KB binary.**

## Requirements

- macOS 13+ (developed and verified on macOS 26.6, Apple Silicon)
- **Accessibility permission** — required to post events at all: to move the
  pointer, and to press and release the button. The app prompts on first launch;
  the menu shows a warning until it is granted.
- For **Trackpad Dragging**: "Use trackpad for dragging" switched **off** in
  System Settings ▸ Accessibility ▸ Pointer Control ▸ Trackpad Options.
- Command Line Tools only; Xcode is not needed to build.

## Build and install

```
make install        # build, bundle, ad-hoc sign, copy to /Applications
open /Applications/InfinitePointer.app
```

Other targets: `make bundle` (build without installing), `make run`,
`make dist` (universal, shareable build — see below), `make uninstall`,
`make spike` (build the calibration tools), `make clean`.

### Sharing a build

```
make dist
```

Produces `dist/InfinitePointer.zip` — universal (arm64 + x86_64) and signed
**ad-hoc**, not with the local certificate. That distinction is the whole point:
the certificate from `setup-signing.sh` is trusted on this machine only, so
anywhere else its chain fails to validate, and macOS reports the app as damaged
and refuses to open it with no override offered. An ad-hoc signature is merely
*unidentified*, which the recipient is allowed to override. Worse-looking,
actually openable.

The universal build uses two `--triple` builds and `lipo`, because
`swift build --arch` needs full Xcode and this project deliberately does not.

What the recipient has to do, once:

1. Unzip, move to `/Applications`, try to open it — macOS will refuse.
2. System Settings ▸ Privacy & Security ▸ scroll down ▸ **Open Anyway**.
   (Equivalently, `xattr -dr com.apple.quarantine /Applications/InfinitePointer.app`.)
3. Grant **Accessibility** when asked — nothing works without it.
4. For Trackpad Dragging: turn **off** "Use trackpad for dragging" in
   Accessibility ▸ Pointer Control ▸ Trackpad Options.

The only way to remove step 1–2 is Developer ID signing plus notarization, which
needs a paid Apple Developer account. Nothing about the app changes; Apple just
vouches for the binary so Gatekeeper stops asking.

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
| **Edge Drag Continuation** | The edge-pan half. Off means unsubscribed, not ignored |
| **Trackpad Dragging** | Tap-then-hold dragging, done by the app. Shows which of the two is in charge |
| **Drag window** | 80–500 ms slider, shown while the app is the one dragging. How long after a tap a new contact may still start a drag |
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
- `headingTau = 0.045` — velocity smoother time constant, so the remembered
  direction reflects roughly the last few centimetres of travel.
- `minHeadingSpeed = 0.20` pad widths/second (~3 cm/s) — below this the
  direction reading is noise.
- `maxHeadingAngle = 60°` — furthest the heading may pull the pan off the edge
  normal.

Pad coordinates are normalized to 0…1 on both axes, but the surface is not
square (`MTDeviceGetSensorSurfaceDimensions` reports 142.7 × 85.1 mm here), so
raw normalized velocity exaggerates every slope — a physical 45° drag reads as
63°. The engine divides the aspect ratio back out before using the heading, and
falls back to 1.6 if the framework won't report a size.

## spike/

Throwaway validation tools, kept because they are useful when a macOS update
breaks something:

- `mtspike.swift` — dumps raw contact frames plus a hex dump of the first
  `MTTouch`, to re-verify the struct layout.
- `mtcalib.swift` — rolling summary of coordinate ranges, drag detection and
  contact sizes. Run it, use the trackpad, `pkill -x mtcalib`.
- `mtdims.swift` — prints the physical surface and sensor-grid dimensions of
  every attached trackpad. No interaction needed; run it to check the aspect
  ratio the diagonal logic depends on.
- `taplist.swift` — lists every event tap on the system. Kept from the earlier
  approach: useful for confirming the app installs no tap at all, and for
  finding out which other process is intercepting input when something feels
  wrong.
- `dragtrace.swift` — finger transitions and left-button events on one clock.
  This is what measured the cooldown. Its event half needs **Input Monitoring**,
  not just Accessibility — a listen-only tap is created successfully without it
  and then silently receives nothing, which reads exactly like "no events
  happened". The app's own trace has no such problem:

  ```
  /usr/bin/log stream --predicate 'subsystem == "com.gleb.infinitepointer"' --level debug --style compact
  ```

## Known limitations

- `MultitouchSupport` is a private framework. It has been stable for years and
  the app degrades to a clear "Unsupported" menu state rather than crashing, but
  a future macOS could break it.
- Not sandboxed, so it cannot ship on the Mac App Store. This is a personal tool.
- Apps that read raw HID motion (some games) will ignore the synthetic events.
- Left button only.
- The pan offset and the finger's own motion are combined by adding them, which
  assumes the pointer has settled where the previous frame put it. At 125 Hz it
  has; under heavy load a frame's delta could be slightly off, and it
  self-corrects on the next one.
- Trackpad Dragging replaces one gesture, not all of them. Three-finger drag is
  not reimplemented — three fingers do not move the pointer on their own, so it
  would mean driving the cursor as well and matching Apple's acceleration curve
  by hand.
- Only the drag window is adjustable. It is the threshold that decides whether
  an ordinary click followed by moving the pointer becomes an accidental drag —
  most noticeable in text and terminals, where a stray drag selects something —
  so it is the one worth reaching for first. Shorten it if drags happen by
  accident, lengthen it if the gesture stops answering. The rest of the
  thresholds are still constants in `TapDragEngine.K`.
- macOS is not told that dragging has been switched off on its behalf; that is
  the user's own setting, deliberately. The app only reads it.
