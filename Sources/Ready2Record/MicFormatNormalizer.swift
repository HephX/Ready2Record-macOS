import AVFoundation
import CoreAudio
import CoreMedia

/// Wandelt Mikrofon-Buffer beliebigen PCM-Formats in ein festes Format (48 kHz, Mono, Float32) um,
/// damit der TrackWriter auch bei Formatwechseln des laufenden Streams denselben Eingang sieht.
/// Nicht thread-safe: nur von der Writer-Queue aufrufen.
final class MicFormatNormalizer {
    static let outputSampleRate: Double = 48_000
    static let outputFormat = AVAudioFormat(standardFormatWithSampleRate: outputSampleRate, channels: 1)!

    private struct Stage {
        let signature: String
        let inputFormat: AVAudioFormat
        let floatFormat: AVAudioFormat // Float32, nicht interleaved, Eingangsrate und -kanäle
        let monoFormat: AVAudioFormat  // Float32, Mono, Eingangsrate
        let toFloat: AVAudioConverter?
        let toOutputRate: AVAudioConverter?
    }

    private var stage: Stage?
    private let log: (String) -> Void

    init(log: @escaping (String) -> Void = { _ in }) { self.log = log }

    /// Liefert nil, wenn der Konverter (z. B. durch Resampler-Priming) noch keine Frames ausgibt.
    func normalize(_ sampleBuffer: CMSampleBuffer) throws -> CMSampleBuffer? {
        guard CMSampleBufferDataIsReady(sampleBuffer) else {
            throw Self.failure("validate", "Mikrofonbuffer ist nicht bereit.")
        }
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard frames > 0, pts.isNumeric,
              let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee else {
            throw Self.failure("validate", "Mikrofonbuffer ohne gültige Samples, Format oder Zeitstempel.")
        }

        let stage = try stage(for: asbd, description: description)
        let source = try readPCM(sampleBuffer, frames: frames, format: stage.inputFormat)
        let floats = try convert(source, with: stage.toFloat, to: stage.floatFormat, capacity: frames)
        let mono = mixToMono(floats, format: stage.monoFormat)
        let ratio = Self.outputSampleRate / stage.monoFormat.sampleRate
        let output = try convert(mono, with: stage.toOutputRate, to: Self.outputFormat,
                                 capacity: Int((Double(frames) * ratio).rounded(.up)) + 64)
        guard output.frameLength > 0 else { return nil }

        return try AudioSampleBufferConversion.create(
            from: output.audioBufferList,
            formatDescription: Self.outputFormat.formatDescription,
            presentationTimeStamp: pts
        )
    }

    private func stage(for asbd: AudioStreamBasicDescription, description: CMAudioFormatDescription) throws -> Stage {
        let signature = [asbd.mFormatID, asbd.mFormatFlags, asbd.mChannelsPerFrame, asbd.mBitsPerChannel,
                         asbd.mBytesPerFrame, asbd.mBytesPerPacket, asbd.mFramesPerPacket]
            .map(String.init).joined(separator: ":") + ":\(asbd.mSampleRate)"
        if let stage, stage.signature == signature { return stage }

        guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mChannelsPerFrame > 0,
              asbd.mSampleRate.isFinite, asbd.mSampleRate > 0 else {
            throw Self.failure("validateFormat", "Mikrofonformat ist kein gültiges lineares PCM.")
        }
        let channels = Int(asbd.mChannelsPerFrame)
        var mutableASBD = asbd
        guard let inputFormat = AVAudioFormat(streamDescription: &mutableASBD,
                                              channelLayout: Self.layout(channels: channels)),
              let floatFormat = Self.floatFormat(rate: asbd.mSampleRate, channels: channels),
              let monoFormat = Self.floatFormat(rate: asbd.mSampleRate, channels: 1) else {
            throw Self.failure("configure", "Mikrofonformat wird nicht unterstützt: \(Self.describe(asbd)).")
        }
        let toFloat: AVAudioConverter? = inputFormat == floatFormat ? nil : AVAudioConverter(from: inputFormat, to: floatFormat)
        let toRate: AVAudioConverter? = monoFormat == Self.outputFormat ? nil : AVAudioConverter(from: monoFormat, to: Self.outputFormat)
        if (inputFormat != floatFormat && toFloat == nil) || (monoFormat != Self.outputFormat && toRate == nil) {
            throw Self.failure("configure", "Kein Konverter für \(Self.describe(asbd)).")
        }

        log("R2R MIC INPUT FORMAT changed previous=\(self.stage?.signature ?? "none") new=\(Self.describe(asbd))")
        log("R2R MIC CONVERTER configured input=\(Self.describe(asbd)) output=48000Hz/1ch")
        let created = Stage(signature: signature, inputFormat: inputFormat, floatFormat: floatFormat,
                            monoFormat: monoFormat, toFloat: toFloat, toOutputRate: toRate)
        self.stage = created
        return created
    }

    private func readPCM(_ sampleBuffer: CMSampleBuffer, frames: Int, format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
            throw Self.failure("readPCM", "PCM-Puffer konnte nicht angelegt werden.")
        }
        pcm.frameLength = AVAudioFrameCount(frames)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frames), into: pcm.mutableAudioBufferList)
        guard status == noErr else {
            throw Self.failure("readPCM", "PCM-Daten konnten nicht gelesen werden.", status: status)
        }
        return pcm
    }

    private func convert(_ input: AVAudioPCMBuffer, with converter: AVAudioConverter?,
                         to format: AVAudioFormat, capacity: Int) throws -> AVAudioPCMBuffer {
        guard let converter else { return input }
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(capacity)) else {
            throw Self.failure("convert", "Ausgabepuffer konnte nicht angelegt werden.")
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied { inputStatus.pointee = .noDataNow; return nil }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        if status == .error {
            throw Self.failure("convert", error?.localizedDescription ?? "Unbekannter Konvertierungsfehler.",
                               status: (error as NSError?).map { OSStatus($0.code) })
        }
        return output
    }

    /// Mittelt alle Kanäle; die Kanalbelegung der Eingangsquelle ist unbekannt.
    private func mixToMono(_ input: AVAudioPCMBuffer, format: AVAudioFormat) -> AVAudioPCMBuffer {
        let channels = Int(input.format.channelCount)
        guard channels > 1, let data = input.floatChannelData,
              let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: input.frameLength),
              let out = mono.floatChannelData?[0] else { return input }
        mono.frameLength = input.frameLength
        let scale = 1 / Float(channels)
        for frame in 0..<Int(input.frameLength) {
            var sum: Float = 0
            for channel in 0..<channels { sum += data[channel][frame] }
            out[frame] = sum * scale
        }
        return mono
    }

    private static func layout(channels: Int) -> AVAudioChannelLayout? {
        switch channels {
        case 1: return AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_Mono)
        case 2: return AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_Stereo)
        default: return AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))
        }
    }

    private static func floatFormat(rate: Double, channels: Int) -> AVAudioFormat? {
        if channels <= 2 { return AVAudioFormat(standardFormatWithSampleRate: rate, channels: AVAudioChannelCount(channels)) }
        guard let layout = layout(channels: channels) else { return nil }
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, interleaved: false, channelLayout: layout)
    }

    private static func describe(_ a: AudioStreamBasicDescription) -> String {
        "\(Int(a.mSampleRate))Hz/\(a.mChannelsPerFrame)ch/\(a.mBitsPerChannel)bit/flags=\(a.mFormatFlags)/bytesPerFrame=\(a.mBytesPerFrame)"
    }

    private static func failure(_ stage: String, _ reason: String, status: OSStatus? = nil) -> AudioSampleBufferConversion.ConversionError {
        .init(stage: "mic.\(stage)", status: status, reason: reason)
    }
}
