import Foundation

@main struct RecordingDragChecks {
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: "/tmp/drag-root", isDirectory: true)
        let a = root.appendingPathComponent("Audio/a.m4a")
        let b = root.appendingPathComponent("Audio/b.m4a")
        let c = root.appendingPathComponent("Audio/c.m4a")
        let available: Set<URL> = [a, b, c]
        let now = Date()
        let drag = RecordingDrag()
        var data = drag.begin(root: root, row: b, selection: [a,b], selecting: false, now: now)
        precondition(drag.take(data, root: root, available: available, now: now)?.urls == [b])
        precondition(drag.take(data, root: root, available: available, now: now) == nil)
        data = drag.begin(root: root, row: b, selection: [a,b], selecting: true, now: now)
        precondition(Set(drag.take(data, root: root, available: available, now: now)!.urls) == [a,b])
        data = drag.begin(root: root, row: c, selection: [a,b], selecting: true, now: now)
        precondition(drag.take(data, root: root, available: available, now: now)?.urls == [c])
        data = drag.begin(root: root, row: a, selection: [a], selecting: false, now: now)
        precondition(drag.take(data, root: URL(fileURLWithPath: "/tmp/other"), available: available, now: now) == nil)
        data = drag.begin(root: root, row: a, selection: [a,b], selecting: true, now: now)
        precondition(drag.take(data, root: root, available: [a], now: now) == nil)
        data = drag.begin(root: root, row: a, selection: [], selecting: false, now: now)
        precondition(drag.take(data, root: root, available: available, now: now.addingTimeInterval(121)) == nil)
        data = drag.begin(root: root, row: a, selection: [], selecting: false)
        drag.cancel()
        precondition(drag.take(data, root: root, available: available) == nil)
        precondition(drag.take(Data("/tmp/external.m4a".utf8), root: root, available: available) == nil)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let source = temporary.appendingPathComponent("Überprüfung.m4a")
        try Data("synthetic audio".utf8).write(to: source)
        let copy = try RecordingDragExport.copyAudio(source, temporaryRoot: temporary)
        precondition(copy != source && copy.lastPathComponent == source.lastPathComponent)
        let copiedData = try Data(contentsOf: copy)
        let originalData = try Data(contentsOf: source)
        precondition(copiedData == originalData)
        let provider = RecordingDragExport.provider(for: copy)
        precondition(provider.hasItemConformingToTypeIdentifier("public.file-url"))
        precondition(provider.hasItemConformingToTypeIdentifier("public.mpeg-4-audio"))
        let exportedData: Data = try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: "public.mpeg-4-audio") { url, error in
                do {
                    guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                    continuation.resume(returning: try Data(contentsOf: url))
                } catch { continuation.resume(throwing: error) }
            }
        }
        precondition(exportedData == originalData)
        try FileManager.default.removeItem(at: copy)
        precondition(FileManager.default.fileExists(atPath: source.path))
        print("PASS external audio copy and file representations")
        print("PASS drag snapshots: single/multiple mode, unselected row, one use, root change, removed item, expiry, cancellation, external payload")
    }
}
