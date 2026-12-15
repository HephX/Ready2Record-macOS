import Foundation
import UniformTypeIdentifiers

/// Opaque tickets move paired recordings internally; external consumers receive audio copies.
/// A ticket owns a snapshot; later selection changes cannot alter the move.
@MainActor
final class RecordingDrag {
    static let shared = RecordingDrag()
    static let typeIdentifier = "de.ready2record.recording-move"
    struct Snapshot {
        let root: URL
        let urls: [URL]
    }
    private var pending: (id: UUID, snapshot: Snapshot, expires: Date)?

    func begin(root: URL, row: URL, selection: Set<URL>, selecting: Bool, now: Date = Date()) -> Data {
        let urls = selecting && selection.contains(row) ? Array(selection) : [row]
        let id = UUID()
        pending = (id, Snapshot(root: root, urls: urls), now.addingTimeInterval(120))
        return Data(id.uuidString.utf8)
    }

    func take(_ data: Data, root: URL, available: Set<URL>, now: Date = Date()) -> Snapshot? {
        guard data.count <= 64, let id = UUID(uuidString: String(decoding: data, as: UTF8.self)),
              let pending, pending.id == id else { return nil }
        self.pending = nil
        guard now < pending.expires,
              pending.snapshot.root.standardizedFileURL.path == root.standardizedFileURL.path,
              !pending.snapshot.urls.isEmpty,
              Set(pending.snapshot.urls).isSubset(of: available) else { return nil }
        return pending.snapshot
    }

    func cancel() { pending = nil }
}

/// Export only a disposable audio copy, so an external move never unpairs the library.
enum RecordingDragExport {
    static func copyAudio(_ audio: URL, temporaryRoot: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let fm = FileManager.default
        let values = try audio.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadInvalidFileName) }
        // Retain exports for slow uploads; clean only our own expired UUID directories.
        let prefix = "Ready2Record-Export-"
        for directory in (try? fm.contentsOfDirectory(at: temporaryRoot, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])) ?? [] {
            guard directory.lastPathComponent.hasPrefix(prefix),
                  UUID(uuidString: String(directory.lastPathComponent.dropFirst(prefix.count))) != nil,
                  let info = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  info.isDirectory == true, info.isSymbolicLink != true,
                  let date = info.contentModificationDate, date < Date().addingTimeInterval(-86400) else { continue }
            try? fm.removeItem(at: directory)
        }
        let directory = temporaryRoot.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let destination = directory.appendingPathComponent(audio.lastPathComponent)
        do { try fm.copyItem(at: audio, to: destination); return destination }
        catch { try? fm.removeItem(at: directory); throw error }
    }
    static func provider(for copy: URL) -> NSItemProvider {
        let provider = NSItemProvider(object: copy as NSURL)
        provider.suggestedName = copy.lastPathComponent
        provider.registerFileRepresentation(forTypeIdentifier: UTType.mpeg4Audio.identifier,
                                            fileOptions: [], visibility: .all) { completion in
            completion(copy, false, nil)
            return nil
        }
        return provider
    }
}
