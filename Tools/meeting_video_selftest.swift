import AVFoundation
import AppKit
import ScreenCaptureKit

@main struct MeetingVideoSelfTest {
    static func main() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        for (app, title, expected) in [
            ("com.microsoft.teams2", "Besprechung mit Maria | Microsoft Teams", true),
            ("com.apple.Safari", "Meet – abc-defg-hij", true),
            ("com.google.Chrome", "Project | Meeting | Microsoft Teams - Google Chrome", true),
            ("com.microsoft.teams2", "Chat | Meeting | Microsoft Teams", false),
            ("com.microsoft.edgemac", "Calendar | Microsoft Teams", false),
            ("com.microsoft.teams2", "Microsoft Teams", false),
            ("com.apple.Safari", "Google Meet", false),
            ("com.apple.Notes", "Meet – abc-defg-hij", false)
        ] {
            precondition(MeetingWindowMatcher.matches(bundleID: app, title: title) == expected, title)
        }

        let audioURL = directory.appendingPathComponent("speech.m4a")
        try writeTone(to: audioURL)
        for (index, offset) in [0.25, -0.25].enumerated() {
            let video = MeetingVideoTrack(url: directory.appendingPathComponent("window-\(index).mp4"))
            var pixel: CVPixelBuffer?
            let status = CVPixelBufferCreate(nil, 160, 90, kCVPixelFormatType_32BGRA,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixel)
            precondition(status == kCVReturnSuccess)
            let start = CMTime(seconds: 100 + offset, preferredTimescale: 600)
            // One frame for the entire meeting: the last frame must survive to stop time.
            try video.queue.sync { try video.append(pixel!, at: start) }
            try await video.finish(at: start + CMTime(seconds: 2, preferredTimescale: 600))
            let output = directory.appendingPathComponent("meeting-\(index).mp4")
            try await video.combine(with: audioURL, audioStart: 100, to: output)
            let asset = AVURLAsset(url: output)
            for (type, expectedStart) in [(AVMediaType.video, max(0, offset)), (.audio, max(0, -offset))] {
                let tracks = try await asset.loadTracks(withMediaType: type)
                precondition(tracks.count == 1)
                let reader = try AVAssetReader(asset: asset)
                let samples = AVAssetReaderTrackOutput(track: tracks[0], outputSettings: nil)
                reader.add(samples)
                precondition(reader.startReading())
                var packet = samples.copyNextSampleBuffer()
                while packet?.numSamples == 0 { packet = samples.copyNextSampleBuffer() }
                precondition(packet != nil, "No media samples")
                // Packet PTS is track-local. Empty MP4 edits carry the offset on the movie timeline.
                let media = try await tracks[0].load(.segments).filter { !$0.isEmpty }
                guard let start = media.first?.timeMapping.target.start.seconds,
                      let end = media.last?.timeMapping.target.end.seconds else { preconditionFailure("No media edits") }
                precondition(abs(start - expectedStart) < 0.06, "\(type) starts at \(start), expected \(expectedStart)")
                precondition(abs(end - expectedStart - 2) < 0.06, "\(type) ends at \(end), expected \(expectedStart + 2)")
            }
        }
        try await checkShortRecordings(in: directory, audio: audioURL)
        if CommandLine.arguments.contains("--window") { try await checkWindowClose(in: directory) }
        print("PASS Teams/Meet window matching, static H.264 frames, AAC, MP4 playback tracks and both A/V offsets")
    }

    static func checkShortRecordings(in directory: URL, audio: URL) async throws {
        let suite = "Ready2Record.short-recordings-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let off = ShortRecordingPolicy(defaults: defaults)
        precondition(!off.enabled && off.seconds == 15)
        defaults.set(true, forKey: ShortRecordingPolicy.enabledKey)
        let policy = ShortRecordingPolicy(defaults: defaults)
        precondition(policy.shouldTrash(duration: 14.999) && !policy.shouldTrash(duration: 15))
        for duration in [0, -1, .nan, .infinity, 15.01, 300.0] {
            precondition(!policy.shouldTrash(duration: duration))
        }
        defaults.set(300, forKey: ShortRecordingPolicy.secondsKey)
        let maximum = ShortRecordingPolicy(defaults: UserDefaults(suiteName: suite)!)
        precondition(maximum.shouldTrash(duration: 299.99) && !maximum.shouldTrash(duration: 300))
        defaults.set(301, forKey: ShortRecordingPolicy.secondsKey)
        precondition(ShortRecordingPolicy(defaults: defaults).seconds == 15)
        defaults.set(false, forKey: ShortRecordingPolicy.enabledKey)
        precondition(!ShortRecordingPolicy(defaults: defaults).shouldTrash(duration: 1))
        precondition(policy.enabled && policy.seconds == 15 && !off.shouldTrash(duration: 1))

        let fm = FileManager.default
        let library = directory.appendingPathComponent("Audio")
        let trash = directory.appendingPathComponent("FakeTrash")
        for folder in [library, trash] { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
        let existing = library.appendingPathComponent("Existing.m4a")
        try fm.copyItem(at: audio, to: existing)
        let kept = library.appendingPathComponent("Kept.m4a")
        let copy = directory.appendingPathComponent("mix.m4a")
        try fm.copyItem(at: audio, to: copy)
        let saved = try await off.finish(export: copy, destination: kept) { _ in fatalError("Disabled setting trashed a file") }
        precondition(saved == .saved(kept) && fm.fileExists(atPath: kept.path))
        for file in [audio, directory.appendingPathComponent("meeting-0.mp4")] {
            let name = "Test 2026-12-14." + file.pathExtension
            let final = library.appendingPathComponent(name)
            let moved = trash.appendingPathComponent(name)
            let outcome = try await policy.finish(export: file, destination: final) { url in
                precondition(url.lastPathComponent == name && !fm.fileExists(atPath: final.path))
                try fm.moveItem(at: url, to: moved)
                return moved
            }
            precondition(outcome == .trashed && fm.fileExists(atPath: moved.path) && !fm.fileExists(atPath: final.path))
        }
        let fallback = library.appendingPathComponent("Fallback.mp4")
        let result = try await policy.finish(export: directory.appendingPathComponent("meeting-1.mp4"), destination: fallback) { _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        guard case .saved(let url, .some) = result, url == fallback, fm.fileExists(atPath: fallback.path) else {
            fatalError("Unavailable Trash lost short video or omitted warning")
        }
        let unreadable = library.appendingPathComponent("Unknown.m4a")
        try Data("invalid audio".utf8).write(to: copy)
        let unknown = try await policy.finish(export: copy, destination: unreadable) { _ in fatalError("Trashed unknown duration") }
        guard case .saved(_, .some) = unknown, fm.fileExists(atPath: unreadable.path) else { fatalError("Unknown duration lost") }
        precondition(fm.fileExists(atPath: existing.path))
        print("PASS opt-in, persistence, strict 15/300-second boundaries, M4A and MP4, existing files, unknown duration and Trash failure")
    }

    /// Optional live regression: only this process's colored fixture is eligible for capture.
    @MainActor static func checkWindowClose(in directory: URL) async throws {
        guard CGPreflightScreenCaptureAccess() else { throw RecorderError.screenCaptureDenied }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        var window: NSWindow? = NSWindow(contentRect: NSRect(x: 50, y: 50, width: 400, height: 300),
                                         styleMask: [.titled], backing: .buffered, defer: false)
        window?.isReleasedWhenClosed = false
        window?.backgroundColor = .blue
        window?.orderFrontRegardless()
        defer { window?.orderOut(nil) }
        try await Task.sleep(nanoseconds: 400_000_000)
        let list = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let target = list.windows.first(where: {
            Int($0.windowID) == window?.windowNumber && $0.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier
        }) else { throw RecorderError.noMeetingWindow }
        let audio = TrackWriter(url: directory.appendingPathComponent("app-audio.m4a"), label: "silent-fixture")
        var closed = false
        var failure: Error?
        let capture = MeetingCapture(target: MeetingWindow(window: target), directory: directory, audio: audio, ended: {
            Task { @MainActor in closed = true }
        }, failed: { error in Task { @MainActor in failure = error } })
        try await capture.start()
        try await Task.sleep(nanoseconds: 1_200_000_000)
        window?.backgroundColor = .green
        try await Task.sleep(nanoseconds: 700_000_000)
        window?.close()
        window = nil
        for _ in 0..<40 {
            if closed || failure != nil { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let detectedClose = closed
        await capture.stop()
        try await capture.video.finish(at: CMClockGetTime(CMClockGetHostTimeClock()))
        try? await audio.finish()
        if let failure { throw failure }
        precondition(detectedClose, "Closing the test window did not end capture")
        let duration = try await AVURLAsset(url: capture.video.url).load(.duration).seconds
        precondition(duration > 1 && duration < 10)
        print("PASS live capture and close of the synthetic window")
    }

    static func writeTone(to url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64000
        ])
        let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 96000)!
        pcm.frameLength = pcm.frameCapacity
        for i in 0..<Int(pcm.frameLength) {
            pcm.floatChannelData![0][i] = Float(0.1 * sin(Double(i) * 2 * .pi * 440 / 48000))
        }
        try file.write(from: pcm)
    }
}
