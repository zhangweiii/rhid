import AppKit

/// 统一处理 macOS 辅助功能（「设备控制和数据访问」）权限查询、重置旧记录与打开设置页。
enum AccessibilityAccess {
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!

    static var isGranted: Bool { AXIsProcessTrusted() }

    static func openSettings(prompt: Bool = true) {
        if prompt {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        }
        NSWorkspace.shared.open(settingsURL)
    }

    /// 清除当前 Bundle ID 的旧版 TCC 记录（临时签名更新后旧 CDHash 会失效），再请求系统重新登记当前 App。
    static func resetAndRequest(bundleID: String? = Bundle.main.bundleIdentifier,
                                runReset: @escaping (String) -> Bool = Self.runTCCReset,
                                openPrompt: @escaping () -> Void = { Self.openSettings(prompt: true) },
                                completion: @escaping (Bool) -> Void) {
        guard let bundleID, !bundleID.isEmpty else {
            openPrompt()
            completion(false)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let resetOK = runReset(bundleID)
            DispatchQueue.main.async {
                openPrompt()
                completion(resetOK)
            }
        }
    }

    static func runTCCReset(bundleID: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", "Accessibility", bundleID]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
