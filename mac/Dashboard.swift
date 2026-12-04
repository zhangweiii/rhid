import SwiftUI

private let accent = Color(red: 0.12, green: 0.48, blue: 0.36)
private let mint = Color(red: 0.57, green: 0.91, blue: 0.76)
private let rail = Color(red: 0.075, green: 0.15, blue: 0.15)

extension BridgePeer {
    var symbol: String {
        let name = (remoteName ?? "").lowercased()
        if name.contains("ipad") || name.contains("tablet") || name.contains("平板") { return "ipad" }
        if name.contains("iphone") || name.contains("phone") || name.contains("手机") { return "iphone" }
        if name.contains("mac") || name.contains("laptop") { return "laptopcomputer" }
        return "rectangle.connected.to.line.below"
    }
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

    private var devices: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("设备").font(.system(size: 29, weight: .bold))
                Spacer()
                Text("\(controller.status?.peers.count ?? 0) 台在线")
                    .font(.system(size: 12, weight: .medium, design: .monospaced)).foregroundStyle(.secondary)
            }.padding(.bottom, 20)
            HStack(spacing: 14) {
                Image(systemName: controller.target?.symbol ?? "laptopcomputer")
                    .font(.system(size: 27, weight: .medium)).foregroundStyle(mint)
                    .frame(width: 42)
                VStack(alignment: .leading, spacing: 4) {
                    Text(controller.target == nil || controller.capturing ? "正在控制" : "正在切换到")
                        .font(.caption).foregroundStyle(.white.opacity(0.73))
                    Text(controller.target.map(controller.displayName) ?? "这台 Mac")
                        .font(.system(size: 19, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                }
                Spacer()
                if controller.target != nil { Button("回到 Mac") { controller.stop() } }
            }.padding(.horizontal, 18).frame(height: 79)
            .background(LinearGradient(colors: [rail, Color(red: 0.13, green: 0.29, blue: 0.25)],
                                       startPoint: .leading, endPoint: .trailing), in: RoundedRectangle(cornerRadius: 13))
            HStack {
                Text("已连接的设备").font(.headline)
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
                                Text("在 iPhone 上用鼠标，还需打开「设置 → 辅助功能 → 触控 → 辅助触控」。").foregroundStyle(.secondary)
                            }
                        }.font(.callout).padding(18).frame(width: 300)
                    }
            }.padding(.top, 23).padding(.bottom, 10)
            if let status = controller.status, !status.peers.isEmpty {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(status.peers, id: \.token) { peer in
                            HStack(spacing: 12) {
                                Image(systemName: peer.symbol).font(.system(size: 19, weight: .medium))
                                    .frame(width: 38, height: 38)
                                    .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(controller.displayName(peer)).font(.system(size: 15, weight: .semibold))
                                        .lineLimit(1).help(controller.displayName(peer))
                                    Text(controller.disconnecting[peer.token] == nil ? peer.capabilities : "正在断开")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 4)
                                Text("\(peer.slot)").font(.system(size: 11, weight: .semibold, design: .monospaced))
                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(.secondary.opacity(0.35)))
                                    .foregroundStyle(.secondary).help("在设备窗口中按 \(peer.slot) 选择")
                                Button(controller.target?.token == peer.token ? (controller.capturing ? "控制中" : "切换中") : "开始控制") { controller.choose(peer) }
                                    .buttonStyle(.borderedProminent).tint(accent)
                                    .disabled(peer.mask == 0 || controller.target != nil || controller.disconnecting[peer.token] != nil)
                                Menu {
                                    Button("设置别名…") { controller.rename(peer) }.disabled(peer.address.isEmpty)
                                    if let name = peer.remoteName { Text("蓝牙名称  \(name)") }
                                    if !peer.address.isEmpty { Text(peer.address.uppercased()) }
                                    Divider()
                                    Button("断开连接") { controller.disconnect(peer) }
                                        .disabled(status.legacy || controller.disconnecting[peer.token] != nil)
                                } label: { Image(systemName: "ellipsis.circle").font(.system(size: 17)) }
                                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                                .accessibilityLabel("\(controller.displayName(peer))的操作")
                            }
                            .padding(.horizontal, 13).frame(height: 61)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.09)))
                        }
                    }.padding(1)
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "antenna.radiowaves.left.and.right").font(.system(size: 26)).foregroundStyle(.secondary)
                    Text(controller.status == nil ? "等待 XIAO 连接到 Mac" : "还没有连接的设备").font(.headline)
                    Text(controller.status == nil ? controller.connectionNote : "在要控制的设备上打开蓝牙设置，点选「XIAO RHID」。")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }.frame(maxWidth: .infinity, minHeight: 135)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11))
            }
            Spacer(minLength: 8)
            if !controller.message.isEmpty { Text(controller.message).font(.caption).foregroundStyle(.secondary) }
            Divider().padding(.vertical, 9)
            HStack {
                Image(systemName: "keyboard")
                Text(controller.shortcutActive ? "\(controller.shortcut.label) 后按设备编号，长按查看列表" : "在设置中重新录制快捷键")
                Spacer()
                Text("Esc  回到 Mac")
            }.foregroundStyle(.secondary).font(.caption)
        }.padding(.horizontal, 25).padding(.top, 20).padding(.bottom, 15)
    }
}

private struct SettingsPanel: View {
    @ObservedObject var controller: BridgeController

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
                    Text("接着按设备编号就能开始控制。按住快捷键约半秒可查看列表，按 Esc 返回。")
                        .font(.caption).foregroundStyle(.secondary)
                    if !controller.shortcutNote.isEmpty { Text(controller.shortcutNote).font(.caption).foregroundStyle(.secondary) }
                }
                section("USB 桥接板", "cable.connector") {
                    Picker("串口", selection: Binding(get: { controller.chosenPort }, set: controller.selectPort)) {
                        Text("自动识别").tag("")
                        ForEach(Array(Set(controller.ports + [controller.chosenPort]).subtracting([""])).sorted(), id: \.self) {
                            Text($0).tag($0)
                        }
                    }
                    Text(controller.currentPort.isEmpty ? controller.connectionNote : controller.currentPort)
                        .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                }
            }.padding(25).frame(maxWidth: .infinity, alignment: .leading)
        }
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
