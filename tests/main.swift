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
expect(interrupted.suspendForwarding() == [UInt16(kVK_Tab)], "系统拦截中断时应释放已发往设备的主键")
expect(interrupted.keepOnMac(stroke(kVK_Tab, [], .keyUp), ignoring: []), "降级后不重复向设备发送释放")
expect(interrupted.keepOnMac(stroke(kVK_Tab, [.command]), ignoring: []), "拦截不可用时将已配置的系统组合留给 Mac")
expect(!interrupted.keepOnMac(stroke(kVK_ANSI_A), ignoring: []), "降级后普通按键仍能转发")

var exitKey = Shortcut.commandEscape
var enabled = true, attempted = 0, notices = [String]()
let capture = MacInputCapture(acceptsEvents: { false }, handleWindowEvent: { _ in false },
    ignoredModifiers: { [] }, bindings: { (exitKey, [ForwardedShortcut(shortcut: .commandTab, isEnabled: enabled)]) },
    endControl: { _ in fatalError("启动可选转发失败时不应退出控制") }, shortcutNotice: { notices.append($0) },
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
_ = feed("RHID2 0\n")
expect(port.needsName(11), "断开后清理会话名称")
_ = feed("RHIDN 23 -\n")
expect(!port.needsName(23), "未公开名称时停止重复请求")
var mouse = Mouse(buttons: 1, x: 140, y: -3, wheel: 0)
expect(mouse.takeReport() == [1,127,253,0] && mouse.takeReport() == [1,13,0,0], "相对移动报告")
expect(mouse.takeReport() == nil, "真实移动发送完毕后不再产生鼠标报告")
print("通过：协议兼容、四设备状态、名称分帧、重连、快捷键和鼠标报告。")
