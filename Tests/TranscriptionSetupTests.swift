import XCTest
@testable import Ready2Record

private final class StubRunner: TranscriptionRunning, @unchecked Sendable {
    var result: TranscriptionProcess.Outcome
    var arguments: [String] = []
    var cancelled = false
    var wait = false
    init(_ code: Int32) { result = .init(exitCode: code) }
    func terminate() { cancelled = true }
    func run(arguments: [String], onEvent: @escaping TranscriptionEventHandler) async throws -> TranscriptionProcess.Outcome {
        self.arguments = arguments
        await onEvent(TranscriptionEvent(event: "downloading_model"))
        while wait && !cancelled { try await Task.sleep(nanoseconds: 1_000_000) }
        if cancelled { throw TranscriptionError.cancelled }
        return result
    }
}

@MainActor
final class TranscriptionSetupTests: XCTestCase {
    private func settle(_ condition: () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTFail("State transition timed out")
    }

    func testFreshSetupAutomaticallyTranscribesOriginalRecordingAndChecksAgain() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let paths = RecordingPaths(root: root)
        try paths.prepare(createRoot: true)
        let audio = paths.audio.appendingPathComponent("fixture.m4a")
        try Data().write(to: audio)
        defer { try? FileManager.default.removeItem(at: root) }
        let workers = [StubRunner(14), StubRunner(0), StubRunner(3), StubRunner(0), StubRunner(3)]
        var count = 0
        let manager = TranscriptionManager { defer { count += 1 }; return workers[count] }
        manager.request(audio)
        try await settle { manager.showSetup }
        XCTAssertEqual(manager.setupState, .notInstalled)
        manager.installAndTranscribe()
        XCTAssertEqual(manager.setupState, .installing)
        manager.installAndTranscribe() // Duplicate click is ignored.
        manager.request(audio) // No parallel operation.
        try await settle { !manager.isBusy }
        XCTAssertEqual(count, 3)
        XCTAssertEqual(manager.setupState, .ready)
        XCTAssertFalse(manager.showSetup)
        XCTAssertEqual(workers[2].arguments[1], audio.path)
        manager.request(audio)
        try await settle { !manager.isBusy }
        XCTAssertEqual(count, 5)
        XCTAssertEqual(workers[3].arguments, ["--check"])
        XCTAssertFalse(manager.showSetup)
    }

    func testFailedDownloadCanRetryAndCancel() async throws {
        let workers = [StubRunner(14), StubRunner(11), StubRunner(0)]
        workers[1].result.errorMessage = "Bitte die Internetverbindung prüfen."
        workers[2].wait = true
        var count = 0
        let manager = TranscriptionManager { defer { count += 1 }; return workers[count] }
        manager.request(URL(fileURLWithPath: "/missing-audio"))
        try await settle { manager.showSetup }
        manager.installAndTranscribe()
        try await settle { if case .failed = manager.setupState { return true }; return false }
        XCTAssertTrue(manager.showSetup)
        manager.installAndTranscribe()
        XCTAssertEqual(manager.setupState, .installing)
        manager.cancelSetup()
        try await settle { !manager.showSetup }
        XCTAssertEqual(manager.setupState, .notInstalled)
        XCTAssertFalse(manager.isBusy)
        XCTAssertTrue(workers[2].cancelled)
    }

    func testBrokenRuntimeShowsFriendlyFailureAndCancelClearsPendingRequest() async throws {
        let worker = StubRunner(10)
        worker.result.errorMessage = "Die Installationsdateien sind beschädigt."
        let manager = TranscriptionManager { worker }
        manager.request(URL(fileURLWithPath: "/audio"))
        try await settle { manager.showSetup }
        XCTAssertEqual(manager.setupState, .failed("Die Installationsdateien sind beschädigt."))
        manager.cancelSetup()
        XCTAssertNil(manager.pendingAudio)
        XCTAssertFalse(manager.isBusy)
    }
}
