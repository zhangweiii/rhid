import AppKit

final class MacInputCapture: InputCapture {
    private var monitor: Any?
    private var onInput: ((CapturedInput) -> Void)?
    private var keyboardEnabled = false
    private var mouseEnabled = false

    init(acceptsEvents: @escaping () -> Bool, handleWindowEvent: @escaping (NSEvent) -> Bool,
         ignoredModifiers: @escaping () -> NSEvent.ModifierFlags) {
        let types: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        monitor = NSEvent.addLocalMonitorForEvents(matching: types) { [weak self] event in
            guard let self, acceptsEvents() else { return event }
            if handleWindowEvent(event) { return nil }
            guard let onInput = self.onInput else { return event }
            switch event.type {
            case .keyDown, .keyUp, .flagsChanged:
                guard self.keyboardEnabled else { return event }
            default:
                guard self.mouseEnabled else { return event }
            }
            if let input = Self.input(from: event, ignoring: ignoredModifiers()) { onInput(input) }
            return nil
        }
    }

    func start(keyboard: Bool, mouse: Bool, onInput: @escaping (CapturedInput) -> Void) throws {
        stop()
        guard monitor != nil else { throw BridgeError("无法接收窗口的键鼠输入，请重新打开 RHID。") }
        if mouse {
            guard CGAssociateMouseAndMouseCursorPosition(0) == .success else {
                throw BridgeError("无法接管鼠标，请把窗口切到前台后重试。")
            }
            NSCursor.hide()
        }
        keyboardEnabled = keyboard
        mouseEnabled = mouse
        self.onInput = onInput
    }

    func stop() {
        onInput = nil
        if mouseEnabled {
            CGAssociateMouseAndMouseCursorPosition(1)
            NSCursor.unhide()
        }
        keyboardEnabled = false
        mouseEnabled = false
    }

    deinit {
        stop()
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    // macOS 虚拟键码 → USB HID Keyboard/Keypad Usage，文字布局由 iPhone 解释。
    private static let usage: [UInt16: UInt8] = [
        0:4, 1:22, 2:7, 3:9, 4:11, 5:10, 6:29, 7:27, 8:6, 9:25, 10:100,
        11:5, 12:20, 13:26, 14:8, 15:21, 16:28, 17:23, 18:30, 19:31, 20:32,
        21:33, 22:35, 23:34, 24:46, 25:38, 26:36, 27:45, 28:37, 29:39, 30:48,
        31:18, 32:24, 33:47, 34:12, 35:19, 36:40, 37:15, 38:13, 39:52, 40:14,
        41:51, 42:49, 43:54, 44:56, 45:17, 46:16, 47:55, 48:43, 49:44,
        50:53, 51:42, 53:41, 64:108, 65:99, 67:85, 69:87, 71:83, 75:84,
        76:88, 78:86, 79:109, 80:110, 81:103, 82:98, 83:89, 84:90, 85:91,
        86:92, 87:93, 88:94, 89:95, 90:111, 91:96, 92:97,
        96:62, 97:63, 98:64, 99:60, 100:65, 101:66, 103:68, 105:104,
        106:107, 107:105, 109:67, 111:69, 113:106, 114:73, 115:74, 116:75,
        117:76, 118:61, 119:77, 120:59, 121:78, 122:58, 123:80, 124:79, 125:81, 126:82
    ]

    static func input(from event: NSEvent, ignoring heldShortcutFlags: NSEvent.ModifierFlags = []) -> CapturedInput? {
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged:
            let modifiers = hidModifiers(event.modifierFlags, ignoring: heldShortcutFlags)
            if event.type == .flagsChanged && event.keyCode == 57 { return .key(.tap(57), modifiers: modifiers) }
            if let usage = usage[event.keyCode] {
                if event.type == .keyUp { return .key(.up(usage), modifiers: modifiers) }
                if event.type == .keyDown && !event.isARepeat { return .key(.down(usage), modifiers: modifiers) }
            }
            return .key(.modifiersOnly, modifiers: modifiers)
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return .move(x: event.deltaX, y: event.deltaY)
        case .scrollWheel:
            return .scroll(event.scrollingDeltaY / (event.hasPreciseScrollingDeltas ? 12 : 1))
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            return .button(index: event.buttonNumber, pressed: true)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            return .button(index: event.buttonNumber, pressed: false)
        default: return nil
        }
    }

    private static func hidModifiers(_ flags: NSEvent.ModifierFlags, ignoring heldShortcutFlags: NSEvent.ModifierFlags) -> UInt8 {
        // NX_DEVICE* 掩码可以区分两侧的 Control、Shift、Option、Command。
        let masks: [UInt] = [0x01, 0x02, 0x20, 0x08, 0x2000, 0x04, 0x40, 0x10]
        var modifiers: UInt8 = 0
        for (index, mask) in masks.enumerated() where flags.rawValue & mask != 0 {
            modifiers |= 1 << index
        }
        let generic: [NSEvent.ModifierFlags] = [.control, .shift, .option, .command]
        for (index, flag) in generic.enumerated() where heldShortcutFlags.contains(flag) {
            modifiers &= ~UInt8(0x11 << index)
        }
        for (index, flag) in generic.enumerated() where flags.contains(flag) && !heldShortcutFlags.contains(flag) {
            if modifiers & (0x11 << index) == 0 { modifiers |= 1 << index }
        }
        return modifiers
    }
}
