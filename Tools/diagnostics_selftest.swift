import Foundation

@main struct DiagnosticsChecks {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "r2r.diagnostics.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { try? FileManager.default.removeItem(at: root); defaults.removePersistentDomain(forName: suite) }
        let log = DiagnosticLog(directory: root, defaults: defaults, limit: 2048)
        log.record("disabled")
        precondition(!FileManager.default.fileExists(atPath: root.path))
        log.setEnabled(true)
        log.record("test.error", error: NSError(domain: "private filename", code: 42,
            userInfo: [NSLocalizedDescriptionKey: "secret transcript", NSFilePathErrorKey: "/private/audio.m4a"]))
        let first = try log.snapshot()
        let text = String(decoding: first, as: UTF8.self)
        precondition(text.contains("test.error") && text.contains("42"))
        precondition(!text.contains("secret") && !text.contains("audio.m4a") && !text.contains("private filename"))
        log.setEnabled(false)
        log.record("should.not.appear")
        let stopped = try log.snapshot(); precondition(first == stopped)
        let restarted = DiagnosticLog(directory: root, defaults: defaults, limit: 2048)
        restarted.record("still.disabled")
        let persisted = try restarted.snapshot(); precondition(first == persisted)
        log.setEnabled(true)
        DispatchQueue.concurrentPerform(iterations: 100) { _ in log.record("concurrent.event") }
        let rotated = try log.snapshot()
        precondition(rotated.count <= 4096)
        for line in String(decoding: rotated, as: UTF8.self).split(separator: "\n") {
            _ = try JSONSerialization.jsonObject(with: Data(line.utf8))
        }
        log.setEnabled(false)
        try log.clear()
        let cleared = try log.snapshot(); precondition(cleared.isEmpty)
        let unavailable = root.appendingPathComponent("file")
        try Data().write(to: unavailable)
        let broken = DiagnosticLog(directory: unavailable, defaults: defaults)
        broken.setEnabled(true)
        do { _ = try broken.snapshot(); fatalError("Expected storage error") } catch {}
        print("PASS: opt-in, persistence, privacy, disable, concurrent writes, rotation, clear, IO failure")
    }
    static func tryEqual(_ a: Data, _ b: Data) -> Bool { a == b }
}
