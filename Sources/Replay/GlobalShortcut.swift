import AppKit
import Carbon
import SwiftUI

/// Carbon hotkeys receive only the registered combination; no key monitoring or Accessibility access is needed.
final class GlobalShortcut: ObservableObject {
    static let shared = GlobalShortcut()
    static let search = GlobalShortcut(search: true)
    var onSearch: (() -> Void)?
    private let isSearch: Bool
    private let prefix: String
    private var hotKeyID: UInt32 { isSearch ? 2 : 1 }
    @Published private(set) var title: String
    @Published private(set) var enabled: Bool
    @Published private(set) var error: String?
    private var keyCode: UInt32
    private var modifiers: UInt32
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let defaults = UserDefaults.standard

    private init(search: Bool = false) {
        isSearch = search
        prefix = search ? "searchShortcut" : "shortcut"
        let saved = UserDefaults.standard
        keyCode = saved.object(forKey: prefix + "KeyCode") == nil ? UInt32(search ? kVK_Space : kVK_ANSI_R) : UInt32(saved.integer(forKey: prefix + "KeyCode"))
        modifiers = saved.object(forKey: prefix + "Modifiers") == nil ? UInt32(search ? controlKey | shiftKey : controlKey | optionKey) : UInt32(saved.integer(forKey: prefix + "Modifiers"))
        title = saved.string(forKey: prefix + "Title") ?? (search ? "⌃⇧Space" : "⌃⌥R")
        enabled = saved.object(forKey: prefix + "Enabled") == nil ? true : saved.bool(forKey: prefix + "Enabled")
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID(signature: 0, id: 0)
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier)
            guard status == noErr, identifier.signature == 0x54464c44 else { return OSStatus(eventNotHandledErr) }
            let target = Unmanaged<GlobalShortcut>.fromOpaque(userData).takeUnretainedValue()
            guard identifier.id == target.hotKeyID else { return OSStatus(eventNotHandledErr) }
            DispatchQueue.main.async { target.trigger() }
            return noErr
        }
        let install = InstallEventHandler(GetApplicationEventTarget(), callback, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
        if install != noErr { error = "The keyboard shortcut could not be enabled."; enabled = false }
        else if enabled, register(keyCode, modifiers) != noErr { error = "Shortcut unavailable. Choose another in Settings."; enabled = false }
    }
    private func trigger() {
        if isSearch { onSearch?(); return }
        let model = ReplayModel.shared
        guard model.isRunning || model.hasFrozenHistory else { model.error = "Start recording before saving a clip."; return }
        model.save(seconds: model.quickSeconds)
    }
    @discardableResult private func register(_ key: UInt32, _ flags: UInt32) -> OSStatus {
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(key, flags, EventHotKeyID(signature: 0x54464c44, id: hotKeyID), GetApplicationEventTarget(), 0, &ref)
        if status == noErr { hotKey = ref }
        return status
    }
    func setEnabled(_ on: Bool) {
        defaults.set(on, forKey: prefix + "Enabled")
        if let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
        if on && register(keyCode, modifiers) != noErr { enabled = false; error = "Shortcut unavailable. Choose another." }
        else { enabled = on; error = nil }
    }
    func setShortcut(key: UInt32, modifiers flags: UInt32, title newTitle: String) {
        let previousKey = keyCode, previousFlags = modifiers, wasEnabled = enabled
        if let hotKey { UnregisterEventHotKey(hotKey); self.hotKey = nil }
        if wasEnabled && register(key, flags) != noErr {
            if register(previousKey, previousFlags) != noErr { enabled = false }
            error = "That shortcut is already in use. Choose another."
            return
        }
        keyCode = key; modifiers = flags; title = newTitle; error = nil
        defaults.set(Int(key), forKey: prefix + "KeyCode"); defaults.set(Int(flags), forKey: prefix + "Modifiers"); defaults.set(newTitle, forKey: prefix + "Title")
    }
    deinit { if let hotKey { UnregisterEventHotKey(hotKey) }; if let handler { RemoveEventHandler(handler) } }
}

struct ShortcutRecorder: NSViewRepresentable {
    @ObservedObject var shortcut: GlobalShortcut
    func makeNSView(context: Context) -> ShortcutButton { let view = ShortcutButton(); view.targetShortcut = shortcut; return view }
    func updateNSView(_ view: ShortcutButton, context: Context) { view.targetShortcut = shortcut; if !view.recording { view.title = shortcut.title } }
}
final class ShortcutButton: NSButton {
    weak var targetShortcut: GlobalShortcut?
    var recording = false
    override var acceptsFirstResponder: Bool { true }
    override init(frame frameRect: NSRect) { super.init(frame: frameRect); bezelStyle = .rounded; title = "Record shortcut" }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override func mouseDown(with event: NSEvent) { recording = true; title = "Press shortcut…"; window?.makeFirstResponder(self) }
    override func keyDown(with event: NSEvent) {
        guard recording else { super.keyDown(with: event); return }
        if event.keyCode == UInt16(kVK_Escape) { recording = false; title = targetShortcut?.title ?? "Record shortcut"; return }
        let keys = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard !keys.intersection([.command, .option, .control]).isEmpty,
              let character = event.charactersIgnoringModifiers?.uppercased(), !character.isEmpty,
              character.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { NSSound.beep(); return }
        var flags: UInt32 = 0, label = ""
        if keys.contains(.control) { flags |= UInt32(controlKey); label += "⌃" }
        if keys.contains(.option) { flags |= UInt32(optionKey); label += "⌥" }
        if keys.contains(.shift) { flags |= UInt32(shiftKey); label += "⇧" }
        if keys.contains(.command) { flags |= UInt32(cmdKey); label += "⌘" }
        targetShortcut?.setShortcut(key: UInt32(event.keyCode), modifiers: flags, title: label + (character == " " ? "Space" : character))
        recording = false; title = targetShortcut?.title ?? "Record shortcut"
    }
    override func resignFirstResponder() -> Bool { recording = false; title = targetShortcut?.title ?? "Record shortcut"; return super.resignFirstResponder() }
}
