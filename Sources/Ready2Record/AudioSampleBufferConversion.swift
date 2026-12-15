import AVFoundation
import CoreAudio
import CoreMedia

enum AudioSampleBufferConversion {
    struct ConversionError: LocalizedError {
        let stage: String
        let status: OSStatus?
        let reason: String

        var errorDescription: String? {
            let statusText = status.map { " (OSStatus \($0))" } ?? ""
            return "\(stage)\(statusText): \(reason)"
        }
    }

    /// Copies one complete PCM stream into an owned, ready sample buffer.
    /// The caller keeps the list and its samples alive until this call returns.
    /// An aggregate device's unrelated input streams must be selected beforehand.
    static func create(
        from audioListPtr: UnsafePointer<AudioBufferList>,
        formatDescription: CMAudioFormatDescription,
        presentationTimeStamp: CMTime
    ) throws -> CMSampleBuffer {
        guard CMFormatDescriptionGetMediaType(formatDescription) == kCMMediaType_Audio,
              let asbdPointer = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription) else {
            throw failure("validateFormat", "Die Formatbeschreibung enthält kein Audioformat.")
        }
        let asbd = asbdPointer.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else {
            throw failure("validateFormat", "Der Eingang muss lineares PCM enthalten.")
        }
        guard asbd.mChannelsPerFrame > 0,
              asbd.mSampleRate.isFinite, asbd.mSampleRate > 0,
              asbd.mSampleRate <= Double(Int32.max),
              asbd.mSampleRate.rounded() == asbd.mSampleRate else {
            throw failure("validateFormat", "Kanalzahl oder ganzzahlige PCM-Samplerate ist ungültig.")
        }

        let isNonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let isSignedInteger = asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger != 0
        let isPacked = asbd.mFormatFlags & kAudioFormatFlagIsPacked != 0
        let bitsPerChannel = Int(asbd.mBitsPerChannel)
        let supportedSamples = isFloat
            ? !isSignedInteger && (bitsPerChannel == 32 || bitsPerChannel == 64)
            : isSignedInteger && [8, 16, 24, 32].contains(bitsPerChannel)
        guard isPacked, supportedSamples else {
            throw failure("validateFormat", "Erwartet wird gepacktes Float32/64- oder vorzeichenbehaftetes Integer-PCM.")
        }

        let channelCount = Int(asbd.mChannelsPerFrame)
        let bytesPerSample = bitsPerChannel / 8
        let bytesPerFrame = Int(asbd.mBytesPerFrame)
        let expectedBytesPerFrame = isNonInterleaved ? bytesPerSample : bytesPerSample * channelCount
        guard bytesPerFrame == expectedBytesPerFrame,
              asbd.mFramesPerPacket == 1,
              asbd.mBytesPerPacket == asbd.mBytesPerFrame else {
            throw failure("validateFormat", "PCM-Bittiefe, Layout und Frame-/Paketgrößen widersprechen sich.")
        }
        guard presentationTimeStamp.isNumeric else {
            throw failure("validateTiming", "Der Zeitstempel des ersten Frames ist ungültig.")
        }

        // The wrapper accounts for AudioBufferList's header and trailing array.
        // This mutable-pointer adapter is used only to READ Core Audio's input.
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioListPtr))
        let expectedBufferCount = isNonInterleaved ? channelCount : 1
        guard buffers.count == expectedBufferCount else {
            throw failure("validateBufferList", "Erwartet: \(expectedBufferCount) PCM-Puffer; vorhanden: \(buffers.count).")
        }
        let byteCount = Int(buffers[0].mDataByteSize)
        guard byteCount > 0, byteCount % bytesPerFrame == 0 else {
            throw failure("validateBufferList", "Die Puffergröße enthält keine vollständigen PCM-Frames.")
        }
        let frameCount = byteCount / bytesPerFrame
        let expectedChannelsPerBuffer = isNonInterleaved ? 1 : channelCount
        for (index, buffer) in buffers.enumerated() {
            guard Int(buffer.mNumberChannels) == expectedChannelsPerBuffer else {
                throw failure("validateBufferList", "Puffer \(index): Kanalzahl passt nicht zum PCM-Layout.")
            }
            guard buffer.mData != nil else {
                throw failure("validateBufferList", "Puffer \(index): Audiodaten fehlen trotz angegebener Größe.")
            }
            guard Int(buffer.mDataByteSize) == byteCount else {
                throw failure("validateBufferList", "Die PCM-Kanäle enthalten unterschiedlich viele Frames.")
            }
        }

        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(asbd.mSampleRate)),
                                        presentationTimeStamp: presentationTimeStamp,
                                        decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        var sampleSize = bytesPerFrame
        let createStatus = withUnsafePointer(to: &sampleSize) { sizePointer in
            CMSampleBufferCreate(
                allocator: kCFAllocatorDefault,
                dataBuffer: nil,
                dataReady: false,
                makeDataReadyCallback: nil,
                refcon: nil,
                formatDescription: formatDescription,
                sampleCount: CMItemCount(frameCount),
                sampleTimingEntryCount: 1,
                sampleTimingArray: &timing,
                sampleSizeEntryCount: isNonInterleaved ? 0 : 1,
                sampleSizeArray: isNonInterleaved ? nil : sizePointer,
                sampleBufferOut: &sampleBuffer
            )
        }
        try check(createStatus, stage: "CMSampleBufferCreate")
        guard let sampleBuffer else {
            throw failure("CMSampleBufferCreate", "Core Media lieferte keinen Samplebuffer.")
        }

        // Core Media copies the complete list's PCM data synchronously. No
        // borrowed callback pointers or separately allocated copies escape.
        let setStatus = CMSampleBufferSetDataBufferFromAudioBufferList(
            sampleBuffer,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            bufferList: audioListPtr
        )
        try check(setStatus, stage: "CMSampleBufferSetDataBufferFromAudioBufferList")
        try check(CMSampleBufferSetDataReady(sampleBuffer), stage: "CMSampleBufferSetDataReady")
        guard CMSampleBufferDataIsReady(sampleBuffer) else {
            throw failure("CMSampleBufferDataIsReady", "Die kopierten Audiodaten sind nicht bereit.")
        }
        return sampleBuffer
    }

    private static func failure(_ stage: String, _ reason: String, status: OSStatus? = nil) -> ConversionError {
        ConversionError(stage: stage, status: status, reason: reason)
    }

    private static func check(_ status: OSStatus, stage: String) throws {
        guard status == noErr else {
            throw failure(stage, "Core Media hat den Aufruf abgelehnt.", status: status)
        }
    }
}
