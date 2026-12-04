struct InputReports {
    private var keyboard = Keyboard()
    private var mouse = Mouse()

    mutating func handle(_ input: CapturedInput, send: (String, [UInt8]) throws -> Void) rethrows {
        switch input {
        case .key(let change, let modifiers):
            for report in keyboard.update(change, modifiers: modifiers) { try send("K", report) }
        case .move(let x, let y):
            mouse.x += x
            mouse.y += y
        case .scroll(let delta):
            mouse.wheel += delta
        case .button(let index, let pressed):
            guard (0..<5).contains(index) else { return }
            while let pending = mouse.takeReport() { try send("M", pending) }
            let bit = UInt8(1 << index)
            if pressed { mouse.buttons |= bit } else { mouse.buttons &= ~bit }
            if let report = mouse.takeReport(force: true) { try send("M", report) }
        }
    }

    mutating func takeMouseReport() -> [UInt8]? { mouse.takeReport() }
}

private struct Keyboard {
    private var pressed = [UInt8]()
    private var modifiers: UInt8 = 0

    private var report: [UInt8] {
        let keys = pressed.count > 6 ? Array(repeating: UInt8(1), count: 6) : pressed
        return [modifiers, 0] + keys + Array(repeating: 0, count: 6 - keys.count)
    }

    mutating func update(_ change: KeyChange, modifiers: UInt8) -> [[UInt8]] {
        let before = report
        self.modifiers = modifiers
        switch change {
        case .down(let usage):
            if !pressed.contains(usage) { pressed.append(usage) }
        case .up(let usage):
            pressed.removeAll { $0 == usage }
        case .tap(let usage):
            pressed.append(usage)
            let down = report
            pressed.removeLast()
            return [down, report]
        case .modifiersOnly: break
        }
        return report == before ? [] : [report]
    }
}

struct Mouse {
    var buttons: UInt8 = 0
    var x: Double = 0
    var y: Double = 0
    var wheel: Double = 0

    mutating func takeReport(force: Bool = false) -> [UInt8]? {
        func step(_ value: Double) -> Int8 { Int8(max(-127, min(127, value))) }
        let dx = step(x), dy = step(y), dz = step(wheel)
        guard force || dx != 0 || dy != 0 || dz != 0 else { return nil }
        x -= Double(dx)
        y -= Double(dy)
        wheel -= Double(dz)
        return [buttons, UInt8(bitPattern: dx), UInt8(bitPattern: dy), UInt8(bitPattern: dz)]
    }
}
