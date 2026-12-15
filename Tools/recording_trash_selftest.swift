import Foundation

@main struct RecordingTrashSelfTest {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("r2r-trash-" + UUID().uuidString, isDirectory: true)
        let paths = RecordingPaths(root: root)
        try paths.prepare(createRoot: true)
        defer { try? fm.removeItem(at: root) }
        let trash = root.appendingPathComponent("test-trash", isDirectory: true)
        try fm.createDirectory(at: trash, withIntermediateDirectories: false)
        func require(_ value: Bool, _ message: String) throws {
            if !value { throw NSError(domain: message, code: 1) }
        }
        func fixture(_ name: String, transcript: Bool = true) throws -> URL {
            let url = paths.audio.appendingPathComponent(name + ".m4a")
            try Data("synthetic fixture".utf8).write(to: url)
            if transcript { try Data("test transcript".utf8).write(to: paths.transcript(for: url)) }
            return url
        }
        func move(_ url: URL) throws -> URL {
            let destination = trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try fm.moveItem(at: url, to: destination)
            return destination
        }
        let a = try fixture("A")
        let b = try fixture("B", transcript: false)
        let untouched = try fixture("Unselected")
        let result = RecordingTrash.remove([a, b, a], trash: move)
        try require(result.removed == [a, b] && result.failures.isEmpty, "Batch or duplicate handling failed")
        try require(!fm.fileExists(atPath: a.path) && !fm.fileExists(atPath: paths.transcript(for: a).path), "Pair not removed")
        try require(fm.fileExists(atPath: untouched.path), "Unselected file touched")

        let c = try fixture("Rollback")
        let failed = RecordingTrash.remove([c], trash: { url in
            if url == c { throw CocoaError(.fileWriteNoPermission) }
            return try move(url)
        })
        try require(failed.removed.isEmpty && failed.failures.count == 1, "Failure not reported")
        try require(fm.fileExists(atPath: c.path) && fm.fileExists(atPath: paths.transcript(for: c).path), "Pair rollback failed")

        let d = try fixture("Transcript-failure")
        let e = try fixture("Successful")
        let partial = RecordingTrash.remove([d, e], trash: { url in
            if url == paths.transcript(for: d) { throw CocoaError(.fileWriteNoPermission) }
            return try move(url)
        })
        try require(partial.removed == [e] && partial.failures.count == 1 && fm.fileExists(atPath: d.path), "Partial batch handling failed")
        let missing = RecordingTrash.remove([root.appendingPathComponent("missing.m4a")], trash: move)
        try require(missing.failures.count == 1, "Missing file not reported")

        let suite = "Ready2Record.trash-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let location = RecordingLocation(defaults: defaults, defaultRoot: root, override: root)
        let active = try location.beginOperation()
        do {
            _ = try location.beginOperation(exclusive: true)
            throw NSError(domain: "Deletion allowed during active operation", code: 1)
        } catch RecordingLocationError.busy { }
        location.endOperation(active)
        let exclusive = try location.beginOperation(exclusive: true)
        try require(location.isMutatingFiles, "Mutation state not published")
        do {
            _ = try location.beginOperation()
            throw NSError(domain: "Capture/transcription allowed during deletion", code: 1)
        } catch RecordingLocationError.busy { }
        location.endOperation(exclusive)
        let next = try location.beginOperation()
        location.endOperation(next)
        try require(!location.isMutatingFiles && location.activeOperations == 0, "Lock not released")
        print("PASS batch trash, transcript pairing, no-transcript case, duplicate URLs, rollback, partial failure, missing files and exclusive operation locking")
    }
}
