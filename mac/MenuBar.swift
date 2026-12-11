import AppKit

final class MenuBar: NSObject, NSMenuDelegate {
    private unowned let controller: BridgeController
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

    init(_ controller: BridgeController) {
        self.controller = controller
        super.init()
        item.button?.image = AppMark.image(size: 20, template: true)
        item.button?.toolTip = "RHID · 键鼠转发"
        item.button?.setAccessibilityLabel("RHID 设备控制")
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        item.menu = menu

        let main = NSMenu()
        let app = NSMenuItem()
        main.addItem(app)
        let appMenu = NSMenu()
        app.submenu = appMenu
        add(appMenu, "RHID 设置…", #selector(settings), key: ",")
        add(appMenu, "检查更新…", #selector(checkUpdates))
        appMenu.addItem(.separator())
        add(appMenu, "退出 RHID", #selector(quit), key: "q")
        let edit = NSMenuItem(title: "编辑", action: nil, keyEquivalent: "")
        main.addItem(edit)
        let editing = NSMenu(title: "编辑")
        edit.submenu = editing
        for (title, action, key) in [("剪切", "cut:", "x"), ("拷贝", "copy:", "c"), ("粘贴", "paste:", "v"),
                                     ("全选", "selectAll:", "a")] {
            editing.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        NSApp.mainMenu = main
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let title = controller.target.map { "\(controller.capturing ? "正在控制" : "正在切换到") · \(controller.displayName($0))" } ?? "正在控制 · 这台 Mac"
        add(menu, title, nil)
        menu.addItem(.separator())
        let peers = controller.status?.peers ?? []
        let offline = controller.offlineDevices
        if peers.isEmpty && offline.isEmpty {
            add(menu, controller.status == nil ? controller.connectionNote : "等待蓝牙设备连接", nil)
        }
        for p in peers {
            let row = add(menu, "\(p.slot)   \(controller.displayName(p))", #selector(choose))
            row.representedObject = NSNumber(value: p.token)
            row.state = controller.target?.token == p.token ? .on : .off
            row.isEnabled = p.mask != 0 && controller.disconnecting[p.token] == nil && !controller.isUnpairing(p.address)
        }
        for device in offline {
            let name = controller.displayName(for: device.address, remoteName: device.remoteName)
            let suffix = controller.isUnpairing(device.address) ? "（正在删除配对）" : "（未连接）"
            add(menu, "–   \(name)\(suffix)", nil)
        }
        add(menu, "回到 Mac", #selector(stop)).isEnabled = controller.target != nil
        if !peers.isEmpty && controller.status?.legacy == false {
            let disconnect = NSMenu(title: "断开连接")
            disconnect.autoenablesItems = false
            let group = NSMenuItem(title: "断开连接", action: nil, keyEquivalent: "")
            group.submenu = disconnect
            menu.addItem(group)
            for peer in peers {
                let row = add(disconnect, controller.displayName(peer), #selector(disconnectPeer(_:)))
                row.representedObject = NSNumber(value: peer.token)
                row.isEnabled = controller.disconnecting[peer.token] == nil && !controller.isUnpairing(peer.address)
            }
        }
        if let status = controller.status, status.supportsBonds, !status.bondedAddresses.isEmpty {
            let unpair = NSMenu(title: "删除配对")
            unpair.autoenablesItems = false
            let group = NSMenuItem(title: "删除配对", action: nil, keyEquivalent: "")
            group.submenu = unpair
            menu.addItem(group)
            for peer in peers where status.isBonded(peer.address) {
                let row = add(unpair, controller.displayName(peer), #selector(unpairDevice(_:)))
                row.representedObject = peer.address.lowercased()
                row.isEnabled = !controller.isUnpairing(peer.address)
            }
            for device in offline {
                let name = controller.displayName(for: device.address, remoteName: device.remoteName)
                let row = add(unpair, "\(name)（未连接）", #selector(unpairDevice(_:)))
                row.representedObject = device.address
                row.isEnabled = !controller.isUnpairing(device.address)
            }
        }
        menu.addItem(.separator())
        add(menu, "设备窗口", #selector(devices))
        add(menu, "设置…", #selector(settings))
        add(menu, "检查更新…", #selector(checkUpdates)).isEnabled = !controller.busyForAppUpdate
        menu.addItem(.separator())
        add(menu, "退出 RHID", #selector(quit))
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, _ action: Selector?, key: String = "") -> NSMenuItem {
        let row = NSMenuItem(title: title, action: action, keyEquivalent: key)
        row.target = self
        row.isEnabled = action != nil
        menu.addItem(row)
        return row
    }
    @objc private func choose(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? NSNumber,
              let p = controller.status?.peers.first(where: { $0.token == token.uint32Value }) else { return }
        controller.choose(p)
    }
    @objc private func disconnectPeer(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? NSNumber,
              let peer = controller.status?.peers.first(where: { $0.token == token.uint32Value }) else { return }
        controller.disconnect(peer)
    }
    @objc private func unpairDevice(_ sender: NSMenuItem) {
        guard let address = sender.representedObject as? String else { return }
        if let peer = controller.status?.peers.first(where: { $0.address.lowercased() == address }) {
            controller.confirmUnpair(address: address, name: controller.displayName(peer), isConnected: true)
        } else {
            controller.confirmUnpair(address: address, name: controller.displayName(for: address), isConnected: false)
        }
    }
    @objc private func stop() { controller.stop() }
    @objc private func devices() { controller.show(.devices) }
    @objc private func settings() { controller.show(.settings) }
    @objc private func checkUpdates() { controller.appUpdates.check() }
    @objc private func quit() { NSApp.terminate(nil) }
}
