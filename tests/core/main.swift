import Foundation

// 内存串口使用真实的命令编码、分帧和设备状态解析。
final class MemorySerial: SerialTransport {
    var received: [[UInt8]] = []
    var written: [String] = []

    func read(into buffer: inout [UInt8]) throws -> Int {
        guard !received.isEmpty else { return 0 }
        let chunk = received.removeFirst()
        precondition(chunk.count <= buffer.count)
        buffer.replaceSubrange(0..<chunk.count, with: chunk)
        return chunk.count
    }

    func write(_ bytes: [UInt8]) throws { written.append(String(decoding: bytes, as: UTF8.self)) }
}

var sequence = ShortcutSequence()
sequence.phase = .held(10)
precondition(!sequence.advance(to: 10.4) && sequence.phase == .held(10), "数字直选前不弹窗")
sequence.release(at: 10.45)
precondition(!sequence.advance(to: 10.8) && sequence.phase == .released(10.45), "松开后仍可立即选择数字")
precondition(!sequence.advance(to: 11.4) && sequence.phase == .idle, "短按超时静默取消")
sequence.phase = .held(20)
precondition(sequence.advance(to: 20.7) && !sequence.advance(to: 21), "长按只显示一次")

let serial = MemorySerial()
let link = SerialLink(transport: serial)
serial.received = ["RHID2 0 1/11/3/", "02:00:00:00:00:01\nRHIDN 11 506164\n"].map { Array($0.utf8) }
let initial = try link.readStatus().last
precondition(initial?.peers.first?.remoteName == "Pad")
precondition(initial?.supportsBonds == false && initial?.bondedAddresses.isEmpty == true, "旧固件无 RHIDB 时保持兼容")

serial.received = ["RHIDV 3\nRHID2 0 1/11/3/02:00:00:00:00:01\nRHIDB 02:00:00:00:00:01 02:00:", "00:00:00:02\n"].map { Array($0.utf8) }
let withBonds = try link.readStatus().last
precondition(withBonds?.firmwareRevision == 3 && withBonds?.supportsBonds == true)
precondition(withBonds?.bondedAddresses == ["02:00:00:00:00:01", "02:00:00:00:00:02"])
precondition(withBonds?.offlineBondedAddresses == ["02:00:00:00:00:02"], "已配对但未连接的设备应单独列出")
precondition(withBonds?.isBonded("02:00:00:00:00:01") == true && withBonds?.isBonded("02:00:00:00:00:03") == false)
precondition(withBonds?.description == "Pad（键盘和鼠标），02:00:00:00:00:02（未连接）")

serial.received = ["RHID2 0\nRHIDB bad-addr\n"].map { Array($0.utf8) }
let afterInvalidBonds = try link.readStatus().last
precondition(afterInvalidBonds?.bondedAddresses == ["02:00:00:00:00:01", "02:00:00:00:00:02"], "忽略格式错误的 RHIDB")

serial.received = ["RHID2 0\nRHIDB\n"].map { Array($0.utf8) }
let clearedBonds = try link.readStatus().last
precondition(clearedBonds?.supportsBonds == true && clearedBonds?.bondedAddresses.isEmpty == true, "空 RHIDB 清空配对列表")
precondition(SerialLink.unpairCommand(for: "02:aa:bb:cc:dd:01") == "U02AABBCCDD01")
precondition(SerialLink.unpairCommand(for: "invalid") == nil)

func versionedStatus(_ chunks: [String]) throws -> BridgeStatus {
    let serial = MemorySerial()
    serial.received = chunks.map { Array($0.utf8) }
    return try SerialLink(transport: serial).readStatus().last!
}
let oldBoard = try versionedStatus(["RHID1 0 0 0\n"])
precondition(oldBoard.firmwareRevision == nil && oldBoard.offersFirmware(1), "未报告版本时保留可选安装入口")
let currentBoard = try versionedStatus(["RHID", "V 10\nRHID2 0\nRHID1 0 0 0\n"])
precondition(currentBoard.firmwareRevision == 10 && !currentBoard.legacy)
precondition(!currentBoard.offersFirmware(10) && !currentBoard.offersFirmware(2) && currentBoard.offersFirmware(11))
let unknown = try versionedStatus(["RHIDV abc\nRHID2 0\n"])
precondition(unknown.firmwareRevision == nil && unknown.offersFirmware(1))

var reports = InputReports()
func send(_ input: CapturedInput) throws { try reports.handle(input, send: link.sendReport) }
try send(.key(.down(4), modifiers: 2))
try send(.key(.down(4), modifiers: 2))
try send(.key(.up(4), modifiers: 0))
try send(.key(.tap(57), modifiers: 0))
precondition(serial.written == ["K0200040000000000\n", "K0000000000000000\n",
                                "K0000390000000000\n", "K0000000000000000\n"])
serial.written.removeAll()
try send(.move(x: 140, y: -2))
try send(.scroll(1))
try send(.button(index: 0, pressed: true))
try send(.button(index: 0, pressed: false))
precondition(serial.written == ["M007FFE01\n", "M000D0000\n", "M01000000\n", "M00000000\n"])
precondition(reports.takeMouseReport() == nil)

// 防休眠配置、持久化与多设备独立调度验证。
let keepPrefs = UserDefaults(suiteName: "org.rhid.core.tests.\(UUID().uuidString)")!
var keepConfig = KeepAwakeConfig.saved(in: keepPrefs)
precondition(keepConfig.mode == .key && keepConfig.key == .rightControl && keepConfig.intervalSeconds == 60, "默认使用右 Control 每 60 秒保活")
precondition(keepConfig.command(for: 0x0B) == "WK0000000B1000", "默认右 Control 指令格式")
keepConfig.setEnabled(true, for: "02:00:00:00:00:01")
keepConfig.setEnabled(true, for: "02:00:00:00:00:02")
keepConfig.save(in: keepPrefs)
let reloadedConfig = KeepAwakeConfig.saved(in: keepPrefs)
precondition(reloadedConfig.isEnabled(for: "02:00:00:00:00:01") && reloadedConfig.isEnabled(for: "02:00:00:00:00:02"))
precondition(!reloadedConfig.isEnabled(for: "02:00:00:00:00:03"))

var scheduler = KeepAwakeScheduler()
let v1Status = try versionedStatus(["RHIDV 1\nRHID2 0 1/11/3/02:00:00:00:00:01 2/12/1/02:00:00:00:00:02 3/13/3/02:00:00:00:00:03\n"])
precondition(scheduler.dueCommands(status: v1Status, activeToken: nil, config: keepConfig, now: 100).isEmpty, "旧版固件不发送定向防休眠指令")
precondition(scheduler.dueCommands(status: v1Status, activeToken: nil, config: keepConfig, now: 200).isEmpty)

let v2Status = try versionedStatus(["RHIDV 2\nRHID2 0 1/11/3/02:00:00:00:00:01 2/12/1/02:00:00:00:00:02 3/13/3/02:00:00:00:00:03\n"])
precondition(scheduler.dueCommands(status: v2Status, activeToken: nil, config: keepConfig, now: 100).isEmpty, "刚连接或刚开启先等待一个周期")
precondition(scheduler.dueCommands(status: v2Status, activeToken: nil, config: keepConfig, now: 159).isEmpty)
precondition(scheduler.dueCommands(status: v2Status, activeToken: nil, config: keepConfig, now: 160) == ["WK0000000B1000", "WK0000000C1000"], "多个开启设备独立触发，未开启设备不触发")
precondition(scheduler.dueCommands(status: v2Status, activeToken: 11, config: keepConfig, now: 220) == ["WK0000000C1000"], "主动控制设备 11 时跳过该设备，不影响后台设备 12")
precondition(scheduler.dueCommands(status: v2Status, activeToken: nil, config: keepConfig, now: 221).isEmpty, "退出控制设备 11 后重新计时")
precondition(scheduler.dueCommands(status: v2Status, activeToken: nil, config: keepConfig, now: 280) == ["WK0000000B1000", "WK0000000C1000"])

keepConfig.key = .f16
precondition(keepConfig.command(for: 12) == "WK0000000C006B", "自定义功能键 F16 指令编码")
keepConfig.mode = .mouse
keepConfig.intervalSeconds = 30
precondition(scheduler.dueCommands(status: v2Status, activeToken: nil, config: keepConfig, now: 281).isEmpty, "缩短间隔后按新间隔钳制")
precondition(scheduler.dueCommands(status: v2Status, activeToken: nil, config: keepConfig, now: 311) == ["WM0000000B"], "鼠标微动模式仅向订阅鼠标的设备发送")
print("通过：共享层的键盘、鼠标、串口编码、分帧、设备名称、快捷键计时和防休眠调度。")
