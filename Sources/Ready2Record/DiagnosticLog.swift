import Foundation

/// Opt-in, bounded diagnostics. Never pass user text, paths or helper output.
final class DiagnosticLog: @unchecked Sendable {
    static let preferenceKey = "diagnosticsEnabled.v1"
    static let shared = DiagnosticLog()
    private let queue = DispatchQueue(label: "de.ready2record.diagnostics", qos: .utility)
    private let directory: URL
    private let defaults: UserDefaults
    private let limit: Int
    private var enabled: Bool
    private var writeFailure: Error?
    private let session = UUID().uuidString
    private var current: URL { directory.appendingPathComponent("diagnostics.jsonl") }
    private var previous: URL { directory.appendingPathComponent("diagnostics.previous.jsonl") }

    init(directory: URL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/Ready2Record", isDirectory: true),
         defaults: UserDefaults = .standard, limit: Int = 1_048_576) {
        self.directory = directory; self.defaults = defaults; self.limit = limit
        enabled = defaults.bool(forKey: Self.preferenceKey)
        record("app.diagnostics.started")
    }

    func setEnabled(_ value: Bool) {
        queue.sync {
            enabled = value
            defaults.set(value, forKey: Self.preferenceKey)
            if value { append("diagnostics.enabled", error: nil, code: nil) }
        }
    }

    func record(_ event: StaticString, error: Error? = nil, code: Int? = nil, file: String = #fileID, line: Int = #line) {
        // Serialize before returning: switching off guarantees no pending writes.
        queue.sync {
            guard enabled else { return }
            append(event, error: error, code: code, file: file, line: line)
        }
    }

    private func append(_ event: StaticString, error: Error?, code: Int?, file: String = #fileID, line: Int = #line) {
        do {
            var entry: [String: Any] = ["time": ISO8601DateFormatter().string(from: Date()),
                "event": String(describing: event), "session": session, "source": file, "line": line,
                "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development",
                "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development",
                "os": ProcessInfo.processInfo.operatingSystemVersionString,
                "architecture": Self.architecture]
            if let code { entry["code"] = code }
            if let error {
                let ns = error as NSError
                // Error descriptions/userInfo may contain filenames or transcript text.
                entry["errorType"] = String(reflecting: type(of: error))
                entry["errorCode"] = ns.code
                let safeDomains = [NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain, NSURLErrorDomain, "AVFoundationErrorDomain"]
                if safeDomains.contains(ns.domain) { entry["errorDomain"] = ns.domain }
            }
            var data = try JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys])
            data.append(10)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let size = (try? FileManager.default.attributesOfItem(atPath: current.path)[.size] as? NSNumber)?.intValue ?? 0
            if size + data.count > limit {
                if FileManager.default.fileExists(atPath: previous.path) { try FileManager.default.removeItem(at: previous) }
                if FileManager.default.fileExists(atPath: current.path) { try FileManager.default.moveItem(at: current, to: previous) }
            }
            if !FileManager.default.fileExists(atPath: current.path) {
                try Data().write(to: current, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: current.path)
            }
            let handle = try FileHandle(forWritingTo: current)
            defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: data)
            writeFailure = nil
        } catch { writeFailure = error }
    }

    /// Captures a consistent snapshot even while diagnostics are enabled.
    func snapshot() throws -> Data {
        try queue.sync {
            if let writeFailure { throw writeFailure }
            var data = Data()
            for url in [previous, current] where FileManager.default.fileExists(atPath: url.path) {
                data.append(try Data(contentsOf: url))
            }
            return data
        }
    }

    func clear() throws {
        try queue.sync {
            for url in [previous, current] where FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            writeFailure = nil
        }
    }

    private static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }
}
