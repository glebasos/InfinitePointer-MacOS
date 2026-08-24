import AppKit

// Menu bar only: no Dock icon, no app switcher entry. LSUIElement in Info.plist
// covers the bundled case; this makes running the bare binary behave too.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

let delegate = AppDelegate()
app.delegate = delegate
app.run()
