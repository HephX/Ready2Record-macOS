import Foundation

@main struct RecordingFoldersSelfTest {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("r2r-folders-" + UUID().uuidString)
        let base = RecordingPaths(root: root)
        try base.prepare(createRoot: true)
        defer { try? fm.removeItem(at: root) }
        func require(_ value: Bool, _ message: String) throws {
            if !value { throw NSError(domain: message, code: 1) }
        }
        try require(base.transcripts.lastPathComponent == "Transcripts" && base.notes.lastPathComponent == "Notes", "English defaults")
        let legacyRoot = root.appendingPathComponent("legacy-library")
        for name in ["Audio", "Transkripte", "Notizen", ".zwischenaufnahmen"] {
            try fm.createDirectory(at: legacyRoot.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        let legacy = RecordingPaths(root: legacyRoot)
        try require(legacy.transcripts.lastPathComponent == "Transkripte" && legacy.notes.lastPathComponent == "Notizen", "Legacy layout")
        let oldAudio = legacy.audio.appendingPathComponent("Old.m4a")
        try Data("audio".utf8).write(to: oldAudio)
        try Data("transcript".utf8).write(to: legacy.transcript(for: oldAudio))
        try Data("note".utf8).write(to: legacy.note(for: oldAudio))
        let oldFolder = try RecordingFolders.create("Client", parent: "", root: legacyRoot)
        let oldMoved = try RecordingFolders.move([oldAudio], to: oldFolder, root: legacyRoot)[oldAudio]!
        try require(try RecordingNotes.read(for: oldMoved) == "note", "Legacy notes pairing")
        try require(try String(contentsOf: Storage.transcriptURL(for: oldMoved), encoding: .utf8) == "transcript", "Legacy transcript pairing")
        _ = try RecordingFolderStructure.copy(from: legacy, to: base)
        try require(fm.fileExists(atPath: base.transcripts.appendingPathComponent("Client").path), "Legacy to English structure")
        try fm.createDirectory(at: legacyRoot.appendingPathComponent("Transcripts"), withIntermediateDirectories: false)
        try require(RecordingPaths(root: legacyRoot).transcripts == legacy.transcripts, "Mixed layout preserves legacy")
        // Already captured paths do not change when directories appear later.
        let snapshotRoot = root.appendingPathComponent("snapshot")
        let snapshot = RecordingPaths(root: snapshotRoot)
        try fm.createDirectory(at: snapshotRoot.appendingPathComponent("Transkripte"), withIntermediateDirectories: true)
        try require(snapshot.transcripts.lastPathComponent == "Transcripts", "Immutable snapshot")
        func fixture(_ name: String, folder: String = "", text: Bool = true) throws -> URL {
            let paths = RecordingPaths(root: root, folder: folder)
            let audio = paths.audio.appendingPathComponent(name + ".m4a")
            try Data("fixture".utf8).write(to: audio)
            if text { try Data("Transcript: \(name)".utf8).write(to: paths.transcript(for: audio)) }
            return audio
        }
        let parent = try RecordingFolders.create("Kunden", parent: "", root: root)
        let child = try RecordingFolders.create("Müller & Söhne", parent: parent, root: root)
        try require(Set(RecordingFolders.list(in: root)) == Set([parent, child, "Client"]), "Nested folder listing")
        let a = try fixture("A")
        let b = try fixture("B", text: false)
        let moved = try RecordingFolders.move([a, b], to: child, root: root)
        let newA = moved[a]!, newB = moved[b]!
        try require(RecordingPaths.containing(newA).folder == child, "Nested path mapping")
        try require(try String(contentsOf: Storage.transcriptURL(for: newA), encoding: .utf8) == "Transcript: A", "Pairing lost")
        try require(!fm.fileExists(atPath: a.path) && !fm.fileExists(atPath: Storage.transcriptURL(for: a).path), "Old pair left behind")
        try require(Storage.transcriptURL(for: newB).deletingLastPathComponent() == RecordingPaths(root: root, folder: child).transcripts, "Future transcript destination")
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
        try fm.setAttributes([.modificationDate: yesterday.addingTimeInterval(3600)], ofItemAtPath: newA.path)
        try fm.setAttributes([.modificationDate: today], ofItemAtPath: newB.path)
        let library = RecordingLibrary()
        await library.reload(in: base)
        try require(Set(library.items.map(\.url)) == Set([newA, newB]), "Recursive scan")
        try require(library.count(in: nil) == (2, 2) && library.count(in: "") == (0, 0), "All vs inbox")
        try require(library.count(in: parent) == (0, 2) && library.count(in: child) == (2, 2), "Nested counts")
        try require(library.count(in: "Client") == (0, 0), "Empty folder counts")
        try require(library.item(at: newA)?.folder == child && library.item(at: newA)?.transcript == "Transcript: A", "Indexed nested item")
        let matches = library.listing(folder: child, search: "  a ", sort: .name)
        try require(matches.urls == [newA] && matches.items.map(\.url) == [newA], "Scoped name search")
        try require(matches === library.listing(folder: child, search: "a", sort: .name), "Repeated query rebuilt the list")
        try require(library.listing(folder: parent, search: "", sort: .name).items.isEmpty, "Descendants in parent list")
        try require(library.listing(folder: nil, search: "", sort: .name).items.map(\.url) == [newA, newB], "All by name")
        let oneDay = RecordingFilter(days: [today])
        let dated = library.listing(folder: child, search: "", sort: .name, filter: oneDay)
        try require(dated.urls == [newB], "Midnight must belong to today")
        try require(library.filterCandidates(folder: child, search: " A ").map(\.url) == [newA], "Days with recordings must respect search")
        try require(dated === library.listing(folder: child, search: "", sort: .name, filter: oneDay), "Opening calendar evicted cache")
        try require(library.listing(folder: child, search: "a", sort: .name, filter: oneDay).urls.isEmpty, "Day and search intersection")
        let bothDays = RecordingFilter(days: [yesterday, today])
        try require(library.listing(folder: child, search: "", sort: .newest, filter: bothDays).items.map(\.url) == [newB, newA], "Multiple days and sort order")
        try require(library.listing(folder: "", search: "", sort: .newest, filter: bothDays).urls.isEmpty, "Folder and date intersection")
        try require(library.listing(folder: child, search: "", sort: .newest, filter: RecordingFilter(minimumSeconds: 1)).urls.isEmpty, "Unknown duration should not match")
        try require(library.listing(folder: child, search: "", sort: .newest).urls == [newA, newB], "Clearing filters")
        try checkFilters()
        let beforeVideo = library.listing(folder: "", search: "", sort: .newest)
        try require(beforeVideo.items.isEmpty, "Empty inbox")
        let movie = base.audio.appendingPathComponent("Meeting.mp4")
        try Data("video".utf8).write(to: movie)
        try Data("words".utf8).write(to: base.transcript(for: movie))
        try RecordingNotes.save("summary", for: movie)
        await library.reload(in: base)
        try require(library.count(in: "") == (1, 1) && library.count(in: nil) == (3, 3), "New video counts")
        try require(library.listing(folder: "", search: "", sort: .newest).urls == [movie], "Stale inbox after reload")
        try require(library.item(at: movie)?.transcript == "words", "Video transcript missing")
        guard let video = library.items.first(where: { $0.url == movie }) else { throw RecordingFolderError.unavailable }
        let renamedVideo = try library.rename(video, to: "Meeting renamed")
        try require(renamedVideo.pathExtension == "mp4", "Renaming video changed its type")
        let movedVideo = try RecordingFolders.move([renamedVideo], to: "Client", root: root)[renamedVideo]!
        try require(try RecordingNotes.read(for: movedVideo) == "summary" && RecordingTranscript.read(for: movedVideo) == "words", "Video sidecars")
        let collision = try fixture("Meeting renamed")
        do { _ = try RecordingFolders.move([collision], to: "Client", root: root); throw NSError(domain: "Cross-format collision", code: 1) }
        catch RecordingFolderError.conflict { }
        let item = library.items.first { $0.url == newA }!
        let renamed = try library.rename(item, to: "Renamed")
        try require(fm.fileExists(atPath: Storage.transcriptURL(for: renamed).path), "Nested paired rename")
        let c = try fixture("Collision")
        _ = try fixture("Collision", folder: child)
        do { _ = try RecordingFolders.move([c], to: child, root: root); throw NSError(domain: "Collision accepted", code: 1) }
        catch RecordingFolderError.conflict { }
        try require(fm.fileExists(atPath: c.path), "Collision modified source")
        let d = try fixture("Rollback")
        do {
            _ = try RecordingFolders.move([d], to: child, root: root) { from, to in
                if from.pathExtension == "txt" { throw CocoaError(.fileWriteNoPermission) }
                try fm.moveItem(at: from, to: to)
            }
            throw NSError(domain: "Injected failure ignored", code: 1)
        } catch let error as CocoaError { try require(error.code == .fileWriteNoPermission, "Unexpected error") }
        try require(fm.fileExists(atPath: d.path) && fm.fileExists(atPath: Storage.transcriptURL(for: d).path), "Pair rollback")
        let batchFirst = try fixture("Batch-A")
        let batchLast = try fixture("Batch-Z")
        do {
            _ = try RecordingFolders.move([batchFirst, batchLast], to: child, root: root) { from, to in
                if from.lastPathComponent == "Batch-Z.txt" { throw CocoaError(.fileWriteNoPermission) }
                try fm.moveItem(at: from, to: to)
            }
            throw NSError(domain: "Batch failure ignored", code: 1)
        } catch let error as CocoaError { try require(error.code == .fileWriteNoPermission, "Unexpected batch error") }
        for audio in [batchFirst, batchLast] {
            try require(fm.fileExists(atPath: audio.path) && fm.fileExists(atPath: Storage.transcriptURL(for: audio).path), "Whole batch rollback")
        }
        let orphan = try fixture("Orphan")
        let targetPaths = RecordingPaths(root: root, folder: child)
        try Data("Existing transcript".utf8).write(to: targetPaths.transcripts.appendingPathComponent("Orphan.txt"))
        do { _ = try RecordingFolders.move([orphan], to: child, root: root); throw NSError(domain: "Orphan overwritten", code: 1) }
        catch RecordingFolderError.conflict { }
        let same1 = try fixture("Same")
        let same2 = try fixture("Same", folder: parent)
        do { _ = try RecordingFolders.move([same1, same2], to: child, root: root); throw NSError(domain: "Duplicate batch accepted", code: 1) }
        catch RecordingFolderError.conflict { }
        for name in ["../escape", ".hidden", "Audio", "Transkripte", "", "a:b"] {
            do { _ = try RecordingFolders.create(name, parent: "", root: root); throw NSError(domain: "Invalid name accepted", code: 1) }
            catch RecordingFolderError.invalidName { }
        }
        try fm.createSymbolicLink(at: base.audio.appendingPathComponent("Link"), withDestinationURL: root)
        try require(!RecordingFolders.list(in: root).contains("Link"), "Symlink enumerated")
        do { _ = try RecordingFolders.paths(root: root, folder: "Link"); throw NSError(domain: "Symlink accepted", code: 1) }
        catch RecordingFolderError.unavailable { }
        let trash = root.appendingPathComponent("trash")
        try fm.createDirectory(at: trash, withIntermediateDirectories: false)
        let result = RecordingTrash.remove([renamed]) { source in
            let target = trash.appendingPathComponent(source.lastPathComponent)
            try fm.moveItem(at: source, to: target)
            return target
        }
        try require(result.removed == [renamed] && fm.fileExists(atPath: trash.appendingPathComponent("Renamed.txt").path), "Nested paired deletion")
        let renamedParent = try RecordingFolders.rename(parent, to: "Aufträge", root: root)
        let renamedChild = renamedParent + "/Müller & Söhne"
        let movedB = RecordingPaths(root: root, folder: renamedChild).audio.appendingPathComponent("B.m4a")
        try require(fm.fileExists(atPath: movedB.path), "Subtree audio rename")
        try require(fm.fileExists(atPath: RecordingPaths(root: root, folder: renamedChild).transcripts.appendingPathComponent("Orphan.txt").path), "Orphan transcript subtree rename")
        _ = try RecordingFolders.create("Occupied", parent: "", root: root)
        do { _ = try RecordingFolders.rename(renamedParent, to: "Occupied", root: root); throw NSError(domain: "Folder collision accepted", code: 1) }
        catch RecordingFolderError.conflict { }
        do {
            _ = try RecordingFolders.rename(renamedParent, to: "Failed", root: root) { from, to in
                if from.path.contains("/Transcripts/") { throw CocoaError(.fileWriteNoPermission) }
                try fm.moveItem(at: from, to: to)
            }
            throw NSError(domain: "Folder rename failure ignored", code: 1)
        } catch let error as CocoaError { try require(error.code == .fileWriteNoPermission, "Unexpected rename error") }
        try require(fm.fileExists(atPath: movedB.path), "Folder rename rollback")
        do {
            try RecordingFolders.trash(renamedParent, root: root) { from in
                if from.path.contains("/Audio/") { throw CocoaError(.fileWriteNoPermission) }
                let target = trash.appendingPathComponent(UUID().uuidString)
                try fm.moveItem(at: from, to: target)
                return target
            }
            throw NSError(domain: "Folder trash failure ignored", code: 1)
        } catch let error as CocoaError { try require(error.code == .fileWriteNoPermission, "Unexpected trash error") }
        try require(fm.fileExists(atPath: RecordingPaths(root: root, folder: renamedChild).transcripts.path), "Folder trash rollback")
        var trashedFolders: [URL] = []
        try RecordingFolders.trash(renamedParent, root: root) { from in
            let target = trash.appendingPathComponent(UUID().uuidString)
            try fm.moveItem(at: from, to: target)
            trashedFolders.append(target)
            return target
        }
        try require(trashedFolders.count == 2 && !RecordingFolders.list(in: root).contains(renamedParent), "Paired subtree trash")
        try require(fm.fileExists(atPath: trashedFolders[1].appendingPathComponent("Müller & Söhne/B.m4a").path), "Trashed descendants preserved")
        await library.reload(in: base)
        try require(library.count(in: child) == (0, 0) && library.item(at: newA) == nil, "Stale nested index after trash")
        try require(library.listing(folder: "Client", search: "meeting", sort: .duration).urls == [movedVideo], "Moved video visibility")
        library.invalidate()
        try require(library.count(in: nil) == (0, 0) && library.listing(folder: "Client", search: "meeting", sort: .duration).urls.isEmpty, "Stale cache on root change")
        await library.reload(in: legacy)
        try require(library.item(at: oldMoved)?.transcript == "transcript" && library.count(in: "Client") == (1, 1), "Legacy layout after root change")
        print("PASS indexed counts, cached selection, filtered search, folder changes and legacy transcripts")
        do { try RecordingFolders.trash("", root: root); throw NSError(domain: "Root trash allowed", code: 1) }
        catch RecordingFolderError.unavailable { }
        let sortItems = [
            RecordingItem(url: root.appendingPathComponent("B.m4a"), date: Date(timeIntervalSince1970: 3), duration: 20, transcript: nil),
            RecordingItem(url: root.appendingPathComponent("A10.m4a"), date: Date(timeIntervalSince1970: 1), duration: nil, transcript: nil),
            RecordingItem(url: root.appendingPathComponent("A2.m4a"), date: Date(timeIntervalSince1970: 2), duration: 60, transcript: nil)
        ]
        try require(RecordingSort.name.sorted(sortItems).map(\.name) == ["A2", "A10", "B"], "Natural name order")
        try require(RecordingSort.duration.sorted(sortItems).map(\.name) == ["A2", "B", "A10"], "Duration order / missing metadata")
        try require(RecordingSort.newest.sorted(sortItems).map(\.name) == ["B", "A2", "A10"], "Newest first")
        print("PASS nested folders, Unicode, recursive library, paired moves/rename/trash, future transcript paths, conflicts, rollback, invalid names and symlinks")
    }

    private static func checkFilters() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        let first = calendar.date(from: DateComponents(year: 2026, month: 3, day: 29))!
        let last = calendar.date(from: DateComponents(year: 2026, month: 10, day: 25))!
        var filter = RecordingFilter(days: [first, last])
        let steps = RecordingFilter.durationSteps
        let end = steps.count - 1
        precondition(steps.first == 10 && steps[end - 1] == 1200 && steps.last == 1201)
        precondition(steps == Array(Set(steps)).sorted())
        precondition(filter.step(for: .lower) == 0 && filter.step(for: .upper) == end)
        filter.move(.lower, to: steps.firstIndex(of: 30)!)
        filter.move(.upper, to: steps.firstIndex(of: 300)!)
        func matches(_ day: Date, _ duration: Double?, _ value: RecordingFilter) -> Bool {
            let item = RecordingItem(url: URL(fileURLWithPath: "/sample.mp4"), date: day, duration: duration)
            return value.matches(item, calendar: calendar)
        }
        for day in [first, last] {
            let nextDay = calendar.date(byAdding: .day, value: 1, to: day)!
            precondition(matches(day, 30, filter) && matches(nextDay.addingTimeInterval(-1), 300.99, filter))
            precondition(!matches(nextDay, 60, filter) && !matches(day.addingTimeInterval(-1), 60, filter))
            precondition(!matches(day, 29.99, filter) && !matches(day, 301, filter) && !matches(day, nil, filter))
        }
        filter.move(.lower, to: end + 1)
        precondition(filter.minimumSeconds == 300 && filter.maximumSeconds == 300)
        filter.move(.lower, to: -1)
        filter.move(.upper, to: -1)
        precondition(matches(first, 10, filter) && !matches(first, 9.99, filter) && !matches(first, 11, filter))
        filter.move(.upper, to: end - 1)
        precondition(matches(first, 1200.9, filter) && !matches(first, 1201, filter))
        filter.move(.upper, to: end + 1)
        precondition(filter.maximumSeconds == nil && matches(first, 7200, filter))
        filter.move(.lower, to: end)
        precondition(!matches(first, 1200.9, filter) && matches(first, 1201, filter) && matches(first, 7200, filter))
        precondition(!matches(first, .nan, filter))
        filter.clearDuration()
        precondition(!filter.hasDuration && filter.days == [first, last] && matches(first, 2, filter) && matches(first, nil, filter))
        filter.move(.upper, to: steps.firstIndex(of: 90)!)
        precondition(filter.minimumSeconds == 10 && matches(first, 90, filter) && !matches(first, 91, filter))
        print("PASS calendar, DST days, slider stops, crossing handles, 10 seconds, 20+ minutes and clearing the duration")
    }
}
