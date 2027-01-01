InfinitePointer — two fixes for dragging on the macOS trackpad
==============================================================

Edge drag continuation — when you drag something and run out of trackpad,
holding your finger against the edge keeps the pointer travelling that way
instead of the drag stopping dead. Hit the edge at an angle and the pan
continues at that angle.

Trackpad dragging — tap, then hold, and drag. Letting go ends the drag
immediately and the next one can start immediately, without the ~700 ms
cooldown macOS imposes between its own gesture drags.

It lives in the menu bar and has no Dock icon.

Requires macOS 13 or later. Works on both Apple Silicon and Intel Macs.


INSTALLING
----------

1.  Drag InfinitePointer onto the Applications folder in this window.

2.  Open it. macOS will refuse, saying it cannot verify the developer.
    This is expected — see below.

3.  Open System Settings > Privacy & Security. Scroll down to the message
    about InfinitePointer being blocked and click "Open Anyway", then confirm.

    You only have to do this once.


WHY THE WARNING
---------------

Apple only vouches for apps from developers who pay for a Developer Program
membership. This one is not in that programme, so macOS shows every recipient
the same refusal it shows for any app it has not been told about. The warning
is about the absence of a paid registration, not about anything found in the
app.


ACCESSIBILITY PERMISSION
------------------------

InfinitePointer needs Accessibility permission to work at all. That grant is
what lets it move the pointer, press and release the mouse button, and mark
your finger's motion as dragging. Nothing happens without it.

The app asks the first time it launches. If you miss the prompt, its menu bar
icon stays dimmed, and its menu offers to open the right settings page: System
Settings > Privacy & Security > Accessibility, where InfinitePointer needs to
be switched on.

If it is already listed there and switched on but still does nothing, remove it
with the minus button and add it back. The permission is tied to a specific
version of the app, so expect to do this after every update.


UPDATING
--------

Quit InfinitePointer from its menu first, then drag the new version onto
Applications and choose Replace. Steps 2 and 3 above, and the Accessibility
permission, are needed again.

Input Monitoring is NOT needed. If something asks for it, it is not this app.


TURNING OFF MACOS DRAGGING
--------------------------

Edge drag continuation works straight away, with any kind of drag.

Trackpad dragging is the app's replacement for a macOS feature, so the macOS
one has to be off first: System Settings > Accessibility > Pointer Control >
Trackpad Options, and switch off "Use trackpad for dragging".

If it is left on, InfinitePointer stands down and lets macOS keep the gesture —
no conflict, but no improvement either. The menu says which of the two is
currently in charge, and can open that settings page for you.


USING IT
--------

There is nothing to learn: drag as you already do, and both fixes apply.

It works with the built-in trackpad and with a Magic Trackpad.

The menu bar icon has a switch for each feature, how fast the edge pan travels,
how wide the edge band is, and whether the app starts at login. Both features
are on by default; starting at login is not.

Nothing about your trackpad, your pointer, or anything else leaves your Mac.
