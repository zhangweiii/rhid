/// 普通键码与修饰键位图遵循板子使用的 USB HID 键盘报告格式。
enum KeyChange {
    case down(UInt8), up(UInt8), tap(UInt8), modifiersOnly
}

enum CapturedInput {
    case key(KeyChange, modifiers: UInt8)
    case move(x: Double, y: Double)
    case scroll(Double)
    case button(index: Int, pressed: Bool)
}

protocol InputCapture: AnyObject {
    /// 在桌面事件循环中按顺序回调已启用的输入类型。启动失败时释放已获取的资源。
    func start(keyboard: Bool, mouse: Bool, onInput: @escaping (CapturedInput) -> Void) throws
    /// 停止回调并归还本机键鼠，可重复调用。
    func stop()
}

enum ShortcutStroke {
    case down, up, number(Int), escape
}

protocol GlobalShortcuts<Binding>: AnyObject {
    associatedtype Binding
    var action: ((ShortcutStroke) -> Void)? { get set }
    /// 注册失败时保留上次成功的绑定。
    func install(_ shortcut: Binding) -> Bool
    func listenForNumber(after shortcut: Binding)
    func stopListeningForNumber()
}

protocol SerialTransport: AnyObject {
    /// 非阻塞读取：返回本次写入缓冲区的字节数，无可用数据返回 0，断开时抛错。
    func read(into buffer: inout [UInt8]) throws -> Int
    /// 按顺序完整提交这批字节，失败时抛错，上层将关闭会话。
    func write(_ bytes: [UInt8]) throws
}
