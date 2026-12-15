import AVFoundation
import Foundation

@main struct AudioBitrateSelfTest {
    static func main() async throws {
        let suite = "Ready2Record.bitrate-test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw NSError(domain: message, code: 1) }
        }
        try require(AudioBitrate.selected(in: defaults) == .balanced, "Missing preference must default to 64")
        defaults.set(17, forKey: AudioBitrate.preferenceKey)
        try require(AudioBitrate.selected(in: defaults) == .balanced, "Invalid preference must default to 64")
        for rate in AudioBitrate.allCases {
            defaults.set(rate.rawValue, forKey: AudioBitrate.preferenceKey)
            try require(AudioBitrate.selected(in: UserDefaults(suiteName: suite)!) == rate, "Preference did not persist")
        }
        let snapshot = AudioBitrate.selected(in: defaults)
        defaults.set(32, forKey: AudioBitrate.preferenceKey)
        try require(snapshot == .high && AudioBitrate.selected(in: defaults) == .compact, "Snapshot changed")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var sources: [Exporter.Source] = []
        // Separate input sources occupy different stereo channels, so losing either is detectable.
        for source in 0..<2 {
            let url = dir.appendingPathComponent("source-\(source).caf")
            let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
            var timeline = AudioTimeline()
            do {
                let file = try AVAudioFile(forWriting: url, settings: format.settings)
                let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480)!
                pcm.frameLength = 480
                for block in 0..<3000 {
                    for i in 0..<480 {
                        let time = Double(block * 480 + i) / 48000
                        pcm.floatChannelData![source][i] = Float(0.25 * sin(2 * .pi * Double(source == 0 ? 440 : 880) * time))
                        pcm.floatChannelData![1 - source][i] = 0
                    }
                    try file.write(from: pcm)
                    try timeline.append(pts: 100 + Double(block) * 0.01, frames: 480, rate: 48000, sourceDuration: 0.01, format: "stereo48k")
                }
            }
            sources.append(.init(url: url, firstPTS: 100, timeline: timeline))
        }
        var previousSize = 0
        for rate in AudioBitrate.allCases {
            let url = dir.appendingPathComponent("\(rate.rawValue).m4a")
            try await Exporter.mix(sources, to: url, bitrate: rate)
            try await Exporter.verify(url)
            let file = try AVAudioFile(forReading: url)
            try require(file.processingFormat.channelCount == 2, "Stereo channels lost")
            let duration = Double(file.length) / file.processingFormat.sampleRate
            try require(abs(duration - 30) < 0.1, "Duration changed")
            let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48000)!
            file.framePosition = 48000
            try file.read(into: pcm)
            for channel in 0..<2 {
                let energy = (0..<Int(pcm.frameLength)).reduce(0.0) { $0 + pow(Double(pcm.floatChannelData![channel][$1]), 2) }
                try require(sqrt(energy / Double(pcm.frameLength)) > 0.10, "Source/channel missing")
            }
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize!
            let actual = Double(size * 8) / duration
            let asset = AVURLAsset(url: url)
            let track = try await asset.loadTracks(withMediaType: .audio).first!
            let payloadRate = try await track.load(.estimatedDataRate)
            print("MEASURE target=\(rate.bitsPerSecond), payload=\(payloadRate), including container=\(actual)")
            try require(abs(Double(payloadRate) / Double(rate.bitsPerSecond) - 1) < 0.12, "Unexpected payload bitrate: \(payloadRate)")
            try require(size > previousSize, "Higher setting did not increase file size")
            previousSize = size
            print("PASS \(rate.rawValue) kbit/s: \(Int(actual)) bit/s including container; two sources/channels and 30s preserved")
        }
        print("PASS defaults, persistence, invalid preference fallback and immutable snapshot")
    }
}
