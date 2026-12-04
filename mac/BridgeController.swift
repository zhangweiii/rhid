import AppKit
import SwiftUI

enum Panel { case devices, settings }

final class BridgeController: NSObject, ObservableObject, NSApplicationDelegate, NSWindowDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 565),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
    private let preferences: UserDefaults
    private let hotKey: any GlobalShortcuts<Shortcut>
    private var menuBar: MenuBar?
    private var port: SerialLink?
    private let explicitPort: String?
    private var inputCapture: (any InputCapture)?
    private var timer: Timer?
    private var nextScan = 0.0, nextPing = 0.0, lastReply = -Double.infinity
    private var started = 0.0
    private var nameQueries = [UInt32: Double]()
    private var reports = InputReports()
    private var sequence = ShortcutSequence()
    private enum ShortcutView { case none, picker, capture }
    private var shortcutView = ShortcutView.none
    private let captureWindow = CaptureWindow()
    private var previousApp: NSRunningApplication?
    private var selectionKeys = Set<UInt16>()
    private var heldShortcutFlags: NSEvent.ModifierFlags = []

    @Published var pairingHelp = false
    @Published var panel: Panel = .devices
    @Published private(set) var status: BridgeStatus?
    @Published private(set) var target: BridgePeer?
    @Published private(set) var capturing = false
    @Published private(set) var ports = [String]()
    @Published private(set) var chosenPort: String
    @Published private(set) var currentPort = ""
    @Published private(set) var connectionNote = "正在查找 XIAO…"
    @Published private(set) var message = ""
    @Published private(set) var disconnecting = [UInt32: Double]()
    @Published private(set) var aliases: [String: String]
    @Published private(set) var shortcut: Shortcut
    @Published private(set) var shortcutActive = false
    @Published private(set) var recording = false
    @Published private(set) var shortcutNote = ""
    private var uptime: Double { ProcessInfo.processInfo.systemUptime }

    init(path: String?, preferences: UserDefaults = .standard,
         hotKey: any GlobalShortcuts<Shortcut> = MacGlobalShortcuts()) {
        self.hotKey = hotKey
        self.preferences = preferences
        explicitPort = path
        chosenPort = path ?? preferences.string(forKey: "usbPort") ?? ""
        aliases = preferences.dictionary(forKey: "deviceAliases") as? [String: String] ?? [:]
        shortcut = Shortcut.saved(in: preferences)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        window.title = "RHID"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = NSSize(width: 770, height: 530)
        window.delegate = self
        captureWindow.delegate = self
        window.acceptsMouseMovedEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.contentView = NSHostingView(rootView: Dashboard(controller: self))
        window.center()
        menuBar = MenuBar(self)
        hotKey.action = { [weak self] stroke in self?.handleShortcut(stroke) }
        shortcutActive = hotKey.install(shortcut)
        if !shortcutActive { shortcutNote = "快捷键已被占用，可录制其他组合。" }
        inputCapture = MacInputCapture(
            acceptsEvents: { [weak self] in
                guard let self else { return false }
                return (self.window.isKeyWindow || self.captureWindow.isKeyWindow) && self.window.attachedSheet == nil
            },
            handleWindowEvent: { [weak self] event in self?.handleWindowEvent(event) ?? false },
            ignoredModifiers: { [weak self] in self?.heldShortcutFlags ?? [] }
        )
        let clock = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.tick() }
        timer = clock
        RunLoop.main.add(clock, forMode: .common)
        show(.devices)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show(.devices)
        return true
    }

    func show(_ page: Panel) {
        cancelSequence()
        stop(restoreFocus: false)
        recording = false
        panel = page
        showWindow()
    }

    private func showWindow() {
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    private func handleShortcut(_ stroke: ShortcutStroke) {
        switch stroke {
        case .down:
            if recording { recordShortcut(); return }
            guard window.attachedSheet == nil else { return }
            sequence.phase = .held(uptime)
            hotKey.listenForNumber(after: shortcut)
        case .up:
            sequence.release(at: uptime)
        case .escape:
            cancelSequence()
            stop()
        case .number(let slot):
            guard sequence.phase != .idle, (1...MacGlobalShortcuts.numbers.count).contains(slot) else { return }
            let code = UInt16(MacGlobalShortcuts.numbers[slot - 1])
            cancelSequence()
            selectNumber(slot, code: code)
        }
    }

    private func cancelSequence() {
        sequence.phase = .idle
        hotKey.stopListeningForNumber()
    }

    private func selectNumber(_ slot: Int, code: UInt16) {
        guard let peer = status?.peers.first(where: { $0.slot == slot && $0.mask != 0 }),
              disconnecting[peer.token] == nil else { NSSound.beep(); return }
        choose(peer, direct: true, numberKey: code)
    }

    private func startShortcutView(_ view: ShortcutView) {
        if shortcutView == .none {
            let front = NSWorkspace.shared.frontmostApplication
            previousApp = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier ? nil : front
        }
        // 先改变模式，避免窗口交接时的 resignKey 终止新会话。
        shortcutView = view
        if view == .picker {
            panel = .devices
            showWindow()
            captureWindow.orderOut(nil)
        } else {
            window.orderOut(nil)
            captureWindow.takeFocus()
        }
    }

    private func endShortcutView(restoreFocus: Bool) {
        let old = shortcutView
        guard old != .none else { return }
        shortcutView = .none
        if old == .picker { window.orderOut(nil) } else { captureWindow.orderOut(nil) }
        if restoreFocus, NSApp.isActive {
            if let previousApp, !previousApp.isTerminated { previousApp.activate(options: [.activateIgnoringOtherApps]) }
            else { NSApp.hide(nil) }
        }
        previousApp = nil
    }

    func displayName(_ peer: BridgePeer) -> String {
        aliases[peer.address.lowercased()] ?? peer.title
    }

    func rename(_ peer: BridgePeer) {
        guard !peer.address.isEmpty else { return }
        show(.devices)
        let address = peer.address.lowercased()
        let field = NSTextField(string: aliases[address] ?? "")
        field.placeholderString = peer.remoteName ?? "例如：工作手机"
        field.frame = NSRect(x: 0, y: 0, width: 290, height: 26)
        let alert = NSAlert()
        alert.messageText = "设备别名"
        alert.informativeText = "别名保存在这台 Mac。留空可恢复蓝牙名称。"
        alert.accessoryView = field
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            let text = String(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).prefix(48))
            self.aliases[address] = text.isEmpty ? nil : text
            self.preferences.set(self.aliases, forKey: "deviceAliases")
        }
    }

    func recordShortcut() {
        recording.toggle()
        shortcutNote = recording ? "请按修饰键和字母、数字或空格。Esc 取消。" : ""
    }

    func applyShortcut(_ value: Shortcut) {
        recording = false
        guard hotKey.install(value) else { shortcutNote = shortcutActive ? "组合已被占用，原快捷键仍保留。" : "组合已被占用，请换一个。"; return }
        shortcutActive = true
        shortcut = value
        preferences.set(try? JSONEncoder().encode(value), forKey: "shortcut")
        shortcutNote = ""
    }

    func selectPort(_ path: String) {
        chosenPort = path
        preferences.set(path, forKey: "usbPort")
        resetLink("正在连接桥接板…")
        nextScan = 0
    }

    private func scan() {
        let found = USBPorts.discover()
        if ports != found { ports = found }
        guard port == nil else { return }
        let selected = chosenPort.isEmpty ? (found.count == 1 ? found.first : nil) : chosenPort
        guard let selected, selected == explicitPort || found.contains(selected) else {
            connectionNote = found.count > 1 ? "请在设置中选择 USB 串口" : "等待 XIAO 通过 USB 连接"
            return
        }
        do {
            port = try SerialLink(path: selected)
            currentPort = selected
            connectionNote = "正在等待固件响应"
            lastReply = uptime
            nextPing = 0
        } catch { connectionNote = error.localizedDescription }
    }

    private func resetLink(_ reason: String) {
        stop()
        port = nil
        status = nil
        currentPort = ""
        nameQueries.removeAll()
        disconnecting.removeAll()
        connectionNote = reason
        nextScan = uptime + 2
    }

    func choose(_ peer: BridgePeer, direct: Bool = false, numberKey: UInt16? = nil) {
        guard let status, let port, status.peers.contains(where: { $0.token == peer.token && $0.mask != 0 }),
              disconnecting[peer.token] == nil, uptime - lastReply < 1 else { return }
        if direct || shortcutView == .picker {
            releaseTarget()
            startShortcutView(.capture)
            selectionKeys = [UInt16(shortcut.code)]
            if let numberKey { selectionKeys.insert(numberKey) }
            heldShortcutFlags = NSEvent.modifierFlags.intersection([.control, .command, .option, .shift])
        } else { show(.devices) }
        target = peer
        started = uptime
        message = ""
        do { try port.send(status.legacy ? "A" : String(format: "A%08X", peer.token)) }
        catch { resetLink(error.localizedDescription) }
    }

    func disconnect(_ peer: BridgePeer) {
        guard let port, let status, !status.legacy, status.peers.contains(where: { $0.token == peer.token }),
              disconnecting[peer.token] == nil else { return }
        if target?.token == peer.token { stop() }
        disconnecting[peer.token] = uptime
        do { try port.send(String(format: "D%08X", peer.token)) } catch { resetLink(error.localizedDescription) }
    }

    private func beginCapture(_ peer: BridgePeer) {
        let receiver = shortcutView == .capture ? captureWindow : window
        guard receiver.isKeyWindow, NSApp.isActive, let inputCapture else { return }
        do {
            try inputCapture.start(keyboard: peer.mask & 1 != 0, mouse: peer.mask & 2 != 0) { [weak self] input in
                self?.forward(input)
            }
            capturing = true
        } catch {
            stop()
            message = error.localizedDescription
        }
    }

    func stop(restoreFocus: Bool = true) {
        cancelSequence()
        releaseTarget()
        endShortcutView(restoreFocus: restoreFocus)
    }

    private func releaseTarget() {
        guard target != nil else { return }
        target = nil
        capturing = false
        inputCapture?.stop()
        reports = InputReports()
        selectionKeys.removeAll()
        heldShortcutFlags = []
        do { try port?.send("R") } catch { resetLink(error.localizedDescription) }
    }

    // 窗口快捷键先消费对应事件，其余输入交给当前捕获会话。
    private func handleWindowEvent(_ event: NSEvent) -> Bool {
        let isKey = event.type == .keyDown || event.type == .keyUp
        if isKey && event.keyCode == 53 && event.type == .keyDown &&
            (shortcutView != .none || sequence.phase != .idle || target != nil) {
            stop()
            return true
        }
        if shortcutView == .capture {
            heldShortcutFlags.formIntersection(event.modifierFlags)
            if isKey && selectionKeys.contains(event.keyCode) {
                if event.type == .keyUp || !event.isARepeat { selectionKeys.remove(event.keyCode) }
                if event.type == .keyUp || event.isARepeat { return true }
            }
            if !capturing { return true }
        }
        if recording && event.type == .keyDown {
            if event.keyCode == 53 { recordShortcut() }
            else if let value = Shortcut(event: event) { applyShortcut(value) }
            else { shortcutNote = "至少使用 ⌃、⌥、⌘ 中的一个修饰键。" }
            return true
        }
        if (shortcutView == .picker || sequence.phase != .idle) && event.type == .keyDown &&
            !event.isARepeat, let index = MacGlobalShortcuts.numbers.firstIndex(of: Int(event.keyCode)) {
            cancelSequence()
            selectNumber(index + 1, code: event.keyCode)
            return true
        }
        if !capturing && target == nil && panel == .devices &&
            event.type == .keyDown && !event.isARepeat &&
            event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
           let number = Int(event.charactersIgnoringModifiers ?? ""),
           let peer = status?.peers.first(where: { $0.slot == number && $0.mask != 0 }) {
            choose(peer)
            return true
        }
        return false
    }

    private func tick() {
        let now = uptime
        if sequence.phase != .idle {
            let showPicker = sequence.advance(to: now)
            if sequence.phase == .idle { hotKey.stopListeningForNumber() }
            if showPicker {
                releaseTarget()
                startShortcutView(.picker)
            }
        }
        if now >= nextScan { nextScan = now + 2; scan() }
        guard let port else { return }
        do {
            for reply in try port.readStatus() {
                lastReply = now
                if status != reply {
                    status = reply
                    message = ""
                    connectionNote = "USB 已连接"
                    nameQueries = nameQueries.filter { id, _ in reply.peers.contains { $0.token == id } }
                    disconnecting = disconnecting.filter { id, _ in reply.peers.contains { $0.token == id } }
                }
                if let target {
                    let present = reply.peers.contains { $0.token == target.token && $0.mask == target.mask }
                    if !present || (capturing && reply.activeToken != target.token) { stop() }
                    else if !capturing && reply.activeToken == target.token { beginCapture(target) }
                }
            }
            if disconnecting.values.contains(where: { now - $0 > 3 }) {
                disconnecting = disconnecting.filter { now - $0.value <= 3 }
                message = "设备仍在线，可以重试断开。"
            }
            if target != nil && !capturing && now - started > 1 { stop() }
            if now - lastReply > 1, status != nil { stop(); status = nil; connectionNote = "等待固件响应" }
            if now - lastReply > 4 { resetLink("桥接板暂时无响应，正在重连"); return }
            if now >= nextPing {
                try port.send(capturing ? "P" : "?")
                nextPing = now + 0.25
                if let status, !status.legacy, let peer = status.peers.first(where: {
                    $0.mask != 0 && port.needsName($0.token) && now >= nameQueries[$0.token, default: 0]
                }) {
                    try port.send(String(format: "N%08X", peer.token))
                    nameQueries[peer.token] = now + 4
                }
            }
            if capturing, let report = reports.takeMouseReport() { try port.sendReport("M", report) }
        } catch { resetLink(error.localizedDescription) }
    }

    private func forward(_ input: CapturedInput) {
        guard let port else { return }
        do { try reports.handle(input, send: port.sendReport) }
        catch { resetLink(error.localizedDescription) }
    }

    func windowDidResignKey(_ notification: Notification) {
        recording = false
        let receiver = shortcutView == .capture ? captureWindow : window
        if notification.object as? NSWindow === receiver { stop(restoreFocus: false) }
    }
    func windowWillClose(_ notification: Notification) { recording = false; stop(restoreFocus: false) }
    func applicationWillResignActive(_ notification: Notification) { stop(restoreFocus: false) }
    func applicationWillTerminate(_ notification: Notification) {
        stop()
        timer?.invalidate()
        inputCapture = nil
    }
}
