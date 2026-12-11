import Foundation

enum KeepAwakeMode: String, Codable, Equatable, CaseIterable {
    case key
    case mouse

    var title: String {
        switch self {
        case .key: return "按键"
        case .mouse: return "鼠标微动"
        }
    }

    var requiredMask: Int {
        switch self {
        case .key: return 1
        case .mouse: return 2
        }
    }
}

struct KeepAwakeKey: Codable, Equatable, Hashable {
    var modifiers: UInt8
    var usage: UInt8
    var label: String

    var id: String { "\(modifiers):\(usage)" }
    var isValid: Bool { (modifiers != 0 || usage != 0) && usage <= 0x73 }

    static let rightControl = KeepAwakeKey(modifiers: 0x10, usage: 0, label: "右 Control (⌃)")
    static let leftControl = KeepAwakeKey(modifiers: 0x01, usage: 0, label: "左 Control (⌃)")
    static let rightShift = KeepAwakeKey(modifiers: 0x20, usage: 0, label: "右 Shift (⇧)")
    static let leftShift = KeepAwakeKey(modifiers: 0x02, usage: 0, label: "左 Shift (⇧)")
    static let f13 = KeepAwakeKey(modifiers: 0, usage: 0x68, label: "F13")
    static let f16 = KeepAwakeKey(modifiers: 0, usage: 0x6B, label: "F16")
    static let f17 = KeepAwakeKey(modifiers: 0, usage: 0x6C, label: "F17")
    static let f18 = KeepAwakeKey(modifiers: 0, usage: 0x6D, label: "F18")
    static let f19 = KeepAwakeKey(modifiers: 0, usage: 0x6E, label: "F19")
    static let f20 = KeepAwakeKey(modifiers: 0, usage: 0x6F, label: "F20")

    static let presets: [KeepAwakeKey] = [
        .rightControl, .f16, .f17, .f18, .f19, .f20, .f13, .leftControl, .rightShift, .leftShift
    ]
}

struct KeepAwakeConfig: Codable, Equatable {
    static let preferenceKey = "keepAwakeConfig"
    static let minimumFirmwareRevision: UInt32 = 2
    static let intervalChoices = [30, 60, 120, 180, 300]

    var mode: KeepAwakeMode = .key
    var key: KeepAwakeKey = .rightControl
    var intervalSeconds: Int = 60
    var enabledAddresses: Set<String> = []

    func isEnabled(for address: String) -> Bool {
        let normalized = address.lowercased()
        return !normalized.isEmpty && enabledAddresses.contains(normalized)
    }

    mutating func setEnabled(_ enabled: Bool, for address: String) {
        let normalized = address.lowercased()
        guard !normalized.isEmpty else { return }
        if enabled { enabledAddresses.insert(normalized) }
        else { enabledAddresses.remove(normalized) }
    }

    func command(for token: UInt32) -> String? {
        switch mode {
        case .mouse:
            return String(format: "WM%08X", token)
        case .key:
            guard key.isValid else { return nil }
            return String(format: "WK%08X%02X%02X", token, key.modifiers, key.usage)
        }
    }

    static func saved(in preferences: UserDefaults) -> KeepAwakeConfig {
        guard let data = preferences.data(forKey: preferenceKey),
              var config = try? JSONDecoder().decode(KeepAwakeConfig.self, from: data) else {
            return KeepAwakeConfig()
        }
        if !config.key.isValid { config.key = .rightControl }
        if config.intervalSeconds < 10 { config.intervalSeconds = 60 }
        config.enabledAddresses = Set(config.enabledAddresses.map { $0.lowercased() }.filter { !$0.isEmpty })
        return config
    }

    func save(in preferences: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) {
            preferences.set(data, forKey: Self.preferenceKey)
        }
    }
}

struct KeepAwakeScheduler {
    private var nextTrigger = [UInt32: Double]()

    mutating func reset() {
        nextTrigger.removeAll()
    }

    mutating func dueCommands(status: BridgeStatus, activeToken: UInt32?, config: KeepAwakeConfig, now: Double) -> [String] {
        guard let revision = status.firmwareRevision, revision >= KeepAwakeConfig.minimumFirmwareRevision else {
            nextTrigger.removeAll()
            return []
        }
        let interval = Double(max(10, config.intervalSeconds))
        let requiredMask = config.mode.requiredMask
        var eligibleTokens = Set<UInt32>()
        var commands = [String]()

        for peer in status.peers {
            guard config.isEnabled(for: peer.address), (peer.mask & requiredMask) != 0 else { continue }
            eligibleTokens.insert(peer.token)
            if peer.token == activeToken {
                // 主动控制该设备期间不发保活，退出后重新开始计时。
                nextTrigger[peer.token] = now + interval
                continue
            }
            if let scheduled = nextTrigger[peer.token] {
                if scheduled > now + interval { nextTrigger[peer.token] = now + interval }
            } else {
                nextTrigger[peer.token] = now + interval
            }
            if now >= nextTrigger[peer.token]! {
                if let command = config.command(for: peer.token) { commands.append(command) }
                nextTrigger[peer.token] = now + interval
            }
        }
        nextTrigger = nextTrigger.filter { eligibleTokens.contains($0.key) }
        return commands
    }
}
