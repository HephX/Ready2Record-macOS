import AVFoundation
import Foundation

/// Schmale Schnittstelle zwischen Oberfläche und Aufnahme.
@MainActor
final class Recorder {
    /// Wird genau einmal pro erfolgreich gespeicherter Aufnahme aufgerufen, nachdem die Datei vollständig vorliegt.
    /// Hier später die Transkription anschließen.
    var onRecordingSaved: ((URL) -> Void)?
    /// Eine Quelle ist während der Aufnahme ausgefallen; der Aufrufer sollte `stop()` aufrufen.
    var onSourceFailure: ((RecorderError) -> Void)?

    var onCaptureEnded: (() -> Void)?
    private(set) var windowLabel: String?
    private var windowEnded = false
    private let location = RecordingLocation.shared
    private var locationToken: UUID?

    private struct Session {
        let bitrate: AudioBitrate
        let shortRecordings: ShortRecordingPolicy
        let id: UUID
        let dir: URL
        let paths: RecordingPaths
        let start: Date
        let closeLookup: CloseIntegration.Lookup?
        let sysWriter: TrackWriter
        let micWriter: TrackWriter
        let meeting: MeetingCapture?
        let system: SystemAudioCapture?
        let mic: MicCapture
    }
    private var session: Session?
    private var busy = false
    private var failure: RecorderError?

    var isActive: Bool { session != nil || busy }

    func start(mode: ManualRecordingMode = .audio) async throws {
        guard !isActive else { throw RecorderError.alreadyActive }
        let bitrate = AudioBitrate.selected()
        let shortRecordings = ShortRecordingPolicy()
        locationToken = try location.beginOperation()
        busy = true
        defer {
            busy = false
            if session == nil { location.endOperation(locationToken); locationToken = nil }
        }
        failure = nil
        windowLabel = nil
        windowEnded = false

        let paths = try await location.prepareForRecording()
        try Task.checkCancellation()
        let target = mode == .video ? try await MeetingWindow.select() : nil
        try Task.checkCancellation()
        try await ensurePermissions()
        try Task.checkCancellation()

        let start = Date()
        let sessionID = UUID()
        let dir = paths.recovery.appendingPathComponent("\(Self.stamp(start))-\(sessionID.uuidString)", isDirectory: true)
        // Permissions may have kept a dialog open while an external disk disappeared.
        try await Task.detached { try paths.prepare(createRoot: false) }.value
        try Task.checkCancellation()
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false) }
        catch { DiagnosticLog.shared.record("Recorder.error", error: error); throw RecordingLocationError.unavailable }

        let sysWriter = TrackWriter(url: dir.appendingPathComponent("system.m4a"), label: "system")
        let micWriter = TrackWriter(url: dir.appendingPathComponent("mikrofon.m4a"), label: "mic")
        let system = target == nil ? SystemAudioCapture(writer: sysWriter) : nil
        let meeting = target.map { target in
            MeetingCapture(target: target, directory: dir, audio: sysWriter) { [weak self] in
                Task { @MainActor in
                    guard let self, self.session?.id == sessionID else { return }
                    self.windowEnded = true
                    if !self.busy { self.onCaptureEnded?() }
                }
            } failed: { [weak self] error in
                Task { @MainActor in self?.sourceFailed(error, source: "Video", sessionID: sessionID) }
            }
        }
        windowLabel = target?.label
        let mic = MicCapture(writer: micWriter)
        let s = Session(bitrate: bitrate, shortRecordings: shortRecordings, id: sessionID, dir: dir, paths: paths, start: start, closeLookup: CloseIntegration.shared.begin(at: start), sysWriter: sysWriter, micWriter: micWriter, meeting: meeting, system: system, mic: mic)
        session = s
        sysWriter.onError = { [weak self] error in
            Task { @MainActor in self?.sourceFailed(error, source: "Systemaudio", sessionID: sessionID) }
        }
        system?.onError = sysWriter.onError
        mic.onError = { [weak self] error in
            Task { @MainActor in self?.sourceFailed(error, source: "Mikrofon", sessionID: sessionID) }
        }

        micWriter.onError = mic.onError

        do {
            try mic.start()
            if let meeting { try await meeting.start() }
            else { try await system?.start() }
            try await waitForFirstSamples(s)
            try Task.checkCancellation()
            if let sourceError = sourceFailure(for: s) { throw sourceError }
            if windowEnded { onCaptureEnded?() }
        } catch {
            DiagnosticLog.shared.record("Recorder.error", error: error)
            mic.stop()
            await system?.stop()
            await meeting?.stop()
            try? await meeting?.video.finish(at: CMClockGetTime(CMClockGetHostTimeClock()))
            // Auch bei einem Startfehler kann das Mikrofon bereits verwertbares Audio enthalten.
            // Erst beide Writer abschließen; die Spuren bleiben zur Wiederherstellung erhalten.
            let cleanupErrors = await Self.finishWriters(s)
            Self.writeTiming(for: s)
            let startError: Error = sourceFailure(for: s).map { $0 as Error } ?? error
            CloseIntegration.shared.cancel(s.closeLookup)
            session = nil
            for cleanupError in cleanupErrors {
                print("R2R recovery writer: \(cleanupError.localizedDescription)")
            }
            if error is CancellationError {
                try? FileManager.default.removeItem(at: dir)
                throw CancellationError()
            }
            print("R2R start failed: \(startError.localizedDescription); recovery=\(dir.path)")
            throw startError
        }
    }

    /// Explicit discard: stop/drain capture and remove only this session's temporary files.
    func discard() async throws {
        guard let s = session, !busy else { return }
        busy = true
        defer {
            CloseIntegration.shared.cancel(s.closeLookup)
            session = nil; busy = false
            location.endOperation(locationToken); locationToken = nil
        }
        CloseIntegration.shared.cancel(s.closeLookup)
        s.mic.stop()
        await s.system?.stop()
        await s.meeting?.stop()
        try? await s.meeting?.video.finish(at: CMClockGetTime(CMClockGetHostTimeClock()))
        _ = await Self.finishWriters(s)
        try FileManager.default.removeItem(at: s.dir)
    }

    /// Beendet beide Quellen, finalisiert die Dateien, mischt und exportiert.
    func stop() async throws -> RecordingOutcome {
        guard let s = session, !busy else { throw RecorderError.alreadyActive }
        busy = true
        defer {
            CloseIntegration.shared.cancel(s.closeLookup)
            session = nil; busy = false
            location.endOperation(locationToken); locationToken = nil
        }

        s.mic.stop()
        let end = CMClockGetTime(CMClockGetHostTimeClock())
        await s.system?.stop()
        await s.meeting?.stop()
        // Zwischenaufnahmen bleiben bei jedem Fehler im Ordner erhalten.
        let writerErrors = await Self.finishWriters(s)
        Self.writeTiming(for: s)
        try await s.meeting?.video.finish(at: end)

        if let sourceError = sourceFailure(for: s) { throw sourceError }
        if let writerError = writerErrors.first { throw writerError }

        let sources = [s.sysWriter, s.micWriter].compactMap { writer -> Exporter.Source? in
            guard writer.hasAcceptedSamples, let pts = writer.firstPTS else { return nil }
            return Exporter.Source(url: writer.url, firstPTS: pts.seconds, timeline: writer.diagnostics.timeline)
        }
        guard let audioStart = sources.map(\.firstPTS).min(), s.micWriter.hasAcceptedSamples,
              s.meeting != nil || s.sysWriter.hasAcceptedSamples else { throw RecorderError.noAudioReceived }
        let mixURL = s.dir.appendingPathComponent("mix.m4a")
        try await Exporter.mix(sources, to: mixURL, bitrate: s.bitrate)
        try await Exporter.verify(mixURL)
        if let sourceError = sourceFailure(for: s) { throw sourceError }

        let output: URL
        if let video = s.meeting?.video {
            output = s.dir.appendingPathComponent("meeting.mp4")
            try await video.combine(with: mixURL, audioStart: audioStart, to: output)
        } else { output = mixURL }
        let paths = s.paths
        try await Task.detached { try paths.prepare(createRoot: false) }.value
        let closeName = await CloseIntegration.shared.finish(s.closeLookup)
        let final = Self.uniqueURL(for: s.start, in: s.paths, closeName: closeName, extension: output.pathExtension)
        let outcome = try await s.shortRecordings.finish(export: output, destination: final, trash: RecordingTrash.moveToTrash)

        // Timing-only evidence survives successful cleanup for the real long-call verification.
        // UUID names avoid changing the recording rename/delete contract.
        let diagnosticsDirectory = s.paths.recovery.appendingPathComponent("Diagnostics", isDirectory: true)
        do {
            if !FileManager.default.fileExists(atPath: diagnosticsDirectory.path) {
                try FileManager.default.createDirectory(at: diagnosticsDirectory, withIntermediateDirectories: false)
            }
            let data = try JSONEncoder().encode(["system": s.sysWriter.diagnostics, "microphone": s.micWriter.diagnostics])
            let diagnosticsURL = diagnosticsDirectory.appendingPathComponent("\(Self.stamp(s.start))-\(s.id.uuidString).json")
            try data.write(to: diagnosticsURL, options: .atomic)
            print("R2R timing diagnostics: \(diagnosticsURL.path)")
        } catch { DiagnosticLog.shared.record("Recorder.error", error: error); print("R2R timing diagnostics could not be saved: \(error.localizedDescription)") }
        try? FileManager.default.removeItem(at: s.dir)

        switch outcome {
        case .saved(let url, _):
            if let closeName { CloseIntegration.shared.recordingSaved(closeName, audio: url, date: s.start) }
            onRecordingSaved?(url)
        case .trashed:
            CloseIntegration.shared.shortRecordingTrashed(closeName, lookup: s.closeLookup)
        }
        return outcome
    }

    // MARK: - Intern

    private func sourceFailed(_ error: Error, source: String, sessionID: UUID) {
        DiagnosticLog.shared.record("recording.source.failed", error: error)
        guard session?.id == sessionID, failure == nil else { return }
        let reported = RecorderError.sourceError(source: source, message: error.localizedDescription)
        failure = reported
        // Während des Starts prüft waitForFirstSamples den Fehler und räumt selbst auf.
        // Während des Stopps wartet der laufende Abschluss bereits auf beide Quellen.
        if !busy { onSourceFailure?(reported) }
    }

    /// Die Capture-Snapshots sind bereits gesetzt, bevor ein Fehler-Task den MainActor erreicht.
    private func sourceFailure(for s: Session) -> RecorderError? {
        if let failure { return failure }
        if let error = s.system?.failure {
            return .sourceError(source: "Systemaudio", message: error.localizedDescription)
        }
        if let error = s.mic.failure {
            return .sourceError(source: "Mikrofon", message: error.localizedDescription)
        }
        return nil
    }

    private static func finishWriters(_ s: Session) async -> [Error] {
        async let systemError = finishError(s.sysWriter)
        async let microphoneError = finishError(s.micWriter)
        let (system, microphone) = await (systemError, microphoneError)
        // A silent application can emit no audio buffers at all.
        if s.meeting != nil, case RecorderError.noAudioReceived? = system { return [microphone].compactMap { $0 } }
        return [system, microphone].compactMap { $0 }
    }

    private static func finishError(_ writer: TrackWriter) async -> Error? {
        do { try await writer.finish(); return nil }
        catch { DiagnosticLog.shared.record("Recorder.error", error: error); return error }
    }

    private static func writeTiming(for s: Session) {
        if let diagnostics = try? JSONEncoder().encode(["system": s.sysWriter.diagnostics, "microphone": s.micWriter.diagnostics]) {
            try? diagnostics.write(to: s.dir.appendingPathComponent("diagnostics.json"), options: .atomic)
        }
        var timing: [String: Double] = [:]
        if let pts = s.sysWriter.firstPTS?.seconds, pts.isFinite { timing["system"] = pts }
        if let pts = s.micWriter.firstPTS?.seconds, pts.isFinite { timing["mikrofon"] = pts }
        if let pts = s.meeting?.video.firstPTS?.seconds, pts.isFinite { timing["video"] = pts }
        guard !timing.isEmpty, let data = try? JSONSerialization.data(withJSONObject: timing, options: [.sortedKeys]) else { return }
        try? data.write(to: s.dir.appendingPathComponent("timing.json"), options: [.atomic])
    }

    private func ensurePermissions() async throws {
        DiagnosticLog.shared.record("permissions.microphone", code: AVCaptureDevice.authorizationStatus(for: .audio).rawValue)
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw RecorderError.microphoneDenied }
        default: throw RecorderError.microphoneDenied
        }
    }

    /// Beide Quellen müssen gültige Puffer liefern; Leerlauf oder Pause darf nicht als Berechtigungsfehler gemeldet werden.
    private func waitForFirstSamples(_ s: Session) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        var nextDiagnostic = clock.now
        while clock.now < deadline {
            try Task.checkCancellation()
            guard session?.id == s.id else { throw CancellationError() }
            if let sourceError = sourceFailure(for: s) { throw sourceError }
            if let f = s.sysWriter.failure ?? s.micWriter.failure { throw f }
            if let video = s.meeting?.video {
                if s.micWriter.hasAcceptedSamples, video.firstPTS != nil { return }
                if windowEnded { throw RecorderError.noVideoFrames }
            } else if s.sysWriter.hasAcceptedSamples, s.micWriter.hasAcceptedSamples { return }
            if let system = s.system, clock.now >= nextDiagnostic {
                print("R2R start diag: \(system.diagnosticsSummary())")
                nextDiagnostic = clock.now.advanced(by: .seconds(1))
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        if let sourceError = sourceFailure(for: s) { throw sourceError }
        if let f = s.sysWriter.failure ?? s.micWriter.failure { throw f }
        DiagnosticLog.shared.record("recording.samples.timeout", code: (s.sysWriter.hasAcceptedSamples ? 2 : 0) + (s.micWriter.hasAcceptedSamples ? 1 : 0))
        if let meeting = s.meeting, meeting.video.firstPTS == nil { throw RecorderError.noVideoFrames }
        let summary = s.system?.diagnosticsSummary() ?? "Video"
        print("R2R start timeout diag: \(summary)")
        if !s.sysWriter.hasAcceptedSamples, s.micWriter.hasAcceptedSamples {
            throw RecorderError.sourceTimeout("Systemaudio")
        }
        if !s.micWriter.hasAcceptedSamples, s.sysWriter.hasAcceptedSamples {
            throw RecorderError.sourceTimeout("Das Mikrofon")
        }
        throw RecorderError.sourceTimeout("Keine Audioquelle")
    }

    private static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return f.string(from: date)
    }

    private static func uniqueURL(for date: Date, in paths: RecordingPaths, closeName: CloseRecordingName? = nil, extension ext: String) -> URL {
        let base = closeName?.filename(at: date) ?? stamp(date)
        var name = base
        var n = 2
        while !paths.isFree(name) { name = "\(base) (\(n))"; n += 1 }
        return paths.audio.appendingPathComponent(name).appendingPathExtension(ext)
    }
}
