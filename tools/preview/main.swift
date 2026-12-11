// 用虚构的蓝牙设备通过真实串口协议渲染 README 配图。
import AppKit
import Darwin

var master: Int32 = -1, slave: Int32 = -1
var path = [CChar](repeating: 0, count: 128)
guard openpty(&master, &slave, &path, nil, nil) == 0 else { exit(1) }
_ = fcntl(master, F_SETFL, O_NONBLOCK)
let names: [UInt32: String] = [11: "工作手机", 12: "iPad Air"]
let statusLine = "RHIDV 3\nRHID2 0 1/11/3/02:00:00:00:00:01 2/12/3/02:00:00:00:00:02\nRHIDB 02:00:00:00:00:01 02:00:00:00:00:02\n"
let app = NSApplication.shared
app.appearance = NSAppearance(named: .aqua)
app.setActivationPolicy(.accessory)
let prefs = UserDefaults(suiteName: "org.rhid.preview.\(UUID().uuidString)")!
let controller = BridgeController(path: String(cString: path), preferences: prefs)
app.delegate = controller
var buffer = ""
let start = ProcessInfo.processInfo.systemUptime
let clock = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { _ in
    var bytes = [UInt8](repeating: 0, count: 256)
    let count = read(master, &bytes, bytes.count)
    if count > 0 { buffer += String(decoding: bytes.prefix(count), as: UTF8.self) }
    while let end = buffer.firstIndex(of: "\n") {
        let command = String(buffer[..<end])
        buffer.removeSubrange(...end)
        var response = ""
        if command == "?" { response = statusLine }
        if command.hasPrefix("N"), let id = UInt32(command.dropFirst(), radix: 16), let name = names[id] {
            response = "RHIDN \(id) " + name.utf8.map { String(format: "%02X", $0) }.joined() + "\n"
        }
        let data = Array(response.utf8)
        if !data.isEmpty { _ = data.withUnsafeBytes { write(master, $0.baseAddress!, $0.count) } }
    }
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    if elapsed > 9 { fputs("预览未取得演示设备\n", stderr); exit(1) }
    guard elapsed > 2, controller.status?.peers.compactMap(\.remoteName).count == 2,
          let view = controller.window.contentView else { return }
    view.layoutSubtreeIfNeeded()
    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
    view.cacheDisplay(in: view.bounds, to: bitmap)
    try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
    exit(0)
}
app.run()
