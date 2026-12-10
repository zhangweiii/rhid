import AppKit

/// 接收前台键鼠事件，让数字直选可以沿用窗口内的转发逻辑。
final class CaptureWindow: NSWindow {
    override var canBecomeKey: Bool { true }

    init() {
        super.init(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isOpaque = false
        hasShadow = false
        // 完全透明的像素会被 WindowServer 的鼠标命中测试跳过。
        backgroundColor = NSColor.black.withAlphaComponent(0.005)
        acceptsMouseMovedEvents = true
        animationBehavior = .none
        level = .popUpMenu
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isExcludedFromWindowsMenu = true
    }

    func takeFocus() {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let screen { setFrame(screen.frame, display: false) }
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
    }
}
