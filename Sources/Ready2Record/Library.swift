import AVFoundation
import Darwin

@MainActor
enum Storage {
    static var paths: RecordingPaths { RecordingLocation.shared.paths }
    static var audioFolder: URL { paths.audio }
    static var transcriptFolder: URL { paths.transcripts }

    nonisolated static func transcriptURL(for audio: URL) -> URL {
        RecordingPaths.containing(audio).transcript(for: audio)
    }
}

struct RecordingItem: Identifiable, Hashable {
    var id: URL { url }
    let url: URL
    let date: Date
    var duration: TimeInterval?
    /// Inhalt der gleichnamigen TXT-Datei, falls vorhanden und lesbar.
    var transcript: String?
    /// Relative to Audio, captured while enumerating the library.
    var folder: String = ""
    var name: String { url.deletingPathExtension().lastPathComponent }
}

enum RenameError: LocalizedError {
    case invalidName, exists, failed
    var errorDescription: String? {
        switch self {
        case .invalidName: return "Ungültiger Name. Er darf nicht leer sein und weder „/“ noch „:“ enthalten."
        case .exists: return "Eine Aufnahme, ein Transkript oder eine Notiz mit diesem Namen existiert bereits."
        case .failed: return "Die Datei konnte nicht umbenannt werden."
        }
    }
}

/// Verschiebt/benennt Audio und zugehöriges TXT gemeinsam um, ohne etwas zu überschreiben; bei Teilfehler Rollback.
enum FileNameMigration {
    private static let legacyPrefix = try! NSRegularExpression(
        pattern: #"^Aufnahme (\d{4}-\d{2}-\d{2} \d{2}-\d{2}-\d{2}(?: \(\d+\))?)$"#)

    /// Führt die Altbestands-Anpassungen aus (Ordnerstruktur, Präfix „Aufnahme “). Nur starten, wenn nichts abspielt oder transkribiert.
    static func run(in paths: RecordingPaths) {
        let fm = FileManager.default
        let root = paths.root

        for dir in [root, paths.transcripts] {
            for n in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where n.hasSuffix(".txt.partial") {
                try? fm.removeItem(at: dir.appendingPathComponent(n))
            }
        }

        // Altbestand im Hauptordner -> Audio/ und Transkripte/
        for n in ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).sorted() where n.hasSuffix(".m4a") {
            let oldBase = String(n.dropLast(4))
            _ = try? move(audio: root.appendingPathComponent(n), txt: root.appendingPathComponent(oldBase + ".txt"),
                     toBase: strippedBase(oldBase), unique: true, in: paths)
        }
        for n in ((try? fm.contentsOfDirectory(atPath: root.path)) ?? []).sorted() where n.hasSuffix(".txt") {
            let dst = paths.transcripts.appendingPathComponent(n)
            if !fm.fileExists(atPath: dst.path) { try? fm.moveItem(at: root.appendingPathComponent(n), to: dst) }
        }

        // Präfix „Aufnahme “ in bereits einsortierten Dateien
        for n in ((try? fm.contentsOfDirectory(atPath: paths.audio.path)) ?? []).sorted() where n.hasSuffix(".m4a") {
            let oldBase = String(n.dropLast(4))
            let stripped = strippedBase(oldBase)
            guard stripped != oldBase else { continue }
            _ = try? move(audio: paths.audio.appendingPathComponent(n),
                     txt: paths.transcripts.appendingPathComponent(oldBase + ".txt"),
                     toBase: stripped, unique: true, in: paths)
        }
    }

    private static func strippedBase(_ base: String) -> String {
        let r = NSRange(base.startIndex..., in: base)
        guard let m = legacyPrefix.firstMatch(in: base, range: r), let g = Range(m.range(at: 1), in: base) else { return base }
        return String(base[g])
    }

    /// Verschiebt Audio (und vorhandenes TXT) unter dem Basisnamen in die Zielordner. Liefert die neue Audio-URL.
    static func move(audio: URL, txt: URL, toBase desired: String, unique: Bool, in paths: RecordingPaths) throws -> URL {
        let fm = FileManager.default
        var base = desired
        var n = 2
        while !paths.isFree(base) {
            guard unique else { throw RenameError.exists }
            base = "\(desired) (\(n))"; n += 1
        }
        let dstAudio = paths.audio.appendingPathComponent(base + "." + audio.pathExtension)
        let dstTxt = paths.transcripts.appendingPathComponent(base + ".txt")
        let note = paths.note(for: audio)
        let dstNote = paths.notes.appendingPathComponent(base + ".txt")
        try RecordingNotes.validateDirectory(paths)
        var steps = [(audio, dstAudio)]
        for pair in [(txt, dstTxt), (note, dstNote)] where fm.fileExists(atPath: pair.0.path) {
            try RecordingNotes.validateFile(pair.0)
            steps.append(pair)
        }
        try RecordingFolders.performMoves(steps)
        return dstAudio
    }
}

/// Dates are local calendar days. Duration bounds use whole seconds, as in the list.
struct RecordingFilter: Equatable {
    var days: Set<Date> = []
    var minimumSeconds: Int?
    var maximumSeconds: Int?

    var hasDuration: Bool { minimumSeconds != nil || maximumSeconds != nil }
    var isActive: Bool { !days.isEmpty || hasDuration }

    func matches(_ item: RecordingItem, calendar: Calendar) -> Bool {
        if !days.isEmpty && !days.contains(calendar.startOfDay(for: item.date)) { return false }
        guard hasDuration else { return true }
        guard let duration = item.duration, duration.isFinite, duration >= 0 else { return false }
        let seconds = duration.rounded(.down)
        if let minimumSeconds, seconds < Double(minimumSeconds) { return false }
        if let maximumSeconds, seconds > Double(maximumSeconds) { return false }
        return true
    }

    enum Handle { case lower, upper }

    // Give short calls more space on the slider. The last stop is the open-ended
    // bucket after 20:00, starting at the first displayed second beyond 20 minutes.
    static let overTwentyMinutes = 20 * 60 + 1
    static let durationSteps = Array(stride(from: 10, through: 120, by: 10))
        + Array(stride(from: 150, through: 600, by: 30))
        + Array(stride(from: 660, through: 1200, by: 60))
        + [overTwentyMinutes]

    func step(for handle: Handle) -> Int {
        switch handle {
        case .lower: return Self.durationSteps.firstIndex(of: minimumSeconds ?? 10) ?? 0
        case .upper: return Self.durationSteps.firstIndex(of: maximumSeconds ?? Self.overTwentyMinutes) ?? Self.durationSteps.count - 1
        }
    }

    mutating func move(_ handle: Handle, to step: Int) {
        let steps = Self.durationSteps
        switch handle {
        case .lower:
            minimumSeconds = steps[max(0, min(step, self.step(for: .upper)))]
        case .upper:
            let index = min(steps.count - 1, max(step, self.step(for: .lower)))
            minimumSeconds = minimumSeconds ?? steps[0]
            maximumSeconds = index == steps.count - 1 ? nil : steps[index]
        }
    }

    mutating func clearDuration() {
        minimumSeconds = nil
        maximumSeconds = nil
    }
}

private struct LibraryIndex {
    let folders: [String]
    var items: [RecordingItem]
    private var positions: [URL: Int] = [:]
    private var counts: [String: (direct: Int, total: Int)] = [:]

    init(folders: [String] = [], items: [RecordingItem] = []) {
        self.folders = folders
        self.items = items
        for (i, item) in items.enumerated() {
            positions[item.url] = i
            counts[item.folder, default: (0, 0)].direct += 1
        }
        // Roll up each nonempty folder once. The inbox isn't an ancestor.
        for (folder, count) in counts {
            var path = folder
            counts[path, default: (0, 0)].total += count.direct
            while let separator = path.lastIndex(of: "/") {
                path = String(path[..<separator])
                counts[path, default: (0, 0)].total += count.direct
            }
        }
    }

    func item(at url: URL) -> RecordingItem? {
        positions[url].map { items[$0] }
    }

    func count(in folder: String?) -> (direct: Int, total: Int) {
        guard let folder else { return (items.count, items.count) }
        return counts[folder] ?? (0, 0)
    }
}

/// Liest fertige Endaufnahmen aus dem Audio-Ordner.
@MainActor
final class RecordingLibrary: ObservableObject {
    @Published private var index = LibraryIndex()
    var items: [RecordingItem] { index.items }
    var folders: [String] { index.folders }
    private var durationTask: Task<Void, Never>?
    private var generation = 0
    deinit { durationTask?.cancel() }

    func item(at url: URL) -> RecordingItem? { index.item(at: url) }
    func count(in folder: String?) -> (direct: Int, total: Int) { index.count(in: folder) }

    /// Keep just the current window's last query, including the membership set used by selection.
    final class Listing {
        let items: [RecordingItem]
        let urls: Set<URL>
        init(_ items: [RecordingItem], urls: Set<URL>? = nil) {
            self.items = items
            self.urls = urls ?? Set(items.map(\.url))
        }
    }
    private var cachedList: (folder: String?, query: String, sort: RecordingSort, filter: RecordingFilter, result: Listing)?

    func listing(folder: String?, search: String, sort: RecordingSort, filter: RecordingFilter = RecordingFilter()) -> Listing {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cachedList, cachedList.folder == folder, cachedList.query == query,
           cachedList.sort == sort, cachedList.filter == filter {
            return cachedList.result
        }
        let filtered = matchingItems(folder: folder, query: query, filter: filter)
        let result = Listing(sort == .newest ? filtered : sort.sorted(filtered))
        cachedList = (folder, query, sort, filter, result)
        return result
    }

    /// Only requested while editing filters. Don't evict the list's cached selection.
    func filterCandidates(folder: String?, search: String) -> [RecordingItem] {
        matchingItems(folder: folder, query: search.trimmingCharacters(in: .whitespacesAndNewlines),
                      filter: RecordingFilter())
    }

    private func matchingItems(folder: String?, query: String, filter: RecordingFilter) -> [RecordingItem] {
        if folder == nil && query.isEmpty && !filter.isActive { return items }
        let calendar = Calendar.current
        return items.filter {
            (folder == nil || $0.folder == folder) && filter.matches($0, calendar: calendar)
                && (query.isEmpty || $0.name.localizedStandardContains(query))
        }
    }

    func invalidate() {
        generation += 1
        durationTask?.cancel()
        cachedList = nil
        index = LibraryIndex()
    }

    func reload(in selectedPaths: RecordingPaths? = nil) async {
        durationTask?.cancel()
        generation += 1
        let gen = generation
        let root = selectedPaths?.root ?? RecordingLocation.shared.root
        let previous = index
        let changed = await Task.detached {
            Self.scan(in: selectedPaths ?? RecordingPaths(root: root), previous: previous)
        }.value
        guard gen == generation else { return }
        if let changed {
            cachedList = nil
            index = changed
        }

        // The list and file operations don't need to wait for media metadata.
        // Only this generation may use the positions from this scan.
        durationTask = Task.detached(priority: .utility) { [weak self, items] in
            var batch: [Int: TimeInterval] = [:]
            var lastUpdate = ContinuousClock.now
            for (i, item) in items.enumerated() where item.duration == nil {
                guard !Task.isCancelled else { return }
                guard let seconds = try? await AVURLAsset(url: item.url).load(.duration).seconds,
                      seconds.isFinite else { continue }
                batch[i] = seconds
                if lastUpdate.duration(to: .now) >= .milliseconds(250) {
                    await self?.applyDurations(batch, generation: gen)
                    batch.removeAll(keepingCapacity: true)
                    lastUpdate = .now
                }
            }
            if !batch.isEmpty { await self?.applyDurations(batch, generation: gen) }
        }
    }

    private func applyDurations(_ batch: [Int: TimeInterval], generation: Int) {
        guard generation == self.generation else { return }
        var updated = index
        for (i, seconds) in batch { updated.items[i].duration = seconds }
        // Unknown durations are excluded by a length filter. Newly matched rows
        // must enter the list and its selection set together.
        if cachedList?.filter.hasDuration == true {
            cachedList = nil
        } else if let list = cachedList {
            let rows = list.result.items.compactMap { updated.item(at: $0.url) }
            let ordered = list.sort == .duration ? list.sort.sorted(rows) : rows
            cachedList?.result = Listing(ordered, urls: list.result.urls)
        }
        index = updated
    }

    /// Benennt Audio und TXT gemeinsam um und liefert die neue Audio-URL. Überschreibt nie.
    func rename(_ item: RecordingItem, to newName: String) throws -> URL {
        DiagnosticLog.shared.record("library.rename.requested")
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 200, !name.hasPrefix("."),
              !name.contains("/"), !name.contains(":"), !name.contains("\0") else { throw RenameError.invalidName }
        if name == item.name { return item.url }
        let paths = RecordingPaths.containing(item.url)
        guard paths.isFree(name) else { throw RenameError.exists }
        return try FileNameMigration.move(audio: item.url, txt: Storage.transcriptURL(for: item.url),
                                          toBase: name, unique: false, in: paths)
    }

    private nonisolated static func readTranscript(at url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    private nonisolated static func scan(in paths: RecordingPaths, previous: LibraryIndex) -> LibraryIndex? {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        let folders = RecordingFolders.list(in: paths)
        var found: [RecordingItem] = []
        var current = paths
        for folder in [""] + folders {
            current.folder = folder
            let directory = current.audio
            let urls = (try? FileManager.default.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
            for entry in urls where RecordingPaths.isRecording(entry) {
                guard let v = try? entry.resourceValues(forKeys: Set(keys)), v.isRegularFile == true,
                      v.isSymbolicLink != true, let date = v.contentModificationDate else { continue }
                let url = directory.appendingPathComponent(entry.lastPathComponent.precomposedStringWithCanonicalMapping,
                                                           isDirectory: false)
                let old = previous.item(at: url)
                let duration = old?.date == date ? old?.duration : nil
                found.append(RecordingItem(url: url, date: date, duration: duration,
                    transcript: readTranscript(at: current.transcript(for: url)), folder: folder))
            }
        }
        let sorted = RecordingSort.newest.sorted(found)
        guard folders != previous.folders || sorted != previous.items else { return nil }
        return LibraryIndex(folders: folders, items: sorted)
    }
}


// File operations run off the main actor; callers hold an exclusive location token.
enum RecordingTrash {
    struct Result {
        var removed: Set<URL> = []
        var failures: [String] = []
    }
    static let willChange = Notification.Name("Ready2Record.libraryWillTrash")
    static let didChange = Notification.Name("Ready2Record.libraryDidTrash")

    static func moveToTrash(_ url: URL) throws -> URL {
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        guard let result else {
            throw CocoaError(.fileWriteUnknown)
        }
        return result as URL
    }

    /// Roll back all trashed sidecars if a later step fails.
    static func remove(_ urls: [URL], trash: (URL) throws -> URL = moveToTrash) -> Result {
        DiagnosticLog.shared.record("library.trash.requested")
        let fm = FileManager.default
        var result = Result()
        for audio in Set(urls).sorted(by: { $0.path < $1.path }) {
            let paths = RecordingPaths.containing(audio)
            var completed: [(URL, URL)] = []
            do {
                _ = try RecordingFolders.paths(root: paths.root, folder: paths.folder)
                try RecordingNotes.validateFile(audio)
                for sidecar in [paths.transcript(for: audio), paths.note(for: audio)] where fm.fileExists(atPath: sidecar.path) {
                    try RecordingNotes.validateFile(sidecar)
                    completed.append((sidecar, try trash(sidecar)))
                }
                _ = try trash(audio)
                result.removed.insert(audio)
            } catch {
                DiagnosticLog.shared.record("Library.error", error: error)
                var message = "\(audio.lastPathComponent): \(error.localizedDescription)"
                for (original, trashed) in completed.reversed() {
                    do { try fm.moveItem(at: trashed, to: original) }
                    catch { DiagnosticLog.shared.record("Library.error", error: error); message += " Die Datei liegt im Papierkorb: " + trashed.path }
                }
                result.failures.append(message)
            }
        }
        return result
    }
}


enum RecordingFolderError: LocalizedError {
    case invalidName, unavailable, conflict, rollback(String)
    var errorDescription: String? {
        switch self {
        case .invalidName: return "Bitte einen Ordnernamen ohne /, : oder führenden Punkt verwenden. „Audio“ und „Transkripte“ sind reserviert."
        case .unavailable: return "Der Ordner ist nicht verfügbar. Bitte laden Sie die Bibliothek erneut."
        case .conflict: return "Am Ziel existiert bereits eine gleichnamige Aufnahme, ein Transkript, eine Notiz oder ein Ordner. Es wurde nichts überschrieben."
        case .rollback(let paths): return "Der Vorgang konnte nicht vollständig zurückgesetzt werden. Bitte die Dateien an diesen Orten prüfen: " + paths
        }
    }
}

/// Physical folder hierarchy is mirrored below Audio/ and Transkripte/.
enum RecordingFolders {
    static func list(in root: URL) -> [String] {
        list(in: RecordingPaths(root: root))
    }

    static func list(in paths: RecordingPaths) -> [String] {
        var rootPaths = paths
        rootPaths.folder = ""
        let base = rootPaths.audio.resolvingSymlinksInPath()
        guard let enumerator = FileManager.default.enumerator(at: base,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]) else { return [] }
        var result: [String] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { continue }
            if values.isSymbolicLink == true { enumerator.skipDescendants(); continue }
            if values.isDirectory == true {
                if ["audio", "transkripte"].contains(url.lastPathComponent.lowercased()) { enumerator.skipDescendants(); continue }
                let relative = url.resolvingSymlinksInPath().path.dropFirst(base.path.count + 1)
                result.append(String(relative).precomposedStringWithCanonicalMapping)
            }
        }
        return result.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    static func validName(_ input: String) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 120, !name.hasPrefix("."),
              !name.contains("/"), !name.contains(":"), !name.contains("\0"),
              !["audio", "transkripte"].contains(name.lowercased()) else { throw RecordingFolderError.invalidName }
        return name
    }

    /// Reject symlinks/path traversal below the chosen root before modifying anything.
    static func paths(root: URL, folder: String) throws -> RecordingPaths {
        let parts = folder.isEmpty ? [] : folder.components(separatedBy: "/")
        for part in parts {
            guard try validName(part) == part else { throw RecordingFolderError.invalidName }
        }
        for kind in ["Audio", RecordingPaths(root: root).transcriptDirectoryName] {
            var current = root
            for part in [kind] + parts {
                current.appendPathComponent(part, isDirectory: true)
                let value = try current.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard value.isDirectory == true, value.isSymbolicLink != true else { throw RecordingFolderError.unavailable }
            }
        }
        let result = RecordingPaths(root: root, folder: folder)
        try RecordingNotes.validateDirectory(result)
        return result
    }

    @discardableResult
    static func create(_ name: String, parent: String, root: URL) throws -> String {
        DiagnosticLog.shared.record("folder.create.requested")
        let name = try validName(name)
        let parentPaths = try paths(root: root, folder: parent)
        let a = parentPaths.audio.appendingPathComponent(name, isDirectory: true)
        let t = parentPaths.transcripts.appendingPathComponent(name, isDirectory: true)
        let fm = FileManager.default
        guard !fm.fileExists(atPath: a.path), !fm.fileExists(atPath: t.path),
              !fm.fileExists(atPath: parentPaths.notes.appendingPathComponent(name).path) else { throw RecordingFolderError.conflict }
        try fm.createDirectory(at: a, withIntermediateDirectories: false)
        do { try fm.createDirectory(at: t, withIntermediateDirectories: false) }
        catch { DiagnosticLog.shared.record("Library.error", error: error); try? fm.removeItem(at: a); throw error }
        return parent.isEmpty ? name : parent + "/" + name
    }

    /// Rename all complete subtrees, including orphan transcripts and notes.
    static func rename(_ folder: String, to input: String, root: URL,
                       mover: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }) throws -> String {
        guard !folder.isEmpty else { throw RecordingFolderError.unavailable }
        let source = try paths(root: root, folder: folder)
        let name = try validName(input)
        var parts = folder.components(separatedBy: "/")
        if parts.last == name { return folder }
        parts[parts.count - 1] = name
        let newFolder = parts.joined(separator: "/")
        let target = RecordingPaths(root: root, folder: newFolder)
        let fm = FileManager.default
        guard !fm.fileExists(atPath: target.audio.path), !fm.fileExists(atPath: target.transcripts.path),
              !fm.fileExists(atPath: target.notes.path) else {
            throw RecordingFolderError.conflict
        }
        var steps = [(source.audio, target.audio), (source.transcripts, target.transcripts)]
        if fm.fileExists(atPath: source.notes.path) { steps.append((source.notes, target.notes)) }
        try performMoves(steps, mover: mover)
        return newFolder
    }

    /// Trash all subtrees; never replace a failed Trash operation with permanent deletion.
    static func trash(_ folder: String, root: URL,
                      trash: (URL) throws -> URL = RecordingTrash.moveToTrash) throws {
        guard !folder.isEmpty else { throw RecordingFolderError.unavailable }
        let source = try paths(root: root, folder: folder)
        var completed: [(URL, URL)] = []
        do {
            for directory in [source.transcripts, source.notes, source.audio] where FileManager.default.fileExists(atPath: directory.path) {
                completed.append((directory, try trash(directory)))
            }
        } catch {
            DiagnosticLog.shared.record("Library.error", error: error)
            let original = error
            var failed: [String] = []
            for (directory, trashed) in completed.reversed() {
                do { try FileManager.default.moveItem(at: trashed, to: directory) }
                catch { DiagnosticLog.shared.record("Library.error", error: error); failed.append(trashed.path) }
            }
            if !failed.isEmpty { throw RecordingFolderError.rollback(failed.joined(separator: ", ")) }
            throw original
        }
    }

    /// Preflight the entire selection; reverse all completed moves on a recoverable failure.
    static func move(_ urls: [URL], to folder: String, root: URL,
                     mover: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }) throws -> [URL: URL] {
        let destination = try paths(root: root, folder: folder)
        let fm = FileManager.default
        var steps: [(URL, URL)] = []
        var result: [URL: URL] = [:]
        var targets = Set<String>()
        for audio in Set(urls).sorted(by: { $0.path < $1.path }) {
            let sourcePaths = RecordingPaths.containing(audio)
            guard sourcePaths.root.standardizedFileURL.path == root.standardizedFileURL.path,
                  RecordingPaths.isRecording(audio) else { throw RecordingFolderError.unavailable }
            _ = try paths(root: root, folder: sourcePaths.folder)
            let values = try audio.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw RecordingFolderError.unavailable }
            if sourcePaths.folder == folder { result[audio] = audio; continue }
            let newAudio = destination.audio.appendingPathComponent(audio.lastPathComponent)
            let newText = destination.transcript(for: newAudio)
            let oldText = sourcePaths.transcript(for: audio)
            let base = newAudio.deletingPathExtension().lastPathComponent
            guard destination.isFree(base), targets.insert(base.lowercased()).inserted else { throw RecordingFolderError.conflict }
            steps.append((audio, newAudio))
            for (old, new) in [(oldText, newText), (sourcePaths.note(for: audio), destination.note(for: newAudio))] where fm.fileExists(atPath: old.path) {
                try RecordingNotes.validateFile(old)
                steps.append((old, new))
            }
            result[audio] = newAudio
        }
        if steps.contains(where: { $0.1.deletingLastPathComponent() == destination.notes }) {
            try RecordingNotes.validateDirectory(destination, create: true)
        }
        try performMoves(steps, mover: mover)
        return result
    }

    static func performMoves(_ steps: [(URL, URL)],
                             mover: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }) throws {
        var completed: [(URL, URL)] = []
        do {
            for step in steps { try mover(step.0, step.1); completed.append(step) }
        } catch {
            DiagnosticLog.shared.record("Library.error", error: error)
            var failed: [String] = []
            for step in completed.reversed() {
                do { try mover(step.1, step.0) }
                catch { DiagnosticLog.shared.record("Library.error", error: error); failed.append(step.1.path) }
            }
            if !failed.isEmpty { throw RecordingFolderError.rollback(failed.joined(separator: ", ")) }
            throw error
        }
    }
}


enum RecordingSort: String, CaseIterable, Identifiable {
    case newest, name, duration
    var id: String { rawValue }
    var title: String {
        switch self { case .newest: return "Neueste"; case .name: return "Name"; case .duration: return "Dauer" }
    }
    func sorted(_ items: [RecordingItem]) -> [RecordingItem] {
        items.sorted { a, b in
            switch self {
            case .newest:
                if a.date != b.date { return a.date > b.date }
            case .name:
                let order = a.name.localizedStandardCompare(b.name)
                if order != .orderedSame { return order == .orderedAscending }
            case .duration:
                // Unknown lengths stay last until metadata has loaded.
                if a.duration != b.duration { return (a.duration ?? -1) > (b.duration ?? -1) }
            }
            if a.date != b.date { return a.date > b.date }
            return a.url.path < b.url.path
        }
    }
}


/// Notes are optional UTF-8 sidecars. Older libraries need no migration.
enum RecordingNotes {
    private static let writeLock = NSLock()
    static func validateFile(_ url: URL) throws {
        // A URL from a previous scan can cache resource values past a removal or replacement.
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw RecordingFolderError.unavailable }
    }

    /// Check every component, including dangling symlinks, before reading or creating a notes directory.
    static func validateDirectory(_ paths: RecordingPaths, create: Bool = false) throws {
        let fm = FileManager.default
        var current = paths.root
        for part in [paths.noteDirectoryName] + (paths.folder.isEmpty ? [] : paths.folder.components(separatedBy: "/")) {
            current.appendPathComponent(part, isDirectory: true)
            do {
                let attributes = try fm.attributesOfItem(atPath: current.path)
                guard attributes[.type] as? FileAttributeType == .typeDirectory else { throw RecordingFolderError.unavailable }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                if create { try fm.createDirectory(at: current, withIntermediateDirectories: false) }
                else { return }
            }
        }
    }

    static func read(for audio: URL) throws -> String {
        let paths = RecordingPaths.containing(audio)
        _ = try RecordingFolders.paths(root: paths.root, folder: paths.folder)
        try validateFile(audio)
        let note = paths.note(for: audio)
        do {
            try validateFile(note)
            return try String(contentsOf: note, encoding: .utf8)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return ""
        }
    }

    static func save(_ text: String, for audio: URL, expected: String? = nil) throws {
        DiagnosticLog.shared.record("note.save.requested")
        writeLock.lock()
        defer { writeLock.unlock() }
        if let expected, try read(for: audio) != expected {
            throw NSError(domain: "RecordingNotes", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "Die Notiz wurde zwischenzeitlich geändert. Ihre Eingabe bleibt hier erhalten. Bitte kopieren Sie sie vor dem Schließen und öffnen Sie die aktuelle Notiz erneut."])
        }
        let paths = RecordingPaths.containing(audio)
        _ = try RecordingFolders.paths(root: paths.root, folder: paths.folder)
        try validateFile(audio)
        try validateDirectory(paths, create: true)
        let note = paths.note(for: audio)
        do { try validateFile(note) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { }
        try text.write(to: note, atomically: true, encoding: .utf8)
    }
}


/// One draft per recording across windows; selection changes never discard unsaved text.
@MainActor
final class RecordingNoteDraft: ObservableObject {
    private static var drafts: [URL: RecordingNoteDraft] = [:]
    static var pending: [RecordingNoteDraft] { drafts.values.filter { $0.dirty || $0.saving } }
    static func forRecording(_ audio: URL) -> RecordingNoteDraft {
        if let draft = drafts[audio] { return draft }
        let draft = RecordingNoteDraft(audio: audio)
        drafts[audio] = draft
        return draft
    }
    let audio: URL
    @Published private(set) var text = ""
    @Published private(set) var loaded = false
    @Published private(set) var saving = false
    @Published private(set) var error: String?
    private var original = ""
    private var token: UUID?
    private var loading = false
    private var revision = 0
    private let location: RecordingLocation
    var dirty: Bool { text != original }

    init(audio: URL, location: RecordingLocation? = nil) {
        self.audio = audio; self.location = location ?? .shared
    }
    func reload() async {
        guard !dirty, !saving, !loading else { return }
        loading = true
        let generation = revision
        defer { loading = false }
        do {
            let url = audio
            let value = try await Task.detached { try RecordingNotes.read(for: url) }.value
            // A previously loaded editor may have been changed while disk IO was running.
            guard generation == revision, !dirty, !saving else { return }
            original = value; text = value; loaded = true; error = nil
        } catch { DiagnosticLog.shared.record("Library.error", error: error); self.error = error.localizedDescription }
    }
    func edit(_ value: String) {
        guard loaded, !saving else { return }
        do {
            if value != original, token == nil { token = try location.beginOperation() }
            revision += 1
            text = value; error = nil
            if !dirty { release() }
        } catch { DiagnosticLog.shared.record("Library.error", error: error); self.error = error.localizedDescription }
    }
    func save() async {
        guard loaded, dirty, !saving else { return }
        saving = true
        defer { saving = false }
        do {
            let url = audio, value = text, expected = original
            try await Task.detached { try RecordingNotes.save(value, for: url, expected: expected) }.value
            original = value; error = nil; release()
            NotificationCenter.default.post(name: RecordingTrash.didChange, object: nil)
        } catch { DiagnosticLog.shared.record("Library.error", error: error); self.error = error.localizedDescription }
    }
    func discard() {
        guard !saving else { return }
        revision += 1
        text = original; error = nil; release()
        Task { await reload() }
    }
    private func release() {
        if let token { location.endOperation(token) }
        token = nil
    }
}


/// Editing holds an exclusive operation so transcription and paired file mutations cannot race it.
@MainActor
final class TranscriptEditor: ObservableObject {
    private static var active: TranscriptEditor?
    static var hasUnsavedChanges: Bool { active.map { $0.saving || $0.text != ($0.original ?? "") } ?? false }
    @Published private(set) var audio: URL?
    @Published var text = ""
    @Published private(set) var error: String?
    @Published private(set) var saving = false
    private var original: String?
    private var token: UUID?

    // The library treats an existing but blank sidecar as having no transcript.
    // Keep its exact contents in original for the conflict check on save.
    var isCreating: Bool { original?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true }
    var canSave: Bool {
        audio != nil && !saving && (!isCreating || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private let location: RecordingLocation
    init(location: RecordingLocation? = nil) { self.location = location ?? .shared }

    func open(_ url: URL, allowCreation: Bool = false) async {
        guard token == nil else { return }
        do {
            token = try location.beginOperation(exclusive: true)
            let value = try await Task.detached { try RecordingTranscript.read(for: url, allowMissing: allowCreation) }.value
            original = value; text = value ?? ""; error = nil; audio = url
            Self.active = self
        } catch {
            close()
            self.error = error.localizedDescription
        }
    }
    func save() async {
        guard let audio, canSave else { return }
        saving = true
        do {
            let value = text, expected = original
            try await Task.detached { try RecordingTranscript.save(value, for: audio, expected: expected) }.value
            saving = false
            close()
            NotificationCenter.default.post(name: RecordingTrash.didChange, object: audio)
        } catch {
            DiagnosticLog.shared.record("transcript.edit.failed", error: error)
            self.error = error.localizedDescription; saving = false
        }
    }
    func close() {
        guard !saving else { return }
        if let token { location.endOperation(token) }
        token = nil; audio = nil
        if Self.active === self { Self.active = nil }
    }
}

enum RecordingTranscript {
    private static func validatedURL(for audio: URL) throws -> URL {
        let paths = RecordingPaths.containing(audio)
        _ = try RecordingFolders.paths(root: paths.root, folder: paths.folder)
        try RecordingNotes.validateFile(audio)
        return paths.transcript(for: audio)
    }

    static func read(for audio: URL, allowMissing: Bool = false) throws -> String? {
        let url = try validatedURL(for: audio)
        do {
            try RecordingNotes.validateFile(url)
        } catch let error as CocoaError where allowMissing && (error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile) {
            return nil
        }
        return try String(contentsOf: url, encoding: .utf8)
    }

    static func save(_ text: String, for audio: URL, expected: String?) throws {
        let url = try validatedURL(for: audio)
        let conflict = NSError(domain: "RecordingTranscript", code: 1, userInfo: [NSLocalizedDescriptionKey:
            "Das Transkript wurde zwischenzeitlich geändert. Ihre Eingabe bleibt erhalten. Bitte kopieren Sie sie und öffnen Sie das aktuelle Transkript erneut."])
        if let expected {
            try RecordingNotes.validateFile(url)
            guard try String(contentsOf: url, encoding: .utf8) == expected else { throw conflict }
            try text.write(to: url, atomically: true, encoding: .utf8)
            return
        }

        // Publish a complete new file only if no other process claimed the name while editing.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        try Data(text.utf8).write(to: temporary, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temporary) }
        if renamex_np(temporary.path, url.path, UInt32(RENAME_EXCL)) != 0 {
            let code = errno
            if code == EEXIST { throw conflict }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
