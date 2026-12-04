struct ShortcutSequence {
    enum Phase: Equatable { case idle, held(Double), released(Double) }
    var phase = Phase.idle
    static let holdDelay = 0.6
    static let numberDelay = 0.8

    mutating func release(at now: Double) {
        if case .held = phase { phase = .released(now) }
    }

    mutating func advance(to now: Double) -> Bool {
        switch phase {
        case .held(let start) where now >= start + Self.holdDelay:
            phase = .idle
            return true
        case .released(let start) where now >= start + Self.numberDelay:
            phase = .idle
        default: break
        }
        return false
    }
}
