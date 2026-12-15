import Foundation
#if !R2R_SELFTEST
@testable import Ready2Record
#endif

enum CallSessionChecks {
    struct Failure: Error { let message: String }
    static func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
        if !value() { throw Failure(message: message) }
    }
    static func stateMachine() throws {
        var state = CallSessionState()
        try require(state.update(.active, at: 0) == nil, "Disabled session acted")
        state.begin()
        for t in [0.0, 0.5, 1, 1.5] { try require(state.update(.active, at: t) == nil, "Premature start") }
        try require(state.update(.active, at: 2) == .startRecording, "Call already active was missed")
        for t in [2.5, 3, 3.5, 4] { try require(state.update(.inactive, at: t) == nil, "Premature end") }
        try require(state.update(.uncertain, at: 4.5) == nil && state.phase == .recording, "Unknown state stopped recording")
        for i in 0..<10 { try require(state.update(.inactive, at: 5 + Double(i) / 2) == nil, "Grace period too short") }
        try require(state.update(.inactive, at: 10) == .stopRecording, "Call end did not stop")
        state.suppressCurrentCall()
        for i in 0..<20 { try require(state.update(.active, at: 10.5 + Double(i) / 2) == nil, "Manual stop was undone") }
        for i in 0...10 { _ = state.update(.inactive, at: 21 + Double(i) / 2) }
        try require(state.phase == .waiting, "Next call not armed")
        _ = state.update(.active, at: 26.5)
        try require(state.update(.active, at: 100) == nil, "Sleep counted as continuous evidence")
        state.end()
        try require(state.phase == .off && state.update(.active, at: 101) == nil, "Ended session restarted")
    }
    static func classification() throws {
        typealias P = NativeCallActivity.Process
        let phone = P(pid: 10, bundleID: "com.apple.mobilephone", input: true, output: true)
        try require(NativeCallActivity.classify(.init(processes: [phone], complete: true), ownPID: 20) == .active, "Native activity missed")
        try require(NativeCallActivity.classify(.init(processes: [phone], complete: true), ownPID: 10) == .inactive, "Self-capture kept session alive")
        let music = P(pid: 11, bundleID: "com.example.music", input: true, output: true)
        try require(NativeCallActivity.classify(.init(processes: [music], complete: true)) == .inactive, "Unrelated app triggered")
        let muted = P(pid: 10, bundleID: "com.apple.FaceTime", input: false, output: true)
        try require(NativeCallActivity.classify(.init(processes: [muted], complete: true)) == .uncertain, "Mute treated as call end")
        try require(NativeCallActivity.classify(.init(processes: [], complete: false)) == .uncertain, "Read failure treated as call end")
    }

    @MainActor final class FakeRecorder: SessionRecorder {
        var onCaptureEnded: (() -> Void)?
        var windowLabel: String?
        var onSourceFailure: ((RecorderError) -> Void)?
        var onRecordingSaved: ((URL) -> Void)?
        var modes: [ManualRecordingMode] = []
        var starts = 0
        var stops = 0
        var discards = 0
        var trashShortRecording = false
        func discard() async throws { discards += 1 }
        var suspend = false
        var fail = false
        var waitCancellably = false
        var continuation: CheckedContinuation<Void, Never>?
        func start(mode: ManualRecordingMode) async throws {
            modes.append(mode)
            starts += 1
            if waitCancellably { try await Task.sleep(nanoseconds: 60_000_000_000) }
            if suspend { await withCheckedContinuation { continuation = $0 } }
            if fail { throw RecorderError.noMicrophone }
        }
        func stop() async throws -> RecordingOutcome {
            stops += 1
            if trashShortRecording { return .trashed }
            let url = URL(fileURLWithPath: "/tmp/call-session-fixture.m4a")
            onRecordingSaved?(url)
            return .saved(url)
        }
    }
    @MainActor static func settle(_ predicate: () -> Bool) async throws {
        for _ in 0..<100 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        throw Failure(message: "State transition timed out")
    }
    @MainActor static func controller() async throws {
        let recorder = FakeRecorder()
        let model = RecorderViewModel(recorder: recorder)
        model.beginSession()
        for i in 0...4 { await model.processSignal(.active, at: Double(i) / 2) }
        try require(recorder.starts == 1 && model.state == .recording, "Auto-start missing")
        try require(recorder.modes == [.audio], "Automatic session selected video")
        model.beginSession() // Must not replace a live session.
        for i in 0...10 { await model.processSignal(.uncertain, at: 2.5 + Double(i) / 2) }
        try require(recorder.stops == 0, "Uncertain activity stopped capture")
        model.toggle() // Manual stop during this call.
        try await settle { recorder.stops == 1 }
        for i in 0...10 { await model.processSignal(.active, at: 8 + Double(i) / 2) }
        try require(recorder.starts == 1, "Manual stop immediately retriggered")
        for i in 0...10 { await model.processSignal(.inactive, at: 13.5 + Double(i) / 2) }
        for i in 0...4 { await model.processSignal(.active, at: 19 + Double(i) / 2) }
        try require(recorder.starts == 2, "Next call not captured")
        recorder.trashShortRecording = true
        for i in 0...10 { await model.processSignal(.inactive, at: 21.5 + Double(i) / 2) }
        try require(recorder.stops == 2 && model.sessionActive && model.state == .finished(.trashed),
                    "Trashed short call must leave the session armed")
        recorder.trashShortRecording = false
        for i in 0...4 { await model.processSignal(.active, at: 27 + Double(i) / 2) }
        try require(recorder.starts == 3 && model.state == .recording, "Did not re-arm after a short call")
        for i in 0...10 { await model.processSignal(.inactive, at: 29.5 + Double(i) / 2) }
        try require(recorder.stops == 3 && model.sessionActive, "Call end did not save and re-arm")
        model.endSession()
        await model.processSignal(.active, at: 36)
        try require(recorder.starts == 3 && !model.sessionActive, "Disabled session triggered")

        let delayed = FakeRecorder(); delayed.suspend = true
        let racing = RecorderViewModel(recorder: delayed)
        racing.beginSession()
        for i in 0..<4 { await racing.processSignal(.active, at: Double(i) / 2) }
        let pending = Task { await racing.processSignal(.active, at: 2) }
        try await settle { delayed.continuation != nil }
        racing.endSession()
        delayed.continuation?.resume(); delayed.continuation = nil
        await pending.value
        try require(delayed.starts == 1 && delayed.stops == 1 && !racing.sessionActive, "End during start leaked a recording")

        let broken = FakeRecorder(); broken.fail = true
        let failing = RecorderViewModel(recorder: broken)
        failing.beginSession()
        for i in 0...4 { await failing.processSignal(.active, at: Double(i) / 2) }
        try require(!failing.sessionActive && broken.starts == 1, "Failure caused an auto-retry loop")

        let cancellableRecorder = FakeRecorder(); cancellableRecorder.waitCancellably = true
        let cancellable = RecorderViewModel(recorder: cancellableRecorder)
        cancellable.toggle()
        try await settle { cancellableRecorder.starts == 1 }
        cancellable.cancel()
        try await settle { cancellable.state == .ready }
        try require(cancellableRecorder.stops == 0 && cancellableRecorder.discards == 0, "Cooperative cancellation saved audio")

        let waitingRecorder = FakeRecorder(); waitingRecorder.suspend = true
        let waiting = RecorderViewModel(recorder: waitingRecorder)
        waiting.toggle()
        try await settle { waitingRecorder.continuation != nil }
        try require(!waiting.buttonDisabled && waiting.isBusy, "Waiting startup must remain cancellable")
        waiting.toggle()
        try require(waiting.state == .cancelling, "Startup cancellation unavailable")
        waiting.toggle() // Repeated taps must not start another capture.
        waitingRecorder.continuation?.resume(); waitingRecorder.continuation = nil
        try await settle { waiting.state == .ready }
        try require(waitingRecorder.starts == 1 && waitingRecorder.stops == 0 && waitingRecorder.discards == 1, "Cancelled start saved or leaked capture")
        waitingRecorder.suspend = false
        waiting.toggle()
        try await settle { waiting.state == .recording }
        waiting.cancel()
        try await settle { waiting.state == .ready }
        try require(waitingRecorder.discards == 2 && waitingRecorder.stops == 0, "Explicit discard exported audio")

        let videoRecorder = FakeRecorder()
        let video = RecorderViewModel(recorder: videoRecorder)
        video.toggle(mode: .video)
        try await settle { video.state == .recording }
        try require(videoRecorder.modes == [.video] && !video.sessionActive, "Manual video armed a call session")
        videoRecorder.onCaptureEnded?()
        videoRecorder.onCaptureEnded?()
        try await settle { videoRecorder.stops == 1 }
        try require(videoRecorder.discards == 0, "Closing the meeting window discarded the recording")

        let manualRecorder = FakeRecorder()
        let manual = RecorderViewModel(recorder: manualRecorder)
        manual.beginSession(); manual.toggle()
        try await settle { manual.state == .recording }
        manual.endSession()
        try require(manualRecorder.stops == 0, "Session end stopped an independently manual recording")
        manual.toggle()
        try await settle { manualRecorder.stops == 1 }
    }
}
