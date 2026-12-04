import AppKit
import Carbon

struct Shortcut: Equatable, Codable {
    var code: UInt32
    var modifiers: UInt32
    var key: String
    static let standard = Shortcut(code: UInt32(kVK_ANSI_K), modifiers: UInt32(controlKey | cmdKey), key: "K")

    static func saved(in preferences: UserDefaults) -> Shortcut {
        let firstUpgrade = !preferences.bool(forKey: "numberShortcutMigrated")
        if firstUpgrade { preferences.set(true, forKey: "numberShortcutMigrated") }
        guard let data = preferences.data(forKey: "shortcut"),
              let saved = try? JSONDecoder().decode(Self.self, from: data) else { return .standard }
        // 旧版的「恢复默认」也会把旧组合写进偏好。只迁移一次，仍允许用户改回它。
        if firstUpgrade && saved.code == standard.code && saved.modifiers == UInt32(controlKey | optionKey | cmdKey) {
            preferences.removeObject(forKey: "shortcut")
            return .standard
        }
        return saved
    }

    var label: String {
        [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
            .filter { modifiers & UInt32($0.0) != 0 }.map(\.1).joined() + key
    }

    init(code: UInt32, modifiers: UInt32, key: String) {
        self.code = code; self.modifiers = modifiers; self.key = key
    }

    init?(event: NSEvent) {
        let flags = event.modifierFlags
        guard !flags.intersection([.control, .option, .command]).isEmpty,
              let chars = event.characters(byApplyingModifiers: []), chars.count == 1,
              let char = chars.uppercased().first, char.isLetter || char.isNumber || char == " " else { return nil }
        let choices: [(NSEvent.ModifierFlags, Int)] = [(.control, controlKey), (.option, optionKey),
                                                       (.shift, shiftKey), (.command, cmdKey)]
        code = UInt32(event.keyCode)
        modifiers = choices.reduce(0) { $0 | (flags.contains($1.0) ? UInt32($1.1) : 0) }
        key = char == " " ? "空格" : String(char)
    }
}

final class MacGlobalShortcuts: GlobalShortcuts {
    var action: ((ShortcutStroke) -> Void)?
    static let numbers = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4]
    private var temporary = [EventHotKeyRef]()
    private var pressed = false
    private var registration: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var current: Shortcut?

    func install(_ shortcut: Shortcut) -> Bool {
        if current == shortcut { return true }
        if handler == nil {
            var types = [kEventHotKeyPressed, kEventHotKeyReleased].map {
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
            }
            let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                var id = EventHotKeyID()
                guard GetEventParameter(event, UInt32(kEventParamDirectObject), UInt32(typeEventHotKeyID),
                        nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                      id.signature == 0x52484944 else { return OSStatus(eventNotHandledErr) }
                let owner = Unmanaged<MacGlobalShortcuts>.fromOpaque(context).takeUnretainedValue()
                owner.receive(id.id, down: GetEventKind(event) == UInt32(kEventHotKeyPressed))
                return noErr
            }, 2, &types, Unmanaged.passUnretained(self).toOpaque(), &handler)
            if result != noErr { return false }
        }
        var newRef: EventHotKeyRef?
        let id = EventHotKeyID(signature: 0x52484944, id: 1)
        guard RegisterEventHotKey(shortcut.code, shortcut.modifiers, id, GetApplicationEventTarget(), 0, &newRef) == noErr else { return false }
        if let registration { UnregisterEventHotKey(registration) }
        registration = newRef
        current = shortcut
        return true
    }

    private func receive(_ id: UInt32, down: Bool) {
        if id == 1 {
            guard pressed != down else { return }
            pressed = down
            action?(down ? .down : .up)
        } else if down && !temporary.isEmpty {
            let index = Int(id - 2) % (Self.numbers.count + 1)
            if index == Self.numbers.count { action?(.escape) }
            else { action?(.number(index + 1)) }
        }
    }

    func listenForNumber(after shortcut: Shortcut) {
        stopListeningForNumber()
        let keys = Self.numbers + [kVK_Escape]
        for (group, modifiers) in [shortcut.modifiers, 0].enumerated() {
            for (index, key) in keys.enumerated() {
                let id = EventHotKeyID(signature: 0x52484944, id: UInt32(2 + group * keys.count + index))
                var ref: EventHotKeyRef?
                if RegisterEventHotKey(UInt32(key), modifiers, id, GetApplicationEventTarget(), 0, &ref) == noErr,
                   let ref { temporary.append(ref) }
            }
        }
    }

    func stopListeningForNumber() {
        for ref in temporary { UnregisterEventHotKey(ref) }
        temporary.removeAll()
    }

    deinit {
        stopListeningForNumber()
        if let registration { UnregisterEventHotKey(registration) }
        if let handler { RemoveEventHandler(handler) }
    }
}
