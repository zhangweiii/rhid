import AppKit
import Carbon

struct Shortcut: Equatable, Codable {
    var code: UInt32
    var modifiers: UInt32
    var key: String
    static let standard = Shortcut(code: UInt32(kVK_ANSI_K), modifiers: UInt32(controlKey | cmdKey), key: "K")
    static let escape = Shortcut(code: UInt32(kVK_Escape), modifiers: 0, key: "Esc")
    static let commandEscape = Shortcut(code: UInt32(kVK_Escape), modifiers: UInt32(cmdKey), key: "Esc")
    static let commandTab = Shortcut(code: UInt32(kVK_Tab), modifiers: UInt32(cmdKey), key: "Tab")
    static let forwardingPresets = [
        Shortcut(code: UInt32(kVK_LeftArrow), modifiers: UInt32(controlKey), key: "←"),
        Shortcut(code: UInt32(kVK_RightArrow), modifiers: UInt32(controlKey), key: "→"),
        commandTab,
        Shortcut(code: UInt32(kVK_Space), modifiers: UInt32(cmdKey), key: "空格")
    ]
    static let modifierChoices = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
    // 使用物理键位选择，⌘Tab 等被系统占用的组合也可以在界面内设置。
    static let keyChoices: [(UInt32, String)] = [
        (53,"Esc"), (48,"Tab"), (49,"空格"), (36,"Return"), (51,"Delete"), (117,"⌦"),
        (123,"←"), (124,"→"), (125,"↓"), (126,"↑"), (115,"Home"), (119,"End"),
        (116,"Page Up"), (121,"Page Down"),
        (0,"A"), (11,"B"), (8,"C"), (2,"D"), (14,"E"), (3,"F"), (5,"G"), (4,"H"), (34,"I"),
        (38,"J"), (40,"K"), (37,"L"), (46,"M"), (45,"N"), (31,"O"), (35,"P"), (12,"Q"),
        (15,"R"), (1,"S"), (17,"T"), (32,"U"), (9,"V"), (13,"W"), (7,"X"), (16,"Y"), (6,"Z"),
        (29,"0"), (18,"1"), (19,"2"), (20,"3"), (21,"4"), (23,"5"), (22,"6"), (26,"7"),
        (28,"8"), (25,"9"), (50,"`"), (27,"-"), (24,"="), (33,"["), (30,"]"), (42,"\\"),
        (41,";"), (39,"'"), (43,","), (47,"."), (44,"/"),
        (122,"F1"), (120,"F2"), (99,"F3"), (118,"F4"), (96,"F5"), (97,"F6"),
        (98,"F7"), (100,"F8"), (101,"F9"), (109,"F10"), (103,"F11"), (111,"F12")
    ]

    func sameKeys(as other: Self) -> Bool { code == other.code && modifiers == other.modifiers }

    func matches(_ event: NSEvent, ignoring flags: NSEvent.ModifierFlags = []) -> Bool {
        code == UInt32(event.keyCode) && modifiers == Self.carbonFlags(event.modifierFlags.subtracting(flags))
    }

    static func carbonFlags(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        let choices: [(NSEvent.ModifierFlags, Int)] = [(.control, controlKey), (.option, optionKey),
                                                       (.shift, shiftKey), (.command, cmdKey)]
        return choices.reduce(0) { $0 | (flags.contains($1.0) ? UInt32($1.1) : 0) }
    }

    var eventFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if modifiers & UInt32(controlKey) != 0 { flags.insert(.control) }
        if modifiers & UInt32(optionKey) != 0 { flags.insert(.option) }
        if modifiers & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        if modifiers & UInt32(cmdKey) != 0 { flags.insert(.command) }
        return flags
    }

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
        Self.modifierChoices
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
        code = UInt32(event.keyCode)
        modifiers = Self.carbonFlags(flags)
        key = char == " " ? "空格" : String(char)
    }
}

struct ForwardedShortcut: Codable {
    let shortcut: Shortcut
    var isEnabled: Bool
    var id: String { "\(shortcut.modifiers):\(shortcut.code)" }
    var isPreset: Bool { Shortcut.forwardingPresets.contains(where: shortcut.sameKeys) }
    static let preferenceKey = "forwardedShortcutSettings"

    static func saved(in preferences: UserDefaults) -> [Self] {
        let decoder = JSONDecoder()
        let saved: [Self]
        if let data = preferences.data(forKey: preferenceKey), let rows = try? decoder.decode([Self].self, from: data) {
            saved = rows
        } else {
            let legacy = preferences.data(forKey: "forwardedShortcuts").flatMap { try? decoder.decode([Shortcut].self, from: $0) } ?? []
            saved = legacy.map { Self(shortcut: $0, isEnabled: true) }
        }
        let presets = Shortcut.forwardingPresets.map { key in
            Self(shortcut: key, isEnabled: saved.first { key.sameKeys(as: $0.shortcut) }?.isEnabled ?? false)
        }
        return presets + saved.filter { !$0.isPreset }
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
