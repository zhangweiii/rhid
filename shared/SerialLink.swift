import Foundation

struct BridgeError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

let maximumPeers = 4
let maximumBonds = 4

struct BridgePeer: Equatable {
    let slot: Int
    let token: UInt32
    let mask: Int
    let address: String

    var remoteName: String? = nil
    var title: String { remoteName ?? "蓝牙设备 \(slot)" }
    var capabilities: String { ["正在连接", "键盘", "鼠标", "键盘和鼠标"][mask] }
}

struct BridgeStatus: Equatable {
    var firmwareRevision: UInt32?
    func offersFirmware(_ bundled: UInt32) -> Bool { firmwareRevision.map { $0 < bundled } ?? true }
    var peers: [BridgePeer]
    var bondedAddresses: [String] = []
    let activeToken: UInt32?
    let legacy: Bool
    var supportsBonds = false
    var isAtCapacity: Bool { !legacy && peers.count == maximumPeers }
    var isBondCapacityFull: Bool { supportsBonds && bondedAddresses.count >= maximumBonds }
    var offlineBondedAddresses: [String] {
        let connected = Set(peers.map { $0.address.lowercased() })
        return bondedAddresses.filter { !connected.contains($0) }
    }

    func isBonded(_ address: String) -> Bool {
        let normalized = address.lowercased()
        return !normalized.isEmpty && bondedAddresses.contains(normalized)
    }

    static func isValidAddress(_ text: Substring) -> Bool {
        let octets = text.split(separator: ":")
        return octets.count == 6 && octets.allSatisfy { $0.count == 2 && UInt8($0, radix: 16) != nil }
    }

    init?(_ line: String) {
        let parts = line.split(separator: " ")
        if parts.first == "RHID1" {
            guard parts.count == 4, let mask = Int(parts[1]), (0...3).contains(mask),
                  let token = UInt32(parts[2]), ["0", "1"].contains(parts[3]) else { return nil }
            peers = mask == 0 ? [] : [BridgePeer(slot: 1, token: token, mask: mask, address: "")]
            activeToken = parts[3] == "1" ? token : nil
            legacy = true
            return
        }
        guard (2...(2 + maximumPeers)).contains(parts.count), parts[0] == "RHID2", let active = UInt32(parts[1]) else { return nil }
        var devices = [BridgePeer]()
        for item in parts.dropFirst(2) {
            let fields = item.split(separator: "/")
            guard fields.count == 4, let slot = Int(fields[0]), (1...maximumPeers).contains(slot),
                  let token = UInt32(fields[1]), token != 0, let mask = Int(fields[2]), (0...3).contains(mask),
                  !devices.contains(where: { $0.slot == slot || $0.token == token }) else { return nil }
            guard BridgeStatus.isValidAddress(fields[3]) else { return nil }
            devices.append(BridgePeer(slot: slot, token: token, mask: mask, address: String(fields[3])))
        }
        guard active == 0 || devices.contains(where: { $0.token == active && $0.mask != 0 }) else { return nil }
        peers = devices
        activeToken = active == 0 ? nil : active
        legacy = false
    }

    var description: String {
        let online = peers.map { peer in
            "\(peer.title)（\(peer.capabilities)）" + (peer.token == activeToken ? " 正在转发" : "")
        }
        let offline = offlineBondedAddresses.map { "\($0.uppercased())（未连接）" }
        let all = online + offline
        guard !all.isEmpty else { return "等待蓝牙设备连接" }
        return all.joined(separator: "，")
    }
}

final class SerialLink {
    private let transport: any SerialTransport
    private var incoming = [UInt8]()
    private var discardLine = false
    private var sawMultiDeviceStatus = false
    private var sawBonds = false
    private var bondedAddresses = [String]()
    private var revision: UInt32?
    private var names: [UInt32: String] = [:]

    func needsName(_ token: UInt32) -> Bool { names[token] == nil }

    static func unpairCommand(for address: String) -> String? {
        guard BridgeStatus.isValidAddress(address[...]) else { return nil }
        return "U" + address.replacingOccurrences(of: ":", with: "").uppercased()
    }

    private func readBonds(_ line: String) {
        let parts = line.split(separator: " ")
        guard parts.first == "RHIDB", parts.count <= 1 + maximumBonds else { return }
        var addresses = [String]()
        for item in parts.dropFirst() {
            guard BridgeStatus.isValidAddress(item) else { return }
            let normalized = String(item).lowercased()
            if !addresses.contains(normalized) { addresses.append(normalized) }
        }
        bondedAddresses = addresses
        sawBonds = true
    }

    private func readName(_ line: String) {
        let parts = line.split(separator: " ")
        guard parts.count == 3, parts[0] == "RHIDN", let token = UInt32(parts[1]) else { return }
        if parts[2] == "-" { names[token] = ""; return }
        guard parts[2].count <= 128, parts[2].count.isMultiple(of: 2) else { return }
        var bytes = [UInt8]()
        var i = parts[2].startIndex
        while i < parts[2].endIndex {
            let end = parts[2].index(i, offsetBy: 2)
            guard let byte = UInt8(parts[2][i..<end], radix: 16) else { return }
            bytes.append(byte)
            i = end
        }
        // 截断在多字节字符中间时，保留前面完整的名称。
        while !bytes.isEmpty && String(bytes: bytes, encoding: .utf8) == nil { bytes.removeLast() }
        let text = String(decoding: bytes, as: UTF8.self)
        names[token] = text.components(separatedBy: .controlCharacters).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    init(transport: any SerialTransport) {
        self.transport = transport
    }

    func send(_ line: String) throws {
        try transport.write(Array((line + "\n").utf8))
    }

    func sendReport(_ type: String, _ bytes: [UInt8]) throws {
        let digits = Array("0123456789ABCDEF".utf8)
        let hex = bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }
        try send(type + String(decoding: hex, as: UTF8.self))
    }

    func readStatus() throws -> [BridgeStatus] {
        var statuses = [BridgeStatus]()
        var bytes = [UInt8](repeating: 0, count: 512)
        while true {
            let count = try transport.read(into: &bytes)
            if count == 0 { break }
            for byte in bytes.prefix(count) {
                if byte == 10 {
                    if !discardLine {
                        let line = String(decoding: incoming, as: UTF8.self)
                        if line == "RHIDB" || line.hasPrefix("RHIDB ") { readBonds(line) }
                        if line.hasPrefix("RHIDN ") { readName(line) }
                        if line.hasPrefix("RHIDV "), let value = UInt32(line.dropFirst(6)), value > 0 {
                            revision = value
                        }
                        if var status = BridgeStatus(line) {
                            status.firmwareRevision = revision
                            if !status.legacy { sawMultiDeviceStatus = true }
                            if !status.legacy || !sawMultiDeviceStatus {
                                names = names.filter { id, _ in status.peers.contains { $0.token == id } }
                                statuses.append(status)
                            }
                        }
                    }
                    incoming.removeAll(keepingCapacity: true)
                    discardLine = false
                } else if incoming.count < 256 {
                    incoming.append(byte)
                } else {
                    discardLine = true
                }
            }
        }
        return statuses.map { value in
            var status = value
            if !status.legacy && sawBonds {
                status.bondedAddresses = bondedAddresses
                status.supportsBonds = true
            }
            for index in status.peers.indices {
                if let name = names[status.peers[index].token], !name.isEmpty {
                    status.peers[index].remoteName = name
                }
            }
            return status
        }
    }
}
