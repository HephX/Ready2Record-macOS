import Foundation

// Minimal storage fixture; the manager and subprocess implementation are the production source.
enum Storage {
    static func transcriptURL(for audio: URL) -> URL { RecordingPaths.containing(audio).transcript(for: audio) }
}

final class SmokeRunner: TranscriptionRunning, @unchecked Sendable {
    let code: Int32
    var arguments: [String] = []
    var cancelled = false
    var waits = false
    var events = [TranscriptionEvent(event: "downloading_model")]
    init(_ code: Int32) { self.code = code }
    func terminate() { cancelled = true }
    func run(arguments: [String], onEvent: @escaping TranscriptionEventHandler) async throws -> TranscriptionProcess.Outcome {
        self.arguments = arguments
        for event in events { await onEvent(event) }
        while waits && !cancelled { try await Task.sleep(nanoseconds: 1_000_000) }
        if cancelled { throw TranscriptionError.cancelled }
        return .init(exitCode: code, noSpeech: code == 3, errorMessage: code == 11 ? "Download fehlgeschlagen" : nil)
    }
}

@main struct Smoke {
    @MainActor static func checkLivePipes() async throws {
        let out = Pipe(), err = Pipe()
        var updates = [String]()
        let silent = Task {
            for try await _ in TranscriptionProcess.lines(from: err) {}
        }
        let reader = Task {
            for try await line in TranscriptionProcess.lines(from: out) { updates.append(line) }
        }
        // A quiet error channel remains open for the entire transcription.
        // Split a multibyte character, then deliver two lines in one write.
        let data = Data("prüfen\nprogress\nend".utf8)
        try out.fileHandleForWriting.write(contentsOf: data.prefix(3))
        try out.fileHandleForWriting.write(contentsOf: data.dropFirst(3))
        try await settle { updates == ["prüfen", "progress"] }
        try out.fileHandleForWriting.close()
        try err.fileHandleForWriting.close()
        try await reader.value
        try await silent.value
        precondition(updates.last == "end")
    }

    @MainActor static func settle(_ condition: () -> Bool) async throws {
        for _ in 0..<2000 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        fatalError("State transition timed out")
    }
    @MainActor static func main() async throws {
        try await checkLivePipes()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let paths = RecordingPaths(root: root)
        try paths.prepare(createRoot: true)
        let audio = paths.audio.appendingPathComponent("fixture.m4a")
        try Data().write(to: audio)
        defer { try? FileManager.default.removeItem(at: root) }
        let workers = [SmokeRunner(14), SmokeRunner(11), SmokeRunner(0), SmokeRunner(3), SmokeRunner(0), SmokeRunner(3), SmokeRunner(14), SmokeRunner(0)]
        workers[7].waits = true
        var count = 0
        let manager = TranscriptionManager { defer { count += 1 }; return workers[count] }
        manager.request(audio)
        try await settle { manager.showSetup }
        precondition(manager.setupState == .notInstalled)
        precondition(RecordingLocation.shared.activeOperations == 1)
        manager.installAndTranscribe()
        precondition(manager.setupState == .installing)
        manager.installAndTranscribe()
        try await settle { if case .failed = manager.setupState { return true }; return false }
        manager.installAndTranscribe()
        try await settle { !manager.isBusy }
        precondition(manager.setupState == .ready && !manager.showSetup && count == 4)
        precondition(workers[3].arguments[1] == audio.path)
        manager.request(audio)
        try await settle { !manager.isBusy }
        precondition(count == 6 && workers[4].arguments == ["--check"] && !manager.showSetup)
        manager.request(audio)
        try await settle { manager.showSetup }
        manager.installAndTranscribe()
        manager.cancelSetup()
        try await settle { !manager.isBusy }
        precondition(manager.setupState == .notInstalled && !manager.showSetup && workers[7].cancelled)
        precondition(RecordingLocation.shared.activeOperations == 0)

        let progress = SmokeRunner(0)
        progress.events = try [
            #"{"event":"transcribing"}"#, #"{"event":"progress","percent":0}"#,
            #"{"event":"progress","percent":42}"#, #"{"event":"progress","percent":26}"#,
            #"{"event":"progress","percent":100}"#, #"{"event":"progress"}"#,
            #"{"event":"progress","percent":99}"#, #"{"event":"done","language":"de"}"#
        ].map { try JSONDecoder().decode(TranscriptionEvent.self, from: Data($0.utf8)) }
        let retry = SmokeRunner(3)
        retry.events = Array(progress.events.prefix(2))
        var queue = [SmokeRunner(0), progress, SmokeRunner(0), retry]
        let tracking = TranscriptionManager { queue.removeFirst() }
        var percentages = [Int]()
        let observation = tracking.$statuses.sink { states in
            if case .transcribing(let percent?) = states[audio] { percentages.append(percent) }
        }
        try "Test".write(to: paths.transcript(for: audio), atomically: true, encoding: .utf8)
        tracking.request(audio)
        precondition(tracking.statuses[audio] == .checkingModel)
        try await settle { !tracking.isBusy }
        precondition(percentages == [0, 42, 99, 100] && tracking.statuses[audio] == nil)
        percentages = []
        tracking.request(audio)
        try await settle { !tracking.isBusy }
        observation.cancel()
        precondition(percentages == [0] && tracking.statuses[audio] == .failed("Es wurde keine Sprache erkannt."))
        precondition(RecordingLocation.shared.activeOperations == 0)
        print("PASS: first run, duplicate prevention, failure/retry, auto-transcription, cancellation, progress and reset")
    }
}
