import Foundation

enum FirmwareInstallation: Equatable {
    case idle, available(USBPorts.Device), writing(String)
    case restarting(USBPorts.Device, deadline: Double), failed(USBPorts.Device, String)
}

enum FirmwareInstaller {
    // 自动探测的结果必须明确匹配；不能把用户确认的板型当成芯片检测结果。
    static func write(to port: String, in bundle: Bundle = .main, progress: (String) -> Void) throws {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "x86_64"
        #endif
        let helper = bundle.bundleURL.appendingPathComponent("Contents/Helpers/esptool-\(arch)")
        guard FileManager.default.isExecutableFile(atPath: helper.path),
              let firmware = bundle.resourceURL?.appendingPathComponent("Firmware"),
              FileManager.default.fileExists(atPath: firmware.appendingPathComponent("flash_args").path) else {
            throw BridgeError("App 缺少烧录工具或固件，请使用完整的 RHID.app。")
        }
        let serial = ["--port", port, "--connect-attempts", "4"]
        var supported = false
        try run(helper, in: firmware, arguments: serial + ["--chip", "auto", "--no-stub", "--after", "no_reset", "chip_id"]) { line in
            if line.hasPrefix("Chip is ESP32-S3 (") || line.hasPrefix("Chip is ESP32-S3-PICO-1 (") { supported = true }
        }
        guard supported else { throw BridgeError("未识别到可安装的 ESP32-S3。请核对板型，按 RESET 退出烧录模式。") }
        try run(helper, in: firmware, arguments: ["--chip", "esp32s3"] + serial + ["write_flash", "@flash_args"]) { text in
            if text.hasPrefix("Writing at "), let percent = text.range(of: #"\d+\s*%"#, options: .regularExpression) {
                progress("正在写入固件分段 · \(text[percent])")
            } else if text.contains("Hash of data verified") {
                progress("分段校验通过")
            }
        }
    }

    private static func run(_ helper: URL, in directory: URL, arguments: [String], output: (String) -> Void) throws {
        let process = Process()
        process.executableURL = helper
        process.currentDirectoryURL = directory
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        try process.run()
        pipe.fileHandleForWriting.closeFile()
        var buffer = Data()
        var detail = ""
        var fatal = ""
        func line(_ bytes: Data) {
            let text = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            detail = String(text.suffix(280))
            if text.contains("fatal error") { fatal = detail }
            output(text)
        }
        while true {
            let bytes = pipe.fileHandleForReading.availableData
            if bytes.isEmpty { break }
            buffer.append(bytes)
            while let end = buffer.firstIndex(where: { $0 == 10 || $0 == 13 }) {
                line(buffer.prefix(upTo: end))
                buffer.removeSubrange(...end)
            }
        }
        line(buffer)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw BridgeError("安装失败。请检查板型和数据线。如无法连接，按住 BOOT 重新插线后重试。\n\(fatal.isEmpty ? detail : fatal)")
        }
    }
}
