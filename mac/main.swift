import AppKit

let args = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn_") }
do {
    if args.first == "--status", args.count == 2, args[1].hasPrefix("/dev/") {
        let port = try SerialLink(path: args[1])
        var status: BridgeStatus?
        for _ in 0..<16 {
            try port.send("?")
            Thread.sleep(forTimeInterval: 0.25)
            if let latest = try port.readStatus().last {
                status = latest
                if latest.legacy || latest.peers.isEmpty || latest.peers.allSatisfy({ !port.needsName($0.token) }) { break }
                if let p = latest.peers.first(where: { port.needsName($0.token) }) {
                    try port.send(String(format: "N%08X", p.token))
                }
            }
        }
        guard let status else { throw BridgeError("串口已打开，尚未收到 RHID 固件响应") }
        print("RHID：\(status.description)")
    } else {
        guard args.isEmpty || (args.count == 1 && args[0].hasPrefix("/dev/")) else {
            throw BridgeError("用法：rhid-mac [串口] 或 rhid-mac --status /dev/cu.usbmodem…")
        }
        let app = NSApplication.shared
        let controller = BridgeController(path: args.first)
        app.setActivationPolicy(.regular)
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }
} catch {
    fputs("\(error.localizedDescription)\n", stderr)
    exit(1)
}
