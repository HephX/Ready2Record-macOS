import Foundation
import AVFoundation
#if !R2R_SELFTEST
@testable import Ready2Record
#endif

@MainActor
enum RecordingLocationChecks {
    struct Failure: Error { let message: String }
    static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message: message) }
    }
    static func expectFailure(_ work: () async throws -> Void) async throws {
        do { try await work() }
        catch is RecordingLocationError { return }
        throw Failure(message: "Expected a storage error")
    }
    static func run() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("r2r-location-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let suite = "de.ready2record.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let standard = root.appendingPathComponent("Default")
        let chosen = root.appendingPathComponent("Projekt mit Leerzeichen ü")
        try fm.createDirectory(at: chosen, withIntermediateDirectories: true)
        let location = RecordingLocation(defaults: defaults, defaultRoot: standard, override: nil)
        let original = try await location.prepareForRecording()
        let parent = try RecordingFolders.create("Kunden", parent: "", root: original.root)
        let child = try RecordingFolders.create("Müller & Söhne", parent: parent, root: original.root)
        // Reproduce switching roots after creating folders, before any audio exists.
        try await location.select(chosen)
        let targetFolder = try RecordingFolders.paths(root: chosen, folder: child)
        try require(fm.fileExists(atPath: targetFolder.notes.path), "Notes folder structure not carried to new root")
        try await location.resetToDefault()
        let oldAudio = original.audio.appendingPathComponent("old.m4a")
        try waveFixture().write(to: oldAudio)
        try "Original transcript".write(to: original.transcript(for: oldAudio), atomically: true, encoding: .utf8)
        try await location.select(chosen)
        try require(location.root == chosen && location.isCustom, "Selected root not adopted")
        try require(fm.fileExists(atPath: oldAudio.path), "Old recording moved")
        try require(!fm.fileExists(atPath: location.paths.audio.appendingPathComponent("old.m4a").path), "Old recording copied")
        print("PASS folder selection, Unicode paths and old recordings preserved")

        let reopened = RecordingLocation(defaults: defaults, defaultRoot: standard, override: nil)
        try require(reopened.root.standardizedFileURL.resolvingSymlinksInPath() == chosen.standardizedFileURL.resolvingSymlinksInPath(), "Bookmark did not survive reinitialization")
        try require(reopened.isCustom, "Custom preference lost")
        _ = try await reopened.prepareForRecording()
        #if R2R_SELFTEST
        defaults.synchronize()
        let restarted = Process()
        restarted.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        restarted.arguments = ["--restore", suite, standard.path, chosen.path]
        try restarted.run()
        restarted.waitUntilExit()
        try require(restarted.terminationStatus == 0, "Preference failed across process restart")
        #endif
        print("PASS persistent bookmark restoration")

        let token = try location.beginOperation()
        try await expectFailure { try await location.resetToDefault() }
        try await expectFailure { try await location.select(standard) }
        try require(!location.canChange, "Busy location can change")
        location.endOperation(token)
        try require(location.canChange, "Busy token leaked")
        print("PASS operation lock protects recording/setup/transcription")

        let recordingPaths = try await location.prepareForRecording()
        let audio = recordingPaths.audio.appendingPathComponent("new.m4a")
        try writeAAC(to: audio)
        let transcript = Storage.transcriptURL(for: audio)
        try require(transcript == recordingPaths.transcripts.appendingPathComponent("new.txt"), "Wrong transcript root")
        try "Chosen transcript".write(to: transcript, atomically: true, encoding: .utf8)
        let library = RecordingLibrary()
        await library.reload(in: recordingPaths)
        try require(library.items.count == 1 && library.items[0].transcript == "Chosen transcript", "Library does not use selected root")
        let listing = library.listing(folder: "", search: "new", sort: .duration)
        try require(listing.urls == [audio], "Missing item during duration loading")
        let durationFilter = RecordingFilter(days: [Calendar.current.startOfDay(for: library.items[0].date)],
                                             minimumSeconds: 1, maximumSeconds: 2)
        let pending = library.listing(folder: "", search: "new", sort: .duration, filter: durationFilter)
        try require(pending.urls.isEmpty, "Unknown duration should be hidden with active filter")
        for _ in 0..<200 where library.item(at: audio)?.duration == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let filtered = library.listing(folder: "", search: "new", sort: .duration, filter: durationFilter)
        try require(filtered.urls == [audio] && filtered.items.map(\.url) == [audio], "Duration update left a stale selection set")
        let loaded = library.listing(folder: "", search: "new", sort: .duration)
        try require(abs((loaded.items.first?.duration ?? 0) - 1) < 0.05 && loaded.urls == listing.urls, "Background duration did not reach filtered list")
        await library.reload(in: recordingPaths)
        try require(loaded === library.listing(folder: "", search: "new", sort: .duration), "Unchanged reload discarded cached list or duration")
        print("PASS asynchronous duration updates, reusable filtered items and warm reload")
        let player = PlayerModel()
        player.load(audio)
        try require(player.duration > 0 && player.errorMessage == nil, "Playback did not load from chosen folder")
        player.load(nil)
        print("PASS recording paths, transcript storage, library and playback")
        let incoming = recordingPaths.audio.appendingPathComponent("incoming.m4a")
        try waveFixture().write(to: incoming)
        try "New transcript".write(to: recordingPaths.transcript(for: incoming), atomically: true, encoding: .utf8)
        try RecordingNotes.save("New note", for: incoming)
        let nested = try RecordingFolders.move([incoming], to: child, root: chosen)[incoming]!
        try require(RecordingPaths.containing(nested).root.standardizedFileURL.path == chosen.standardizedFileURL.path, "Move used old root")
        let nestedNote = try RecordingNotes.read(for: nested)
        try require(nestedNote == "New note", "Nested note lost after root switch")
        try require(fm.fileExists(atPath: Storage.transcriptURL(for: nested).path), "Nested transcript used old root")
        let otherLibrary = RecordingLibrary()
        await otherLibrary.reload(in: original)
        otherLibrary.invalidate()
        try require(otherLibrary.folders.isEmpty && otherLibrary.items.isEmpty, "Root switch retained stale library")
        await otherLibrary.reload(in: recordingPaths)
        try require(otherLibrary.folders.contains(child) && otherLibrary.items.allSatisfy { RecordingPaths.containing($0.url).root.standardizedFileURL.path == chosen.standardizedFileURL.path }, "Reload retained previous root paths")
        print("PASS empty nested folders follow root switch and accept paired audio/transcript/note moves")

        try await location.resetToDefault()
        try require(location.root == standard && !location.isCustom, "Reset did not choose default")
        try require(defaults.dictionary(forKey: RecordingLocation.preferenceKey) == nil, "Bookmark not removed")
        try require(Storage.transcriptURL(for: audio) == transcript, "Old audio transcript redirected after switch")
        let renamed = try library.rename(library.items[0], to: "renamed")
        try require(renamed.deletingLastPathComponent().standardizedFileURL.path == recordingPaths.audio.standardizedFileURL.path, "Rename changed roots")
        try require(fm.fileExists(atPath: recordingPaths.transcripts.appendingPathComponent("renamed.txt").path), "Transcript rename lost")
        try "Keep".write(to: recordingPaths.transcripts.appendingPathComponent("taken.txt"), atomically: true, encoding: .utf8)
        try require(!recordingPaths.isFree("taken"), "Transcript collision not detected")
        try require(fm.fileExists(atPath: oldAudio.path) && fm.fileExists(atPath: renamed.path), "Reset removed files")
        print("PASS default reset and root-stable rename/transcripts with collision protection")

        try await location.select(chosen)
        try fm.removeItem(at: chosen)
        await location.refreshAvailability()
        try require(location.availabilityMessage != nil && location.isCustom, "Missing root not reported")
        try await expectFailure { _ = try await location.prepareForRecording() }
        try require(!fm.fileExists(atPath: chosen.path), "Disconnected custom root recreated")
        let failedRestore = RecordingLocation(defaults: defaults, defaultRoot: standard, override: nil)
        await failedRestore.refreshAvailability()
        try require(failedRestore.isCustom && failedRestore.availabilityMessage != nil, "Restart silently reset missing root")
        try await location.resetToDefault()
        try require(location.availabilityMessage == nil, "Reset retained error")
        print("PASS missing/deleted root and explicit recovery to default")

        let conflictRoot = root.appendingPathComponent("Conflict")
        let conflictPaths = RecordingPaths(root: conflictRoot)
        try conflictPaths.prepare(createRoot: true)
        let conflictFile = conflictPaths.transcripts.appendingPathComponent("Kunden")
        try "Preserve existing file".write(to: conflictFile, atomically: true, encoding: .utf8)
        try await expectFailure { try await location.select(conflictRoot) }
        try require(location.root == standard, "Conflict adopted incomplete destination")
        let conflictContents = try String(contentsOf: conflictFile, encoding: .utf8)
        try require(conflictContents == "Preserve existing file", "Folder transfer overwrote destination")
        try require(!fm.fileExists(atPath: conflictPaths.audio.appendingPathComponent("Kunden").path), "Conflict left partial structure")
        let linkRoot = root.appendingPathComponent("Linked")
        try fm.createDirectory(at: linkRoot, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: linkRoot.appendingPathComponent("Audio"), withDestinationURL: original.audio)
        try await expectFailure { try await location.select(linkRoot) }
        try require(location.root == standard, "Symlink destination was adopted")
        print("PASS conflicting and linked destination folders preserve original root and files")

        let invalid = root.appendingPathComponent("not-a-directory")
        try Data().write(to: invalid)
        try await expectFailure { try await location.select(invalid) }
        try require(location.root == standard && !location.isCustom, "Failed choice changed configuration")
        let readonly = root.appendingPathComponent("read-only")
        try fm.createDirectory(at: readonly, withIntermediateDirectories: false)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readonly.path)
        try await expectFailure { try await location.select(readonly) }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readonly.path)
        print("PASS non-directory and read-only selections leave previous location intact")

        defaults.set(["path": invalid.path, "bookmark": Data([1, 2, 3])], forKey: RecordingLocation.preferenceKey)
        let broken = RecordingLocation(defaults: defaults, defaultRoot: standard, override: nil)
        try require(broken.availabilityMessage != nil && broken.isCustom, "Corrupt bookmark not reported")
        try await expectFailure { _ = try await broken.prepareForRecording() }
        try await broken.resetToDefault()
        print("PASS damaged bookmark recovery")

        let legacy = RecordingPaths(root: root.appendingPathComponent("Legacy"))
        try legacy.prepare(createRoot: true)
        let legacyAudio = legacy.root.appendingPathComponent("Aufnahme 2026-10-11 10-00-00.m4a")
        try waveFixture().write(to: legacyAudio)
        try "Legacy transcript".write(to: legacyAudio.deletingPathExtension().appendingPathExtension("txt"), atomically: true, encoding: .utf8)
        FileNameMigration.run(in: legacy)
        try require(fm.fileExists(atPath: legacy.audio.appendingPathComponent("2026-10-11 10-00-00.m4a").path), "Legacy migration root wrong")
        try require(fm.fileExists(atPath: legacy.transcripts.appendingPathComponent("2026-10-11 10-00-00.txt").path), "Legacy transcript migration failed")
        print("PASS legacy migration uses explicit root")
    }

    /// Use a real M4A container for AVURLAsset duration checks.
    private static func writeAAC(to url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64000
        ])
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48000)!
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].update(repeating: 0, count: Int(buffer.frameLength))
        try file.write(from: buffer)
    }

    /// A short PCM fixture for tests that only need a file to move.
    private static func waveFixture() -> Data {
        var bytes = Data()
        func text(_ s: String) { bytes.append(contentsOf: s.utf8) }
        func u16(_ n: UInt16) { bytes.append(UInt8(n & 255)); bytes.append(UInt8(n >> 8)) }
        func u32(_ n: UInt32) { u16(UInt16(n & 65535)); u16(UInt16(n >> 16)) }
        let frames: UInt32 = 8000
        text("RIFF"); u32(36 + frames * 2); text("WAVEfmt "); u32(16)
        u16(1); u16(1); u32(8000); u32(16000); u16(2); u16(16)
        text("data"); u32(frames * 2)
        for i in 0..<Int(frames) { u16(UInt16(bitPattern: Int16(sin(Double(i) * 0.2) * 1000))) }
        return bytes
    }
}
