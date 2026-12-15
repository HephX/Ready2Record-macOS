import Foundation

@main struct RecordingNotesSelfTest {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("r2r-notes-" + UUID().uuidString)
        let base = RecordingPaths(root: root)
        try base.prepare(createRoot: true)
        defer { try? fm.removeItem(at: root) }
        func require(_ value: Bool, _ message: String) throws {
            if !value { throw NSError(domain: message, code: 1) }
        }
        func fixture(_ name: String, folder: String = "") throws -> URL {
            let paths = RecordingPaths(root: root, folder: folder)
            let audio = paths.audio.appendingPathComponent(name + ".m4a")
            try Data("audio".utf8).write(to: audio)
            try "transcript".write(to: paths.transcript(for: audio), atomically: true, encoding: .utf8)
            return audio
        }
        let folder = try RecordingFolders.create("Kunden", parent: "", root: root)
        let child = try RecordingFolders.create("Müller & Söhne", parent: folder, root: root)
        let audio = try fixture("Gespräch")
        try require(try RecordingNotes.read(for: audio) == "", "Legacy library without notes")
        let value = "Rückruf vereinbaren 📝\nZweite Zeile"
        try RecordingNotes.save(value, for: audio, expected: "")
        try require(try RecordingNotes.read(for: audio) == value, "Unicode note round trip")
        do {
            try RecordingNotes.save("stale editor", for: audio, expected: "")
            throw NSError(domain: "Stale editor overwrote note", code: 1)
        } catch let error as NSError { try require(error.domain == "RecordingNotes", "Wrong conflict error") }
        let suite = "Ready2Record.inline-note-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let location = RecordingLocation(defaults: defaults, defaultRoot: root, override: root)
        let editor = TranscriptEditor(location: location)
        let nested = RecordingPaths(root: root, folder: child)
        let video = nested.audio.appendingPathComponent("Besprechung.mp4")
        try Data("video".utf8).write(to: video)
        let target = nested.transcript(for: video)
        await editor.open(video, allowCreation: true)
        try require(editor.audio == video && editor.isCreating && editor.text.isEmpty, "Missing transcript must open blank")
        try require(!TranscriptEditor.hasUnsavedChanges && location.isMutatingFiles, "New editor must hold exclusive lock")
        editor.text = "  \n"
        await editor.save()
        try require(!editor.canSave && !fm.fileExists(atPath: target.path), "Empty insert wrote a file")
        editor.text = "Draft"
        try require(TranscriptEditor.hasUnsavedChanges, "New transcript must protect unsaved text")
        editor.close()
        try require(location.activeOperations == 0 && !fm.fileExists(atPath: target.path), "Cancel created transcript")
        await editor.open(video, allowCreation: true)
        editor.text = "Vortrag 🎤\n\nFragen zu Größe und Qualität"
        await editor.save()
        try require(try String(contentsOf: target, encoding: .utf8) == editor.text, "New transcript lost formatting or folder")
        try require(editor.audio == nil && location.activeOperations == 0, "New transcript did not unlock")
        await editor.open(video, allowCreation: true)
        try require(!editor.isCreating && editor.text.contains("Vortrag"), "A stale library hid an existing transcript")
        editor.close()
        let missing = base.audio.appendingPathComponent("Extern.m4a")
        try Data().write(to: missing)
        let external = base.transcript(for: missing)
        await editor.open(missing, allowCreation: true)
        editor.text = "My draft"
        try "Other editor".write(to: external, atomically: true, encoding: .utf8)
        await editor.save()
        try require(editor.error != nil && editor.text == "My draft" && location.isMutatingFiles, "Create conflict lost draft")
        try require(try String(contentsOf: external, encoding: .utf8) == "Other editor", "Create overwrote an external file")
        editor.close()
        try " \n".write(to: external, atomically: true, encoding: .utf8)
        await editor.open(missing, allowCreation: true)
        try require(editor.isCreating && !editor.canSave, "Blank sidecar should allow insertion")
        editor.text = "Pasted text"
        await editor.save()
        try require(try RecordingTranscript.read(for: missing) == "Pasted text", "Did not fill blank sidecar")
        try fm.removeItem(at: external)
        try fm.createSymbolicLink(at: external, withDestinationURL: target)
        await editor.open(missing, allowCreation: true)
        try require(editor.audio == nil && editor.error != nil && location.activeOperations == 0, "Insert accepted a symlink")
        try fm.removeItem(at: external)
        await editor.open(missing, allowCreation: true)
        try require(editor.audio == missing && editor.isCreating, "Insert did not reopen after removing symlink")
        editor.text = "Keep this"
        try fm.removeItem(at: missing)
        await editor.save()
        try require(editor.error != nil && !fm.fileExists(atPath: external.path), "Created orphan transcript")
        editor.close()
        await editor.open(audio)
        try require(editor.text == "transcript" && location.activeOperations == 1, "Transcript editor must load and lock")
        editor.text = "Korrigiert äöü\nZweite Zeile"
        try require(TranscriptEditor.hasUnsavedChanges, "Transcript quit protection")
        await editor.save()
        try require(try RecordingTranscript.read(for: audio) == editor.text, "Transcript save round trip")
        try require(location.activeOperations == 0 && !TranscriptEditor.hasUnsavedChanges, "Transcript save unlock")
        await editor.open(audio)
        editor.text = "Discard this"
        editor.close()
        try require(try RecordingTranscript.read(for: audio) != "Discard this", "Cancel modified transcript")
        await editor.open(audio)
        editor.text = "Keep draft"
        try "External change".write(to: base.transcript(for: audio), atomically: true, encoding: .utf8)
        await editor.save()
        try require(editor.error != nil && editor.text == "Keep draft" && location.activeOperations == 1, "Conflict lost draft or lock")
        editor.close()
        try "transcript".write(to: base.transcript(for: audio), atomically: true, encoding: .utf8)
        let draft = RecordingNoteDraft(audio: audio, location: location)
        await draft.reload()
        draft.edit("Inline draft")
        try require(draft.dirty && location.activeOperations == 1, "Dirty note must lock file mutations")
        await draft.reload()
        try require(draft.text == "Inline draft", "Reload lost unsaved draft")
        await draft.save()
        try require(!draft.dirty && location.activeOperations == 0, "Save must release edit lock")
        try require(try RecordingNotes.read(for: audio) == "Inline draft", "Inline save not persisted")
        draft.edit("Conflicting draft")
        try RecordingNotes.save("External change", for: audio)
        await draft.save()
        try require(draft.dirty && draft.error != nil && draft.text == "Conflicting draft", "Failed save lost draft")
        draft.discard()
        try require(location.activeOperations == 0, "Discard must release edit lock")
        try RecordingNotes.save(value, for: audio)

        let moved = try RecordingFolders.move([audio], to: child, root: root)[audio]!
        try require(try RecordingNotes.read(for: moved) == value, "Note did not move")
        try require(!fm.fileExists(atPath: base.note(for: audio).path), "Old note left behind")
        let library = RecordingLibrary()
        let renamed = try library.rename(RecordingItem(url: moved, date: Date(), transcript: "transcript"), to: "Neuer Name")
        try require(try RecordingNotes.read(for: renamed) == value, "Note did not rename")
        let newFolder = try RecordingFolders.rename(folder, to: "Projekte", root: root)
        let paths = RecordingPaths(root: root, folder: newFolder + "/Müller & Söhne")
        let current = paths.audio.appendingPathComponent(renamed.lastPathComponent)
        try require(try RecordingNotes.read(for: current) == value, "Folder rename lost notes")

        let collision = try fixture("Collision")
        try "orphan".write(to: paths.note(for: collision), atomically: true, encoding: .utf8)
        do {
            _ = try RecordingFolders.move([collision], to: paths.folder, root: root)
            throw NSError(domain: "Orphan note overwritten", code: 1)
        } catch RecordingFolderError.conflict { }
        try require(!paths.isFree("Collision"), "Name allocator ignored orphan note")

        let rollback = try fixture("Rollback")
        try RecordingNotes.save("keep", for: rollback)
        do {
            _ = try RecordingFolders.move([rollback], to: paths.folder, root: root) { from, to in
                if from == base.note(for: rollback) { throw CocoaError(.fileWriteNoPermission) }
                try fm.moveItem(at: from, to: to)
            }
            throw NSError(domain: "Failure ignored", code: 1)
        } catch let error as CocoaError { try require(error.code == .fileWriteNoPermission, "Wrong rollback error") }
        try require(fm.fileExists(atPath: rollback.path) && fm.fileExists(atPath: base.transcript(for: rollback).path), "Audio/transcript rollback")
        try require(try RecordingNotes.read(for: rollback) == "keep", "Note rollback")
        do {
            _ = try RecordingFolders.rename(newFolder, to: "Failed", root: root) { from, to in
                if from == RecordingPaths(root: root, folder: newFolder).notes { throw CocoaError(.fileWriteNoPermission) }
                try fm.moveItem(at: from, to: to)
            }
            throw NSError(domain: "Folder failure ignored", code: 1)
        } catch let error as CocoaError { try require(error.code == .fileWriteNoPermission, "Wrong folder rollback error") }
        try require(try RecordingNotes.read(for: current) == value, "Folder rollback pairing")

        let trash = root.appendingPathComponent("trash")
        try fm.createDirectory(at: trash, withIntermediateDirectories: false)
        func trashItem(_ url: URL) throws -> URL {
            let target = trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try fm.moveItem(at: url, to: target)
            return target
        }
        let failed = RecordingTrash.remove([rollback]) { url in
            if url == rollback { throw CocoaError(.fileWriteNoPermission) }
            return try trashItem(url)
        }
        try require(failed.removed.isEmpty && failed.failures.count == 1, "Trash failure reporting")
        try require(try RecordingNotes.read(for: rollback) == "keep", "Trash must restore both sidecars")
        let removed = RecordingTrash.remove([rollback], trash: trashItem)
        try require(removed.removed == [rollback] && !fm.fileExists(atPath: base.note(for: rollback).path), "Trash left note behind")
        do {
            try RecordingFolders.trash(newFolder, root: root) { url in
                if url == RecordingPaths(root: root, folder: newFolder).audio { throw CocoaError(.fileWriteNoPermission) }
                return try trashItem(url)
            }
            throw NSError(domain: "Folder trash failure ignored", code: 1)
        } catch let error as CocoaError { try require(error.code == .fileWriteNoPermission, "Wrong trash rollback error") }
        try require(try RecordingNotes.read(for: current) == value, "Folder trash rollback lost notes")
        try RecordingFolders.trash(newFolder, root: root, trash: trashItem)
        try require(!fm.fileExists(atPath: paths.notes.path), "Folder trash left notes behind")

        // Existing Audio/Transkripte hierarchy must never be recreated by a stale note editor.
        do {
            try RecordingNotes.save("stale", for: current)
            throw NSError(domain: "Stale editor recreated deleted folder", code: 1)
        } catch { try require(!fm.fileExists(atPath: paths.audio.path), "Deleted folder recreated") }
        try fm.removeItem(at: base.notes)
        let outside = root.appendingPathComponent("outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: base.notes, withDestinationURL: outside)
        do {
            try RecordingNotes.save("escape", for: collision)
            throw NSError(domain: "Notes symlink accepted", code: 1)
        } catch RecordingFolderError.unavailable { }
        try require(try fm.contentsOfDirectory(atPath: outside.path).isEmpty, "Wrote outside notes directory")
        print("PASS notes and transcripts: paste, cancel, locks, Unicode, conflicts, paired moves/renames, Trash, rollback, missing files and symlink rejection")
    }
}
