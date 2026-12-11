import SwiftUI

private let accent = Color(red: 0.12, green: 0.48, blue: 0.36)
private let mint = Color(red: 0.57, green: 0.91, blue: 0.76)
private let rail = Color(red: 0.075, green: 0.15, blue: 0.15)

private func deviceSymbol(for name: String?) -> String {
    let lower = (name ?? "").lowercased()
    if lower.contains("ipad") || lower.contains("tablet") || lower.contains("平板") { return "ipad" }
    if lower.contains("iphone") || lower.contains("phone") || lower.contains("手机") { return "iphone" }
    if lower.contains("mac") || lower.contains("laptop") { return "laptopcomputer" }
    return "rectangle.connected.to.line.below"
}

extension BridgePeer {
    var symbol: String { deviceSymbol(for: remoteName) }
}

struct Dashboard: View {
    @ObservedObject var controller: BridgeController


    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 9) {
                    Image(nsImage: AppMark.image(size: 38))
                    Text("RHID").font(.system(size: 25, weight: .bold, design: .rounded))
                }.foregroundStyle(.white).padding(.bottom, 23)
                nav(.devices, "设备", "rectangle.connected.to.line.below")
                nav(.settings, "设置", "slider.horizontal.3")
                Spacer()
                Divider().overlay(.white.opacity(0.16)).padding(.bottom, 7)
                HStack(spacing: 8) {
                    Circle().fill(controller.status == nil ? Color.gray : mint).frame(width: 7, height: 7)
                    Text("XIAO ESP32S3").font(.system(size: 12, weight: .semibold, design: .monospaced))
                }.foregroundStyle(.white)
                Text(controller.connectionNote).font(.caption).foregroundStyle(.white.opacity(0.74))
                    .lineLimit(2).help(controller.currentPort)
            }
            .padding(.horizontal, 17).padding(.top, 26).padding(.bottom, 20)
            .frame(width: 171).frame(maxHeight: .infinity).background(rail)
            VStack(alignment: .leading, spacing: 0) {
                if controller.panel == .devices { devices } else { SettingsPanel(controller: controller) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .tint(accent)
    }

    private func nav(_ page: Panel, _ title: String, _ icon: String) -> some View {
        Button {
            controller.show(page)
        } label: {
            HStack(spacing: 11) {
                Image(systemName: icon).frame(width: 19)
                Text(title).font(.system(size: 14, weight: .semibold))
                Spacer()
            }.padding(.horizontal, 12).frame(height: 37).contentShape(Rectangle())
        }.buttonStyle(.plain)
        .foregroundStyle(controller.panel == page ? mint : .white.opacity(0.75))
        .background(controller.panel == page ? Color.white.opacity(0.10) : .clear,
                    in: RoundedRectangle(cornerRadius: 8))
    }

    private var deviceSummary: String {
        let online = controller.status?.peers.count ?? 0
        let offline = controller.offlineDevices.count
        return offline == 0 ? "\(online) 台在线" : "\(online) 台在线 · \(offline) 台未连接"
    }

    private var devices: some View {
        let offline = controller.offlineDevices
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("设备").font(.system(size: 29, weight: .bold))
                Spacer()
                Text(deviceSummary)
                    .font(.system(size: 12, weight: .medium, design: .monospaced)).foregroundStyle(.secondary)
            }.padding(.bottom, 20)
            HStack(spacing: 14) {
                Image(systemName: controller.target?.symbol ?? "laptopcomputer")
                    .font(.system(size: 27, weight: .medium)).foregroundStyle(mint)
                    .frame(width: 42)
                VStack(alignment: .leading, spacing: 4) {
                    Text(controller.target == nil || controller.capturing ? "正在控制" : "正在切换到")
                        .font(.caption).foregroundStyle(.white.opacity(0.73))
                    Text(controller.target.map { controller.displayName($0) } ?? "这台 Mac")
                        .font(.system(size: 19, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                }
                Spacer()
                if controller.target != nil { Button("回到 Mac") { controller.stop() } }
            }.padding(.horizontal, 18).frame(height: 79)
            .background(LinearGradient(colors: [rail, Color(red: 0.13, green: 0.29, blue: 0.25)],
                                       startPoint: .leading, endPoint: .trailing), in: RoundedRectangle(cornerRadius: 13))
            if let board = controller.upgradeBoard, let revision = controller.bundledRevision {
                HStack {
                    Text(controller.status?.firmwareRevision.map { "桥接板固件可从版本 \($0) 升级到 \(revision)" }
                         ?? "桥接板固件版本未知，可继续使用或安装内置版本 \(revision)。")
                    Spacer()
                    if controller.ports.count > 1 && controller.chosenPort.isEmpty {
                        Button("选择桥接板") { controller.show(.settings) }
                    } else {
                        Button(controller.status?.firmwareRevision == nil ? "安装内置固件…" : "升级固件…") {
                            controller.confirmInstall(board)
                        }.disabled(controller.busyForAppUpdate)
                    }
                }.font(.callout).padding(.top, 12)
            }
            HStack {
                Text(offline.isEmpty ? "已连接的设备" : "蓝牙设备").font(.headline)
                Spacer()
                Button { controller.pairingHelp.toggle() } label: { Label("如何配对新设备？", systemImage: "questionmark.circle") }
                    .popover(isPresented: $controller.pairingHelp) {
                        VStack(alignment: .leading, spacing: 10) {
                            if controller.status?.isAtCapacity == true {
                                Text("连接已满").font(.headline)
                                Text("先在一台已连接设备旁点「… → 断开连接」，再配对新设备。")
                            } else {
                                Text("在要控制的设备上配对").font(.headline)
                                Text("打开那台设备的蓝牙设置，点选「XIAO RHID」。")
                                Text("配对后，回到这里，点设备旁的「开始控制」。")
                                if controller.status?.isBondCapacityFull == true {
                                    Text("已达到 \(maximumBonds) 台配对上限。如需配对新设备，可先在不需要的设备旁删除配对。")
                                        .foregroundStyle(.secondary)
                                }
                                Text("在 iPhone 上用鼠标，还需打开「设置 → 辅助功能 → 触控 → 辅助触控」。").foregroundStyle(.secondary)
                            }
                        }.font(.callout).padding(18).frame(width: 300)
                    }
            }.padding(.top, 23).padding(.bottom, 10)
            if let status = controller.status, !status.peers.isEmpty || !offline.isEmpty {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(status.peers, id: \.token) { peer in
                            connectedRow(peer, status: status)
                        }
                        if !offline.isEmpty {
                            HStack {
                                Text("已配对 · 未连接").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                Spacer()
                            }.padding(.top, status.peers.isEmpty ? 0 : 8).padding(.bottom, 2)
                            ForEach(offline) { device in
                                offlineRow(device)
                            }
                        }
                    }.padding(1)
                }
            } else {
                VStack(spacing: 10) {
                    if controller.status == nil {
                        FirmwarePanel(controller: controller)
                    } else {
                        Image(systemName: "antenna.radiowaves.left.and.right").font(.system(size: 26)).foregroundStyle(.secondary)
                        Text("还没有连接的设备").font(.headline)
                        Text("在要控制的设备上打开蓝牙设置，点选「XIAO RHID」。").font(.callout).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, minHeight: 135)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11))
            }
            Spacer(minLength: 8)
            if let notice = controller.controlNotice {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(notice).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if !controller.accessibilityGranted && controller.hasEnabledForwardedShortcuts {
                        Button("去授权…") { controller.show(.settings) }
                            .controlSize(.small)
                    }
                }
            }
            if !controller.message.isEmpty { Text(controller.message).font(.caption).foregroundStyle(.secondary) }
            Divider().padding(.vertical, 9)
            HStack {
                Image(systemName: "keyboard")
                Text(controller.shortcutActive ? "\(controller.shortcut.label) 后按设备编号，长按查看列表" : "在设置中重新录制快捷键")
                Spacer()
                Text("\(controller.exitShortcut.label)  回到 Mac")
            }.foregroundStyle(.secondary).font(.caption)
        }.padding(.horizontal, 25).padding(.top, 20).padding(.bottom, 15)
    }

    private func connectedRow(_ peer: BridgePeer, status: BridgeStatus) -> some View {
        let isUnpairing = controller.isUnpairing(peer.address)
        let isDisconnecting = controller.disconnecting[peer.token] != nil
        return HStack(spacing: 12) {
            Image(systemName: peer.symbol).font(.system(size: 19, weight: .medium))
                .frame(width: 38, height: 38)
                .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 4) {
                Text(controller.displayName(peer)).font(.system(size: 15, weight: .semibold))
                    .lineLimit(1).help(controller.displayName(peer))
                if isUnpairing {
                    Text("正在删除配对").font(.caption).foregroundStyle(.secondary)
                } else if isDisconnecting {
                    Text("正在断开").font(.caption).foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 6) {
                        Text(peer.capabilities).font(.caption).foregroundStyle(.secondary)
                        if controller.isKeepAwakeEnabled(peer) {
                            Label(controller.canKeepAwake(peer) ? "防休眠" : "防休眠未生效", systemImage: "cup.and.saucer")
                                .font(.caption)
                                .foregroundStyle(controller.canKeepAwake(peer) ? accent : .orange)
                                .help(controller.keepAwakeDisabledReason(peer) ?? "保持该设备不休眠")
                        }
                    }
                }
            }
            Spacer(minLength: 4)
            Text("\(peer.slot)").font(.system(size: 11, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 5).padding(.vertical, 2)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.secondary.opacity(0.35)))
                .foregroundStyle(.secondary).help("在设备窗口中按 \(peer.slot) 选择")
            Button(controller.target?.token == peer.token ? (controller.capturing ? "控制中" : "切换中") : "开始控制") { controller.choose(peer) }
                .buttonStyle(.borderedProminent).tint(accent)
                .disabled(peer.mask == 0 || controller.target != nil || isDisconnecting || isUnpairing)
            Menu {
                Button("设置别名…") { controller.rename(peer) }.disabled(peer.address.isEmpty)
                Toggle("防止休眠", isOn: Binding(
                    get: { controller.isKeepAwakeEnabled(peer) },
                    set: { controller.setKeepAwake($0, for: peer) }
                )).disabled(!controller.isKeepAwakeEnabled(peer) && !controller.canKeepAwake(peer))
                if let reason = controller.keepAwakeDisabledReason(peer) {
                    Text(reason)
                }
                if let name = peer.remoteName ?? controller.knownNames[peer.address.lowercased()] { Text("蓝牙名称  \(name)") }
                if !peer.address.isEmpty { Text(peer.address.uppercased()) }
                Divider()
                Button("断开连接") { controller.disconnect(peer) }
                    .disabled(status.legacy || isDisconnecting || isUnpairing)
                if status.supportsBonds && status.isBonded(peer.address) {
                    Button("删除配对", role: .destructive) {
                        controller.confirmUnpair(address: peer.address, name: controller.displayName(peer), isConnected: true)
                    }
                    .disabled(isUnpairing)
                }
            } label: { Image(systemName: "ellipsis.circle").font(.system(size: 17)) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("\(controller.displayName(peer))的操作")
        }
        .padding(.horizontal, 13).frame(height: 61)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.09)))
    }

    private func offlineRow(_ device: OfflineDevice) -> some View {
        let isUnpairing = controller.isUnpairing(device.address)
        let name = controller.displayName(for: device.address, remoteName: device.remoteName)
        let hasName = controller.hasCustomOrKnownName(for: device.address, remoteName: device.remoteName)
        let subtitle = isUnpairing ? "正在删除配对" : (hasName ? "未连接" : "未连接 · \(device.address.uppercased())")
        return HStack(spacing: 12) {
            Image(systemName: deviceSymbol(for: device.remoteName ?? controller.aliases[device.address]))
                .font(.system(size: 19, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: 38, height: 38)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.8))
                    .lineLimit(1).help(name)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button(isUnpairing ? "删除中" : "删除配对") {
                controller.confirmUnpair(address: device.address, name: name, isConnected: false)
            }
            .buttonStyle(.bordered)
            .disabled(isUnpairing)
            Menu {
                Button("设置别名…") { controller.rename(address: device.address, remoteName: device.remoteName) }
                if let remote = device.remoteName { Text("蓝牙名称  \(remote)") }
                Text(device.address.uppercased())
                Divider()
                Button("删除配对", role: .destructive) {
                    controller.confirmUnpair(address: device.address, name: name, isConnected: false)
                }
                .disabled(isUnpairing)
            } label: { Image(systemName: "ellipsis.circle").font(.system(size: 17)) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("\(name)的操作")
        }
        .padding(.horizontal, 13).frame(height: 61)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.7), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.07)))
    }
}

private struct FirmwarePanel: View {
    @ObservedObject var controller: BridgeController

    var body: some View {
        switch controller.installation {
        case .idle:
            Text(controller.connectionNote).font(.headline)
            if controller.ports.count > 1 && controller.chosenPort.isEmpty {
                Button("选择 USB 桥接板") { controller.show(.settings) }
            } else {
                Text("使用支持数据传输的 USB 线连接 XIAO ESP32S3。若找不到串口，按住 BOOT 重新插线后松开。")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
        case let .available(board):
            Text("尚未收到 RHID 固件响应").font(.headline)
            Text(board.path).font(.caption.monospaced())
            Button("安装 RHID 固件") { controller.confirmInstall(board) }.buttonStyle(.borderedProminent)
        case let .writing(note):
            ProgressView().controlSize(.small)
            Text(note)
            Text("请保持 USB 连接。").font(.caption)
        case .restarting:
            ProgressView().controlSize(.small)
            Text("已完成写入，正在等待桥接板重启…")
        case let .failed(board, note):
            Text(note).font(.callout).multilineTextAlignment(.center).textSelection(.enabled)
            Button("重试安装") { controller.confirmInstall(board) }.disabled(!controller.ports.contains(board.path))
            Button("选择 USB 桥接板") { controller.show(.settings) }
        }
    }
}

private enum ControlKeyEditor: String, Identifiable {
    case exit, forward
    var id: Self { self }
}

private struct SettingsPanel: View {
    @ObservedObject var controller: BridgeController
    @State private var editor: ControlKeyEditor?
    @State private var forwardingError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 17) {
                Text("设置").font(.system(size: 29, weight: .bold)).padding(.bottom, 3)
                section("全局快捷键", "command") {
                    HStack {
                        Text("选择要控制的设备")
                        Spacer()
                        Text(controller.shortcut.label).font(.system(.body, design: .monospaced))
                        Button(controller.recording ? "取消录制" : "录制") { controller.recordShortcut() }
                        Menu {
                            Button("恢复默认组合") { controller.applyShortcut(.standard) }
                        } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("快捷键操作")
                    }
                    Text("接着按设备编号就能开始控制。按住快捷键约半秒可查看列表，按 Esc 收起列表。")
                        .font(.caption).foregroundStyle(.secondary)
                    if !controller.shortcutNote.isEmpty { Text(controller.shortcutNote).font(.caption).foregroundStyle(.secondary) }
                }
                section("控制中的按键", "keyboard") {
                    HStack {
                        Text("回到 Mac")
                        Spacer()
                        Text(controller.exitShortcut.label)
                        Button("更改") { editor = .exit }
                    }
                    Divider()
                    HStack {
                        Text("发给被控设备的组合键")
                        Spacer()
                        Button("添加组合键") { editor = .forward }
                    }
                    ForEach(controller.forwardedShortcuts, id: \.id) { binding in
                        HStack {
                            Toggle(binding.shortcut.label, isOn: Binding(get: { binding.isEnabled }, set: { enabled in
                                forwardingError = controller.setForwarding(enabled, for: binding.shortcut)
                            })).toggleStyle(.switch)
                            if !binding.isPreset {
                                Button("移除") { controller.removeForwardedShortcut(binding.shortcut); forwardingError = nil }
                            }
                        }
                    }
                    if let forwardingError {
                        Text(forwardingError).font(.caption).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let notice = controller.controlNotice {
                        Text(notice).font(.caption).fixedSize(horizontal: false, vertical: true)
                    }
                    Text("开启的组合键在控制期间发给被控设备，关闭的由 Mac 处理。")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Image(systemName: controller.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(controller.accessibilityGranted ? accent : .orange)
                        Text(controller.accessibilityGranted ? "当前 RHID 已获得系统控制权限" : "当前 RHID 尚未获得系统控制权限")
                        Spacer()
                        if controller.accessibilityGranted {
                            Button("打开系统权限设置…") { controller.openAccessibilitySettings() }
                        }
                    }
                    if !controller.accessibilityGranted {
                        HStack(spacing: 10) {
                            Button("重置并重新授权…") { controller.reauthorizeAccessibility() }
                                .buttonStyle(.borderedProminent)
                                .disabled(controller.resettingAccessibility)
                            Button("打开系统权限设置…") { controller.openAccessibilitySettings() }
                            Button("在访达中显示当前 RHID") {
                                NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                            }
                        }
                    }
                    if !controller.accessibilityNote.isEmpty {
                        Text(controller.accessibilityNote).font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !controller.accessibilityGranted {
                        Text("未公证的测试版更新后会变更本地签名。点「重置并重新授权…」可清除旧记录并引导开启；也可在「设备控制和数据访问」（旧系统称「辅助功能」）中先选中旧 RHID 点「－」移除，再点「＋」添加当前 RHID。")
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                section("防止休眠", "cup.and.saucer") {
                    Picker("触发方式", selection: Binding(get: { controller.keepAwake.mode }, set: controller.setKeepAwakeMode)) {
                        ForEach(KeepAwakeMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }.pickerStyle(.segmented)
                    if controller.keepAwake.mode == .key {
                        HStack {
                            Picker("触发按键", selection: Binding(get: { controller.keepAwake.key }, set: controller.setKeepAwakeKey)) {
                                ForEach(keepAwakeKeyChoices, id: \.id) { choice in
                                    Text(choice.label).tag(choice)
                                }
                            }
                            Button(controller.recordingKeepAwakeKey ? "取消录制" : "录制") {
                                controller.recordKeepAwakeKey()
                            }
                            Menu {
                                Button("恢复默认（右 Control）") { controller.setKeepAwakeKey(.rightControl) }
                            } label: { Image(systemName: "ellipsis.circle") }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("防休眠按键操作")
                        }
                        if !controller.keepAwakeNote.isEmpty {
                            Text(controller.keepAwakeNote).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Picker("触发间隔", selection: Binding(get: { controller.keepAwake.intervalSeconds }, set: controller.setKeepAwakeInterval)) {
                        ForEach(KeepAwakeConfig.intervalChoices, id: \.self) { seconds in
                            Text(intervalLabel(seconds)).tag(seconds)
                        }
                    }
                    Text(controller.keepAwake.mode == .key
                         ? "在设备右侧「…」菜单中可为每台设备单独开关。默认轻按右 Control，看视频时不会弹控制栏；当前正在控制的设备会自动跳过，退出 RHID 后停止。"
                         : "在设备右侧「…」菜单中可为每台设备单独开关。鼠标微动会发送 ±1px 相对位移并自动归位；看视频时可能会短暂唤出播放控制栏。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if controller.status != nil && !controller.supportsKeepAwake {
                        Text("当前桥接板固件暂不支持防休眠，请在设备页升级至版本 \(KeepAwakeConfig.minimumFirmwareRevision) 固件。")
                            .font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                section("USB 桥接板", "cable.connector") {
                    Picker("串口", selection: Binding(get: { controller.chosenPort }, set: controller.selectPort)) {
                        Text("自动识别").tag("")
                        ForEach(Array(Set(controller.ports + [controller.chosenPort]).subtracting([""])).sorted(), id: \.self) {
                            Text($0).tag($0)
                        }
                    }.disabled(controller.installing)
                    Text(controller.currentPort.isEmpty ? controller.connectionNote : controller.currentPort)
                        .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    if let status = controller.status {
                        Text(status.firmwareRevision.map { "板上固件版本 \($0)" } ?? "板上固件版本未知")
                    }
                }
                section("App 更新", "arrow.triangle.2.circlepath") {
                    HStack {
                        Toggle("自动检查更新", isOn: Binding(get: { controller.appUpdates.automaticallyChecks }, set: {
                            controller.objectWillChange.send()
                            controller.appUpdates.automaticallyChecks = $0
                        }))
                        Spacer()
                        Button("检查更新…") { controller.appUpdates.check() }.disabled(controller.busyForAppUpdate)
                    }
                }
            }.padding(25).frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { controller.refreshAccessibility() }
        .sheet(item: $editor) { kind in
            ShortcutEditor(controller: controller, kind: kind)
        }
    }

    private var keepAwakeKeyChoices: [KeepAwakeKey] {
        KeepAwakeKey.presets.contains(where: { $0.id == controller.keepAwake.key.id })
            ? KeepAwakeKey.presets
            : KeepAwakeKey.presets + [controller.keepAwake.key]
    }

    private func intervalLabel(_ seconds: Int) -> String {
        seconds < 60 ? "\(seconds) 秒" : "\(seconds / 60) 分钟"
    }

    private func section<Content: View>(_ title: String, _ symbol: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: symbol).font(.headline)
            Divider()
            content()
        }.padding(15).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.primary.opacity(0.08)))
    }
}

private struct ShortcutEditor: View {
    @ObservedObject var controller: BridgeController
    let kind: ControlKeyEditor
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Shortcut
    @State private var error = ""

    init(controller: BridgeController, kind: ControlKeyEditor) {
        self.controller = controller
        self.kind = kind
        var initial = kind == .exit ? controller.exitShortcut : Shortcut.commandTab
        if kind == .forward { initial.modifiers = 0 }
        _draft = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(kind == .exit ? "退出控制的按键" : "转发组合键").font(.headline)
            HStack {
                ForEach(Shortcut.modifierChoices, id: \.0) { mask, symbol in
                    Toggle(symbol, isOn: Binding(get: { draft.modifiers & UInt32(mask) != 0 }, set: { on in
                        if on { draft.modifiers |= UInt32(mask) } else { draft.modifiers &= ~UInt32(mask) }
                    })).toggleStyle(.button)
                }
                Picker("主键", selection: Binding(get: { draft.code }, set: { code in
                    if let key = Shortcut.keyChoices.first(where: { $0.0 == code }) {
                        draft.code = code
                        draft.key = key.1
                    }
                })) {
                    ForEach(Shortcut.keyChoices, id: \.0) { code, name in Text(name).tag(code) }
                }
            }
            if !error.isEmpty { Text(error).foregroundStyle(.red).font(.callout) }
            HStack {
                Text(draft.label).font(.body.monospaced())
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") {
                    if let reason = controller.saveControlShortcut(draft, forExit: kind == .exit) { error = reason }
                    else { dismiss() }
                }.keyboardShortcut(.defaultAction).disabled(kind == .forward && draft.modifiers == 0)
            }
        }.padding(22).frame(width: 385)
    }
}
