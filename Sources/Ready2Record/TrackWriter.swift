// Ready2Record – abgeleitet vom Aufnahmeansatz von QuickRecorder (https://github.com/lihaoyun6/QuickRecorder),
// Copyright (C) lihaoyun6, GNU AGPL v3 – siehe LICENSE.

import AVFoundation
import Foundation

/// Schreibt Audio-Sample-Buffer einer Quelle fortlaufend als AAC/M4A auf die Festplatte.
/// Writer-Zustand bleibt auf `queue`; die von außen gelesenen Werte schützt `lock`.
final class TrackWriter: @unchecked Sendable {
    enum AppendResult: Sendable {
        case appended
        case queued // Owned by the writer; callers must not retry.
        case failed(Error)
    }

    private enum State: Equatable { case open, finishing, finalizing, closed }

    let url: URL
    let queue: DispatchQueue

    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var state: State = .open
    private var finishResult: Result<Void, Error>?
    private var finishWaiters: [CheckedContinuation<Void, Error>] = []
    private let lock = NSLock()
    private var _firstPTS: CMTime?
    private var _firstAcceptedPTS: CMTime?
    private var _acceptedSampleCount: Int64 = 0
    private var _acceptedBufferCount = 0
    private var _failure: Error?
    private var _timeline = AudioTimeline()
    private var _notReadyCount = 0
    private var _droppedBufferCount = 0
    private var pending: [(buffer: CMSampleBuffer, pts: Double, duration: Double, format: String)] = []
    private var pendingBytes = 0
    private var retryScheduled = false
    private var blockedSince: ContinuousClock.Instant?
    private let readiness: (() -> Bool)?
    var onError: ((Error) -> Void)?

    struct Diagnostics: Codable {
        let timeline: AudioTimeline
        let notReadyCount: Int
        let droppedBufferCount: Int
    }
    var diagnostics: Diagnostics {
        lock.lock(); defer { lock.unlock() }
        return Diagnostics(timeline: _timeline, notReadyCount: _notReadyCount, droppedBufferCount: _droppedBufferCount)
    }

    init(url: URL, label: String, readiness: (() -> Bool)? = nil) {
        self.readiness = readiness
        self.url = url
        self.queue = DispatchQueue(label: "ready2record.writer.\(label)")
    }

    /// Zeitlicher Ursprung der geschriebenen Datei, auch wenn der erste Buffer zurückgestellt wurde.
    var firstPTS: CMTime? { lock.lock(); defer { lock.unlock() }; return _firstPTS }
    var firstAcceptedPTS: CMTime? { lock.lock(); defer { lock.unlock() }; return _firstAcceptedPTS }
    var acceptedSampleCount: Int64 { lock.lock(); defer { lock.unlock() }; return _acceptedSampleCount }
    var acceptedBufferCount: Int { lock.lock(); defer { lock.unlock() }; return _acceptedBufferCount }
    var hasAcceptedSamples: Bool { acceptedSampleCount > 0 }
    var failure: Error? { lock.lock(); defer { lock.unlock() }; return _failure }

    @discardableResult
    private func fail(_ error: Error) -> Error {
        lock.lock()
        defer { lock.unlock() }
        if _failure == nil { _failure = error }
        return _failure ?? error
    }

    /// Only on queue. Backpressured buffers are retained in order, up to 16 MiB; a stall fails after 2 seconds.
    @discardableResult
    func append(_ sb: CMSampleBuffer, sourcePTS: CMTime? = nil, sourceDuration: Double? = nil, sourceFormat: String? = nil) -> AppendResult {
        dispatchPrecondition(condition: .onQueue(queue))
        guard state == .open else { return .failed(RecorderError.writerClosed) }
        if let failure { return .failed(failure) }
        let sampleCount = CMSampleBufferGetNumSamples(sb)
        let pts = sourcePTS ?? CMSampleBufferGetPresentationTimeStamp(sb)
        guard CMSampleBufferDataIsReady(sb), sampleCount > 0 else {
            return .failed(fail(RecorderError.invalidAudioBuffer("Keine schreibbereiten Samples.")))
        }
        guard pts.isValid, pts.seconds.isFinite else {
            return .failed(fail(RecorderError.invalidAudioBuffer("Ungültiger Zeitstempel.")))
        }
        guard let fd = CMSampleBufferGetFormatDescription(sb),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee,
              asbd.mSampleRate.isFinite, asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0 else {
            return .failed(fail(RecorderError.invalidAudioBuffer("Ungültige Audioformatbeschreibung.")))
        }
        let duration = sourceDuration ?? Double(sampleCount) / asbd.mSampleRate
        let format = sourceFormat ?? "\(asbd.mSampleRate)/\(asbd.mChannelsPerFrame)/\(asbd.mFormatFlags)"
        if writer == nil {
            let channels = Int(min(max(asbd.mChannelsPerFrame, 1), 2))
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: asbd.mSampleRate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: 64_000 * channels,
            ]
            do {
                let w = try AVAssetWriter(outputURL: url, fileType: .m4a)
                let i = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: fd)
                writer = w
                input = i
                i.expectsMediaDataInRealTime = true
                guard w.canAdd(i) else { throw RecorderError.writerSetup }
                w.add(i)
                guard w.startWriting() else { throw w.error ?? RecorderError.writerSetup }
                w.startSession(atSourceTime: .zero)
                lock.lock(); _firstPTS = pts; lock.unlock()
            } catch {
                return .failed(fail(error))
            }
        }
        guard let writer, input != nil, writer.status == .writing else {
            return .failed(fail(writer?.error ?? RecorderError.writerSetup))
        }
        let bytes = Self.byteCount(sb)
        if pendingBytes + bytes > 16 * 1024 * 1024 || pending.count >= 2048 {
            lock.lock(); _droppedBufferCount += 1; lock.unlock()
            let error = fail(RecorderError.invalidAudioBuffer("Audiodaten konnten nicht rechtzeitig gespeichert werden. Die Einzelspuren bleiben erhalten."))
            onError?(error)
            return .failed(error)
        }
        pending.append((sb, pts.seconds, duration, format))
        pendingBytes += bytes
        drain()
        if let failure { return .failed(failure) }
        return pending.isEmpty ? .appended : .queued
    }

    private static func byteCount(_ buffer: CMSampleBuffer) -> Int {
        CMSampleBufferGetDataBuffer(buffer).map { CMBlockBufferGetDataLength($0) } ?? CMSampleBufferGetTotalSampleSize(buffer)
    }

    private func drain() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let writer, let input else { return }
        while !pending.isEmpty, failure == nil {
            guard writer.status == .writing else {
                fail(writer.error ?? RecorderError.writerSetup)
                break
            }
            guard (readiness?() ?? true), input.isReadyForMoreMediaData else {
                lock.lock(); _notReadyCount += 1; lock.unlock()
                let now = ContinuousClock.now
                blockedSince = blockedSince ?? now
                if let since = blockedSince, now - since > .seconds(2) {
                    fail(RecorderError.invalidAudioBuffer("Das Speichern der Audiospur ist blockiert. Die Einzelspuren bleiben erhalten."))
                    break
                }
                scheduleRetry()
                return
            }
            blockedSince = nil
            let item = pending[0]
            let frames = CMSampleBufferGetNumSamples(item.buffer)
            guard let fd = CMSampleBufferGetFormatDescription(item.buffer),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee else {
                fail(RecorderError.writerSetup); break
            }
            do {
                var timeline = diagnostics.timeline
                let filePTS = CMTime(seconds: timeline.pcmDuration, preferredTimescale: 1_000_000_000)
                try timeline.append(pts: item.pts, frames: frames, rate: asbd.mSampleRate,
                                    sourceDuration: item.duration, format: item.format)
                var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(asbd.mSampleRate)),
                                                presentationTimeStamp: filePTS, decodeTimeStamp: .invalid)
                var encoded: CMSampleBuffer?
                let status = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault,
                    sampleBuffer: item.buffer, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                    sampleBufferOut: &encoded)
                guard status == noErr, let encoded else { throw RecorderError.writerSetup }
                guard input.append(encoded) else { throw writer.error ?? RecorderError.writerSetup }
                lock.lock()
                _timeline = timeline
                if _firstAcceptedPTS == nil { _firstAcceptedPTS = CMTime(seconds: item.pts, preferredTimescale: 1_000_000_000) }
                _acceptedSampleCount += Int64(frames)
                _acceptedBufferCount += 1
                lock.unlock()
                pendingBytes -= Self.byteCount(item.buffer)
                pending.removeFirst()
            } catch { fail(error); break }
        }
        if let failure {
            lock.lock(); _droppedBufferCount += pending.count; lock.unlock()
            pending.removeAll(); pendingBytes = 0
            onError?(failure)
        }
        if state == .finishing { beginFinishing() }
    }

    private func scheduleRetry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(10)) {
            self.retryScheduled = false
            guard self.state == .open || self.state == .finishing else { return }
            self.drain()
        }
    }

    /// Reiht den Abschluss hinter bereits gelieferte Buffer ein. Wiederholte Aufrufe sind sicher.
    /// Eine verwertbare Spur wird auch bei einem zuvor gemeldeten Fehler fertiggeschrieben;
    /// der Fehler bleibt dabei das Ergebnis. Leere oder gescheiterte Writer werden beendet.
    func finish() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async {
                if let result = self.finishResult {
                    cont.resume(with: result)
                    return
                }
                self.finishWaiters.append(cont)
                guard self.state == .open else { return }
                self.state = .finishing
                if self.pending.isEmpty { self.beginFinishing() }
                else { self.drain() }
            }
        }
    }

    private func beginFinishing() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard state == .finishing else { return }
        state = .finalizing
        guard let writer, let input, hasAcceptedSamples else {
            cancelUnfinishedWriter()
            completeFinishing(.failure(failure ?? RecorderError.noAudioReceived))
            return
        }
        guard writer.status == .writing else {
            let error = failure ?? writer.error ?? RecorderError.writerSetup
            cancelUnfinishedWriter()
            completeFinishing(.failure(error))
            return
        }
        input.markAsFinished()
        writer.finishWriting {
            self.queue.async {
                if writer.status == .completed {
                    if let error = self.failure { self.completeFinishing(.failure(error)) }
                    else { self.completeFinishing(.success(())) }
                } else {
                    let error = self.failure ?? writer.error ?? RecorderError.writerSetup
                    self.cancelUnfinishedWriter()
                    self.completeFinishing(.failure(error))
                }
            }
        }
    }

    private func cancelUnfinishedWriter() {
        if let writer, writer.status == .unknown || writer.status == .writing {
            writer.cancelWriting()
        }
    }

    private func completeFinishing(_ result: Result<Void, Error>) {
        dispatchPrecondition(condition: .onQueue(queue))
        if case .failure(let error) = result { fail(error) }
        writer = nil
        input = nil
        state = .closed
        finishResult = result
        let waiters = finishWaiters
        finishWaiters.removeAll()
        for waiter in waiters { waiter.resume(with: result) }
    }
}
