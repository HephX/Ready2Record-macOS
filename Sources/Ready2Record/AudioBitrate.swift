import Foundation

/// Total AAC bitrate for the finished stereo recording, not per input/channel.
enum AudioBitrate: Int, CaseIterable, Sendable {
    case compact = 32
    case balanced = 64
    case detailed = 96
    case high = 128

    static let preferenceKey = "recordingBitrateKbps.v1"
    static let defaultValue = AudioBitrate.balanced
    var bitsPerSecond: Int { rawValue * 1000 }
    var label: String {
        return "\(rawValue) kbit/s"
    }
    static func selected(in defaults: UserDefaults = .standard) -> AudioBitrate {
        AudioBitrate(rawValue: defaults.integer(forKey: preferenceKey)) ?? defaultValue
    }
}
