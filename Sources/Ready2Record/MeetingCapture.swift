import AVFoundation
import ScreenCaptureKit

/// The selected window supplies video and application audio from a single stream.
final class MeetingCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private let audio: TrackWriter
    let video: MeetingVideoTrack
    private let target: MeetingWindow
    private var stream: SCStream?
    private var windowMonitor: Task<Void, Never>?
    private let ended: () -> Void
    private let failed: (Error) -> Void

    init(target: MeetingWindow, directory: URL, audio: TrackWriter,
         ended: @escaping () -> Void, failed: @escaping (Error) -> Void) {
        self.target = target
        self.audio = audio
        self.video = MeetingVideoTrack(url: directory.appendingPathComponent("window.mp4"))
        self.ended = ended
        self.failed = failed
    }

    func start() async throws {
        let filter = SCContentFilter(desktopIndependentWindow: target.window)
        let size = filter.contentRect.size
        guard size.width > 0, size.height > 0 else { throw RecorderError.noMeetingWindow }
        let scale = min(CGFloat(filter.pointPixelScale), 1920 / size.width, 1080 / size.height)
        let configuration = SCStreamConfiguration()
        configuration.width = max(2, Int(size.width * scale) / 2 * 2)
        configuration.height = max(2, Int(size.height * scale) / 2 * 2)
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.scalesToFit = true
        configuration.ignoreShadowsSingleWindow = true
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48000
        configuration.channelCount = 2

        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        self.stream = stream
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audio.queue)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: video.queue)
        try await stream.startCapture()

        // ScreenCaptureKit can keep a closed window in its shareable-content list and
        // leave the stream suspended. Query only its WindowServer ID, including offscreen windows.
        let id = target.window.windowID
        windowMonitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
                if Self.windowHasClosed(id) {
                    self?.ended()
                    return
                }
            }
        }
    }

    private static func windowHasClosed(_ id: CGWindowID) -> Bool {
        guard let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]] else { return false }
        return info.isEmpty
    }

    func stop() async {
        windowMonitor?.cancel()
        windowMonitor = nil
        if let stream {
            // The window may already have closed. Drain deliveries before finalizing tracks.
            try? await stream.stopCapture()
            try? stream.removeStreamOutput(self, type: .screen)
            try? stream.removeStreamOutput(self, type: .audio)
        }
        stream = nil
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard buffer.isValid, buffer.dataReadiness == .ready else { return }
        if type == .screen {
            guard let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
                  let value = info[.status] as? Int, let status = SCFrameStatus(rawValue: value) else { return }
            if status == .stopped { ended(); return }
            guard status == .complete || status == .started, let image = buffer.imageBuffer else { return }
            do { try video.append(image, at: try hostTime(buffer.presentationTimeStamp, stream: stream)) }
            catch { failed(error) }
        } else if type == .audio, buffer.numSamples > 0 {
            do {
                let pts = buffer.presentationTimeStamp
                let start = try hostTime(pts, stream: stream)
                let end = try hostTime(pts + CMTime(value: Int64(buffer.numSamples), timescale: 48000), stream: stream)
                if case .failed(let error) = audio.append(buffer, sourcePTS: start, sourceDuration: (end - start).seconds) {
                    failed(error)
                }
            } catch { failed(error) }
        }
    }

    private func hostTime(_ pts: CMTime, stream: SCStream) throws -> CMTime {
        guard let clock = stream.synchronizationClock else { throw RecorderError.videoTiming }
        let time = CMSyncConvertTime(pts, from: clock, to: CMClockGetHostTimeClock())
        guard time.isNumeric else { throw RecorderError.videoTiming }
        return time
    }

    func streamDidBecomeInactive(_ stream: SCStream) { ended() }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let ns = error as NSError
        let normalStop = ns.domain == SCStreamErrorDomain
            && [.userStopped, .noCaptureSource].contains(SCStreamError.Code(rawValue: ns.code))
        if normalStop || Self.windowHasClosed(target.window.windowID) {
            ended()
        } else { failed(error) }
    }
}

/// Video callbacks, writer and the retained final frame live on one serial queue.
final class MeetingVideoTrack: @unchecked Sendable {
    let queue = DispatchQueue(label: "ready2record.writer.video")
    let url: URL
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var origin: CMTime?
    private var lastTime = CMTime.invalid
    private var lastImage: CVPixelBuffer?
    private var finished = false
    private var blockedSince: ContinuousClock.Instant?
    var firstPTS: CMTime? { queue.sync { origin } }

    init(url: URL) { self.url = url }

    func append(_ image: CVPixelBuffer, at pts: CMTime) throws {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !finished else { return }
        if writer == nil {
            let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: CVPixelBufferGetWidth(image), AVVideoHeightKey: CVPixelBufferGetHeight(image),
                AVVideoCompressionPropertiesKey: [AVVideoAllowFrameReorderingKey: false]
            ])
            input.expectsMediaDataInRealTime = true
            adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
            guard writer.canAdd(input) else { throw RecorderError.writerSetup }
            writer.add(input)
            guard writer.startWriting() else { throw writer.error ?? RecorderError.writerSetup }
            writer.startSession(atSourceTime: .zero)
            self.writer = writer
            self.input = input
        }
        guard let input, let writer, writer.status == .writing else { throw writer?.error ?? RecorderError.writerSetup }
        guard input.isReadyForMoreMediaData else {
            let now = ContinuousClock.now
            if let blockedSince, now - blockedSince > .seconds(2) { throw RecorderError.writerSetup }
            if blockedSince == nil { blockedSince = now }
            return
        }
        blockedSince = nil
        let time = pts - (origin ?? pts)
        guard !lastTime.isNumeric || time > lastTime else { throw RecorderError.videoTiming }
        guard adaptor?.append(image, withPresentationTime: time) == true else { throw writer.error ?? RecorderError.writerSetup }
        if origin == nil { origin = pts }
        lastTime = time
        lastImage = image
    }

    func finish(at end: CMTime) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                self.finished = true
                guard let writer = self.writer, let input = self.input, let origin = self.origin else {
                    self.writer?.cancelWriting()
                    continuation.resume(throwing: RecorderError.noVideoFrames)
                    return
                }
                let endTime = max(self.lastTime + CMTime(value: 1, timescale: 30), end - origin)
                // Static windows may deliver just one frame throughout a long conversation.
                let tail = endTime - CMTime(value: 1, timescale: 30)
                if tail > self.lastTime, input.isReadyForMoreMediaData, let image = self.lastImage {
                    _ = self.adaptor?.append(image, withPresentationTime: tail)
                }
                self.lastImage = nil
                writer.endSession(atSourceTime: endTime)
                input.markAsFinished()
                writer.finishWriting {
                    if writer.status == .completed { continuation.resume() }
                    else { continuation.resume(throwing: writer.error ?? RecorderError.writerSetup) }
                }
            }
        }
    }

    func combine(with audio: URL, audioStart: Double, to output: URL) async throws {
        guard let firstPTS else { throw RecorderError.noVideoFrames }
        let composition = AVMutableComposition()
        let origin = min(audioStart, firstPTS.seconds)
        for (url, type, start) in [(url, AVMediaType.video, firstPTS.seconds), (audio, .audio, audioStart)] {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: type).first,
                  let destination = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw RecorderError.writerSetup }
            let range = try await track.load(.timeRange)
            try destination.insertTimeRange(range, of: track, at: CMTime(seconds: start - origin, preferredTimescale: 60000))
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw RecorderError.writerSetup
        }
        export.outputURL = output
        export.outputFileType = .mp4
        await export.export()
        guard export.status == .completed else { throw export.error ?? RecorderError.writerSetup }
        let asset = AVURLAsset(url: output)
        for type in [AVMediaType.video, .audio] {
            guard let track = try await asset.loadTracks(withMediaType: type).first,
                  try await track.load(.timeRange).duration.seconds > 0 else { throw RecorderError.writerSetup }
        }
    }
}
