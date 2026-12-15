import Foundation
import Combine
import Darwin

struct TranscriptionEvent: Decodable, Sendable {
    let event: String
    var percent: Int?
    var message: String?
}

// Await each delivery so a late update cannot overtake completion or a retry.
typealias TranscriptionEventHandler = @MainActor @Sendable (TranscriptionEvent) -> Void

/// Startet den Python-Helfer und liest stdout/stderr fortlaufend, ohne zu blockieren.
protocol TranscriptionRunning: Sendable {
    func run(arguments: [String], onEvent: @escaping TranscriptionEventHandler) async throws -> TranscriptionProcess.Outcome
    func terminate()
}

final class TranscriptionProcess: TranscriptionRunning, @unchecked Sendable {
    struct Outcome {
        var exitCode: Int32
        var noSpeech = false
        var errorMessage: String?
        var stderrTail = ""
    }

    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    static var interpreter: URL {
        Bundle.main.resourceURL!.appendingPathComponent("TranscriptionRuntime/python/bin/python3")
    }
    static var script: URL? {
        return Bundle.main.url(forResource: "transcribe", withExtension: "py")
    }

    func terminate() {
        lock.lock(); cancelled = true; let p = process; lock.unlock()
        if let p, p.isRunning {
            p.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if p.isRunning { kill(p.processIdentifier, SIGKILL) }
            }
        }
    }

    func run(arguments: [String], onEvent: @escaping TranscriptionEventHandler) async throws -> Outcome {
        guard FileManager.default.isExecutableFile(atPath: Self.interpreter.path), let script = Self.script else {
            throw TranscriptionError.notSetUp
        }
        let p = Process()
        p.executableURL = Self.interpreter
        p.arguments = ["-I", "-B", script.path] + arguments
        // Do not inherit Python/Homebrew paths or user package configuration.
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let env = ["HOME": home, "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8",
                   "R2R_DATA_DIR": home + "/Library/Application Support/Ready2Record"]
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        let outPipe = Pipe(), errPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = errPipe

        let wasCancelled = lock.withLock { process = p; return cancelled }
        if wasCancelled { throw TranscriptionError.cancelled }

        startReaders(outPipe, errPipe, onEvent)
        var started = true
        let exit: Int32 = await withCheckedContinuation { cont in
            p.terminationHandler = { cont.resume(returning: $0.terminationStatus) }
            lock.lock()
            if cancelled {
                started = false
                cont.resume(returning: -1)
            } else {
                do { try p.run() } catch { DiagnosticLog.shared.record("Transcription.error", error: error); started = false; cont.resume(returning: -1) }
            }
            lock.unlock()
            // Schreibenden Enden im Elternprozess schließen, damit EOF ankommt.
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForWriting.close()
        }
        let (events, tail) = await readersResult()
        let didCancel = lock.withLock { cancelled }
        if didCancel { throw TranscriptionError.cancelled }
        guard started else { throw TranscriptionError.launchFailed }
        var outcome = Outcome(exitCode: exit, stderrTail: tail)
        for e in events {
            if e.event == "no_speech" { outcome.noSpeech = true }
            if e.event == "error" { outcome.errorMessage = e.message }
        }
        let c = lock.withLock { cancelled }
        if c { throw TranscriptionError.cancelled }
        return outcome
    }

    // MARK: - Reader

    private var outTask: Task<[TranscriptionEvent], Never>?
    private var errTask: Task<String, Never>?

    // FileHandle.bytes can serialize reads from different pipes on macOS. A silent
    // stderr must never hold back progress on stdout (or vice versa).
    static func lines(from pipe: Pipe) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { stream in
            DispatchQueue.global(qos: .utility).async {
                var buffer = Data()
                var chunk = [UInt8](repeating: 0, count: 8192)
                do {
                    while true {
                        // A pipe read returns as soon as any bytes arrive, even for one short JSON line.
                        let count = Darwin.read(pipe.fileHandleForReading.fileDescriptor, &chunk, chunk.count)
                        if count == 0 { break }
                        if count < 0 {
                            if errno == EINTR { continue }
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                        buffer.append(contentsOf: chunk.prefix(count))
                        while let newline = buffer.firstIndex(of: 0x0A) {
                            stream.yield(String(decoding: buffer[..<newline], as: UTF8.self))
                            buffer.removeSubrange(...newline)
                        }
                    }
                    if !buffer.isEmpty { stream.yield(String(decoding: buffer, as: UTF8.self)) }
                    stream.finish()
                } catch {
                    stream.finish(throwing: error)
                }
            }
        }
    }

    private func startReaders(_ out: Pipe, _ err: Pipe, _ onEvent: @escaping TranscriptionEventHandler) {
        outTask = Task.detached {
            var events: [TranscriptionEvent] = []
            let decoder = JSONDecoder()
            do {
                for try await line in Self.lines(from: out) {
                    guard let event = try? decoder.decode(TranscriptionEvent.self, from: Data(line.utf8)) else { continue }
                    if event.event == "error" || event.event == "no_speech" { events.append(event) }
                    await onEvent(event)
                }
            } catch { DiagnosticLog.shared.record("Transcription.error", error: error);}
            return events
        }
        errTask = Task.detached {
            var tail = ""
            do {
                for try await line in Self.lines(from: err) {
                    tail = String((tail + line + "\n").suffix(2000))
                }
            } catch { DiagnosticLog.shared.record("Transcription.error", error: error);}
            return tail
        }
    }

    private func readersResult() async -> ([TranscriptionEvent], String) {
        let e = await outTask?.value ?? []
        let t = await errTask?.value ?? ""
        return (e, t)
    }
}

enum TranscriptionError: LocalizedError {
    case notSetUp, launchFailed, cancelled
    var errorDescription: String? {
        switch self {
        case .notSetUp: return "Die Installationsdateien sind unvollständig. Bitte Ready2Record erneut installieren."
        case .launchFailed: return "Der Transkriptionsprozess konnte nicht gestartet werden."
        case .cancelled: return "Die Transkription wurde abgebrochen."
        }
    }
}

/// Zustand der Transkription pro Aufnahme (Schlüssel: Dateipfad der Audiodatei).
@MainActor
final class TranscriptionManager: ObservableObject {
    enum Status: Equatable {
        case checkingModel, loadingModel, transcribing(percent: Int?)
        case failed(String)
        var isActive: Bool {
            if case .failed = self { return false }
            return true
        }
    }

    @Published private(set) var statuses: [URL: Status] = [:]
    /// Wird aufgerufen, nachdem die TXT-Datei vollständig bereitsteht.
    var onFinished: ((URL) async -> Void)?
    enum SetupState: Equatable {
        case notInstalled, installing, ready, failed(String)
    }
    @Published private(set) var setupState: SetupState = .notInstalled
    @Published private(set) var setupStep = "Transkriptionsumgebung wird vorbereitet …"
    @Published var showSetup = false
    @Published private(set) var checking = false
    @Published private(set) var cancelling = false
    private(set) var pendingAudio: URL?
    private var runner: (any TranscriptionRunning)?
    private let makeRunner: () -> any TranscriptionRunning
    private let location: RecordingLocation
    private var locationToken: UUID?

    private func releaseLocation() {
        location.endOperation(locationToken)
        locationToken = nil
    }

    init(location: RecordingLocation? = nil, makeRunner: @escaping () -> any TranscriptionRunning = { TranscriptionProcess() }) {
        self.location = location ?? .shared
        self.makeRunner = makeRunner
    }

    var isBusy: Bool { checking || pendingAudio != nil || statuses.values.contains { $0.isActive } }

    /// Every request checks the actual runtime, module imports, file hashes and model load offline.
    func request(_ audio: URL) {
        guard !isBusy else { return }
        do { locationToken = try location.beginOperation() }
        catch { DiagnosticLog.shared.record("Transcription.error", error: error); statuses[audio] = .failed(error.localizedDescription); return }
        pendingAudio = audio
        checking = true
        statuses[audio] = .checkingModel
        let worker = makeRunner()
        runner = worker
        Task { [self] in
            do {
                let result = try await worker.run(arguments: ["--check"], onEvent: { _ in })
                DiagnosticLog.shared.record("transcription.check.finished", code: Int(result.exitCode))
                checking = false
                statuses[audio] = nil
                runner = nil
                if result.exitCode == 0 {
                    setupState = .ready
                    pendingAudio = nil
                    start(audio)
                } else {
                    setupState = result.exitCode == 14 ? .notInstalled : .failed(result.errorMessage ?? "Die Installationsdateien konnten nicht überprüft werden. Bitte Ready2Record erneut installieren.")
                    showSetup = true
                }
            } catch {
                DiagnosticLog.shared.record("Transcription.error", error: error)
                checking = false
                statuses[audio] = nil
                runner = nil
                setupState = .failed(error.localizedDescription)
                showSetup = true
            }
        }
    }

    func installAndTranscribe() {
        guard let audio = pendingAudio, setupState != .installing, !checking else { return }
        setupState = .installing
        setupStep = "Transkriptionsumgebung wird vorbereitet …"
        cancelling = false
        let worker = makeRunner()
        runner = worker
        Task { [self] in
            do {
                let result = try await worker.run(arguments: ["--prefetch"]) { [weak self] event in
                    guard let self, self.setupState == .installing, !self.cancelling else { return }
                    switch event.event {
                    case "downloading_model": self.setupStep = "Sprachmodell wird heruntergeladen …"
                    case "verifying_model": self.setupStep = "Einrichtung wird überprüft …"
                    default: break
                    }
                }
                DiagnosticLog.shared.record("transcription.setup.finished", code: Int(result.exitCode))
                runner = nil
                if cancelling { finishCancellation(); return }
                guard result.exitCode == 0 else {
                    setupState = .failed(result.errorMessage ?? "Die Einrichtung konnte nicht abgeschlossen werden. Bitte erneut versuchen.")
                    return
                }
                setupState = .ready
                showSetup = false
                pendingAudio = nil
                start(audio)
            } catch {
                DiagnosticLog.shared.record("Transcription.error", error: error)
                runner = nil
                if cancelling { finishCancellation() }
                else { setupState = .failed(error.localizedDescription) }
            }
        }
    }

    func cancelSetup() {
        if setupState == .installing {
            cancelling = true
            setupStep = "Einrichtung wird abgebrochen …"
            runner?.terminate()
        } else { finishCancellation() }
    }

    private func finishCancellation() {
        setupState = .notInstalled
        pendingAudio = nil
        showSetup = false
        cancelling = false
        releaseLocation()
    }

    static func transcriptURL(for audio: URL) -> URL { Storage.transcriptURL(for: audio) }

    private func start(_ audio: URL) {
        guard !isBusy else { return }
        guard FileManager.default.fileExists(atPath: audio.path) else {
            statuses[audio] = .failed("Die Aufnahme ist nicht mehr erreichbar. Bitte prüfen Sie den Speicherort.")
            releaseLocation()
            return
        }
        statuses[audio] = .loadingModel
        let runner = makeRunner()
        self.runner = runner
        Task { [self] in
            do {
                let paths = RecordingPaths.containing(audio)
                try await Task.detached { try paths.prepare(createRoot: false) }.value
                let outcome = try await runner.run(arguments: ["--audio", audio.path, "--output", Self.transcriptURL(for: audio).path]) { [weak self] event in
                    guard let self, let status = self.statuses[audio], status.isActive else { return }
                    switch event.event {
                    case "transcribing" where status == .loadingModel:
                        self.statuses[audio] = .transcribing(percent: nil)
                    case "progress":
                        guard case .transcribing(let previous) = status,
                              let percent = event.percent, (0..<100).contains(percent),
                              percent > (previous ?? -1) else { return }
                        self.statuses[audio] = .transcribing(percent: percent)
                    default: break
                    }
                }
                try await finish(audio, outcome)
            } catch {
                DiagnosticLog.shared.record("Transcription.error", error: error)
                statuses[audio] = .failed(error.localizedDescription)
            }
            self.runner = nil
            releaseLocation()
        }
    }

    private func finish(_ audio: URL, _ o: TranscriptionProcess.Outcome) async throws {
        DiagnosticLog.shared.record("transcription.finished", code: Int(o.exitCode))
        let txt = Self.transcriptURL(for: audio)
        if o.exitCode == 0 {
            let text = (try? String(contentsOf: txt, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if text.isEmpty { throw TranscriptionFailure("Das Transkript konnte nicht gelesen werden.") }
            statuses[audio] = .transcribing(percent: 100)
            await onFinished?(audio)
            statuses[audio] = nil
        } else if o.noSpeech {
            throw TranscriptionFailure("Es wurde keine Sprache erkannt.")
        } else {
            throw TranscriptionFailure(o.errorMessage ?? "Die Transkription konnte nicht abgeschlossen werden. Bitte erneut versuchen.")
        }
    }

    /// Verwirft einen nicht laufenden Status (z. B. nach Umbenennen).
    func forget(_ audio: URL) {
        if statuses[audio]?.isActive == false { statuses[audio] = nil }
    }

    /// Beendet den Hilfsprozess (z. B. beim Beenden der App).
    func terminate() { runner?.terminate() }
}

struct TranscriptionFailure: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}
