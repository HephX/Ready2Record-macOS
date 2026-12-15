import AVFoundation
import Foundation
#if !R2R_SELFTEST
@testable import Ready2Record
#endif

enum AudioDriftChecks {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message: message) }
    }

    static func timeline() throws {
        for seconds in [300, 1800, 3600] {
            for ppm in [-200.0, 0, 200.0] {
                var timeline = AudioTimeline()
                let ratio = 1 + ppm / 1_000_000
                for i in 0..<(seconds * 100) {
                    try timeline.append(pts: 1000 + Double(i) * 0.01 * ratio, frames: 480, rate: 48_000,
                                        sourceDuration: 0.01 * ratio, format: "48k-mono")
                }
                let end = timeline.segments.last!.hostStart + timeline.segments.last!.hostDuration
                try require(abs(end - (1000 + Double(seconds) * ratio)) < 0.000_001, "Source clock end was lost")
                try require(abs(timeline.pcmDuration - Double(seconds)) < 0.000_001, "PCM duration is wrong")
                try require(timeline.discontinuities == 0, "Clock drift was mistaken for a drop")
                for (left, right) in zip(timeline.segments, timeline.segments.dropFirst()) {
                    try require(abs(left.hostStart + left.hostDuration - right.hostStart) < 0.000_001, "Host pieces overlap/gap")
                    try require(abs(left.pcmStart + left.pcmDuration - right.pcmStart) < 0.000_001, "PCM pieces overlap/gap")
                }
                print("MEASURE simulated \(seconds)s \(ppm)ppm: old end error=\(Double(seconds) * (ratio - 1))s; mapped end error=\(end - (1000 + Double(seconds) * ratio))s")
            }
        }
        var gap = AudioTimeline()
        try gap.append(pts: 10, frames: 480, rate: 48000, sourceDuration: 0.01, format: "a")
        try gap.append(pts: 10.51, frames: 480, rate: 48000, sourceDuration: 0.01, format: "a")
        try require(gap.discontinuities == 1 && gap.segments.count == 2, "Lost source buffers must remain a gap")
        try require(abs(gap.segments[0].hostDuration - 0.01) < 1e-9, "Gap was stretched into audio")
        do {
            try gap.append(pts: 9, frames: 480, rate: 48000, sourceDuration: 0.01, format: "a")
            throw Failure(message: "Clock reset accepted")
        } catch is RecorderError { }
    }

    static func buffer(frames: Int = 480, pts: Double, value: Float = 0.25, toneFrameOffset: Int? = nil, rate: Double = 48000) throws -> CMSampleBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        pcm.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames {
            pcm.floatChannelData![0][i] = toneFrameOffset.map { Float(sin(2 * Double.pi * 997 * Double($0 + i) / rate)) * value } ?? value
        }
        return try AudioSampleBufferConversion.create(from: pcm.audioBufferList, formatDescription: format.formatDescription,
            presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 1_000_000_000))
    }

    static func backpressure() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // Accessed only on the writer's serial queue, including its injected readiness check.
        var ready = false
        let writer = TrackWriter(url: dir.appendingPathComponent("queued.m4a"), label: "pressure", readiness: { ready })
        for i in 0..<50 {
            let sample = try buffer(pts: 100 + Double(i) * 0.01)
            let result = writer.queue.sync { writer.append(sample) }
            guard case .queued = result else { throw Failure(message: "Backpressured buffer was not retained") }
        }
        writer.queue.asyncAfter(deadline: .now() + .milliseconds(50)) { ready = true }
        // finish must drain even when no further capture callbacks arrive.
        async let first: Void = writer.finish()
        async let second: Void = writer.finish()
        _ = try await (first, second)
        let diagnostics = writer.diagnostics
        try require(writer.acceptedSampleCount == 24000 && writer.acceptedBufferCount == 50, "Backpressure lost or duplicated frames")
        try require(diagnostics.notReadyCount > 0 && diagnostics.droppedBufferCount == 0, "Backpressure diagnostics are wrong")
        try require(diagnostics.timeline.lastPTS == 100.49, "Queue reordered source timestamps")

        let stalled = TrackWriter(url: dir.appendingPathComponent("stalled.m4a"), label: "stall", readiness: { false })
        let sample = try buffer(pts: 10)
        _ = stalled.queue.sync { stalled.append(sample) }
        do {
            try await stalled.finish()
            throw Failure(message: "Permanent backpressure falsely succeeded")
        } catch is RecorderError { }
        try require(stalled.diagnostics.droppedBufferCount == 1, "Stalled buffer loss is not diagnosed")

        let limited = TrackWriter(url: dir.appendingPathComponent("limited.m4a"), label: "limit", readiness: { false })
        var rejected = false
        for i in 0..<140 {
            let sample = try buffer(frames: 32768, pts: 100 + Double(i) * 32768 / 48000)
            if case .failed = limited.queue.sync(execute: { limited.append(sample) }) { rejected = true; break }
        }
        try require(rejected, "Queue memory limit did not reject overflow")
        do { try await limited.finish(); throw Failure(message: "Overflow falsely succeeded") }
        catch is RecorderError { }
        try require(limited.diagnostics.droppedBufferCount > 1, "Overflow loss was not counted")

    }

    static func mixedSources(bitrate: AudioBitrate = .high) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var sources: [Exporter.Source] = []
        for source in 0..<2 {
            let url = dir.appendingPathComponent("track-\(source).m4a")
            let writer = TrackWriter(url: url, label: "mix-\(source)")
            let offset = source == 0 ? 0.0 : 0.25
            let ratio = source == 0 ? 1.0002 : 0.9998
            for i in 0..<200 {
                let gap = source == 0 && i >= 70 ? 0.25 : 0
                let markerIndex = source == 0 ? 150 : 120
                let marker = (10..<15).contains(i) || (markerIndex..<(markerIndex + 5)).contains(i)
                let sample = try buffer(frames: source == 0 ? 441 : 480, pts: 100 + offset + Double(i) * 0.01 * ratio + gap,
                                        value: marker ? (source == 0 ? 0.5 : -0.5) : 0, rate: source == 0 ? 44100 : 48000)
                let result = writer.queue.sync { writer.append(sample, sourceDuration: 0.01 * ratio) }
                if case .failed(let error) = result { throw error }
            }
            try await writer.finish()
            try require(writer.diagnostics.timeline.discontinuities == (source == 0 ? 1 : 0), "Wrong gap count")
            sources.append(.init(url: url, firstPTS: 100 + offset, timeline: writer.diagnostics.timeline))
        }
        let url = dir.appendingPathComponent("mix.m4a")
        try await Exporter.mix(sources, to: url, bitrate: bitrate)
        let samples = try await read(url)
        for (time, sign) in [(0.1, 1.0), (0.35, -1.0), (1.75, 1.0), (1.45, -1.0)] {
            let lower = Int((time - 0.03) * 48000)
            let upper = Int((time + 0.03) * 48000)
            guard let frame = (lower..<upper).first(where: { Double(samples[$0]) * sign > 0.2 }) else {
                throw Failure(message: "Two-source mix lost marker at \(time)")
            }
            try require(abs(Double(frame) / 48000 - time) < 0.008, "Start offset or gap was lost")
        }
        try require(abs(Double(samples.count) / 48000 - 2.25) < 0.025, "Two-source duration/gap wrong")
    }

    static func segmentBoundaries() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let raw = dir.appendingPathComponent("tone.m4a")
        let writer = TrackWriter(url: raw, label: "tone")
        let ratio = 1.002
        for i in 0..<2100 {
            let sample = try buffer(pts: 100 + Double(i) * 0.01 * ratio, toneFrameOffset: i * 480)
            if case .failed(let error) = writer.queue.sync(execute: { writer.append(sample, sourceDuration: 0.01 * ratio) }) { throw error }
            if i % 50 == 0 { try await Task.sleep(nanoseconds: 2_000_000) }
        }
        try await writer.finish()
        let output = dir.appendingPathComponent("tone-mix.m4a")
        try await Exporter.mix([.init(url: raw, firstPTS: 100, timeline: writer.diagnostics.timeline)], to: output)
        let samples = try await read(output)
        for segment in writer.diagnostics.timeline.segments.dropFirst() {
            let boundary = Int(((segment.hostStart - 100) * 48000).rounded())
            var squaredError = 0.0
            for i in (boundary - 256)..<(boundary + 256) {
                let expected = sin(2 * Double.pi * 997 * Double(i) / 48000 / ratio) * 0.25
                squaredError += pow(Double(samples[i]) - expected, 2)
            }
            let rms = sqrt(squaredError / 512)
            try require(rms < 0.035, "Audible resampling boundary error: \(rms)")
            print("MEASURE section-boundary RMS error=\(rms)")
        }
    }

    /// Decode through AVAssetReader, stopping at end-of-stream rather than reading past EOF.
    static func read(_ url: URL) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .audio).first!
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2])
        reader.add(output)
        try require(reader.startReading(), "Cannot start decoding")
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer() {
            guard let data = CMSampleBufferGetDataBuffer(buffer) else { throw Failure(message: "Missing PCM") }
            let bytes = CMBlockBufferGetDataLength(data)
            var values = [Float](repeating: 0, count: bytes / 4)
            let status = values.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes, destination: $0.baseAddress!) }
            try require(status == noErr, "PCM decoding failed")
            // Inspect one stereo channel; a stereo→mono conversion applies a downmix gain.
            samples += stride(from: 0, to: values.count, by: 2).map { values[$0] }
        }
        try require(reader.status == .completed, "Reader failed: \(String(describing: reader.error))")
        return samples
    }

    static func export() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for ratio in [0.998, 1.0, 1.002] {
            let raw = dir.appendingPathComponent("\(ratio).m4a")
            let writer = TrackWriter(url: raw, label: "drift")
            let normalizer = MicFormatNormalizer()
            // 30 seconds of actual encoded PCM; marker positions expose real export timing.
            for i in 0..<3000 {
                let isMarker = (100..<110).contains(i) || (2800..<2810).contains(i)
                let input = try buffer(pts: 100 + Double(i) * 0.01 * ratio, value: isMarker ? 0.8 : 0)
                let normalized = try normalizer.normalize(input)!
                let result = writer.queue.sync { writer.append(normalized, sourceDuration: 0.01 * ratio) }
                if case .failed(let error) = result { throw error }
                // Synthetic input must not exceed the real-time writer's bounded queue.
                if i % 50 == 0 { try await Task.sleep(nanoseconds: 2_000_000) }
            }
            try await writer.finish()
            let final = dir.appendingPathComponent("mix-\(ratio).m4a")
            try await Exporter.mix([.init(url: raw, firstPTS: 100, timeline: writer.diagnostics.timeline)], to: final)
            let samples = try await read(final)
            func marker(near time: Double) throws -> Double {
                let lower = max(0, Int((time - 0.1) * 48000))
                let upper = min(samples.count, Int((time + 0.1) * 48000))
                guard let found = (lower..<upper).first(where: { abs(samples[$0]) > 0.2 }) else {
                    throw Failure(message: "Export lost marker near \(time)")
                }
                return Double(found) / 48000
            }
            let start = try marker(near: ratio)
            let end = try marker(near: 28 * ratio)
            try require(abs(start - ratio) < 0.008 && abs(end - 28 * ratio) < 0.008,
                        "Decoded export drifted: \(start), \(end), ratio \(ratio)")
            try require(abs(Double(samples.count) / 48000 - 30 * ratio) < 0.025, "Export duration incorrect")
            print("MEASURE encoded/exported ratio=\(ratio): marker errors \(start - ratio)s, \(end - 28 * ratio)s")
        }
    }
}
