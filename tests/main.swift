import AppKit
import Darwin
import Carbon

func expect(_ condition: Bool, _ message: String) {
    if !condition { fputs("验证失败：\(message)\n", stderr); exit(1) }
}

func key(_ flags: NSEvent.ModifierFlags) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                     windowNumber: 0, context: nil, characters: "k", charactersIgnoringModifiers: "k",
                     isARepeat: false, keyCode: UInt16(kVK_ANSI_K))!
}
let shortcut = Shortcut(event: key([.control, .command]))
expect(shortcut == .standard && Shortcut(event: key([])) == nil, "录制实际键码与修饰键")
let storedShortcut = try JSONEncoder().encode(shortcut)
expect(try JSONDecoder().decode(Shortcut.self, from: storedShortcut) == .standard, "自定义快捷键可以保存和恢复")
let prefs = UserDefaults(suiteName: "org.rhid.tests.\(UUID().uuidString)")!
let oldShortcut = Shortcut(event: key([.control, .option, .command]))!
prefs.set(try JSONEncoder().encode(oldShortcut), forKey: "shortcut")
expect(Shortcut.saved(in: prefs) == .standard && Shortcut.standard.label == "⌃⌘K", "旧默认组合升级为 Ctrl Cmd K")
prefs.set(try JSONEncoder().encode(oldShortcut), forKey: "shortcut")
expect(Shortcut.saved(in: prefs) == oldShortcut, "升级后仍能自定义为旧组合")
let selected = MacInputCapture.input(from: key([.control, .command]), ignoring: [.control, .command])
guard case .key(.down(14), modifiers: 0)? = selected else { fatalError("启动快捷键的修饰键不应传给手机") }
let modified = MacInputCapture.input(from: key([.control, .shift]))
guard case .key(.down(14), modifiers: 3)? = modified else { fatalError("macOS 修饰键需要转换为 HID 位图") }

func stroke(_ code: Int, _ flags: NSEvent.ModifierFlags = [], _ type: NSEvent.EventType = .keyDown,
            repeat repeating: Bool = false) -> NSEvent {
    NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                     context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: repeating,
                     keyCode: UInt16(code))!
}
let customExit = Shortcut(code: UInt32(kVK_Escape), modifiers: UInt32(controlKey | shiftKey), key: "Esc")
let presets = ForwardedShortcut.saved(in: prefs)
expect(presets.map(\.shortcut.label) == ["⌃←", "⌃→", "⌘Tab", "⌘空格"] && presets.allSatisfy { !$0.isEnabled }, "新安装显示四个关闭的预设")
var defaultRouting = ShortcutRouter(exit: .commandEscape, forwarded: [], disabled: presets.map(\.shortcut))
expect(defaultRouting.route(stroke(kVK_Escape, [.command]), ignoring: []) == .exit, "⌘Esc 回到 Mac")
expect(defaultRouting.route(stroke(kVK_Escape), ignoring: []) == .pass, "普通 Esc 仍然可转发")
expect(defaultRouting.route(stroke(kVK_Tab, [.command]), ignoring: []) == .pass, "关闭的组合不会被系统事件拦截器接管")
expect(defaultRouting.keepOnMac(stroke(kVK_Tab, [.command]), ignoring: []), "落到窗口的已关闭组合仍交给 Mac")
expect(defaultRouting.keepOnMac(stroke(kVK_Tab, [], .keyUp), ignoring: []), "先松开 Command 时 Tab 的释放也交给 Mac")
expect(!defaultRouting.keepOnMac(stroke(kVK_Tab), ignoring: []), "普通 Tab 仍然可以发送")
prefs.set(try JSONEncoder().encode([Shortcut.commandTab, customExit]), forKey: "forwardedShortcuts")
var migrated = ForwardedShortcut.saved(in: prefs)
expect(migrated.count == 5 && migrated.filter(\.isEnabled).map(\.shortcut) == [.commandTab, customExit], "保留旧版手动开启的预设与自定义项")
migrated[2].isEnabled = false
prefs.set(try JSONEncoder().encode(migrated), forKey: ForwardedShortcut.preferenceKey)
expect(ForwardedShortcut.saved(in: prefs).filter(\.isEnabled).map(\.shortcut) == [customExit], "再次加载不会从旧偏好重新启用已关闭的组合")
var routing = ShortcutRouter(exit: customExit, forwarded: [.commandTab])
expect(routing.route(stroke(kVK_Tab, [.command]), ignoring: []) == .forward, "接管配置的 ⌘Tab")
expect(routing.route(stroke(kVK_Tab, [.command], repeat: true), ignoring: []) == .consume, "持续按住组合键不重复发送按下")
expect(routing.route(stroke(kVK_Tab, [], .keyUp), ignoring: []) == .forward, "先松开修饰键仍发送主键释放")
expect(routing.route(stroke(kVK_Tab, [], .keyUp), ignoring: []) == .pass, "已释放的主键不会被重复拦截")
expect(routing.route(stroke(kVK_Tab, [.command, .shift]), ignoring: []) == .pass, "未配置的组合沿用原来的路径")
expect(routing.route(stroke(kVK_Escape), ignoring: []) == .pass, "改绑后普通 Esc 可以发送到被控端")
expect(routing.route(stroke(kVK_Escape, [.control, .shift]), ignoring: []) == .exit, "配置的组合可退出控制")
expect(routing.route(stroke(kVK_Tab, [.command, .control]), ignoring: [.control]) == .forward, "忽略启动控制时残留的修饰键")
guard case .key(.down(43), modifiers: 8)? = MacInputCapture.input(from: stroke(kVK_Tab, [.command])) else {
    fatalError("被拦截的 ⌘Tab 应转换为被控端的 GUI + Tab")
}

var interrupted = ShortcutRouter(exit: .commandEscape, forwarded: [.commandTab])
expect(interrupted.route(stroke(kVK_Tab, [.command]), ignoring: []) == .forward, "已授权时转发系统组合键")
expect(interrupted.releasePressed() == [UInt16(kVK_Tab)], "系统拦截超时时应释放已发往设备的主键")
expect(interrupted.route(stroke(kVK_Tab, [.command]), ignoring: []) == .forward, "超时恢复后仍接管已开启的组合")
expect(interrupted.route(code: UInt16(kVK_Tab), modifiers: UInt32(cmdKey), down: true) == .consume, "两个入口收到同一次按下只转发一次")
expect(interrupted.route(code: UInt16(kVK_Tab), modifiers: 0, down: false) == .forward, "不同入口收到的按下和释放可以配对")

let customForward = Shortcut(code: UInt32(kVK_ANSI_S), modifiers: UInt32(cmdKey | shiftKey), key: "S")
let combinations = Shortcut.forwardingPresets + [customForward]
for off in combinations {
    let active = combinations.filter { !$0.sameKeys(as: off) }
    var keys = ShortcutRouter(exit: .commandEscape, forwarded: active, disabled: [off])
    for key in combinations {
        let down = stroke(Int(key.code), key.eventFlags)
        let up = stroke(Int(key.code), [], .keyUp)
        if key.sameKeys(as: off) {
            expect(keys.route(down, ignoring: []) == .pass && keys.keepOnMac(down, ignoring: []), "关闭的 \(key.label) 留给 Mac")
            expect(keys.keepOnMac(up, ignoring: []), "关闭的 \(key.label) 完整释放")
        } else {
            expect(keys.route(down, ignoring: []) == .forward, "仅关闭 \(off.label) 后仍能转发 \(key.label)")
            expect(keys.route(up, ignoring: []) == .forward, "\(key.label) 在修饰键先松开时仍能释放")
        }
    }
}

var exitKey = Shortcut.commandEscape
var enabled = true, attempted = 0, notices = [String]()
var pointerCalls = [boolean_t]()
var failFirstRestore = true
let capture = MacInputCapture(acceptsEvents: { false }, handleWindowEvent: { _ in false },
    ignoredModifiers: { [] }, bindings: { (exitKey, [ForwardedShortcut(shortcut: .commandTab, isEnabled: enabled)]) },
    endControl: { _ in fatalError("启动可选转发失败时不应退出控制") }, shortcutNotice: { notices.append($0) },
    associateCursor: { attached in
        pointerCalls.append(attached)
        if attached == 1 && failFirstRestore { failFirstRestore = false; return .failure }
        return .success
    },
    createTap: { _, _, _ in attempted += 1; return nil })
for key in [Shortcut.commandEscape, .escape] {
    exitKey = key
    try capture.start(keyboard: true, mouse: false) { _ in }
    capture.stop()
}
expect(attempted == 2 && notices.count == 2, "可选系统转发失败仍能启动，两种窗口返回键均可用")
enabled = false
try capture.start(keyboard: true, mouse: false) { _ in }
capture.stop()
expect(attempted == 2 && notices.count == 2, "关闭开关时完全跳过系统拦截")
exitKey = customExit
do {
    try capture.start(keyboard: true, mouse: false) { _ in }
    fatalError("无法保证自定义退出键时不应开始捕获")
} catch let error as BridgeError {
    expect(error.message.contains("⌘Esc"), "说明可用的返回键")
}
exitKey = .commandEscape
enabled = true
try capture.start(keyboard: true, mouse: true) { _ in }
expect(pointerCalls == [0], "系统组合键接管失败时，鼠标仍须独占被控端")
capture.stop()
capture.stop()
capture.stop()
expect(pointerCalls == [0, 1, 1], "退出时恢复本机鼠标，系统暂时拒绝恢复时重试")
pointerCalls.removeAll()
enabled = false
try capture.start(keyboard: true, mouse: true) { _ in }
expect(pointerCalls == [0], "组合键关闭时同样独占鼠标")
capture.stop()
capture.stop()
expect(pointerCalls == [0, 1], "重复结束控制不会重复恢复或显示鼠标")

var mouseInputs = [CapturedInput]()
var mouseAssociation = [boolean_t]()
var rejectMouseCapture = false
var mouseIsForeground = true
var mouseEndReasons = [ControlEndReason]()
let mouseCapture = MacInputCapture(acceptsEvents: { mouseIsForeground }, handleWindowEvent: { _ in false },
    ignoredModifiers: { [] }, bindings: { (.commandEscape, [ForwardedShortcut(shortcut: .commandTab, isEnabled: true)]) },
    endControl: { reason in mouseEndReasons.append(reason) }, shortcutNotice: { _ in },
    associateCursor: { attached in
        mouseAssociation.append(attached)
        return attached == 0 && rejectMouseCapture ? .failure : .success
    },
    createTap: { _, _, _ in nil })
let click = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
    windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
try mouseCapture.start(keyboard: true, mouse: true) { mouseInputs.append($0) }
expect(mouseAssociation == [0], "接管本机鼠标后才开始转发")
expect(mouseCapture.handleLocalEvent(click) == nil, "控制期间的点击由被控端独占")
expect(mouseInputs.count == 1, "鼠标点击只转发一次")
mouseCapture.stop()
expect(mouseAssociation == [0, 1], "返回 Mac 时恢复本机鼠标")
expect(mouseCapture.handleLocalEvent(click) != nil && mouseInputs.count == 1, "返回后本机接收点击且停止转发")
mouseAssociation.removeAll()
try mouseCapture.start(keyboard: true, mouse: true) { mouseInputs.append($0) }
mouseIsForeground = false
expect(mouseCapture.handleLocalEvent(click) != nil, "失焦后鼠标事件交还本机")
expect(mouseAssociation == [0, 1] && mouseEndReasons == [.lostFocus], "收到失焦后的首个事件就释放鼠标，且按失焦路径退出不抢回焦点")
_ = mouseCapture.handleLocalEvent(click)
expect(mouseEndReasons.count == 1 && mouseInputs.count == 1, "失焦后不重复退出或继续转发")
mouseIsForeground = true
rejectMouseCapture = true
do {
    try mouseCapture.start(keyboard: true, mouse: true) { mouseInputs.append($0) }
    fatalError("鼠标接管失败时不应继续控制")
} catch let error as BridgeError {
    expect(error.message.contains("鼠标"), "鼠标接管失败时说明原因")
}
expect(mouseCapture.handleLocalEvent(click) != nil && mouseInputs.count == 1, "接管失败后点击交还本机，避免双端同时操作")

// 即使系统拦截不可用，也要验证送达前台窗口的完整 HID 报告以及退出键路由。
var fallbackEnds = [ControlEndReason]()
let fallback = MacInputCapture(acceptsEvents: { true }, handleWindowEvent: { _ in false },
    ignoredModifiers: { [] }, bindings: { (.commandEscape, combinations.map { ForwardedShortcut(shortcut: $0, isEnabled: true) }) },
    endControl: { fallbackEnds.append($0) }, shortcutNotice: { _ in }, createTap: { _, _, _ in nil })
var frames = [[UInt8]](), inputReports = InputReports()
try fallback.start(keyboard: true, mouse: false) { input in
    inputReports.handle(input) { _, report in frames.append(report) }
}
let expectedKeys: [(UInt8, UInt8)] = [(1,80), (1,79), (8,43), (8,44), (10,22)]
for (key, (modifiers, usage)) in zip(combinations, expectedKeys) {
    frames.removeAll()
    expect(fallback.handleLocalEvent(stroke(Int(key.code), key.eventFlags)) == nil, "窗口接管 \(key.label)")
    expect(fallback.handleLocalEvent(stroke(Int(key.code), [], .keyUp)) == nil, "窗口接管 \(key.label) 的松键")
    expect(frames == [[modifiers,0,usage,0,0,0,0,0], [0,0,0,0,0,0,0,0]], "\(key.label) 通过前台回退路径完整发送")
}
expect(fallback.handleLocalEvent(stroke(kVK_Escape, [.command])) == nil && fallbackEnds == [.exit], "⌘Esc 走主动退出路径")
fallback.stop()
expect(fallback.handleLocalEvent(stroke(kVK_Tab, [.command])) != nil, "结束控制后窗口不再拦截")

// 验证辅助功能权限重置逻辑：缺少 Bundle ID 时绝不执行全局 tccutil 重置，正常情况下先重置再打开引导。
var resetCalls = [String]()
var promptCalls = 0
var resetResult: Bool?
AccessibilityAccess.resetAndRequest(bundleID: nil, runReset: { resetCalls.append($0); return true },
    openPrompt: { promptCalls += 1 }, completion: { resetResult = $0 })
expect(resetCalls.isEmpty && promptCalls == 1 && resetResult == false, "缺少 Bundle ID 时不调用 tccutil，仍打开系统设置")
resetResult = nil
AccessibilityAccess.resetAndRequest(bundleID: "", runReset: { resetCalls.append($0); return true },
    openPrompt: { promptCalls += 1 }, completion: { resetResult = $0 })
expect(resetCalls.isEmpty && promptCalls == 2 && resetResult == false, "空 Bundle ID 同样禁止无参数重置")
var order = [String]()
let done = DispatchSemaphore(value: 0)
DispatchQueue.global().async {
    AccessibilityAccess.resetAndRequest(bundleID: "org.rhid.desktop", runReset: { id in
        order.append("reset:\(id)")
        return true
    }, openPrompt: {
        order.append("prompt:\(Thread.isMainThread)")
    }, completion: { ok in
        order.append("done:\(ok):\(Thread.isMainThread)")
        done.signal()
    })
}
let deadline = Date(timeIntervalSinceNow: 2)
while done.wait(timeout: .now()) == .timedOut && Date() < deadline {
    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
}
expect(order == ["reset:org.rhid.desktop", "prompt:true", "done:true:true"], "有效 Bundle ID 按顺序清除旧记录并在主线程打开引导")

let tokens = (1...4).map { "\($0)/\(10 + $0)/3/02:00:00:00:00:0\($0)" }.joined(separator: " ")
expect(BridgeStatus("RHID2 13 \(tokens)")?.peers.count == 4, "解析四台并发设备")
expect(BridgeStatus("RHID2 0 \(tokens)")?.isAtCapacity == true, "全部连接位占用时显示配对提示")
expect(BridgeStatus("RHID2 0 4/14/3/02:00:00:00:00:04")?.isAtCapacity == false, "设备编号较大时仍按在线数量判断")
expect(BridgeStatus("RHID2 999 \(tokens)") == nil, "拒绝过期目标")
expect(BridgeStatus("RHID1 3 0 1")?.activeToken == 0, "兼容旧协议")

var master: Int32 = -1, slave: Int32 = -1
var path = [CChar](repeating: 0, count: 128)
expect(openpty(&master, &slave, &path, nil, nil) == 0, "打开测试伪串口")
defer { close(master); close(slave) }
let port = try SerialLink(path: String(cString: path))
func feed(_ text: String) -> [BridgeStatus] {
    let bytes = Array(text.utf8)
    _ = bytes.withUnsafeBytes { Darwin.write(master, $0.baseAddress!, $0.count) }
    usleep(12000)
    return try! port.readStatus()
}
let name = "测试手机"
let hex = name.utf8.map { String(format: "%02X", $0) }.joined()
expect(feed("RHIDN 11 \(hex.prefix(5))").isEmpty, "缓冲不完整帧")
let result = feed("\(hex.dropFirst(5))\nRHID2 0 \(tokens)\nRHID1 0 0 0\n")
expect(result.count == 1 && result.first?.peers.first?.remoteName == name, "识别 UTF-8 名称并忽略兼容帧")
let reverse = feed("RHID2 0 \(tokens)\nRHIDN 12 \(hex)\n")
expect(reverse.last?.peers[1].remoteName == name, "状态先于名称到达时也要展示名称")
let bonded = feed("RHIDV 3\nRHID2 0 1/11/3/02:00:00:00:00:01\nRHIDB 02:00:00:00:00:01 02:00:00:00:00:02 02:00:00:00:00:03 02:00:00:00:00:04\n").last
expect(bonded?.supportsBonds == true && bonded?.isBondCapacityFull == true, "识别满配对上限")
expect(bonded?.offlineBondedAddresses == ["02:00:00:00:00:02", "02:00:00:00:00:03", "02:00:00:00:00:04"], "区分在线与离线已配对设备")
_ = feed("RHID2 0\nRHIDB\n")
expect(port.needsName(11), "断开后清理会话名称")
_ = feed("RHIDN 23 -\n")
expect(!port.needsName(23), "未公开名称时停止重复请求")
func scrollEvent(units: CGScrollEventUnit, value: Int32, inverted: Bool) -> NSEvent {
    let cg = CGEvent(scrollWheelEvent2Source: nil, units: units, wheelCount: 1, wheel1: value, wheel2: 0, wheel3: 0)!
    // CoreGraphics 内部字段 137 对应 NSEvent.isDirectionInvertedFromDevice。
    cg.setIntegerValueField(CGEventField(rawValue: 137)!, value: inverted ? 1 : 0)
    return NSEvent(cgEvent: cg)!
}
guard case .scroll(-2)? = MacInputCapture.input(from: scrollEvent(units: .line, value: -2, inverted: false)) else {
    fatalError("关闭自然滚动时应保持原始鼠标滚轮方向")
}
guard case .scroll(-2)? = MacInputCapture.input(from: scrollEvent(units: .line, value: 2, inverted: true)) else {
    fatalError("开启自然滚动时应抵消本机反转，发出与直连一致的鼠标滚轮方向")
}
guard case .scroll(-2)? = MacInputCapture.input(from: scrollEvent(units: .pixel, value: -24, inverted: false)) else {
    fatalError("关闭自然滚动时精准滚轮应按比例缩放并保持方向")
}
guard case .scroll(-2)? = MacInputCapture.input(from: scrollEvent(units: .pixel, value: 24, inverted: true)) else {
    fatalError("开启自然滚动时精准滚轮应抵消本机反转")
}

func modifierEvent(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags) -> NSEvent {
    NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: 0,
                     windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                     isARepeat: false, keyCode: keyCode)!
}
expect(MacInputCapture.keepAwakeKey(from: modifierEvent(62, [.control])) == .rightControl, "录制右 Control 修饰键")
expect(MacInputCapture.keepAwakeKey(from: modifierEvent(62, [])) == nil, "忽略修饰键释放事件")
expect(MacInputCapture.keepAwakeKey(from: modifierEvent(56, [.shift])) == .leftShift, "录制左 Shift 修饰键")
expect(MacInputCapture.keepAwakeKey(from: stroke(106)) == .f16, "录制 F16 功能键")
expect(MacInputCapture.keepAwakeKey(from: stroke(kVK_Space)) == KeepAwakeKey(modifiers: 0, usage: 44, label: "空格"), "录制自定义普通键")
expect(MacInputCapture.keepAwakeKey(from: stroke(kVK_Escape)) == nil, "Esc 保留用于取消录制")

var mouse = Mouse(buttons: 1, x: 140, y: -3, wheel: 0)
expect(mouse.takeReport() == [1,127,253,0] && mouse.takeReport() == [1,13,0,0], "相对移动报告")
expect(mouse.takeReport() == nil, "真实移动发送完毕后不再产生鼠标报告")
print("通过：协议兼容、四设备状态、名称分帧、重连、快捷键和鼠标报告。")
