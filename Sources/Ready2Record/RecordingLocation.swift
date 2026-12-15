import Foundation
import Darwin
import Combine

/// Paths are values: a recording or transcript keeps its original root during async work.
struct RecordingPaths: Equatable, Sendable {
    let root: URL
    var folder: String = ""
    let transcriptDirectoryName: String
    let noteDirectoryName: String
    let recoveryDirectoryName: String

    init(root: URL, folder: String = "") {
        self.root = root
        self.folder = folder
        // Resolve once so an active operation keeps an immutable layout snapshot.
        // Legacy entries take precedence, including symlinks/files that validation must reject.
        func directory(_ english: String, legacy: String) -> String {
            let path = root.appendingPathComponent(legacy).path
            return (try? FileManager.default.attributesOfItem(atPath: path)) != nil ? legacy : english
        }
        transcriptDirectoryName = directory("Transcripts", legacy: "Transkripte")
        noteDirectoryName = directory("Notes", legacy: "Notizen")
        recoveryDirectoryName = directory(".intermediate-recordings", legacy: ".zwischenaufnahmen")
    }
    var audio: URL {
        let base = root.appendingPathComponent("Audio", isDirectory: true)
        return folder.isEmpty ? base : base.appendingPathComponent(folder, isDirectory: true)
    }
    var transcripts: URL {
        let base = root.appendingPathComponent(transcriptDirectoryName, isDirectory: true)
        return folder.isEmpty ? base : base.appendingPathComponent(folder, isDirectory: true)
    }
    var notes: URL {
        let base = root.appendingPathComponent(noteDirectoryName, isDirectory: true)
        return folder.isEmpty ? base : base.appendingPathComponent(folder, isDirectory: true)
    }
    func note(for audio: URL) -> URL {
        notes.appendingPathComponent(audio.deletingPathExtension().lastPathComponent + ".txt")
    }
    var recovery: URL { root.appendingPathComponent(recoveryDirectoryName, isDirectory: true) }

    static func containing(_ audio: URL) -> RecordingPaths {
        var directory = audio.deletingLastPathComponent()
        var components: [String] = []
        while directory.path != "/" {
            if directory.lastPathComponent == "Audio" {
                return RecordingPaths(root: directory.deletingLastPathComponent(), folder: components.reversed().joined(separator: "/"))
            }
            components.append(directory.lastPathComponent)
            directory.deleteLastPathComponent()
        }
        // Legacy recordings outside Audio are only handled by the migration.
        return RecordingPaths(root: audio.deletingLastPathComponent().deletingLastPathComponent())
    }

    func transcript(for audio: URL) -> URL {
        transcripts.appendingPathComponent(audio.deletingPathExtension().lastPathComponent + ".txt")
    }

    static let mediaExtensions = ["m4a", "mp4"]

    static func isRecording(_ url: URL) -> Bool { mediaExtensions.contains(url.pathExtension.lowercased()) }

    func isFree(_ base: String) -> Bool {
        let fm = FileManager.default
        return Self.mediaExtensions.allSatisfy { !fm.fileExists(atPath: audio.appendingPathComponent(base + "." + $0).path) }
            && !fm.fileExists(atPath: transcripts.appendingPathComponent(base + ".txt").path)
            && !fm.fileExists(atPath: notes.appendingPathComponent(base + ".txt").path)
    }

    /// Never recreate a disappeared user-selected root (e.g. an unmounted volume).
    func prepare(createRoot: Bool, verifyWriting: Bool = true) throws {
        let fm = FileManager.default
        do {
            if createRoot { try fm.createDirectory(at: root, withIntermediateDirectories: true) }
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue,
                  fm.isReadableFile(atPath: root.path), fm.isWritableFile(atPath: root.path) else {
                throw RecordingLocationError.unavailable
            }
            // A removed nested folder must not silently reappear during transcription.
            if !folder.isEmpty {
                guard fm.fileExists(atPath: audio.path), fm.fileExists(atPath: transcripts.path) else {
                    throw RecordingLocationError.unavailable
                }
            }
            for folder in [audio, transcripts, recovery] {
                var childIsDirectory: ObjCBool = false
                if fm.fileExists(atPath: folder.path, isDirectory: &childIsDirectory) {
                    guard childIsDirectory.boolValue else { throw RecordingLocationError.unavailable }
                } else {
                    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                }
                guard fm.isReadableFile(atPath: folder.path), fm.isWritableFile(atPath: folder.path) else {
                    throw RecordingLocationError.unavailable
                }
                if verifyWriting {
                    let probe = folder.appendingPathComponent(".ready2record-write-check-" + UUID().uuidString)
                    defer { try? fm.removeItem(at: probe) }
                    try Data().write(to: probe, options: .withoutOverwriting)
                }
            }
        } catch {
            DiagnosticLog.shared.record("RecordingLocation.error", error: error)
            throw RecordingLocationError.unavailable
        }
    }
}

/// Carry folder names to a newly selected root without moving or copying any files.
enum RecordingFolderStructure {
    static func copy(from source: RecordingPaths, to destination: RecordingPaths) throws -> [URL] {
        let fm = FileManager.default
        var folders: [String] = []
        func scan(_ directory: URL, relative: String) throws {
            for child in try fm.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) {
                let values = try child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
                let name = child.lastPathComponent.precomposedStringWithCanonicalMapping
                guard !["audio", "transkripte"].contains(name.lowercased()), !name.contains(":"), name.count <= 120 else { continue }
                let path = relative.isEmpty ? name : relative + "/" + name
                folders.append(path)
                try scan(child, relative: path)
            }
        }
        if fm.fileExists(atPath: source.audio.path) {
            try validate(source.audio)
            try scan(source.audio, relative: "")
        }
        // Even an empty library must have valid base directories at the destination.
        var targets: [URL] = []
        for kind in ["Audio", destination.transcriptDirectoryName, destination.noteDirectoryName] {
            let base = destination.root.appendingPathComponent(kind, isDirectory: true)
            targets.append(base)
            targets += folders.sorted {
                let a = $0.components(separatedBy: "/").count, b = $1.components(separatedBy: "/").count
                return a == b ? $0 < $1 : a < b
            }.map { base.appendingPathComponent($0, isDirectory: true) }
        }
        // Preflight every existing component, including dangling symlinks, before writing.
        for target in targets { try validate(target, allowMissing: true) }
        var created: [URL] = []
        do {
            for target in targets {
                if try !validate(target, allowMissing: true) {
                    try fm.createDirectory(at: target, withIntermediateDirectories: false)
                    created.append(target)
                }
            }
            return created
        } catch {
            DiagnosticLog.shared.record("RecordingLocation.error", error: error)
            rollback(created)
            throw error
        }
    }

    @discardableResult
    private static func validate(_ url: URL, allowMissing: Bool = false) throws -> Bool {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw RecordingLocationError.unavailable }
            return true
        } catch let error as CocoaError where allowMissing && (error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile) {
            return false
        }
    }

    static func rollback(_ created: [URL]) {
        // rmdir cannot remove existing contents, even if another process writes during rollback.
        for url in created.reversed() { _ = url.path.withCString { Darwin.rmdir($0) } }
    }
}

enum RecordingLocationError: LocalizedError {
    case unavailable, busy, bookmark
    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Der Speicherort ist nicht erreichbar oder nicht beschreibbar. Verbinden Sie das Laufwerk erneut oder wählen Sie in den Einstellungen einen anderen Ordner bzw. den Standardordner."
        case .busy:
            return "Der Speicherort kann während einer Aufnahme, Transkription oder Einrichtung nicht geändert werden."
        case .bookmark:
            return "Der gespeicherte Ordnerzugriff konnte nicht wiederhergestellt werden. Bitte wählen Sie den Ordner in den Einstellungen erneut aus."
        }
    }
}

@MainActor
final class RecordingLocation: ObservableObject {
    static let shared = RecordingLocation()
    static let willChange = Notification.Name("Ready2RecordRecordingLocationWillChange")
    static let didChange = Notification.Name("Ready2RecordRecordingLocationDidChange")
    static let preferenceKey = "recordingLocation.v1"

    @Published private(set) var root: URL
    @Published private(set) var isCustom = false
    @Published private(set) var availabilityMessage: String?
    @Published private(set) var isChanging = false
    @Published private(set) var activeOperations = 0
    let defaultRoot: URL
    let isOverridden: Bool
    var paths: RecordingPaths { RecordingPaths(root: root) }
    var canChange: Bool { !isOverridden && !isChanging && activeOperations == 0 }

    private let defaults: UserDefaults
    private var scopedURL: URL?
    private var bookmarkUnavailable = false
    private var operations: Set<UUID> = []
    private var exclusiveOperation: UUID?
    @Published private(set) var isMutatingFiles = false
    private var revision = 0

    init(defaults: UserDefaults = .standard, defaultRoot: URL? = nil,
         override: URL? = ProcessInfo.processInfo.environment["R2R_RECORDINGS_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }) {
        self.defaults = defaults
        self.defaultRoot = defaultRoot ?? FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ready2Record", isDirectory: true)
        self.isOverridden = override != nil
        self.root = override ?? self.defaultRoot
        guard override == nil, let saved = defaults.dictionary(forKey: Self.preferenceKey) else { return }
        isCustom = true
        if let path = saved["path"] as? String { root = URL(fileURLWithPath: path, isDirectory: true) }
        do {
            guard let data = saved["bookmark"] as? Data else { throw RecordingLocationError.bookmark }
            let scoped = saved["scoped"] as? Bool ?? false
            var stale = false
            let restored = try URL(resolvingBookmarkData: data,
                                   options: scoped ? [.withSecurityScope, .withoutUI, .withoutMounting] : [.withoutUI, .withoutMounting],
                                   relativeTo: nil, bookmarkDataIsStale: &stale)
            if restored.startAccessingSecurityScopedResource() { scopedURL = restored }
            root = restored
            if stale { try persist(restored) }
        } catch {
            DiagnosticLog.shared.record("RecordingLocation.error", error: error)
            bookmarkUnavailable = true
            availabilityMessage = RecordingLocationError.bookmark.localizedDescription
        }
    }

    deinit { scopedURL?.stopAccessingSecurityScopedResource() }

    /// A token spans permission prompts, setup sheets and finalization across all app windows.
    func beginOperation(exclusive: Bool = false) throws -> UUID {
        guard !isChanging, !isMutatingFiles, !exclusive || operations.isEmpty else { throw RecordingLocationError.busy }
        let token = UUID()
        operations.insert(token)
        if exclusive { exclusiveOperation = token; isMutatingFiles = true }
        activeOperations = operations.count
        return token
    }

    func endOperation(_ token: UUID?) {
        guard let token else { return }
        operations.remove(token)
        if exclusiveOperation == token { exclusiveOperation = nil; isMutatingFiles = false }
        activeOperations = operations.count
    }

    func prepareForRecording() async throws -> RecordingPaths {
        guard !bookmarkUnavailable else { throw RecordingLocationError.bookmark }
        let current = paths
        let createRoot = !isCustom
        let generation = revision
        do {
            try await Task.detached { try current.prepare(createRoot: createRoot) }.value
            if revision == generation { availabilityMessage = nil }
            return current
        } catch {
            DiagnosticLog.shared.record("RecordingLocation.error", error: error)
            if revision == generation { availabilityMessage = error.localizedDescription }
            throw error
        }
    }

    func refreshAvailability() async {
        guard !isChanging, activeOperations == 0 else { return }
        do { _ = try await prepareForRecording() } catch { DiagnosticLog.shared.record("RecordingLocation.error", error: error); /* prepareForRecording publishes the current failure. */ }
    }

    func select(_ url: URL) async throws {
        DiagnosticLog.shared.record("storage.change.requested")
        guard canChange else { throw RecordingLocationError.busy }
        isChanging = true
        defer { isChanging = false }
        let accessed = url.startAccessingSecurityScopedResource()
        var adopted = false
        defer { if accessed && !adopted { url.stopAccessingSecurityScopedResource() } }
        let candidate = RecordingPaths(root: url)
        let previous = paths
        let created = try await Task.detached {
            do {
                let created = try RecordingFolderStructure.copy(from: previous, to: candidate)
                do { try candidate.prepare(createRoot: false); return created }
                catch { DiagnosticLog.shared.record("RecordingLocation.error", error: error); RecordingFolderStructure.rollback(created); throw error }
            } catch { DiagnosticLog.shared.record("RecordingLocation.error", error: error); throw RecordingLocationError.unavailable }
        }.value
        do { try persist(url) } catch {
            DiagnosticLog.shared.record("RecordingLocation.error", error: error)
            await Task.detached { RecordingFolderStructure.rollback(created) }.value
            throw RecordingLocationError.bookmark
        }
        NotificationCenter.default.post(name: Self.willChange, object: self)
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = accessed ? url : nil
        adopted = true
        isCustom = true
        bookmarkUnavailable = false
        availabilityMessage = nil
        revision += 1
        root = url
        DiagnosticLog.shared.record("storage.change.completed")
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    func resetToDefault() async throws {
        DiagnosticLog.shared.record("storage.reset.requested")
        guard canChange else { throw RecordingLocationError.busy }
        isChanging = true
        defer { isChanging = false }
        let candidate = RecordingPaths(root: defaultRoot)
        let previous = paths
        try await Task.detached {
            try candidate.prepare(createRoot: true)
            _ = try RecordingFolderStructure.copy(from: previous, to: candidate)
        }.value
        NotificationCenter.default.post(name: Self.willChange, object: self)
        scopedURL?.stopAccessingSecurityScopedResource()
        scopedURL = nil
        defaults.removeObject(forKey: Self.preferenceKey)
        isCustom = false
        bookmarkUnavailable = false
        availabilityMessage = nil
        revision += 1
        root = defaultRoot
        DiagnosticLog.shared.record("storage.change.completed")
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    private func persist(_ url: URL) throws {
        // The current app is not sandboxed. Prefer a scoped bookmark; ordinary bookmarks
        // also preserve folder identity on systems where security-scoped creation is unavailable.
        let scoped = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        let data = try scoped ?? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(["path": url.path, "bookmark": data, "scoped": scoped != nil], forKey: Self.preferenceKey)
    }
}
