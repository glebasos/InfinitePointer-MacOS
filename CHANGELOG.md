# Changelog

## 1.1

**Fixed**

- A short pointer movement after a click, or the end of a physical click, could
  count as a tap and turn the next touch into a drag.
- The first tap after sleep or a trackpad change could be ignored.
- A Magic Trackpad connected after launch was not picked up, and on a laptop was
  ignored altogether.
- Dragging could stop tracking after the Accessibility permission was removed and
  granted again.
- The mouse button could stay held if the app was stopped, the Mac slept or the
  user switched in the middle of a drag.
- Edge panning could aim the pointer into the gap between displays of different
  sizes.
- With two trackpads, diagonal pans used the wrong pad's proportions.

**Added**

- An app icon, and an About item showing the version.
- The menu says when no trackpad is found, and no longer calls dragging active
  while Accessibility is missing.
- Contact data that makes no sense is ignored, in case a macOS update changes its
  private format.

## 1.0

First release.
