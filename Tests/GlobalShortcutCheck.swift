import Foundation
import AppKit
import Carbon
final class ReplayModel { static let shared = ReplayModel(); var isRunning = true; var hasFrozenHistory = false; var error: String?; var quickSeconds = 120; var savedSeconds = 0; func save(seconds: Int) { savedSeconds = seconds } }
@main struct Test { static func main() {
    _ = NSApplication.shared
    let shortcut = GlobalShortcut.shared
    shortcut.setEnabled(true)
    shortcut.setShortcut(key: UInt32(kVK_ANSI_Y), modifiers: UInt32(controlKey | optionKey | shiftKey), title: "⌃⌥⇧Y")
    precondition(shortcut.enabled && shortcut.title == "⌃⌥⇧Y" && shortcut.error == nil)
    shortcut.setEnabled(false); precondition(!shortcut.enabled)
    shortcut.setEnabled(true); precondition(shortcut.enabled)
    var event: EventRef?
    precondition(CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, EventAttributes(kEventAttributeUserEvent), &event) == noErr)
    var identifier = EventHotKeyID(signature: 0x54464c44, id: 1)
    precondition(SetEventParameter(event!, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), MemoryLayout<EventHotKeyID>.size, &identifier) == noErr)
    precondition(SendEventToEventTarget(event!, GetApplicationEventTarget()) == noErr)
    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    precondition(ReplayModel.shared.savedSeconds == 120, "hotkey did not save the selected duration")
    ReleaseEvent(event!)
    print("Global shortcut registration, customization, disable and re-enable passed")
} }
