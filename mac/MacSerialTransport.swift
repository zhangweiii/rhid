import Darwin

final class MacSerialTransport: SerialTransport {
    private let fd: Int32

    init(path: String) throws {
        let port = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard port >= 0 else { throw BridgeError("无法打开 \(path)：\(String(cString: strerror(errno)))") }
        var settings = termios()
        guard ioctl(port, TIOCEXCL) == 0, tcgetattr(port, &settings) == 0 else {
            let reason = String(cString: strerror(errno))
            close(port)
            throw BridgeError("无法独占或读取串口配置：\(reason)")
        }
        cfmakeraw(&settings)
        settings.c_cflag |= tcflag_t(CLOCAL | CREAD)
        settings.c_cflag &= ~tcflag_t(CCTS_OFLOW | CRTS_IFLOW)
        cfsetspeed(&settings, speed_t(B115200))
        guard tcsetattr(port, TCSANOW, &settings) == 0 else {
            close(port)
            throw BridgeError("无法配置串口")
        }
        fd = port
    }

    deinit { close(fd) }

    func read(into buffer: inout [UInt8]) throws -> Int {
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count >= 0 { return count }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { return 0 }
            throw BridgeError("USB 串口已断开")
        }
    }

    func write(_ bytes: [UInt8]) throws {
        let written = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
        guard written == bytes.count else { throw BridgeError("USB 串口写入失败，请重新连接并启动程序") }
    }
}

extension SerialLink {
    convenience init(path: String) throws {
        self.init(transport: try MacSerialTransport(path: path))
    }
}
