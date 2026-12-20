import AppKit

// Pure AppKit entry point. Pacer is an accessory app: a status item and a popover, no Dock icon
// (LSUIElement is also set in Info.plist).
let application = NSApplication.shared
let appDelegate = AppDelegate()
application.delegate = appDelegate
application.setActivationPolicy(.accessory)
application.run()
