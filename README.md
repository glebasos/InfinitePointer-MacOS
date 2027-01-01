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

- a contact under 0.30 s that travels less than 3% of the pad is the opening tap
- a new contact within the **drag window** of that tap becoming the hold
  (250 ms)
- the hold becomes a drag once it has lasted 0.18 s — long enough that a quick
  double-tap stays a double-click instead of turning into a zero-length drag
- **or** immediately, the moment it moves 1% of the pad, if the gap before it
  was under 130 ms
- the pad clearing ends it, in the same frame

That last pair is one rule split in two, and the split is what stops an ordinary
click from turning into a drag when you move the pointer off whatever you just
clicked — an app in the Dock, a chat in a messenger.

Both gestures are a tap, a gap, a re-plant and then movement, and the only thing
that separates them is the gap. Measured here: across 11 deliberate tap-drags
every re-plant landed 80–128 ms after the tap lifted, and across 6
click-then-move-away gestures every one landed at 136 ms or later. How fast the
finger then leaves says nothing — the two overlap almost exactly on opening
speed, 0.32–0.84 pad widths per second deliberate against 0.20–2.66 accidental,
because sweeping the pointer away is often perfectly gentle.

One frame of margin is too little to hang a yes/no on, so it is not one. Past
130 ms a drag is not refused, it is only made to prove itself: movement stops
being enough and the finger has to sit still for the full 0.18 s instead.
Guessing wrong costs 180 ms of waiting, never the gesture. Under 130 ms, where
the re-plant is unambiguously part of one motion, the drag still starts the
instant you push.

A contact is only eligible to open a tap if nothing else has been on the pad
since it was last empty. Fingers do not leave together at the end of a
two-finger scroll, so its tail — one finger remaining for a frame or two, then
gone — is indistinguishable from a short stationary tap by duration and travel
alone. Without that rule, scrolling and then moving the pointer starts a drag,
which in text or a terminal shows up as a selection you never asked for.

For the same reason, a contact that has been turned down — the pointer sweep
above, or a physical click — stays turned down until the pad is empty. What is
left of it is often short and still enough to pass for a tap of its own.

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
which point `PointerWriter.flushDrag()` sends at most one event carrying
whatever they jointly decided. The engines are order-independent as a result,
which is one fewer thing to get wrong later.

"At most" is usually none. Since the finger's own motion became the tap's job,
the only thing left for the writer to say during an app-driven drag is the pan,
so on a frame where nothing ran into an edge no event goes out at all.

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

Measured on 1.0: **0.0% CPU idle, 11 MB memory footprint.**

## Which trackpad

All of them: the built-in one and any Magic Trackpad, including one that connects
later. Only one drives at a time, whichever was touched first, until it is clear
again. A Magic Mouse also reports as a multitouch device and is left out.

The app lets go of everything when the Mac sleeps, when another user switches in,
and when it is told to quit, so a drag in progress cannot leave the button held.

## Requirements

- macOS 13+ (gestures measured on macOS 26.6, Apple Silicon)
- **Accessibility permission** — required to post events at all: to move the
  pointer, to press and release the button, and to run the tap that relabels
  motion as dragging. The app prompts on first launch; the menu shows a warning
  until it is granted. Input Monitoring is *not* needed — that is only for the
  listen-only taps in `spike/`.
- For **Trackpad Dragging**: "Use trackpad for dragging" switched **off** in
  System Settings ▸ Accessibility ▸ Pointer Control ▸ Trackpad Options.
- Command Line Tools only; Xcode is not needed to build.

## Build and install

```
make install        # build, bundle, ad-hoc sign, copy to /Applications
open /Applications/InfinitePointer.app
```

Other targets: `make test` (the gesture rules, played against a fake trackpad —
safe to run while the app is running), `make bundle` (build without installing),
`make run`, `make icon` (redraw the icon from `Resources/make-icon.swift`),
`make dmg` / `make dist` (universal, shareable build — see below),
`make uninstall`, `make spike` (build the calibration tools), `make clean`.

### Sharing a build

```
make dmg
```

Runs the tests, then produces `dist/InfinitePointer-<version>.dmg` — the app, an `/Applications` alias to
drag it onto, and a `Read Me First.txt` carrying the instructions below. They
live *inside* the image on purpose: a covering email is the part that gets lost,
and every recipient hits the Gatekeeper refusal.

`make dist` builds the same app as a `.zip` instead. Both wrap `make dist-app`,
print a SHA-256 to publish next to the download, and leave earlier versions in
`dist/` alone. The version comes from `CFBundleShortVersionString` in
`Resources/Info.plist`; for a release, raise it and `CFBundleVersion`, and add
the changes to `CHANGELOG.md`.

The app in either is universal (arm64 + x86_64) and signed
**ad-hoc**, not with the local certificate. That distinction is the whole point:
the certificate from `setup-signing.sh` is trusted on this machine only, so
anywhere else its chain fails to validate, and macOS reports the app as damaged
and refuses to open it with no override offered. An ad-hoc signature is merely
*unidentified*, which the recipient is allowed to override. Worse-looking,
actually openable.

The universal build uses two `--triple` builds and `lipo`, because
`swift build --arch` needs full Xcode and this project deliberately does not.

What the recipient has to do, once:

1. Drag it to `/Applications`, try to open it — macOS will refuse.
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
| **Speed** | Slow 350 / Normal 600 / Fast 1100 / Extreme 1900 points per second at full edge penetration |
| **Edge Sensitivity** | Width of the trigger band: Narrow 4% / Normal 6% / Wide 10% of the pad |
| **Launch at Login** | Via `SMAppService`; requires the app to live in /Applications |

Nothing about the drag gesture itself is here — see the last section for why,
and for the one `defaults` key that is still settable by hand.

## Tuning notes

Constants live in the two engines' `K` enums, and were derived from real
measurements (see `spike/`) rather than picked by feel.

### `EdgeDragEngine.K`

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

### `TapDragEngine.K`

- `tapMaxDuration = 0.30` / `tapMaxTravel = 0.03` — what still counts as the
  opening tap. Deliberately looser than the edge engine's contact filter: a
  quick tap can measure as little as 0.2, and missing it loses the whole
  gesture. Palm rejection here comes from the tap-then-hold shape instead.
- `holdToDrag = 0.18` — how long a still hold takes to become a drag.
  Comfortably longer than the tap-to-click threshold, so a quick double-tap
  stays a double-click rather than a zero-length drag.
- `moveToDrag = 0.010` — or 1% of the pad of movement, instead of the wait.
- `deliberateGap = 0.130` — which of those two applies. Measured across 11
  deliberate tap-drags and 6 click-then-move-the-pointer-away gestures: every
  deliberate re-plant landed 80–128 ms after the tap lifted, every accidental
  one at 136 ms or later, and nothing else told them apart. Opening speed
  overlapped almost exactly — 0.32–0.84 pad widths/second deliberate against
  0.20–2.66 accidental — because sweeping the pointer away is often perfectly
  gentle. Past this gap `moveToDrag` stops applying and only `holdToDrag` can
  start a drag, so the cost of landing on the wrong side of a one-frame margin
  is 180 ms rather than the gesture.
- `foreignClickHold = 0.05` — how long someone else's button press must last
  before the app stands aside for it. With tap-to-click on, the opening tap
  posts a real press/release pair ~19 ms apart, and treating that as the user
  taking the button would abandon the gesture it just started.

The trace behind those numbers is still compiled in — `TapDragEngine` logs one
`opening:` line per hold with the gap, the travel at 20/40/60/100 ms and the
peak speed, whichever way it went:

```
opening: gap 112 ms  travel@20/40/60/100ms 0.003 0.009  --  --  peak  0.35 pad/s  -> drag after 56 ms
```

### Pad geometry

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
- `taplist.swift` — lists every event tap on the system. Useful for checking
  that the app's own tap is enabled only while a drag is running, and for
  finding out which other process is intercepting input when something feels
  wrong.
- `dragflood.swift` — what the event stream looks like while a drag is running:
  rate, how much of it the app is responsible for, how stale each event is on
  delivery, and how long the runs of same-type events are. This is what found
  the drag-session lag — ~225 Hz of perfectly alternating types, so nothing
  coalesced. Same Input Monitoring caveat as `dragtrace.swift` below.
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
- The tap that relabels motion sits at the session tap, downstream of where the
  cursor is positioned, so it cannot affect pointer movement. The trade is that
  anything reading events *upstream* of it still sees `mouseMoved` during a
  drag. Nothing that receives events through normal app delivery is affected,
  which is every drag destination; moving the tap to the HID tap is the fix if
  something ever is.
- Left button only.
- The pan offset and the finger's own motion are combined by adding them, which
  assumes the pointer has settled where the previous frame put it. At 125 Hz it
  has; under heavy load a frame's delta could be slightly off, and it
  self-corrects on the next one.
- Trackpad Dragging replaces one gesture, not all of them. Three-finger drag is
  not reimplemented — three fingers do not move the pointer on their own, so it
  would mean driving the cursor as well and matching Apple's acceleration curve
  by hand.
- Nothing about the drag gesture is in the menu. There used to be a drag-window
  slider, and it was removed once the settle rule made it dishonest: the obvious
  thing to reach for when a drag happened by accident was to shorten the window,
  and shortening it past 130 ms switches off the rule that prevents exactly
  that. A control that punishes the intuition it invites is worse than no
  control. The window is still readable and still settable by hand, clamped to
  130–500 ms so it cannot swallow the inner threshold:

      defaults write com.gleb.infinitepointer dragWindow -float 0.3

  The rest of the thresholds are constants in `TapDragEngine.K`.
- macOS is not told that dragging has been switched off on its behalf; that is
  the user's own setting, deliberately. The app only reads it.
