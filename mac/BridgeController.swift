import AppKit
import SwiftUI

enum Panel { case devices, settings }

struct OfflineDevice: Equatable, Identifiable {
    let address: String
    let remoteName: String?
    var id: String { address }
}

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
    private var connectedUSB: USBPorts.Device?
    @Published private(set) var installation = FirmwareInstallation.idle
    let bundledRevision: UInt32? = Bundle.main.url(forResource: "revision", withExtension: "txt", subdirectory: "Firmware")
        .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        .flatMap { UInt32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    lazy var appUpdates = AppUpdates { [weak self] in self?.busyForAppUpdate ?? true }
    var busyForAppUpdate: Bool { target != nil || installing || window.attachedSheet != nil }
    var upgradeBoard: USBPorts.Device? {
        guard let status, let bundledRevision, status.offersFirmware(bundledRevision) else { return nil }
        return connectedUSB
    }
    private var nextScan = 0.0, nextPing = 0.0, lastReply = -Double.infinity
    private var nextAccessibilityCheck = 0.0
    private var started = 0.0
    private var nameQueries = [UInt32: Double]()
    private var reports = InputReports()
    private var sequence = ShortcutSequence()
    private var keepAwakeScheduler = KeepAwakeScheduler()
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
    @Published private(set) var controlNotice: String?
    @Published private(set) var disconnecting = [UInt32: Double]()
    @Published private(set) var unpairing = [String: Double]()
    @Published private(set) var aliases: [String: String]
    @Published private(set) var knownNames: [String: String]
    @Published private(set) var keepAwake: KeepAwakeConfig
    @Published private(set) var recordingKeepAwakeKey = false
    @Published private(set) var keepAwakeNote = ""
    @Published private(set) var shortcut: Shortcut
    @Published private(set) var exitShortcut: Shortcut
    @Published private(set) var forwardedShortcuts: [ForwardedShortcut]
    @Published private(set) var shortcutActive = false
    @Published private(set) var recording = false
    @Published private(set) var shortcutNote = ""
    @Published private(set) var accessibilityGranted = AccessibilityAccess.isGranted
    @Published private(set) var accessibilityNote = ""
    @Published private(set) var resettingAccessibility = false
    var hasEnabledForwardedShortcuts: Bool {
        forwardedShortcuts.contains(where: \.isEnabled) ||
            (!exitShortcut.sameKeys(as: .escape) && !exitShortcut.sameKeys(as: .commandEscape))
    }
    private var uptime: Double { ProcessInfo.processInfo.systemUptime }

    init(path: String?, preferences: UserDefaults = .standard,
         hotKey: any GlobalShortcuts<Shortcut> = MacGlobalShortcuts()) {
        self.hotKey = hotKey
        self.preferences = preferences
        explicitPort = path
        chosenPort = path ?? preferences.string(forKey: "usbPort") ?? ""
        aliases = preferences.dictionary(forKey: "deviceAliases") as? [String: String] ?? [:]
        knownNames = preferences.dictionary(forKey: "deviceNames") as? [String: String] ?? [:]
        keepAwake = KeepAwakeConfig.saved(in: preferences)
        shortcut = Shortcut.saved(in: preferences)
        let bindings = ForwardedShortcut.saved(in: preferences)
        forwardedShortcuts = bindings
        if let data = preferences.data(forKey: "exitShortcut"), let saved = try? JSONDecoder().decode(Shortcut.self, from: data) {
            exitShortcut = saved
        } else if bindings.contains(where: { $0.isEnabled && $0.shortcut.sameKeys(as: .commandEscape) }) {
            // 旧版用户可能已经把 ⌘Esc 专门留给被控端。
            exitShortcut = .escape
            preferences.set(try? JSONEncoder().encode(Shortcut.escape), forKey: "exitShortcut")
        } else {
            exitShortcut = .commandEscape
        }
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
        let container = NSView(frame: window.contentRect(forFrameRect: window.frame))
        let hosting = NSHostingView(rootView: Dashboard(controller: self))
        hosting.sizingOptions = []
        hosting.frame = container.bounds
        hosting.autoresizingMask = [.width, .height]
        container.addSubview(hosting)
        window.contentView = container
        window.center()
        menuBar = MenuBar(self)
        appUpdates.start()
        hotKey.action = { [weak self] stroke in self?.handleShortcut(stroke) }
        shortcutActive = hotKey.install(shortcut)
        if !shortcutActive { shortcutNote = "快捷键已被占用，可录制其他组合。" }
        inputCapture = MacInputCapture(
            acceptsEvents: { [weak self] in self?.captureIsInForeground ?? false },
            handleWindowEvent: { [weak self] event in self?.handleWindowEvent(event) ?? false },
            ignoredModifiers: { [weak self] in self?.heldShortcutFlags ?? [] },
            bindings: { [weak self] in (self?.exitShortcut ?? .commandEscape, self?.forwardedShortcuts ?? []) },
            endControl: { [weak self] reason in
                switch reason {
                case .exit:
                    self?.stop(restoreFocus: true)
                case .lostFocus:
                    self?.stop(restoreFocus: false)
                case .interrupted(let note):
                    self?.stop(restoreFocus: false)
                    self?.controlNotice = note
                }
            },
            shortcutNotice: { [weak self] note in self?.controlNotice = note }
        )
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.willSleepNotification] {
            workspace.addObserver(self, selector: #selector(workspaceChanged), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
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
        recordingKeepAwakeKey = false
        panel = page
        refreshAccessibility()
        showWindow()
    }

    func refreshAccessibility() {
        let granted = AccessibilityAccess.isGranted
        if accessibilityGranted != granted {
            accessibilityGranted = granted
            if granted {
                accessibilityNote = ""
                if controlNotice?.contains("未允许") == true || controlNotice?.contains("辅助功能") == true {
                    controlNotice = nil
                }
            }
        }
    }

    func openAccessibilitySettings() {
        AccessibilityAccess.openSettings(prompt: !accessibilityGranted)
        refreshAccessibility()
    }

    func reauthorizeAccessibility() {
        guard !resettingAccessibility else { return }
        resettingAccessibility = true
        accessibilityNote = "正在清除旧版本权限记录…"
        AccessibilityAccess.resetAndRequest { [weak self] resetOK in
            guard let self else { return }
            self.resettingAccessibility = false
            self.refreshAccessibility()
            if !self.accessibilityGranted {
                self.accessibilityNote = resetOK
                    ? "已清除旧版本权限记录，请在刚打开的系统设置中开启 RHID。若开启后此处未自动变为已授权，请退出并重新打开 RHID。"
                    : "未能自动清除旧记录。请在系统设置的「设备控制和数据访问」或「辅助功能」中先选中旧 RHID 点「－」移除，再点「＋」添加当前 RHID。"
            }
        }
    }

    @objc private func appDidBecomeActive(_ note: Notification) {
        refreshAccessibility()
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
            if recordingKeepAwakeKey { recordKeepAwakeKey(); return }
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
              disconnecting[peer.token] == nil, !isUnpairing(peer.address) else { NSSound.beep(); return }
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
            // 从 RHID 自身开始控制时，返回设备窗口，保持下一次控制可用。
            else { showWindow() }
        }
        previousApp = nil
    }

    var offlineDevices: [OfflineDevice] {
        guard let status else { return [] }
        return status.offlineBondedAddresses.map { address in
            OfflineDevice(address: address, remoteName: knownNames[address])
        }
    }

    func isUnpairing(_ address: String) -> Bool {
        let normalized = address.lowercased()
        return !normalized.isEmpty && unpairing[normalized] != nil
    }

    func displayName(_ peer: BridgePeer) -> String {
        let address = peer.address.lowercased()
        return aliases[address] ?? peer.remoteName ?? knownNames[address] ?? peer.title
    }

    func displayName(for address: String, remoteName: String? = nil) -> String {
        let normalized = address.lowercased()
        return aliases[normalized] ?? remoteName ?? knownNames[normalized] ?? "已配对设备"
    }

    func hasCustomOrKnownName(for address: String, remoteName: String? = nil) -> Bool {
        let normalized = address.lowercased()
        return aliases[normalized] != nil || remoteName != nil || knownNames[normalized] != nil
    }

    func rename(address rawAddress: String, remoteName: String?) {
        let address = rawAddress.lowercased()
        guard !address.isEmpty else { return }
        show(.devices)
        let field = NSTextField(string: aliases[address] ?? "")
        field.placeholderString = remoteName ?? knownNames[address] ?? "例如：工作手机"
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

    func rename(_ peer: BridgePeer) {
        rename(address: peer.address, remoteName: peer.remoteName)
    }

    func confirmUnpair(address rawAddress: String, name: String, isConnected: Bool) {
        let address = rawAddress.lowercased()
        guard !installing, !appUpdates.relaunching, window.attachedSheet == nil,
              let status, status.supportsBonds, !address.isEmpty, unpairing[address] == nil else { return }
        show(.devices)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "删除「\(name)」的配对？"
        alert.informativeText = isConnected
            ? "会断开当前连接，并从 XIAO 中移除配对记录。之后如需重新连接，请在目标设备的蓝牙设置中先忽略「XIAO RHID」。"
            : "会从 XIAO 中移除这台设备的配对记录。之后如需重新连接，请在目标设备的蓝牙设置中先忽略「XIAO RHID」。"
        let remove = alert.addButton(withTitle: "删除配对")
        remove.hasDestructiveAction = true
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            self.unpair(address: address)
        }
    }

    func unpair(address rawAddress: String) {
        let address = rawAddress.lowercased()
        guard let port, let status, status.supportsBonds, unpairing[address] == nil,
              let command = SerialLink.unpairCommand(for: address) else { return }
        if target?.address.lowercased() == address { stop() }
        unpairing[address] = uptime
        message = ""
        do { try port.send(command) } catch { resetLink(error.localizedDescription) }
    }

    func recordShortcut() {
        recordingKeepAwakeKey = false
        keepAwakeNote = ""
        recording.toggle()
        shortcutNote = recording ? "请按修饰键和字母、数字或空格。Esc 取消。" : ""
    }

    var supportsKeepAwake: Bool {
        (status?.firmwareRevision ?? 0) >= KeepAwakeConfig.minimumFirmwareRevision
    }

    func isKeepAwakeEnabled(_ peer: BridgePeer) -> Bool {
        keepAwake.isEnabled(for: peer.address)
    }

    func canKeepAwake(_ peer: BridgePeer) -> Bool {
        !peer.address.isEmpty && supportsKeepAwake && (peer.mask & keepAwake.mode.requiredMask) != 0
    }

    func isKeepAwakeActive(_ peer: BridgePeer) -> Bool {
        isKeepAwakeEnabled(peer) && canKeepAwake(peer)
    }

    func keepAwakeDisabledReason(_ peer: BridgePeer) -> String? {
        guard !peer.address.isEmpty else { return "旧版固件不支持按设备防休眠" }
        if !supportsKeepAwake { return "需先升级桥接板固件至版本 \(KeepAwakeConfig.minimumFirmwareRevision)" }
        if (peer.mask & keepAwake.mode.requiredMask) == 0 {
            return keepAwake.mode == .mouse ? "设备未启用鼠标（iPhone 需开启辅助触控）" : "设备未启用键盘"
        }
        return nil
    }

    func setKeepAwake(_ enabled: Bool, for peer: BridgePeer) {
        guard !peer.address.isEmpty else { return }
        keepAwake.setEnabled(enabled, for: peer.address)
        keepAwake.save(in: preferences)
    }

    func setKeepAwakeMode(_ mode: KeepAwakeMode) {
        recordingKeepAwakeKey = false
        keepAwakeNote = ""
        keepAwake.mode = mode
        keepAwake.save(in: preferences)
    }

    func setKeepAwakeKey(_ key: KeepAwakeKey) {
        guard key.isValid else { return }
        recordingKeepAwakeKey = false
        keepAwakeNote = ""
        keepAwake.key = key
        keepAwake.save(in: preferences)
    }

    func setKeepAwakeInterval(_ seconds: Int) {
        keepAwake.intervalSeconds = seconds
        keepAwake.save(in: preferences)
    }

    func recordKeepAwakeKey() {
        recording = false
        shortcutNote = ""
        recordingKeepAwakeKey.toggle()
        keepAwakeNote = recordingKeepAwakeKey ? "请按要发送的按键（支持修饰键或功能键）。Esc 取消。" : ""
    }

    func applyShortcut(_ value: Shortcut) {
        recording = false
        guard !exitShortcut.sameKeys(as: value), !forwardedShortcuts.contains(where: { $0.isEnabled && $0.shortcut.sameKeys(as: value) }) else {
            shortcutNote = "这个组合已用于退出控制或转发。"
            return
        }
        guard hotKey.install(value) else { shortcutNote = shortcutActive ? "组合已被占用，原快捷键仍保留。" : "组合已被占用，请换一个。"; return }
        shortcutActive = true
        shortcut = value
        preferences.set(try? JSONEncoder().encode(value), forKey: "shortcut")
        shortcutNote = ""
    }

    func saveControlShortcut(_ value: Shortcut, forExit: Bool) -> String? {
        if shortcut.sameKeys(as: value) { return "这个组合已用于选择设备。" }
        if forExit {
            if forwardedShortcuts.contains(where: { $0.isEnabled && $0.shortcut.sameKeys(as: value) }) {
                return "请先关闭这个组合的转发。"
            }
            exitShortcut = value
            preferences.set(try? JSONEncoder().encode(value), forKey: "exitShortcut")
        } else {
            if value.modifiers == 0 { return "请至少选择一个修饰键。" }
            if exitShortcut.sameKeys(as: value) { return "这个组合已用于退出控制。" }
            if forwardedShortcuts.contains(where: { $0.shortcut.sameKeys(as: value) }) { return "列表中已有这个组合，可直接使用开关。" }
            forwardedShortcuts.append(ForwardedShortcut(shortcut: value, isEnabled: true))
            saveForwardedShortcuts()
        }
        return nil
    }

    func setForwarding(_ enabled: Bool, for value: Shortcut) -> String? {
        if enabled && shortcut.sameKeys(as: value) { return "这个组合已用于选择设备。" }
        if enabled && exitShortcut.sameKeys(as: value) { return "这个组合已用于退出控制。" }
        guard let index = forwardedShortcuts.firstIndex(where: { $0.shortcut.sameKeys(as: value) }) else { return nil }
        forwardedShortcuts[index].isEnabled = enabled
        saveForwardedShortcuts()
        return nil
    }

    func removeForwardedShortcut(_ value: Shortcut) {
        forwardedShortcuts.removeAll { !$0.isPreset && $0.shortcut.sameKeys(as: value) }
        saveForwardedShortcuts()
    }

    private func saveForwardedShortcuts() {
        preferences.set(try? JSONEncoder().encode(forwardedShortcuts), forKey: ForwardedShortcut.preferenceKey)
    }

    func selectPort(_ path: String) {
        guard !installing else { return }
        installation = .idle
        chosenPort = path
        preferences.set(path, forKey: "usbPort")
        resetLink("正在连接桥接板…")
        nextScan = 0
    }

    private func scan() {
        let found = USBPorts.discover()
        let paths = found.map(\.path)
        if ports != paths { ports = paths }
        let selected: String?
        if case let .restarting(board, _) = installation {
            selected = found.first { board.sameConnection(as: $0) }?.path
        } else {
            selected = chosenPort.isEmpty ? (paths.count == 1 ? paths.first : nil) : chosenPort
            if case let .available(board) = installation, !found.contains(board) || selected != board.path {
                installation = .idle
            }
            if case let .failed(board, reason) = installation, let next = found.first(where: { $0.path == selected }), next != board {
                installation = next.sameConnection(as: board) ? .failed(next, reason) : .idle
            }
        }
        guard port == nil else { return }
        guard let selected, selected == explicitPort || paths.contains(selected) else {
            connectionNote = found.count > 1 ? "请在设置中选择 USB 串口" : "等待 XIAO 通过 USB 连接"
            return
        }
        do {
            port = try SerialLink(path: selected)
            connectedUSB = found.first { $0.path == selected }
            currentPort = selected
            connectionNote = "正在等待固件响应"
            lastReply = uptime
            nextPing = 0
        } catch {
            connectionNote = error.localizedDescription
        }
    }

    private func offerInstallationForSilentBoard() {
        guard let board = connectedUSB else { return }
        switch installation {
        case .idle: installation = .available(board)
        case let .failed(previous, _) where previous != board: installation = .available(board)
        default: break
        }
    }

    private func resetLink(_ reason: String) {
        stop()
        port = nil
        connectedUSB = nil
        status = nil
        currentPort = ""
        nameQueries.removeAll()
        disconnecting.removeAll()
        unpairing.removeAll()
        keepAwakeScheduler.reset()
        connectionNote = reason
        nextScan = uptime + 2
    }

    var installing: Bool {
        switch installation {
        case .writing, .restarting: return true
        default: return false
        }
    }

    func confirmInstall(_ board: USBPorts.Device) {
        let connected = status != nil
        guard !busyForAppUpdate, !appUpdates.relaunching, !connected || board == upgradeBoard else { return }
        let alert = NSAlert()
        if let current = status?.firmwareRevision, let revision = bundledRevision {
            alert.messageText = "将桥接板固件从版本 \(current) 升级到 \(revision)？"
        } else if connected, let revision = bundledRevision {
            alert.messageText = "在桥接板上安装内置固件版本 \(revision)？"
        } else {
            alert.messageText = "安装 RHID 固件？"
        }
        alert.informativeText = "请确认 \(board.path) 连接的是 Seeed Studio XIAO ESP32S3。安装将覆盖这块板上的程序。"
        alert.addButton(withTitle: "安装固件")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .alertFirstButtonReturn, let self else { return }
            let devices = USBPorts.discover()
            let selected = self.chosenPort.isEmpty ? (devices.count == 1 ? devices.first?.path : nil) : self.chosenPort
            let eligible = connected ? self.upgradeBoard == board : self.status == nil
            guard !self.installing, self.target == nil, !self.appUpdates.relaunching, eligible, selected == board.path, devices.contains(board) else {
                self.message = "设备连接已变化，请重新选择要安装的桥接板。"
                return
            }
            self.resetLink("正在安装 RHID 固件")
            self.message = ""
            self.installation = .writing("正在连接烧录器并检查芯片…")
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try FirmwareInstaller.write(to: board.path) { note in
                        DispatchQueue.main.async { self.installation = .writing(note) }
                    }
                    DispatchQueue.main.async {
                        self.installation = .restarting(board, deadline: self.uptime + 18)
                        self.nextScan = 0
                    }
                } catch {
                    DispatchQueue.main.async {
                        self.installation = .failed(board, error.localizedDescription)
                        self.nextScan = 0
                    }
                }
            }
        }
    }

    func choose(_ peer: BridgePeer, direct: Bool = false, numberKey: UInt16? = nil) {
        guard !appUpdates.relaunching, !installing, window.attachedSheet == nil,
              let status, let port, status.peers.contains(where: { $0.token == peer.token && $0.mask != 0 }),
              disconnecting[peer.token] == nil, !isUnpairing(peer.address), uptime - lastReply < 1 else { return }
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
        controlNotice = nil
        do { try port.send(status.legacy ? "A" : String(format: "A%08X", peer.token)) }
        catch { resetLink(error.localizedDescription) }
    }

    func disconnect(_ peer: BridgePeer) {
        guard let port, let status, !status.legacy, status.peers.contains(where: { $0.token == peer.token }),
              disconnecting[peer.token] == nil, !isUnpairing(peer.address) else { return }
        if target?.token == peer.token { stop() }
        disconnecting[peer.token] = uptime
        do { try port.send(String(format: "D%08X", peer.token)) } catch { resetLink(error.localizedDescription) }
    }

    private func beginCapture(_ peer: BridgePeer) {
        guard captureIsInForeground, let inputCapture else { return }
        do {
            try inputCapture.start(keyboard: peer.mask & 1 != 0, mouse: peer.mask & 2 != 0) { [weak self] input in
                self?.forward(input)
            }
            capturing = true
        } catch {
            stop(restoreFocus: false)
            show(.devices)
            controlNotice = error.localizedDescription
        }
    }

    private var captureIsInForeground: Bool {
        let receiver = shortcutView == .capture ? captureWindow : window
        return NSApp.isActive && receiver.isKeyWindow && receiver.isVisible && receiver.isOnActiveSpace && window.attachedSheet == nil
    }

    @objc private func workspaceChanged(_ note: Notification) {
        if target != nil { stop(restoreFocus: false) }
    }

    func stop(restoreFocus: Bool = true) {
        cancelSequence()
        releaseTarget()
        endShortcutView(restoreFocus: restoreFocus)
    }

    private func releaseTarget() {
        inputCapture?.stop()
        guard target != nil else { return }
        target = nil
        capturing = false
        reports = InputReports()
        selectionKeys.removeAll()
        heldShortcutFlags = []
        do { try port?.send("R") } catch { resetLink(error.localizedDescription) }
    }

    // 窗口快捷键先消费对应事件，其余输入交给当前捕获会话。
    private func handleWindowEvent(_ event: NSEvent) -> Bool {
        let isKey = event.type == .keyDown || event.type == .keyUp
        if event.type == .keyDown {
            let exitsControl = target != nil && exitShortcut.matches(event, ignoring: heldShortcutFlags)
            let closesPicker = (shortcutView == .picker || sequence.phase != .idle) && event.keyCode == 53
            if exitsControl || closesPicker {
                stop()
                return true
            }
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
        if recordingKeepAwakeKey && (event.type == .keyDown || event.type == .flagsChanged) {
            if event.type == .keyDown && event.keyCode == 53 {
                recordKeepAwakeKey()
                return true
            }
            if let key = MacInputCapture.keepAwakeKey(from: event) {
                setKeepAwakeKey(key)
                return true
            }
            if event.type == .keyDown {
                keepAwakeNote = "无法识别该按键，请改用其他按键或从列表选择。"
                return true
            }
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
        // 数字直选交接窗口时可能收不到启动组合的松键事件；松开后不要再屏蔽新的 ⌃ 或 ⌘。
        if !heldShortcutFlags.isEmpty { heldShortcutFlags.formIntersection(NSEvent.modifierFlags) }
        if capturing && !captureIsInForeground { stop(restoreFocus: false) }
        if !accessibilityGranted && window.isVisible && now >= nextAccessibilityCheck {
            nextAccessibilityCheck = now + 0.5
            refreshAccessibility()
        }
        appUpdates.resumeIfIdle()
        if case .writing = installation { return }
        if case let .restarting(board, deadline) = installation, now > deadline {
            installation = .failed(board, "固件已写入，尚未收到 RHID 响应。请按一下 RESET 并检查 USB 连接。")
        }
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
                var installNote = ""
                if case let .restarting(board, _) = installation {
                    installNote = bundledRevision != nil && reply.firmwareRevision == bundledRevision
                        ? "固件安装完成，可在目标设备的蓝牙设置中配对 XIAO RHID。"
                        : "桥接板已连接，但返回的固件版本与本次写入的版本不符。"
                    if let usb = connectedUSB, board.sameConnection(as: usb), chosenPort == board.path, chosenPort != usb.path {
                        chosenPort = usb.path
                        preferences.set(chosenPort, forKey: "usbPort")
                    }
                }
                if case let .failed(_, reason) = installation { installNote = reason }
                if installation != .idle { installation = .idle }
                if status != reply {
                    status = reply
                    message = installNote
                    connectionNote = "USB 已连接"
                    nameQueries = nameQueries.filter { id, _ in reply.peers.contains { $0.token == id } }
                    disconnecting = disconnecting.filter { id, _ in reply.peers.contains { $0.token == id } }
                    var namesChanged = false
                    for peer in reply.peers {
                        let address = peer.address.lowercased()
                        if !address.isEmpty, let name = peer.remoteName, !name.isEmpty, knownNames[address] != name {
                            knownNames[address] = name
                            namesChanged = true
                        }
                    }
                    if namesChanged { preferences.set(knownNames, forKey: "deviceNames") }
                }
                if !unpairing.isEmpty {
                    let completed = unpairing.keys.filter { address in
                        !reply.bondedAddresses.contains(address) &&
                        !reply.peers.contains { $0.address.lowercased() == address }
                    }
                    if !completed.isEmpty {
                        var namesChanged = false
                        var keepAwakeChanged = false
                        for address in completed {
                            unpairing.removeValue(forKey: address)
                            if knownNames.removeValue(forKey: address) != nil { namesChanged = true }
                            if keepAwake.isEnabled(for: address) {
                                keepAwake.setEnabled(false, for: address)
                                keepAwakeChanged = true
                            }
                        }
                        if namesChanged { preferences.set(knownNames, forKey: "deviceNames") }
                        if keepAwakeChanged { keepAwake.save(in: preferences) }
                    }
                }
                if let target {
                    let present = reply.peers.contains { $0.token == target.token && $0.mask == target.mask }
                    if !present || (capturing && reply.activeToken != target.token) { stop() }
                    else if !capturing && reply.activeToken == target.token { beginCapture(target) }
                }
            }
            if let target, !capturing, status?.activeToken == target.token, captureIsInForeground {
                beginCapture(target)
            }
            if disconnecting.values.contains(where: { now - $0 > 3 }) {
                disconnecting = disconnecting.filter { now - $0.value <= 3 }
                message = "设备仍在线，可以重试断开。"
            }
            if unpairing.values.contains(where: { now - $0 > 3 }) {
                unpairing = unpairing.filter { now - $0.value <= 3 }
                message = "配对记录尚未清除，可以重试。"
            }
            if target != nil && !capturing && now - started > 1 { stop() }
            if now - lastReply > 1, status != nil { stop(); status = nil; connectionNote = "等待固件响应" }
            if now - lastReply > 4 {
                offerInstallationForSilentBoard()
                resetLink("桥接板暂时无响应，正在重连")
                return
            }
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
            if let status {
                for command in keepAwakeScheduler.dueCommands(status: status, activeToken: target?.token, config: keepAwake, now: now) {
                    try port.send(command)
                }
            }
        } catch {
            if status == nil { offerInstallationForSilentBoard() }
            resetLink(error.localizedDescription)
        }
    }

    private func forward(_ input: CapturedInput) {
        guard let port else { return }
        do { try reports.handle(input, send: port.sendReport) }
        catch { resetLink(error.localizedDescription) }
    }

    func windowDidResignKey(_ notification: Notification) {
        recording = false
        recordingKeepAwakeKey = false
        let receiver = shortcutView == .capture ? captureWindow : window
        if notification.object as? NSWindow === receiver { stop(restoreFocus: false) }
    }
    func windowWillClose(_ notification: Notification) { recording = false; recordingKeepAwakeKey = false; stop(restoreFocus: false) }
    func applicationWillResignActive(_ notification: Notification) { stop(restoreFocus: false) }
    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        stop()
        timer?.invalidate()
        inputCapture = nil
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if appUpdates.relaunching && busyForAppUpdate { return .terminateCancel }
        if case .writing = installation {
            show(.devices)
            message = "正在写入固件，请在安装结束后退出。"
            return .terminateCancel
        }
        return .terminateNow
    }
}
