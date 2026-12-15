import AppKit
import Combine
import Foundation

enum ManualRecordingMode: String {
    case audio, video
    static let preferenceKey = "manualRecordingMode.v1"
}

@MainActor
protocol SessionRecorder: AnyObject {
    var onSourceFailure: ((RecorderError) -> Void)? { get set }
    var onRecordingSaved: ((URL) -> Void)? { get set }
    var onCaptureEnded: (() -> Void)? { get set }
    var windowLabel: String? { get }
    func start(mode: ManualRecordingMode) async throws
    func discard() async throws
    func stop() async throws -> RecordingOutcome
}
extension Recorder: SessionRecorder {}

@MainActor
final class RecorderViewModel: ObservableObject {
    static let shared = RecorderViewModel()
    static let willStart = Notification.Name("Ready2Record.recordingWillStart")
    static let didSave = Notification.Name("Ready2Record.recordingDidSave")
    enum State: Equatable {
        case ready, starting, recording, cancelling, finalizing
        case finished(RecordingOutcome)
        case failed(String, permission: Bool)
    }
    @Published private(set) var state: State = .ready
    @Published private(set) var sessionActive = false
    @Published private(set) var sessionStatus = ""
    @Published private(set) var capturingVideo = false
    var windowLabel: String? { recorder.windowLabel }
    private(set) var recordingStart: Date?
    private let recorder: any SessionRecorder
    private let polling: Bool
    private var session = CallSessionState()
    private var monitor: Task<Void, Never>?
    private var pendingStop = false
    private var automaticRecording = false
    private var stopAfterStart = false
    private var startTask: Task<Void, Error>?
    private var cancelRequested = false

    convenience init() { self.init(recorder: Recorder(), polling: true) }
    init(recorder: any SessionRecorder, polling: Bool = false) {
        self.recorder = recorder
        self.polling = polling
        recorder.onRecordingSaved = { url in NotificationCenter.default.post(name: Self.didSave, object: url) }
        let requestStop = { [weak self] in
            guard let self else { return }
            self.pendingStop = true
            if self.state == .recording { Task { @MainActor in await self.stop() } }
        }
        recorder.onSourceFailure = { _ in requestStop() }
        recorder.onCaptureEnded = requestStop
    }
    deinit { monitor?.cancel() }
    var buttonDisabled: Bool { state == .finalizing || state == .cancelling }
    var isBusy: Bool { buttonDisabled || state == .starting || state == .recording }

    func recordingDeleted(_ url: URL) {
        if case .finished(.saved(let saved, _)) = state, saved == url { state = .ready }
    }
    func recordingRenamed(from oldURL: URL, to newURL: URL) {
        if case .finished(.saved(let saved, let warning)) = state, saved == oldURL {
            state = .finished(.saved(newURL, warning: warning))
        }
    }

    func toggleSession() {
        if sessionActive { endSession() } else { beginSession() }
    }
    func beginSession() {
        guard !sessionActive, !isBusy else { return }
        session.begin()
        sessionActive = true
        sessionStatus = "Warte auf Anruf …"
        DiagnosticLog.shared.record("session.started")
        guard polling else { return }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                let snapshot = await Task.detached { NativeCallActivity.snapshot() }.value
                guard !Task.isCancelled, let self, self.sessionActive else { return }
                await self.processSignal(NativeCallActivity.classify(snapshot), at: ProcessInfo.processInfo.systemUptime)
                do { try await Task.sleep(nanoseconds: 500_000_000) } catch { DiagnosticLog.shared.record("RecorderViewModel.error", error: error); return }
            }
        }
    }
    func endSession() {
        sessionActive = false
        session.end()
        sessionStatus = ""
        monitor?.cancel(); monitor = nil
        DiagnosticLog.shared.record("session.ended")
        if automaticRecording {
            if state == .starting { stopAfterStart = true }
            else if state == .recording { Task { await stop() } }
        }
    }
    func processSignal(_ signal: CallSessionState.Signal, at now: TimeInterval) async {
        guard sessionActive else { return }
        let previous = session.phase
        let action = session.update(signal, at: now)
        if previous != session.phase {
            switch session.phase {
            case .off: DiagnosticLog.shared.record("session.off")
            case .waiting: DiagnosticLog.shared.record("session.waiting")
            case .candidate: DiagnosticLog.shared.record("session.candidate")
            case .recording: DiagnosticLog.shared.record("session.recording")
            case .ending: DiagnosticLog.shared.record("session.ending")
            case .suppressed: DiagnosticLog.shared.record("session.suppressed")
            }
        }
        switch session.phase {
        case .candidate: sessionStatus = "Anruf-Audio erkannt …"
        case .recording: sessionStatus = signal == .uncertain ? "Anrufstatus unklar — Aufnahme läuft weiter" : "Session aktiv"
        case .ending: sessionStatus = "Prüfe, ob der Anruf beendet ist …"
        case .suppressed: sessionStatus = "Automatik pausiert bis zum nächsten Anruf"
        default: sessionStatus = signal == .uncertain ? "Anrufstatus unklar — manuelle Aufnahme möglich" : "Warte auf Anruf …"
        }
        if action == .startRecording {
            guard !isBusy else { session.suppressCurrentCall(); return }
            // Ending monitoring must not cancel an in-flight capture start/save.
            await Task { await start(automatic: true) }.value
        } else if action == .stopRecording, automaticRecording, state == .recording {
            await Task { await stop() }.value
        }
    }
    func toggle(mode: ManualRecordingMode = .audio) {
        if state == .starting { cancel(); return }
        guard !buttonDisabled else { return }
        if sessionActive { session.suppressCurrentCall(); sessionStatus = "Automatik pausiert bis zum nächsten Anruf" }
        if state == .recording { Task { await stop() } }
        else { Task { await start(automatic: false, mode: mode) } }
    }
    private func start(automatic: Bool, mode: ManualRecordingMode = .audio) async {
        guard !isBusy else { return }
        capturingVideo = mode == .video
        automaticRecording = automatic
        stopAfterStart = false
        pendingStop = false
        cancelRequested = false
        state = .starting; DiagnosticLog.shared.record("recording.starting")
        NotificationCenter.default.post(name: Self.willStart, object: nil)
        var didStart = false
        do {
            let task = Task { try await recorder.start(mode: mode) }
            startTask = task
            defer { startTask = nil }
            try await task.value
            didStart = true
            if cancelRequested {
                try await recorder.discard()
                automaticRecording = false
                state = .ready
                return
            }
            recordingStart = Date()
            state = .recording; DiagnosticLog.shared.record("recording.active")
            if pendingStop || stopAfterStart || (automatic && !sessionActive) { await stop() }
        } catch {
            DiagnosticLog.shared.record("RecorderViewModel.error", error: error)
            automaticRecording = false
            if (cancelRequested || error is CancellationError) && !didStart {
                recordingStart = nil
                state = .ready
                return
            }
            endSession()
            state = .failed(error.localizedDescription, permission: (error as? RecorderError)?.isPermissionProblem ?? false)
        }
    }
    /// Cancel startup, or discard an explicitly cancelled recording without exporting it.
    func cancel() {
        guard state == .starting || state == .recording else { return }
        if sessionActive { session.suppressCurrentCall(); sessionStatus = "Automatik pausiert bis zum nächsten Anruf" }
        if state == .starting {
            cancelRequested = true
            state = .cancelling; DiagnosticLog.shared.record("recording.cancelling")
            startTask?.cancel()
        } else {
            state = .cancelling; DiagnosticLog.shared.record("recording.cancelling")
            automaticRecording = false
            Task {
                do { try await recorder.discard(); recordingStart = nil; state = .ready }
                catch { DiagnosticLog.shared.record("RecorderViewModel.error", error: error); state = .failed(error.localizedDescription, permission: false) }
            }
        }
    }

    private func stop() async {
        guard state == .recording else { return }
        state = .finalizing; DiagnosticLog.shared.record("recording.finalizing")
        automaticRecording = false
        do {
            let outcome = try await recorder.stop()
            state = .finished(outcome)
            switch outcome {
            case .saved: DiagnosticLog.shared.record("recording.saved")
            case .trashed: DiagnosticLog.shared.record("recording.short.trashed")
            }
        } catch {
            DiagnosticLog.shared.record("RecorderViewModel.error", error: error)
            endSession()
            state = .failed(error.localizedDescription, permission: false)
        }
    }
}
