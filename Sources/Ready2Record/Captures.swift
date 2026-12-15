// Ready2Record – abgeleitet vom Aufnahmeansatz von QuickRecorder (https://github.com/lihaoyun6/QuickRecorder),
// Copyright (C) lihaoyun6, GNU AGPL v3 – siehe LICENSE.

import AVFoundation
import CoreAudio
import CoreMedia

/// Systemaudio über einen Core-Audio-Process-Tap (macOS 14.2+), ohne Bildschirmaufnahme.
/// Der Tap ist „unmuted“: Die normale Wiedergabe (auch über Kopfhörer) läuft weiter.
final class SystemAudioCapture {
    struct Diagnostics {
        var callbackCount = 0
        var callbackWithHostTime = 0
        var nonZeroBufferCount = 0
        var invalidBufferCount = 0
        var sampleBufferCreateCount = 0
        var sampleBufferReadyCount = 0
        var appendSuccessCount = 0
        var appendRejectedCount = 0
        var lastReason: String?
    }

    private let writer: TrackWriter
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let diagnosticsLock = NSLock()
    private var diagnostics = Diagnostics()
    private var isStopping = false // Protected by diagnosticsLock.
    private var captureFailure: Error? // Protected by diagnosticsLock.
    // Accessed only on writer.queue, where the IO block is delivered.
    private var reportedFailure = false
    var onError: ((Error) -> Void)?

    init(writer: TrackWriter) { self.writer = writer }

    var failure: Error? {
        diagnosticsLock.lock()
        defer { diagnosticsLock.unlock() }
        return captureFailure
    }

    func diagnosticsSummary() -> String {
        diagnosticsLock.lock()
        let snapshot = diagnostics
        diagnosticsLock.unlock()
        let reason = snapshot.lastReason ?? "ok"
        return "sys-audio callbacks=\(snapshot.callbackCount), hostTime=\(snapshot.callbackWithHostTime), nonEmptyCallbacks=\(snapshot.nonZeroBufferCount), invalidBuffers=\(snapshot.invalidBufferCount), sampleBuffers=\(snapshot.sampleBufferCreateCount), ready=\(snapshot.sampleBufferReadyCount), appended=\(snapshot.appendSuccessCount), notReady=\(writer.diagnostics.notReadyCount), rejected=\(snapshot.appendRejectedCount), lastReason=\(reason)"
    }

    private func updateDiagnostics(_ update: (inout Diagnostics) -> Void) {
        diagnosticsLock.lock()
        update(&diagnostics)
        diagnosticsLock.unlock()
    }

    func start() async throws {
        do { try startSync() } catch { teardown(); throw error }
    }

    func stop() async { teardown() }

    private func startSync() throws {
        let tap = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        tap.uuid = UUID()
        tap.isPrivate = true
        tap.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(tap, &tapID), "Process-Tap")

        var format = AudioStreamBasicDescription()
        try read(tapID, kAudioTapPropertyFormat, &format)
        var fmtDesc: CMAudioFormatDescription?
        try check(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &format, layoutSize: 0, layout: nil,
                                                magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                                formatDescriptionOut: &fmtDesc), "CMAudioFormatDescriptionCreate")
        guard let fmtDesc else { throw RecorderError.systemAudioFailed("Audioformat") }

        var outDevice = AudioObjectID(kAudioObjectUnknown)
        try read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, &outDevice)
        var uidRef: Unmanaged<CFString>?
        try read(outDevice, kAudioDevicePropertyDeviceUID, &uidRef)
        guard let outputUID = uidRef?.takeRetainedValue() as String? else {
            throw RecorderError.systemAudioFailed("Ausgabegerät")
        }

        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Ready2Record Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: tap.uuid.uuidString,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregateID), "Aggregate Device")

        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, writer.queue) { [weak self] _, inData, inTime, _, _ in
            self?.process(inData, at: inTime.pointee, formatDescription: fmtDesc)
        }, "IO-Proc")
        try check(AudioDeviceStart(aggregateID, procID), "Start")
    }

    /// The borrowed AudioBufferList and its PCM data remain inside this callback.
    /// Core Media copies the data synchronously before the sample buffer reaches the writer.
    private func process(_ audioList: UnsafePointer<AudioBufferList>, at time: AudioTimeStamp,
                         formatDescription: CMAudioFormatDescription) {
        diagnosticsLock.lock()
        diagnostics.callbackCount += 1
        let shouldProcess = !isStopping
        diagnosticsLock.unlock()
        guard shouldProcess else { return }
        guard !reportedFailure else { return }
        guard time.mFlags.contains(.hostTimeValid) else {
            updateDiagnostics { $0.lastReason = "hostTime invalid" }
            return
        }
        updateDiagnostics { $0.callbackWithHostTime += 1 }

        // This view accounts for AudioBufferList's header and variable-length mBuffers.
        // It is read-only here: neither the list nor the callback's data is ours to free.
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioList))
        guard buffers.contains(where: { $0.mDataByteSize > 0 }) else {
            // No frames can occur while the device is idle. Zero-valued PCM *with*
            // frames, on the other hand, is valid audio and is written normally.
            updateDiagnostics { $0.lastReason = "no PCM bytes (idle callback)" }
            return
        }
        updateDiagnostics { $0.nonZeroBufferCount += 1 }

        do {
            let sampleBuffer = try AudioSampleBufferConversion.create(
                from: audioList,
                formatDescription: formatDescription,
                presentationTimeStamp: CMClockMakeHostTimeFromSystemUnits(time.mHostTime)
            )
            updateDiagnostics {
                $0.sampleBufferCreateCount += 1
                $0.sampleBufferReadyCount += 1
            }
            switch writer.append(sampleBuffer) {
            case .appended, .queued:
                updateDiagnostics {
                    $0.appendSuccessCount += 1
                    $0.lastReason = nil
                }
            case .failed(let error):
                updateDiagnostics {
                    $0.appendRejectedCount += 1
                    $0.lastReason = error.localizedDescription
                }
                reportFailure(error, audioList: audioList, formatDescription: formatDescription)
            }
        } catch {
            updateDiagnostics {
                $0.invalidBufferCount += 1
                $0.lastReason = error.localizedDescription
            }
            reportFailure(error, audioList: audioList, formatDescription: formatDescription)
        }
    }

    private func reportFailure(_ error: Error, audioList: UnsafePointer<AudioBufferList>,
                               formatDescription: CMAudioFormatDescription) {
        guard !reportedFailure else { return }
        reportedFailure = true
        diagnosticsLock.lock()
        captureFailure = error
        diagnosticsLock.unlock()
        print("R2R system audio failure: \(error.localizedDescription)")
        if let format = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)?.pointee {
            print("R2R tap format: formatID=\(format.mFormatID), sampleRate=\(format.mSampleRate), flags=\(format.mFormatFlags), channels=\(format.mChannelsPerFrame), bitsPerChannel=\(format.mBitsPerChannel), bytesPerFrame=\(format.mBytesPerFrame), bytesPerPacket=\(format.mBytesPerPacket), framesPerPacket=\(format.mFramesPerPacket)")
        }
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioList))
        for (index, buffer) in buffers.enumerated() {
            print("R2R tap buffer \(index): channels=\(buffer.mNumberChannels), bytes=\(buffer.mDataByteSize), hasData=\(buffer.mData != nil)")
        }
        // Recorder schedules its response on MainActor. Never stop/destroy the
        // AudioDevice synchronously from its own IO callback queue.
        onError?(error)
    }

    private func teardown() {
        diagnosticsLock.lock()
        isStopping = true
        diagnosticsLock.unlock()
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    private func check(_ status: OSStatus, _ what: String) throws {
        guard status == noErr else { throw RecorderError.systemAudioFailed("\(what) (Fehler \(status))") }
    }

    private func read<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) throws {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        try check(AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &value), "Eigenschaft lesen")
    }
}

/// Mikrofon (Standard-Eingabegerät) über AVCaptureSession.
final class MicCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let writer: TrackWriter
    private var session: AVCaptureSession?
    private var output: AVCaptureAudioDataOutput?
    private var observer: NSObjectProtocol?
    private let errorLock = NSLock()
    private var reportedFailure = false
    private var acceptingBuffers = false
    private var captureFailure: Error?
    private lazy var normalizer = MicFormatNormalizer(log: { Self.debugLog($0) })
    var onError: ((Error) -> Void)?

    init(writer: TrackWriter) { self.writer = writer }

    var failure: Error? {
        errorLock.lock()
        defer { errorLock.unlock() }
        return captureFailure
    }

    func start() throws {
        guard let device = AVCaptureDevice.default(for: .audio) else { throw RecorderError.noMicrophone }
        Self.debugLog("R2R MIC START device=\(device.localizedName) uniqueID=\(device.uniqueID) modelID=\(device.modelID)")
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else { throw RecorderError.noMicrophone }
        session.addInput(input)
        session.addOutput(output)
        errorLock.lock(); acceptingBuffers = true; errorLock.unlock()
        output.setSampleBufferDelegate(self, queue: writer.queue)
        observer = NotificationCenter.default.addObserver(
            forName: .AVCaptureSessionRuntimeError, object: session, queue: nil
        ) { [weak self] note in
            let err = note.userInfo?[AVCaptureSessionErrorKey] as? Error ?? RecorderError.microphoneLost
            Self.debugError("R2R MIC SESSION ERROR", error: err)
            if let userInfo = note.userInfo {
                Self.debugLog("R2R MIC SESSION ERROR notificationUserInfo=\(userInfo)")
            }
            self?.reportFailure(err)
        }
        self.session = session
        self.output = output
        session.startRunning()
        if !session.isRunning { stop(); throw RecorderError.noMicrophone }
    }

    func stop() {
        errorLock.lock(); acceptingBuffers = false; errorLock.unlock()
        if let o = observer { NotificationCenter.default.removeObserver(o); observer = nil }
        output?.setSampleBufferDelegate(nil, queue: nil)
        output = nil
        session?.stopRunning()
        errorLock.lock(); session = nil; errorLock.unlock()
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        errorLock.lock()
        let shouldProcess = acceptingBuffers
        let captureSession = session
        errorLock.unlock()
        guard shouldProcess else { return }

        do {
            // Das Mikrofonformat kann sich zur Laufzeit ändern; der Writer sieht immer 48 kHz/Mono/Float32.
            guard let normalized = try normalizer.normalize(sampleBuffer) else { return }
            guard let clock = captureSession?.synchronizationClock,
                  let fd = CMSampleBufferGetFormatDescription(sampleBuffer),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee else {
                throw RecorderError.invalidAudioBuffer("Die Mikrofon-Zeitbasis ist nicht verfügbar.")
            }
            // AVCapture timestamps belong to its synchronization clock, not necessarily the host clock.
            let sourcePTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let sourceEnd = CMTimeAdd(sourcePTS, CMTime(seconds: Double(CMSampleBufferGetNumSamples(sampleBuffer)) / asbd.mSampleRate,
                                                       preferredTimescale: 1_000_000_000))
            let hostPTS = CMSyncConvertTime(sourcePTS, from: clock, to: CMClockGetHostTimeClock())
            let hostEnd = CMSyncConvertTime(sourceEnd, from: clock, to: CMClockGetHostTimeClock())
            let format = "\(asbd.mSampleRate)/\(asbd.mChannelsPerFrame)/\(asbd.mFormatFlags)"
            if case .failed(let error) = writer.append(normalized, sourcePTS: hostPTS,
                sourceDuration: CMTimeSubtract(hostEnd, hostPTS).seconds, sourceFormat: format) {
                Self.debugError("R2R MIC WRITER ERROR", error: error)
                reportFailure(error)
            }
        } catch {
            Self.debugError("R2R MIC CONVERSION ERROR", error: error)
            reportFailure(error)
        }
    }

    private func reportFailure(_ error: Error) {
        errorLock.lock()
        let shouldReport = acceptingBuffers && !reportedFailure
        if shouldReport {
            reportedFailure = true
            captureFailure = error
        }
        errorLock.unlock()
        if shouldReport {
            Self.debugError("R2R MIC FAILURE", error: error)
            onError?(error)
        }
    }

    private static func debugError(_ prefix: String, error: Error) {
        let nsError = error as NSError
        debugLog("\(prefix) domain=\(nsError.domain) code=\(nsError.code) description=\(nsError.localizedDescription)")
        debugLog("\(prefix) userInfo=\(nsError.userInfo)")

        var current = nsError
        var depth = 0
        while let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError, depth < 8 {
            depth += 1
            debugLog("\(prefix) underlying[\(depth)] domain=\(underlying.domain) code=\(underlying.code) description=\(underlying.localizedDescription) userInfo=\(underlying.userInfo)")
            current = underlying
        }
    }

    private static func debugLog(_ message: String) {
        let line = message + "\n"
        if let data = line.data(using: .utf8) {
            FileHandle.standardError.write(data)
        }
    }
}
