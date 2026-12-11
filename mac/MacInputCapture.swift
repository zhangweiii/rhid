import AppKit

enum ControlEndReason: Equatable {
    case exit
    case lostFocus
    case interrupted(String)
}

struct ShortcutRouter {
    let exit: Shortcut
    let forwarded: [Shortcut]
    private let disabled: [Shortcut]
    private var pressed = Set<UInt16>()
    private var localKeys = Set<UInt16>()
    enum Action { case pass, forward, exit, consume }

    init(exit: Shortcut, forwarded: [Shortcut], disabled: [Shortcut] = []) {
        self.exit = exit
        self.forwarded = forwarded
        self.disabled = disabled
    }

    var exitNeedsTap: Bool { !exit.sameKeys(as: .escape) && !exit.sameKeys(as: .commandEscape) }

    mutating func releasePressed() -> Set<UInt16> {
        let releases = pressed
        pressed.removeAll()
        return releases
    }

    // 即使 macOS 没有为关闭的组合注册系统动作，窗口也应让它走本机事件路径。
    mutating func keepOnMac(_ event: NSEvent, ignoring flags: NSEvent.ModifierFlags) -> Bool {
        if event.type == .keyUp { return localKeys.remove(event.keyCode) != nil }
        guard event.type == .keyDown else { return false }
        if event.isARepeat { return localKeys.contains(event.keyCode) }
        guard disabled.contains(where: { $0.matches(event, ignoring: flags) }) else {
            localKeys.remove(event.keyCode)
            return false
        }
        localKeys.insert(event.keyCode)
        return true
    }

    mutating func route(_ event: NSEvent, ignoring flags: NSEvent.ModifierFlags) -> Action {
        guard event.type == .keyDown || event.type == .keyUp else { return .pass }
        if event.isARepeat { return pressed.contains(event.keyCode) ? .consume : .pass }
        return route(code: event.keyCode, modifiers: Shortcut.carbonFlags(event.modifierFlags.subtracting(flags)), down: event.type == .keyDown)
    }

    mutating func route(code: UInt16, modifiers: UInt32, down: Bool) -> Action {
        if !down { return pressed.remove(code) == nil ? .pass : .forward }
        if exit.code == UInt32(code), exit.modifiers == modifiers { return .exit }
        guard forwarded.contains(where: { $0.code == UInt32(code) && $0.modifiers == modifiers }) else { return .pass }
        return pressed.insert(code).inserted ? .forward : .consume
    }
}

final class MacInputCapture: InputCapture {
    typealias TapFactory = (CGEventMask, CGEventTapCallBack, UnsafeMutableRawPointer) -> CFMachPort?
    private var monitor: Any?
    private var onInput: ((CapturedInput) -> Void)?
    private var keyboardEnabled = false
    private var mouseEnabled = false
    private let acceptsEvents: () -> Bool
    private let handleWindowEvent: (NSEvent) -> Bool
    private let ignoredModifiers: () -> NSEvent.ModifierFlags
    private let bindings: () -> (exit: Shortcut, forwarded: [ForwardedShortcut])
    private let endControl: (ControlEndReason) -> Void
    private let shortcutNotice: (String) -> Void
    private let createTap: TapFactory
    private let associateCursor: (boolean_t) -> CGError
    private enum CursorState { case attached, detached, restoring }
    private var cursorState = CursorState.attached
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var router: ShortcutRouter?

    init(acceptsEvents: @escaping () -> Bool, handleWindowEvent: @escaping (NSEvent) -> Bool,
         ignoredModifiers: @escaping () -> NSEvent.ModifierFlags,
         bindings: @escaping () -> (exit: Shortcut, forwarded: [ForwardedShortcut]),
         endControl: @escaping (ControlEndReason) -> Void, shortcutNotice: @escaping (String) -> Void,
         associateCursor: @escaping (boolean_t) -> CGError = CGAssociateMouseAndMouseCursorPosition,
         createTap: @escaping TapFactory = { mask, callback, context in
             CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                               eventsOfInterest: mask, callback: callback, userInfo: context)
         }) {
        self.acceptsEvents = acceptsEvents
        self.handleWindowEvent = handleWindowEvent
        self.ignoredModifiers = ignoredModifiers
        self.bindings = bindings
        self.endControl = endControl
        self.shortcutNotice = shortcutNotice
        self.createTap = createTap
        self.associateCursor = associateCursor
        let types: NSEvent.EventTypeMask = [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .scrollWheel,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        monitor = NSEvent.addLocalMonitorForEvents(matching: types) { [weak self] event in
            guard let self else { return event }
            return self.handleLocalEvent(event)
        }
    }

    func handleLocalEvent(_ event: NSEvent) -> NSEvent? {
        restoreCursorIfNeeded()
        guard acceptsEvents() else {
            if onInput != nil {
                stop()
                endControl(.lostFocus)
            }
            return event
        }
        if handleWindowEvent(event) { return nil }
        guard let onInput else { return event }
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged:
            guard keyboardEnabled else { return event }
            if router?.keepOnMac(event, ignoring: ignoredModifiers()) == true { return event }
            if intercept(event) { return nil }
        default:
            guard mouseEnabled else { return event }
        }
        if let input = Self.input(from: event, ignoring: ignoredModifiers()) { onInput(input) }
        return nil
    }

    func start(keyboard: Bool, mouse: Bool, onInput: @escaping (CapturedInput) -> Void) throws {
        stop()
        guard cursorState == .attached else { throw BridgeError("正在恢复本机鼠标，请稍后再开始控制。") }
        guard monitor != nil else { throw BridgeError("无法接收窗口的键鼠输入，请重新打开 RHID。") }
        let keys = bindings()
        let activeKeys = keyboard ? keys.forwarded.filter(\.isEnabled).map(\.shortcut) : []
        let disabledKeys = keys.forwarded.filter { !$0.isEnabled }.map(\.shortcut)
        let session = ShortcutRouter(exit: keys.exit, forwarded: activeKeys, disabled: disabledKeys)
        router = session
        // 前台窗口自身可处理 Esc 和 ⌘Esc；系统级组合键接管需要辅助功能授权。
        if (!activeKeys.isEmpty || session.exitNeedsTap) && !startTap() {
            if session.exitNeedsTap {
                stop()
                throw BridgeError(Self.exitUnavailable)
            }
            let labels = activeKeys.map(\.label).joined(separator: "、")
            shortcutNotice("macOS 未允许 RHID 接管 \(labels)。窗口收到的按键仍会转发，可按 \(session.exit.label) 回到 Mac。")
        }
        if mouse {
            guard associateCursor(0) == .success else {
                stop()
                throw BridgeError("无法接管鼠标，请把窗口切到前台后重试。")
            }
            NSCursor.hide()
            cursorState = .detached
        }
        keyboardEnabled = keyboard
        mouseEnabled = mouse
        self.onInput = onInput
    }

    private static let exitUnavailable = "无法接管设置的返回快捷键。请允许 RHID 使用辅助功能，或将「回到 Mac」改为 ⌘Esc 后重试。"

    private func startTap() -> Bool {
        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue) | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        guard let port = createTap(mask, { _, type, event, context in
                    guard let context else { return Unmanaged.passUnretained(event) }
                    let owner = Unmanaged<MacInputCapture>.fromOpaque(context).takeUnretainedValue()
                    if type == .tapDisabledByTimeout, let port = owner.tap {
                        CGEvent.tapEnable(tap: port, enable: true)
                        owner.releaseInterceptedKeys()
                        if !CGEvent.tapIsEnabled(tap: port) { owner.handleTapDisabled() }
                    } else if type == .tapDisabledByUserInput {
                        owner.handleTapDisabled()
                    } else if owner.onInput != nil, owner.acceptsEvents(), let key = NSEvent(cgEvent: event),
                              owner.intercept(key) { return nil }
                    return Unmanaged.passUnretained(event)
                }, Unmanaged.passUnretained(self).toOpaque()) else { return false }
        tap = port
        tapSource = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        if CGEvent.tapIsEnabled(tap: port) { return true }
        stopTap()
        return false
    }

    private func releaseInterceptedKeys() {
        for code in router?.releasePressed() ?? [] {
            if let usage = Self.usage[code] { onInput?(.key(.up(usage), modifiers: 0)) }
        }
    }

    private func handleTapDisabled() {
        releaseInterceptedKeys()
        stopTap()
        if router?.exitNeedsTap == true {
            endControl(.interrupted(Self.exitUnavailable))
        } else if let exit = router?.exit {
            shortcutNotice("系统已暂停组合键接管。窗口收到的按键仍会转发，可按 \(exit.label) 回到 Mac。")
        }
    }

    private func intercept(_ event: NSEvent) -> Bool {
        let flags = ignoredModifiers()
        switch router?.route(event, ignoring: flags) {
        case .exit: endControl(.exit)
        case .forward:
            if let input = Self.input(from: event, ignoring: flags) { onInput?(input) }
        case .consume: break
        default: return false
        }
        return true
    }

    private func stopTap() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), tapSource, .commonModes) }
        tap = nil
        tapSource = nil
    }

    func stop() {
        stopTap()
        router = nil
        onInput = nil
        if cursorState == .detached {
            cursorState = .restoring
            NSCursor.unhide()
        }
        restoreCursorIfNeeded()
        keyboardEnabled = false
        mouseEnabled = false
    }

    private func restoreCursorIfNeeded() {
        if cursorState == .restoring, associateCursor(1) == .success { cursorState = .attached }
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
            // 抵消本机自然滚动反转，让发出的 HID 滚轮方向与鼠标直连被控端一致。
            let direction: Double = event.isDirectionInvertedFromDevice ? -1 : 1
            return .scroll(event.scrollingDeltaY * direction / (event.hasPreciseScrollingDeltas ? 12 : 1))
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

    static func keepAwakeKey(from event: NSEvent) -> KeepAwakeKey? {
        if event.type == .flagsChanged {
            let modifierKeys: [UInt16: (NSEvent.ModifierFlags, KeepAwakeKey)] = [
                59: (.control, .leftControl),
                62: (.control, .rightControl),
                56: (.shift, .leftShift),
                60: (.shift, .rightShift),
                58: (.option, KeepAwakeKey(modifiers: 0x04, usage: 0, label: "左 Option (⌥)")),
                61: (.option, KeepAwakeKey(modifiers: 0x40, usage: 0, label: "右 Option (⌥)")),
                55: (.command, KeepAwakeKey(modifiers: 0x08, usage: 0, label: "左 Command (⌘)")),
                54: (.command, KeepAwakeKey(modifiers: 0x80, usage: 0, label: "右 Command (⌘)"))
            ]
            guard let (flag, key) = modifierKeys[event.keyCode], event.modifierFlags.contains(flag) else { return nil }
            return key
        }
        guard event.type == .keyDown, event.keyCode != 53, let hidUsage = usage[event.keyCode], hidUsage <= 0x73 else { return nil }
        if let preset = KeepAwakeKey.presets.first(where: { $0.modifiers == 0 && $0.usage == hidUsage }) { return preset }
        let extraLabels: [UInt16: String] = [107: "F14", 113: "F15", 114: "Help", 71: "Clear"]
        let label = Shortcut.keyChoices.first(where: { $0.0 == UInt32(event.keyCode) })?.1
            ?? extraLabels[event.keyCode]
            ?? {
                let text = (event.charactersIgnoringModifiers ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? "HID \(hidUsage)" : text.uppercased()
            }()
        return KeepAwakeKey(modifiers: 0, usage: hidUsage, label: label)
    }
}
