import AVFoundation
import CoreMedia
import Foundation

#if !R2R_SELFTEST
@testable import Ready2Record
#endif

/// Shared by XCTest and the command-line runner. Uses the production MicFormatNormalizer and TrackWriter.
enum MicNormalizationChecks {
    struct Segment {
        let channels: Int
        let sampleRate: Double
        let interleaved: Bool
        let buffers: Int
        /// Constant per-channel value, so the expected mono mix is known exactly.
        let channelValues: [Float]
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct Output {
        let pts: CMTime
        let frames: Int
        let signature: String
        let firstSample: Float
    }

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message: message) }
    }

    private static func makeInput(_ segment: Segment, frames: Int, pts: CMTime) throws -> CMSampleBuffer {
        let channelCount = AVAudioChannelCount(segment.channels)
        let layoutTag: AudioChannelLayoutTag = segment.channels == 1 ? kAudioChannelLayoutTag_Mono
            : segment.channels == 2 ? kAudioChannelLayoutTag_Stereo
            : kAudioChannelLayoutTag_DiscreteInOrder | UInt32(segment.channels)
        guard let layout = AVAudioChannelLayout(layoutTag: layoutTag),
              let format = Optional(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: segment.sampleRate,
                                                  interleaved: segment.interleaved, channelLayout: layout)),
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
            throw Failure(message: "Cannot create input fixture")
        }
        pcm.frameLength = AVAudioFrameCount(frames)
        let list = UnsafeMutableAudioBufferListPointer(pcm.mutableAudioBufferList)
        for frame in 0..<frames {
            for channel in 0..<Int(channelCount) {
                let value = segment.channelValues[channel]
                if segment.interleaved {
                    list[0].mData!.assumingMemoryBound(to: Float.self)[frame * Int(channelCount) + channel] = value
                } else {
                    list[channel].mData!.assumingMemoryBound(to: Float.self)[frame] = value
                }
            }
        }
        return try AudioSampleBufferConversion.create(
            from: pcm.audioBufferList, formatDescription: format.formatDescription, presentationTimeStamp: pts
        )
    }

    private static func inspect(_ buffer: CMSampleBuffer) throws -> Output {
        guard let description = CMSampleBufferGetFormatDescription(buffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else {
            throw Failure(message: "Normalized buffer has no format")
        }
        var block: CMBlockBuffer?
        var list = AudioBufferList()
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            buffer, bufferListSizeNeededOut: nil, bufferListOut: &list,
            bufferListSize: MemoryLayout<AudioBufferList>.size, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &block)
        try require(status == noErr, "Cannot read normalized PCM: \(status)")
        let first = withExtendedLifetime(block) { list.mBuffers.mData?.loadUnaligned(as: Float.self) ?? .nan }
        let signature = "\(asbd.mFormatID):\(asbd.mSampleRate):\(asbd.mChannelsPerFrame):\(asbd.mFormatFlags):\(asbd.mBitsPerChannel):\(asbd.mBytesPerFrame)"
        return Output(pts: CMSampleBufferGetPresentationTimeStamp(buffer),
                      frames: CMSampleBufferGetNumSamples(buffer), signature: signature, firstSample: first)
    }

    /// Feeds a simulated stream through the normalizer and a real TrackWriter.
    /// Returns the normalized buffers after validating format and timeline invariants.
    private static func run(_ segments: [Segment], writeToTrack: Bool = true) async throws -> [Output] {
        let base = CMTime(value: 1_000_000, timescale: 48_000)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("r2r-mic-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = TrackWriter(url: directory.appendingPathComponent("mic.m4a"), label: "mic-selftest")
        let normalizer = MicFormatNormalizer()
        var outputs: [Output] = []
        var elapsedSeconds = 0.0

        do {
            for segment in segments {
                let frames = Int(segment.sampleRate / 100)
                for _ in 0..<segment.buffers {
                    let pts = CMTimeAdd(base, CMTime(seconds: elapsedSeconds, preferredTimescale: 480_000))
                    elapsedSeconds += Double(frames) / segment.sampleRate
                    let input = try makeInput(segment, frames: frames, pts: pts)
                    guard let normalized = try normalizer.normalize(input) else { continue }
                    outputs.append(try inspect(normalized))
                    guard writeToTrack else { continue }
                    let deadline = Date().addingTimeInterval(10)
                    while true {
                        let result = writer.queue.sync { writer.append(normalized) }
                        if case .appended = result { break }
                        if case .queued = result { break }
                        if case .failed(let error) = result { throw error }
                        try require(Date() < deadline, "TrackWriter remained backpressured")
                        try await Task.sleep(nanoseconds: 5_000_000)
                    }
                }
            }
            if writeToTrack {
                try require(writer.failure == nil, "TrackWriter reported a failure")
                try await writer.finish()
            }
        } catch {
            try? await writer.finish()
            throw error
        }

        try require(!outputs.isEmpty, "Normalizer produced no output")
        try require(Set(outputs.map(\.signature)).count == 1, "TrackWriter would receive more than one format")
        let expected = "\(kAudioFormatLinearPCM):48000.0:1"
        try require(outputs[0].signature.hasPrefix(expected), "Output is not 48 kHz mono PCM: \(outputs[0].signature)")
        for (previous, next) in zip(outputs, outputs.dropFirst()) {
            let end = CMTimeAdd(previous.pts, CMTime(value: CMTimeValue(previous.frames), timescale: 48_000))
            let gap = CMTimeSubtract(next.pts, end).seconds
            // A rate converter can buffer a fraction of a millisecond. Source PTS remain authoritative;
            // TrackWriter records contiguous PCM separately and Exporter maps it onto host time.
            try require(gap >= -0.002, "Presentation timestamps overlap or go backwards (\(gap)s)")
            try require(gap <= 0.05, "Presentation timeline has an unexpected gap (\(gap)s)")
        }
        return outputs
    }

    private static func mono(_ rate: Double = 48_000, buffers: Int = 20, value: Float = 0.5, interleaved: Bool = true) -> Segment {
        Segment(channels: 1, sampleRate: rate, interleaved: interleaved, buffers: buffers, channelValues: [value])
    }

    private static func three(_ rate: Double = 48_000, buffers: Int = 20, interleaved: Bool = false) -> Segment {
        Segment(channels: 3, sampleRate: rate, interleaved: interleaved, buffers: buffers, channelValues: [0.3, 0.6, 0.9])
    }

    static func verifyMonoPassthrough() async throws {
        let outputs = try await run([mono(value: 0.5)])
        try require(outputs.count == 20 && outputs.allSatisfy { $0.frames == 480 }, "Mono passthrough changed frame count")
        try require(outputs.allSatisfy { abs($0.firstSample - 0.5) < 1e-6 }, "Mono passthrough changed samples")
        try require(CMTimeCompare(outputs[0].pts, CMTime(value: 1_000_000, timescale: 48_000)) == 0,
                    "First timestamp was altered")
    }

    static func verifyThreeChannelsToMono() async throws {
        for interleaved in [false, true] {
            let outputs = try await run([three(interleaved: interleaved)])
            try require(outputs.allSatisfy { abs($0.firstSample - 0.6) < 1e-5 }, "3ch mix is not the channel average")
        }
    }

    static func verifyOneToThreeSwitch() async throws {
        let outputs = try await run([mono(value: 0.5), three(), mono(value: 0.5)])
        try require(outputs.count == 60, "Buffers were dropped across format switches")
        try require(abs(outputs[10].firstSample - 0.5) < 1e-6 && abs(outputs[30].firstSample - 0.6) < 1e-5,
                    "Audio is missing before or after the format switch")
    }

    static func verifyThreeToOneSwitch() async throws {
        let outputs = try await run([three(), mono(value: 0.5, interleaved: false), three(interleaved: true)])
        try require(outputs.count == 60, "Buffers were dropped across format switches")
    }

    static func verifySampleRateSwitch() async throws {
        let outputs = try await run([mono(), mono(44_100, value: 0.5), three(96_000), mono()])
        let frames = outputs.reduce(0) { $0 + $1.frames }
        // 80 x 10 ms = 38400 frames; allow resampler priming loss.
        try require(abs(frames - 38_400) <= 2_400, "Resampled stream has the wrong length: \(frames)")
    }

    static func verifySourceTimestamps() throws {
        for ratio in [0.9998, 1.0002] {
            let normalizer = MicFormatNormalizer()
            for i in 0..<6000 {
                let pts = CMTime(seconds: 100 + Double(i) * 0.01 * ratio, preferredTimescale: 1_000_000_000)
                let input = try makeInput(mono(), frames: 480, pts: pts)
                guard let output = try normalizer.normalize(input) else { throw Failure(message: "Missing output") }
                try require(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(output), pts) == 0,
                            "Normalizer hid source clock drift at buffer \(i), ratio \(ratio)")
            }
        }
    }

    static func verifyTimestampsStayMonotonic() async throws {
        let outputs = try await run([mono(buffers: 50), three(buffers: 50), mono(44_100, buffers: 50)], writeToTrack: false)
        try require(zip(outputs, outputs.dropFirst()).allSatisfy { CMTimeCompare($0.pts, $1.pts) < 0 },
                    "Timestamps are not strictly increasing")
    }
}
