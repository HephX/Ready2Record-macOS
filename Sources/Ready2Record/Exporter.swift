import AVFoundation

/// Aligns each source's PCM to host time before summing it. Bounded buffers avoid
/// AVFoundation's multi-track time-scaled composition mixer and its stalled exports.
enum Exporter {
    struct Source {
        let url: URL
        let firstPTS: Double
        let timeline: AudioTimeline
    }

    private final class Reader {
        let file: AVAudioFile
        let segments: [AudioTimeline.Segment]
        let origin: Double
        let sampleRate: Double
        var index = 0
        var pcm: AVAudioPCMBuffer?
        var start: Int64 = 0
        var end: Int64 = 0

        init(_ source: Source, origin: Double, sampleRate: Double) throws {
            file = try AVAudioFile(forReading: source.url, commonFormat: .pcmFormatFloat32, interleaved: false)
            self.origin = origin
            self.sampleRate = sampleRate
            segments = source.timeline.segments
            guard !segments.isEmpty, (1...2).contains(file.processingFormat.channelCount) else {
                throw RecorderError.exportFailed("Die Audiospur enthält keine unterstützte Zeitachse.")
            }
        }

        func loadNext() throws {
            guard index < segments.count else { pcm = nil; return }
            let segmentIndex = index
            let segment = segments[index]
            index += 1
            let ratio = segment.hostDuration / segment.pcmDuration
            guard ratio.isFinite, (0.98...1.02).contains(ratio), segment.pcmDuration <= 11 else {
                throw RecorderError.exportFailed("Die Audio-Zeitachse ist unplausibel. Die Einzelspuren bleiben erhalten.")
            }
            start = Int64(((segment.hostStart - origin) * sampleRate).rounded())
            end = Int64(((segment.hostStart + segment.hostDuration - origin) * sampleRate).rounded())
            let targetFrames = end - start
            let sourceRate = file.processingFormat.sampleRate
            let sourceStart = Int64((segment.pcmStart * sourceRate).rounded())
            let sourceEnd = Int64(((segment.pcmStart + segment.pcmDuration) * sourceRate).rounded())
            let frames = sourceEnd - sourceStart
            guard frames > 0, targetFrames > 0, sourceStart >= 0, sourceEnd <= file.length else {
                throw RecorderError.exportFailed("Die Audiospur passt nicht zu ihren Zeitstempeln.")
            }
            // Give the filter real context at contiguous piece boundaries. Never borrow
            // samples across a recorded gap. Only the measured core interval is retained.
            let continuousBefore = segmentIndex > 0 && abs(segments[segmentIndex - 1].hostStart + segments[segmentIndex - 1].hostDuration - segment.hostStart) < 0.000_001
            let continuousAfter = index < segments.count && abs(segment.hostStart + segment.hostDuration - segments[index].hostStart) < 0.000_001
            let readStart = continuousBefore ? max(0, sourceStart - 512) : sourceStart
            let readEnd = continuousAfter ? min(file.length, sourceEnd + 512) : sourceEnd
            let readFrames = readEnd - readStart
            let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(readFrames))!
            file.framePosition = readStart
            try file.read(into: input, frameCount: AVAudioFrameCount(readFrames))
            guard input.frameLength == readFrames else { throw RecorderError.exportFailed("Die Audiospur ist unvollständig.") }
            let channels = file.processingFormat.channelCount
            // Rate is measured from accepted frames / source host duration, not another file's length.
            let measuredRate = Double(frames) / Double(targetFrames) * sampleRate
            let measuredFormat = AVAudioFormat(standardFormatWithSampleRate: measuredRate, channels: channels)!
            let measured = AVAudioPCMBuffer(pcmFormat: measuredFormat, frameCapacity: AVAudioFrameCount(readFrames))!
            measured.frameLength = AVAudioFrameCount(readFrames)
            for channel in 0..<Int(channels) {
                measured.floatChannelData![channel].update(from: input.floatChannelData![channel], count: Int(readFrames))
            }
            let targetFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels)!
            let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(targetFrames))!
            if frames == targetFrames {
                output.frameLength = AVAudioFrameCount(targetFrames)
                for channel in 0..<Int(channels) {
                    output.floatChannelData![channel].update(from: input.floatChannelData![channel].advanced(by: Int(sourceStart - readStart)), count: Int(frames))
                }
            } else {
                guard let converter = AVAudioConverter(from: measuredFormat, to: targetFormat) else {
                    throw RecorderError.exportFailed("Die Audio-Zeitkorrektur konnte nicht gestartet werden.")
                }
                converter.primeMethod = .normal
                converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
                let leading = Int((Double(sourceStart - readStart) * Double(targetFrames) / Double(frames)).rounded())
                let capacity = Int((Double(readFrames) * sampleRate / measuredRate).rounded(.up)) + 8
                let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: AVAudioFrameCount(capacity))!
                var supplied = false
                var error: NSError?
                let status = converter.convert(to: converted, error: &error) { _, state in
                    if supplied { state.pointee = .endOfStream; return nil }
                    supplied = true
                    state.pointee = .haveData
                    return measured
                }
                let available = Int(converted.frameLength) - leading
                guard status != .error, error == nil, available >= Int(targetFrames) - 1 else {
                    throw RecorderError.exportFailed(error?.localizedDescription ?? "Die Zeitkorrektur lieferte unvollständige Audiodaten.")
                }
                let count = min(Int(targetFrames), available)
                for channel in 0..<Int(channels) {
                    output.floatChannelData![channel].update(from: converted.floatChannelData![channel].advanced(by: leading), count: count)
                    // The converter can round the final fractional sample down by one frame.
                    if count < targetFrames { output.floatChannelData![channel][count] = 0 }
                }
                output.frameLength = AVAudioFrameCount(targetFrames)
            }
            pcm = output
        }

        func add(to mix: AVAudioPCMBuffer, at position: Int64, frames: Int) throws {
            let blockEnd = position + Int64(frames)
            while true {
                if pcm == nil {
                    guard index < segments.count else { return }
                    try loadNext()
                }
                guard let pcm else { return }
                if start >= blockEnd { return }
                let low = max(position, start)
                let high = min(blockEnd, end)
                if high > low {
                    for channel in 0..<2 {
                        let sourceChannel = min(channel, Int(pcm.format.channelCount) - 1)
                        for frame in low..<high {
                            mix.floatChannelData![channel][Int(frame - position)] += pcm.floatChannelData![sourceChannel][Int(frame - start)]
                        }
                    }
                }
                if end <= blockEnd { self.pcm = nil } else { return }
            }
        }
    }

    static func mix(_ sources: [Source], to outputURL: URL, bitrate: AudioBitrate = .high) async throws {
        let task = Task.detached(priority: .userInitiated) {
            // Apple's stereo AAC encoder rejects 32 kbit/s at 48 kHz.
            // Render the compact speech mode at 24 kHz while preserving both channels.
            let sampleRate: Double = bitrate == .compact ? 24000 : 48000
            let origin = sources.map(\.firstPTS).min() ?? 0
            let readers = try sources.map { try Reader($0, origin: origin, sampleRate: sampleRate) }
            let end = readers.flatMap(\.segments).map { $0.hostStart + $0.hostDuration }.max() ?? origin
            let totalFrames = Int64(((end - origin) * sampleRate).rounded())
            guard totalFrames > 0 else { throw RecorderError.noAudioReceived }
            try? FileManager.default.removeItem(at: outputURL)
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate,
                                          AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: bitrate.bitsPerSecond,
                                          AVEncoderBitRateStrategyKey: AVAudioBitRateStrategy_Constant]
            // AVAudioFile closes/finalizes synchronously when leaving this scope.
            let output = try AVAudioFile(forWriting: outputURL, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let mix = AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: 4096)!
            var position: Int64 = 0
            while position < totalFrames {
                try Task.checkCancellation()
                let frames = Int(min(4096, totalFrames - position))
                mix.frameLength = AVAudioFrameCount(frames)
                for channel in 0..<2 { mix.floatChannelData![channel].update(repeating: 0, count: frames) }
                for reader in readers { try reader.add(to: mix, at: position, frames: frames) }
                try output.write(from: mix)
                position += Int64(frames)
            }
        }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func verify(_ url: URL) async throws {
        let asset = AVURLAsset(url: url)
        let playable = try await asset.load(.isPlayable)
        let duration = try await asset.load(.duration).seconds
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard playable, duration > 0, !tracks.isEmpty else {
            throw RecorderError.exportFailed("Die exportierte Datei ist nicht abspielbar.")
        }
    }
}
