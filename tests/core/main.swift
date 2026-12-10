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
let peers = try link.readStatus().last?.peers
precondition(peers?.first?.remoteName == "Pad")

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
print("通过：共享层的键盘、鼠标、串口编码、分帧、设备名称和快捷键计时。")
