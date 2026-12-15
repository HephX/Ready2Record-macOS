import AVFoundation
import CoreAudio
import CoreMedia
import Foundation

#if !R2R_SELFTEST
@testable import Ready2Record
#endif

/// Shared by XCTest and the command-line runner. All conversions use the app's implementation.
enum AudioConversionChecks {
    enum Layout: String {
        case interleaved
        case planar

        var bufferCount: Int { self == .planar ? 2 : 1 }
        var bytesPerFrame: UInt32 { self == .planar ? 4 : 8 }
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static let sampleRate: Double = 48_000
    private static let fixtureFrames = 512
    private static let fixturePTS = CMTime(value: 123_456, timescale: 48_000)

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message: message) }
    }

    private static func sample(frame: Int, channel: Int, silent: Bool) -> Float {
        guard !silent else { return 0 }
        let frequency = channel == 0 ? 440.0 : 660.0
        let amplitude = channel == 0 ? 0.5 : 0.25
        return Float(sin(Double(frame) * 2 * Double.pi * frequency / sampleRate) * amplitude)
    }

    /// Poisons and frees source audio and the variable-length list before returning.
    /// The result must therefore own its bytes, as after a real IO callback returns.
    private static func withFixture<T>(
        layout: Layout, silent: Bool, frames: Int = fixtureFrames, frameOffset: Int = 0,
        _ body: (UnsafeMutableAudioBufferListPointer, CMAudioFormatDescription) throws -> T
    ) throws -> T {
        let list = AudioBufferList.allocate(maximumBuffers: layout.bufferCount)
        var allocations: [(pointer: UnsafeMutablePointer<Float>, count: Int)] = []
        defer {
            for allocation in allocations {
                for index in 0..<allocation.count { allocation.pointer[index] = .nan }
                allocation.pointer.deinitialize(count: allocation.count)
                allocation.pointer.deallocate()
            }
            // AudioBufferList.allocate uses malloc; Apple requires free for this allocation.
            free(list.unsafeMutablePointer)
        }

        for bufferIndex in 0..<layout.bufferCount {
            let channelsInBuffer = layout == .planar ? 1 : 2
            let count = frames * channelsInBuffer
            let memory = UnsafeMutablePointer<Float>.allocate(capacity: count)
            memory.initialize(repeating: 0, count: count)
            allocations.append((memory, count))
            for frame in 0..<frames {
                for channelInBuffer in 0..<channelsInBuffer {
                    let channel = layout == .planar ? bufferIndex : channelInBuffer
                    memory[frame * channelsInBuffer + channelInBuffer] = sample(
                        frame: frameOffset + frame, channel: channel, silent: silent
                    )
                }
            }
            list[bufferIndex] = AudioBuffer(
                mNumberChannels: UInt32(channelsInBuffer),
                mDataByteSize: UInt32(count * MemoryLayout<Float>.size),
                mData: UnsafeMutableRawPointer(memory)
            )
        }

        var flags = kAudioFormatFlagsNativeFloatPacked
        if layout == .planar { flags |= kAudioFormatFlagIsNonInterleaved }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags,
            mBytesPerPacket: layout.bytesPerFrame, mFramesPerPacket: 1,
            mBytesPerFrame: layout.bytesPerFrame, mChannelsPerFrame: 2,
            mBitsPerChannel: 32, mReserved: 0
        )
        var description: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &description
        )
        guard status == noErr, let description else {
            throw Failure(message: "Fixture format creation failed: \(status)")
        }
        return try body(list, description)
    }

    private static func convertedFixture(
        layout: Layout, silent: Bool, frames: Int = fixtureFrames,
        frameOffset: Int = 0, pts: CMTime = fixturePTS
    ) throws -> CMSampleBuffer {
        try withFixture(layout: layout, silent: silent, frames: frames, frameOffset: frameOffset) { list, format in
            try AudioSampleBufferConversion.create(
                from: UnsafePointer(list.unsafeMutablePointer), formatDescription: format,
                presentationTimeStamp: pts
            )
        }
    }

    static func verifyConversion(layout: Layout, silent: Bool) throws {
        let sampleBuffer = try convertedFixture(layout: layout, silent: silent)
        // All input allocations have already been poisoned and released here.
        try require(CMSampleBufferDataIsReady(sampleBuffer), "Converted sample buffer is not ready")
        try require(CMSampleBufferGetNumSamples(sampleBuffer) == fixtureFrames, "Wrong PCM frame count")
        try require(CMTimeCompare(CMSampleBufferGetPresentationTimeStamp(sampleBuffer), fixturePTS) == 0,
                    "Presentation timestamp changed")
        try require(CMTimeCompare(CMSampleBufferGetDuration(sampleBuffer), CMTime(value: 512, timescale: 48_000)) == 0,
                    "Wrong buffer duration")
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else {
            throw Failure(message: "Converted PCM format is missing")
        }
        try require(asbd.mFormatID == kAudioFormatLinearPCM && asbd.mSampleRate == sampleRate,
                    "PCM format or sample rate changed")
        try require(asbd.mChannelsPerFrame == 2 && asbd.mBitsPerChannel == 32,
                    "Channel count or bit depth changed")
        try require(asbd.mBytesPerFrame == layout.bytesPerFrame &&
                    asbd.mBytesPerPacket == layout.bytesPerFrame && asbd.mFramesPerPacket == 1,
                    "PCM frame/packet sizes changed (planar bytes must not be divided twice)")
        let isPlanar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        try require(isPlanar == (layout == .planar), "PCM interleaving changed")

        let output = AudioBufferList.allocate(maximumBuffers: layout.bufferCount)
        defer { free(output.unsafeMutablePointer) }
        let listBytes = MemoryLayout<AudioBufferList>.size +
            (layout.bufferCount - 1) * MemoryLayout<AudioBuffer>.stride
        var retainedBlock: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil,
            bufferListOut: output.unsafeMutablePointer, bufferListSize: listBytes,
            blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0, blockBufferOut: &retainedBlock
        )
        try require(status == noErr, "Cannot read converted PCM data: \(status)")
        guard let retainedBlock else { throw Failure(message: "Converted PCM has no retained data block") }
        try withExtendedLifetime(retainedBlock) {
            try require(output.count == layout.bufferCount, "Wrong output buffer count")
            for bufferIndex in 0..<output.count {
                let buffer = output[bufferIndex]
                let channelsInBuffer = layout == .planar ? 1 : 2
                try require(Int(buffer.mNumberChannels) == channelsInBuffer, "Wrong channels per output buffer")
                try require(Int(buffer.mDataByteSize) == fixtureFrames * channelsInBuffer * MemoryLayout<Float>.size,
                            "Wrong output byte count")
                guard let data = buffer.mData else { throw Failure(message: "Output audio pointer is nil") }
                for frame in 0..<fixtureFrames {
                    for channelInBuffer in 0..<channelsInBuffer {
                        let channel = layout == .planar ? bufferIndex : channelInBuffer
                        let offset = (frame * channelsInBuffer + channelInBuffer) * MemoryLayout<Float>.size
                        let actual = data.loadUnaligned(fromByteOffset: offset, as: Float.self)
                        let expected = sample(frame: frame, channel: channel, silent: silent)
                        try require(actual.isFinite && abs(actual - expected) < 0.000_001,
                                    "Audio changed at channel \(channel), frame \(frame): \(actual) != \(expected)")
                    }
                }
            }
        }
    }

    static func verifyInvalidLayouts() throws {
        let mutations: [(String, (UnsafeMutableAudioBufferListPointer) -> Void)] = [
            ("nil data", { $0[0].mData = nil }),
            ("partial frame", { $0[0].mDataByteSize -= 1 }),
            ("unequal channel lengths", { $0[1].mDataByteSize -= 4 }),
            ("wrong channels per buffer", { $0[0].mNumberChannels = 2 })
        ]
        for (name, mutate) in mutations {
            try withFixture(layout: .planar, silent: false) { list, description in
                mutate(list)
                do {
                    _ = try AudioSampleBufferConversion.create(
                        from: UnsafePointer(list.unsafeMutablePointer), formatDescription: description,
                        presentationTimeStamp: fixturePTS
                    )
                } catch let error as AudioSampleBufferConversion.ConversionError {
                    try require(error.stage == "validateBufferList" && error.status == nil,
                                "\(name) produced the wrong diagnostic: \(error.localizedDescription)")
                    return
                }
                throw Failure(message: "Invalid layout was accepted: \(name)")
            }
        }
    }

    /// Encodes real production buffers, finishes the writer, and decodes the entire AAC file.
    static func verifyWriter() async throws -> String {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("r2r-audio-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("writer.m4a")
        let writer = TrackWriter(url: url, label: "selftest")
        let chunkCount = 94
        let totalFrames = chunkCount * fixtureFrames

        do {
            for chunk in 0..<chunkCount {
                let offset = chunk * fixtureFrames
                let pts = CMTimeAdd(fixturePTS, CMTime(value: CMTimeValue(offset), timescale: 48_000))
                let buffer = try convertedFixture(layout: .planar, silent: false, frameOffset: offset, pts: pts)
                var accepted = false
                while !accepted {
                    switch writer.queue.sync(execute: { writer.append(buffer) }) {
                    case .appended, .queued:
                        accepted = true
                    case .failed(let error):
                        throw error
                    }
                }
            }
            try await writer.finish()
            try require(writer.acceptedBufferCount == chunkCount && writer.acceptedSampleCount == Int64(totalFrames),
                        "Writer did not accept every PCM frame")
            guard let firstAcceptedPTS = writer.firstAcceptedPTS else {
                throw Failure(message: "Writer has no accepted presentation timestamp")
            }
            try require(CMTimeCompare(firstAcceptedPTS, fixturePTS) == 0, "Writer changed the first accepted timestamp")
            try await writer.finish()
            try await writer.finish() // A repeated stop must observe the same completed result.
        } catch {
            try? await writer.finish()
            throw error
        }

        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        try require(file.processingFormat.channelCount == 2 && file.processingFormat.sampleRate == sampleRate,
                    "Decoded AAC has the wrong channel count or sample rate")
        guard let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else {
            throw Failure(message: "Cannot allocate AAC decode buffer")
        }
        var decodedFrames: Int64 = 0
        var energy = [0.0, 0.0]
        while file.framePosition < file.length {
            try file.read(into: pcm, frameCount: AVAudioFrameCount(min(4096, file.length - file.framePosition)))
            if pcm.frameLength == 0 { break }
            guard let channels = pcm.floatChannelData else { throw Failure(message: "Decoded AAC has no Float32 samples") }
            for channel in 0..<2 {
                for frame in 0..<Int(pcm.frameLength) {
                    let value = Double(channels[channel][frame])
                    try require(value.isFinite, "Decoded AAC contains a non-finite sample")
                    energy[channel] += value * value
                }
            }
            decodedFrames += Int64(pcm.frameLength)
        }
        // AAC can include encoder priming/padding; require the intended duration, not bit-exact PCM.
        try require(abs(decodedFrames - Int64(totalFrames)) <= 4096 && decodedFrames > 0,
                    "AAC duration is incomplete: \(decodedFrames) decoded frames, expected about \(totalFrames)")
        for channel in 0..<2 {
            try require(sqrt(energy[channel] / Double(decodedFrames)) > 0.005,
                        "Decoded AAC channel \(channel) is unexpectedly silent")
        }
        return "\(writer.acceptedSampleCount) PCM frames accepted; \(decodedFrames) AAC frames decoded with signal in both channels"
    }
}
