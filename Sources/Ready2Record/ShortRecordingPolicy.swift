import AVFoundation
import Foundation

enum RecordingOutcome: Equatable, Sendable {
    case saved(URL, warning: String? = nil)
    case trashed
}

/// Only finished exports in the current session's private directory are eligible.
struct ShortRecordingPolicy: Sendable {
    static let enabledKey = "trashShortRecordings.v1"
    static let secondsKey = "shortRecordingThresholdSeconds.v1"
    static let defaultSeconds = 15
    static let range = 5...300
    static let step = 5

    let enabled: Bool
    let seconds: Int

    static func validSeconds(_ value: Int) -> Int {
        range.contains(value) && value.isMultiple(of: step) ? value : defaultSeconds
    }

    init(defaults: UserDefaults = .standard) {
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool == true
        seconds = Self.validSeconds(defaults.integer(forKey: Self.secondsKey))
    }

    func shouldTrash(duration: TimeInterval) -> Bool {
        enabled && duration.isFinite && duration > 0 && duration < Double(seconds)
    }

    /// Decide before the file appears in Audio. No library item or sidecar is ever removed.
    func finish(export: URL, destination: URL, trash: (URL) throws -> URL) async throws -> RecordingOutcome {
        let fm = FileManager.default
        var source = export
        var warning: String?
        if enabled {
            let duration = try? await AVURLAsset(url: export).load(.duration).seconds
            if let duration, duration.isFinite, duration > 0 {
                if shouldTrash(duration: duration) {
                    do {
                        // Keep a recognizable filename in Trash instead of "mix.m4a" or "meeting.mp4".
                        let named = export.deletingLastPathComponent().appendingPathComponent(destination.lastPathComponent)
                        try fm.moveItem(at: export, to: named)
                        source = named
                        _ = try trash(named)
                        return .trashed
                    } catch {
                        DiagnosticLog.shared.record("recording.short.trash.failed", error: error)
                        warning = "Papierkorb nicht verfügbar. Die kurze Aufnahme wurde behalten."
                    }
                }
            } else {
                warning = "Dauer unbekannt. Die Aufnahme wurde behalten."
            }
        }
        try fm.moveItem(at: source, to: destination)
        return .saved(destination, warning: warning)
    }
}
