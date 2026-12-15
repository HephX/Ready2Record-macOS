import Foundation
// The real capture engine is deliberately not linked: tests must never activate microphones.
@MainActor final class Recorder {
    var onCaptureEnded: (() -> Void)?
    var windowLabel: String?
    var onSourceFailure: ((RecorderError) -> Void)?
    var onRecordingSaved: ((URL) -> Void)?
    func discard() async throws { fatalError("Use injected fake recorder") }
    func start(mode: ManualRecordingMode) async throws { fatalError("Use injected fake recorder") }
    func stop() async throws -> RecordingOutcome { fatalError("Use injected fake recorder") }
}
@main struct CallSessionSelfTest {
    static func main() async {
        do {
            try CallSessionChecks.stateMachine()
            try CallSessionChecks.classification()
            try await CallSessionChecks.controller()
            print("PASS session debounce, active call on entry, mute/uncertain state, manual suppression, next call, start/end race, failure, manual fallback and self-exclusion")
        } catch { print("FAIL \(error)"); exit(1) }
    }
}
