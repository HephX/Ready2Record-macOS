import Foundation

/// Audio IO is a conservative call candidate, not proof that the remote party answered.
/// No sound levels, contacts or phone numbers are used.
struct CallSessionState {
    enum Signal: Equatable { case active, inactive, uncertain }
    enum Action: Equatable { case startRecording, stopRecording }
    enum Phase: Equatable { case off, waiting, candidate, recording, ending, suppressed }
    private(set) var phase: Phase = .off
    private var since: TimeInterval?
    private var lastTime: TimeInterval?
    let startDelay: TimeInterval = 2
    let stopDelay: TimeInterval = 5

    mutating func begin() { phase = .waiting; since = nil; lastTime = nil }
    mutating func end() { phase = .off; since = nil; lastTime = nil }
    mutating func suppressCurrentCall() { phase = .suppressed; since = nil }

    mutating func update(_ signal: Signal, at now: TimeInterval) -> Action? {
        guard phase != .off else { return nil }
        // Sleep/wake or a stalled poll is not continuous evidence of a call ending.
        if let lastTime, now - lastTime > 2 || now < lastTime {
            since = nil
            if phase == .candidate { phase = .waiting }
            if phase == .ending { phase = .recording }
        }
        lastTime = now
        switch phase {
        case .off: break
        case .waiting, .candidate:
            if signal == .active {
                if phase != .candidate { phase = .candidate; since = now }
                if now - (since ?? now) >= startDelay {
                    phase = .recording; since = nil
                    return .startRecording
                }
            } else { phase = .waiting; since = nil }
        case .recording, .ending:
            if signal == .inactive {
                if phase != .ending { phase = .ending; since = now }
                if now - (since ?? now) >= stopDelay {
                    phase = .waiting; since = nil
                    return .stopRecording
                }
            } else { phase = .recording; since = nil }
        case .suppressed:
            // A manual stop must not be immediately undone by the same call.
            if signal == .inactive {
                since = since ?? now
                if now - (since ?? now) >= stopDelay { phase = .waiting; since = nil }
            } else { since = nil }
        }
        return nil
    }
}
