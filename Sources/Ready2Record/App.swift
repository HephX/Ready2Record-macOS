import AppKit
import AVKit
import SwiftUI


func formatTime(_ t: TimeInterval) -> String {
    let s = Int(max(t, 0).rounded(.down))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}

/// Ersatz für @State: das SwiftUI-Makro-Plugin ist ohne Xcode-IDE nicht verfügbar.
final class Box<T>: ObservableObject {
    @Published var value: T
    init(_ value: T) { self.value = value }
}

struct FolderTarget: Identifiable {
    let root: URL
    let folder: String
    var id: String { root.path + "/" + folder }
}

struct ContentView: View {
    @AppStorage(AppLanguage.preferenceKey) private var interfaceLanguage = AppLanguage.defaultValue.rawValue
    private var interfaceLocale: Locale { Locale(identifier: interfaceLanguage) }
    @ObservedObject var updateManager: UpdateManager
    @StateObject private var settingsVisible = Box(false)
    @StateObject private var searchQuery = Box("")
    @StateObject private var filterBox = Box(RecordingFilter())
    @StateObject private var showFilters = Box(false)
    @ObservedObject private var close = CloseIntegration.shared
    @ObservedObject private var location = RecordingLocation.shared
    @StateObject private var recorder = RecorderViewModel.shared
    @StateObject private var library = RecordingLibrary()
    // Keep a player per window. Only PlayerView observes playback position changes.
    @StateObject private var playerBox = Box(PlayerModel())
    private var player: PlayerModel { playerBox.value }
    @StateObject private var transcriber = TranscriptionManager()
    @StateObject private var selectionBox = Box<Set<URL>>([])
    @StateObject private var selectingBox = Box(false)
    @StateObject private var pendingDeletion = Box<[URL]>([])
    @StateObject private var deletionError = Box<String?>(nil)
    @StateObject private var renamingBox = Box<URL?>(nil)
    @StateObject private var folderBox = Box<String?>(nil)
    @StateObject private var folderSheet = Box(false)
    @StateObject private var moveSheet = Box(false)
    @StateObject private var folderRename = Box<FolderTarget?>(nil)
    @StateObject private var folderDeletion = Box<FolderTarget?>(nil)
    @AppStorage("recordingSort.v1") private var sortPreference = RecordingSort.newest.rawValue
    private var visible: RecordingLibrary.Listing {
        library.listing(folder: folderBox.value, search: searchQuery.value,
                        sort: RecordingSort(rawValue: sortPreference) ?? .newest, filter: filterBox.value)
    }
    private func folderLabel(_ name: String, icon: String, folder: String?) -> some View {
        let (direct, total) = library.count(in: folder)
        return Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).lineLimit(1)
                Text(total > direct ? L("\(direct) direkt · \(total) gesamt", "\(direct) direct · \(total) total") : "\(direct) \(direct == 1 ? L("Aufnahme") : L("Aufnahmen"))")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        } icon: { Image(systemName: icon) }
    }
    private var selection: URL? {
        get { selectionBox.value.count == 1 ? selectionBox.value.first : nil }
        nonmutating set {
            let next: Set<URL> = newValue.map { [$0] } ?? []
            if selectionBox.value != next { selectionBox.value = next }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            NavigationSplitView {
                foldersSidebar.navigationSplitViewColumnWidth(min: settingsVisible.value ? 320 : 180, ideal: settingsVisible.value ? 350 : 210, max: settingsVisible.value ? 420 : 300)
            } content: {
                sidebar.navigationSplitViewColumnWidth(min: 260, ideal: 300, max: 400)
            } detail: {
                detail
            }
            .disabled(location.isMutatingFiles || location.isChanging)
            if let message = location.availabilityMessage {
                HStack(alignment: .top) {
                    Label(L(message), systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(L("Einstellungen …")) { settingsVisible.value = true }
                }
                .font(.callout).padding(12).background(.orange.opacity(0.1))
            }
        }
        .background(LinearGradient(colors: [Color.accentColor.opacity(0.08), Color(nsColor: .windowBackgroundColor)], startPoint: .topLeading, endPoint: .bottomTrailing))
        .frame(minWidth: 1000, minHeight: 560)
        .focusedSceneValue(\.settingsSidebar, $settingsVisible.value)
        .onReceive(NotificationCenter.default.publisher(for: CloseIntegration.didDelete)) { event in
            if let url = event.object as? URL { recorder.recordingDeleted(url) }
        }
        .onReceive(NotificationCenter.default.publisher(for: CloseIntegration.didRename)) { event in
            if let oldURL = event.object as? URL, let newURL = event.userInfo?["newURL"] as? URL {
                recorder.recordingRenamed(from: oldURL, to: newURL)
            }
        }
        .sheet(item: Binding(get: { close.pendingContacts.first }, set: { _ in })) { choice in
            CloseContactSheet(choice: choice, close: close)
                .environment(\.isEnabled, true)
        }
        .sheet(isPresented: $folderSheet.value) {
            FolderActionSheet(folders: library.folders, initial: folderBox.value ?? "", creating: true) { name, parent in
                try await createFolder(name, parent: parent)
            }
        }
        .sheet(isPresented: $moveSheet.value) {
            FolderActionSheet(folders: library.folders, initial: folderBox.value ?? "", creating: false) { _, destination in
                try await moveSelection(to: destination)
            }
        }
        .sheet(item: $folderRename.value) { target in
            FolderRenameSheet(initial: target.folder.components(separatedBy: "/").last ?? target.folder) { name in
                try await changeFolder(target, name: name)
            }
        }
        .confirmationDialog(L("Ordner löschen?"), isPresented: Binding(
            get: { folderDeletion.value != nil }, set: { if !$0 { folderDeletion.value = nil } }), titleVisibility: .visible) {
            Button(L("Ordner in den Papierkorb"), role: .destructive) {
                guard let target = folderDeletion.value else { return }
                folderDeletion.value = nil
                Task {
                    do { try await changeFolder(target, name: nil) }
                    catch { DiagnosticLog.shared.record("App.error", error: error); deletionError.value = error.localizedDescription }
                }
            }
            Button(L("Abbrechen"), role: .cancel) { folderDeletion.value = nil }
        } message: {
            Text(L("„\(folderDeletion.value?.folder ?? "")“ mit allen Unterordnern, Aufnahmen, Transkripten und Notizen wird in den Papierkorb verschoben.", "“\(folderDeletion.value?.folder ?? "")” and all its subfolders, recordings, transcripts and notes will be moved to Trash."))
        }
        .onChange(of: folderBox.value) { _, _ in selection = nil }

        .sheet(isPresented: $transcriber.showSetup) {
            TranscriptionSetupView(manager: transcriber)
        }
        .confirmationDialog(L("Ausgewählte Aufnahmen löschen?"),
                            isPresented: Binding(get: { !pendingDeletion.value.isEmpty },
                                                 set: { if !$0 { pendingDeletion.value = [] } }),
                            titleVisibility: .visible) {
            Button(pendingDeletion.value.count == 1 ? L("Aufnahme in den Papierkorb") : L("\(pendingDeletion.value.count) Aufnahmen in den Papierkorb", "Move \(pendingDeletion.value.count) recordings to Trash"), role: .destructive) {
                let urls = pendingDeletion.value
                pendingDeletion.value = []
                Task { await deleteRecordings(urls) }
            }
            Button(L("Abbrechen"), role: .cancel) { pendingDeletion.value = [] }
        } message: {
            Text(L("Die ausgewählten Aufnahmen und ihre vorhandenen Transkripte und Notizen werden in den Papierkorb verschoben."))
        }
        .alert(L("Vorgang nicht vollständig möglich"),
               isPresented: Binding(get: { deletionError.value != nil },
                                    set: { if !$0 { deletionError.value = nil } })) {
            Button("OK") { deletionError.value = nil }
        } message: { Text(L(deletionError.value ?? "")) }
        .task {
            transcriber.onFinished = { _ in await library.reload() }
            await location.refreshAvailability()
            if location.availabilityMessage == nil && !location.isCustom && location.activeOperations == 0 {
                FileNameMigration.run(in: location.paths)
            }
            await refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: RecorderViewModel.willStart)) { _ in player.stop() }
        .onReceive(NotificationCenter.default.publisher(for: RecorderViewModel.didSave)) { notification in
            guard let url = notification.object as? URL else { return }
            Task { @MainActor in
                await library.reload()
                resetSearchAndFilters()
                folderBox.value = nil
                selection = url
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            transcriber.terminate()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: RecordingLocation.willChange)) { _ in
            player.load(nil)
            RecordingDrag.shared.cancel()
            selectingBox.value = false
            selection = nil
            renamingBox.value = nil
            pendingDeletion.value = []
            folderRename.value = nil
            folderDeletion.value = nil
            folderBox.value = nil
            folderSheet.value = false
            moveSheet.value = false
            resetSearchAndFilters()
            library.invalidate()
        }
        .onReceive(NotificationCenter.default.publisher(for: RecordingLocation.didChange)) { _ in
            Task { await refresh() }
        }
        .onChange(of: visible.urls) { _, urls in
            if !selectionBox.value.isSubset(of: urls) { selectionBox.value.formIntersection(urls) }
        }
        .onChange(of: searchQuery.value) { _, _ in
            renamingBox.value = nil
        }
        .onChange(of: filterBox.value) { _, _ in renamingBox.value = nil }
        .onChange(of: selectionBox.value) { _, _ in player.load(selection) }
        .onReceive(NotificationCenter.default.publisher(for: RecordingTrash.willChange)) { _ in
            player.load(nil)
            renamingBox.value = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: RecordingTrash.didChange)) { notification in
            if let audio = notification.object as? URL { transcriber.forget(audio) }
            Task { await refresh(); player.load(selection) }
        }
    }

    private func resetSearchAndFilters() {
        searchQuery.value = ""
        showFilters.value = false
        filterBox.value = RecordingFilter()
    }

    private func rename(_ item: RecordingItem, to newName: String) throws {
        guard location.activeOperations == 0, !location.isChanging, transcriber.statuses[item.url]?.isActive != true else { throw RenameError.failed }
        let wasSelected = selection == item.url
        if wasSelected { player.stop() }
        let newURL = try library.rename(item, to: newName)
        transcriber.forget(item.url)
        if wasSelected { selection = newURL }
        Task { await library.reload() }
    }

    /// Liefert eine Fehlermeldung, falls das Umbenennen scheitert.
    private func commitRename(_ item: RecordingItem, _ text: String) -> String? {
        do {
            try rename(item, to: text)
            renamingBox.value = nil
            return nil
        } catch {
            DiagnosticLog.shared.record("App.error", error: error)
            return error.localizedDescription
        }
    }

    private func refresh() async {
        await location.refreshAvailability()
        await library.reload()
        selectionBox.value.formIntersection(Set(library.items.map(\.url)))
        if let folder = folderBox.value, !folder.isEmpty, !library.folders.contains(folder) { folderBox.value = nil }
    }

    private var canDelete: Bool {
        !selectionBox.value.isEmpty && location.activeOperations == 0 && !location.isChanging
            && !recorder.isBusy && !transcriber.isBusy && renamingBox.value == nil
    }

    private func requestDeletion() {
        guard canDelete else { return }
        pendingDeletion.value = library.items.map(\.url).filter { selectionBox.value.contains($0) }
    }

    private func deleteRecordings(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        do {
            // Recheck when confirming: recording/setup may have started while the dialog was open.
            let token = try location.beginOperation(exclusive: true)
            defer { location.endOperation(token) }
            let known = Set(library.items.map(\.url))
            let targets = urls.filter { known.contains($0) && RecordingPaths.containing($0).root.standardizedFileURL.path == location.root.standardizedFileURL.path }
            NotificationCenter.default.post(name: RecordingTrash.willChange, object: nil)
            let result = await Task.detached { RecordingTrash.remove(targets) }.value
            selectionBox.value.subtract(result.removed)
            for url in result.removed { transcriber.forget(url) }
            await library.reload()
            if !result.failures.isEmpty { deletionError.value = result.failures.joined(separator: "\n") }
            NotificationCenter.default.post(name: RecordingTrash.didChange, object: nil)
        } catch RecordingLocationError.busy {
            deletionError.value = "Während einer Aufnahme, Transkription, Einrichtung oder Ordneränderung können keine Aufnahmen gelöscht werden. Bitte versuchen Sie es danach erneut."
        } catch { DiagnosticLog.shared.record("App.error", error: error); deletionError.value = error.localizedDescription }
    }

    private var canMoveRecordings: Bool {
        location.activeOperations == 0 && !location.isChanging && !recorder.isBusy
            && !transcriber.isBusy && renamingBox.value == nil
    }

    private func dragProvider(for row: URL) -> NSItemProvider {
        DiagnosticLog.shared.record("library.drag.requested")
        guard canMoveRecordings else { return NSItemProvider() }
        let data = RecordingDrag.shared.begin(root: location.root, row: row,
            selection: selectionBox.value, selecting: selectingBox.value)
        let provider: NSItemProvider
        do { provider = RecordingDragExport.provider(for: try RecordingDragExport.copyAudio(row)) }
        catch {
            RecordingDrag.shared.cancel()
            deletionError.value = L("Die Audiodatei konnte nicht zum Ziehen bereitgestellt werden.", "The audio file could not be prepared for dragging.")
            return NSItemProvider()
        }
        provider.registerDataRepresentation(forTypeIdentifier: RecordingDrag.typeIdentifier,
                                             visibility: .ownProcess) { completion in
            completion(data, nil)
            return nil
        }
        return provider
    }

    private func folderDropTarget(_ name: String, icon: String, folder: String) -> some View {
        RecordingFolderDropTarget(enabled: canMoveRecordings, receive: { providers in
            DiagnosticLog.shared.record("library.drop.received", code: providers.count)
            guard canMoveRecordings, providers.count == 1, let provider = providers.first else { return false }
            let root = location.root
            provider.loadDataRepresentation(forTypeIdentifier: RecordingDrag.typeIdentifier) { data, error in
                Task { @MainActor in
                    guard let data, error == nil, canMoveRecordings,
                          root.standardizedFileURL.path == location.root.standardizedFileURL.path,
                          let snapshot = RecordingDrag.shared.take(data, root: root, available: Set(library.items.map(\.url))) else {
                        deletionError.value = "Die Aufnahme kann gerade nicht verschoben werden. Bitte ziehen Sie sie erneut auf den Zielordner."
                        return
                    }
                    do { try await moveRecordings(snapshot.urls, root: snapshot.root, to: folder) }
                    catch {
                        DiagnosticLog.shared.record("library.drop.failed", error: error)
                        deletionError.value = error.localizedDescription
                        await refresh()
                    }
                }
            }
            return true
        }) {
            Button { folderBox.value = folder } label: {
                folderLabel(name, icon: icon, folder: folder)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(folderBox.value == folder ? Color.accentColor.opacity(0.18) : .clear))
            }.buttonStyle(.plain)
        }
        .simultaneousGesture(TapGesture().onEnded { folderBox.value = folder })
    }

    private var foldersSidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            if settingsVisible.value {
                RecordingSettingsView(location: location, updateManager: updateManager) { settingsVisible.value = false }
            } else {
            List {
                Button { folderBox.value = nil } label: {
                    folderLabel(L("Alle Aufnahmen"), icon: "square.stack", folder: nil)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                        .background(RoundedRectangle(cornerRadius: 6)
                            .fill(folderBox.value == nil ? Color.accentColor.opacity(0.18) : .clear))
                }.buttonStyle(.plain)
                folderDropTarget(L("Eingang"), icon: "tray", folder: "").tag("")
                Text(L("Ordner")).font(.caption).foregroundStyle(.secondary).padding(.top, 12)
                Group {
                    ForEach(library.folders, id: \.self) { folder in
                        folderDropTarget(folder.components(separatedBy: "/").last ?? folder, icon: "folder", folder: folder)
                            .padding(.leading, CGFloat(folder.components(separatedBy: "/").count - 1) * 12)
                            .help(folder).tag(folder)
                            .contextMenu {
                                Button(L("Im Finder öffnen")) {
                                    NSWorkspace.shared.open(RecordingPaths(root: location.root, folder: folder).audio)
                                }
                                Button(L("Umbenennen …")) { folderRename.value = FolderTarget(root: location.root, folder: folder) }
                                    .disabled(location.activeOperations > 0 || location.isChanging)
                                Divider()
                                Button(L("Löschen …"), role: .destructive) { folderDeletion.value = FolderTarget(root: location.root, folder: folder) }
                                    .disabled(location.activeOperations > 0 || location.isChanging)
                            }
                    }
                }
            }
            .listStyle(.sidebar)
            }
            VStack(alignment: .leading, spacing: 10) {
                if !settingsVisible.value {
                Button { folderSheet.value = true } label: {
                    Label(L("Neuer Ordner"), systemImage: "folder.badge.plus")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(location.activeOperations > 0 || location.isChanging)
                .help(L("Neue Aufnahmen landen im Eingang."))
                }
                SidebarRecordingControls(settingsVisible: $settingsVisible.value, model: recorder)
            }
            .padding(.horizontal, 12).padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }.navigationTitle(settingsVisible.value ? L("Einstellungen") : L("Bibliothek"))
    }

    private func changeFolder(_ target: FolderTarget, name: String?) async throws {
        guard target.root == location.root else { throw RecordingFolderError.unavailable }
        let token = try location.beginOperation(exclusive: true)
        defer { location.endOperation(token) }
        let selectedFolder = folderBox.value
        let affected = library.items.filter {
            let folder = $0.folder
            return folder == target.folder || folder.hasPrefix(target.folder + "/")
        }.map(\.url)
        NotificationCenter.default.post(name: RecordingTrash.willChange, object: nil)
        defer { NotificationCenter.default.post(name: RecordingTrash.didChange, object: nil) }
        do {
            let replacement: String? = try await Task.detached {
                if let name { return try RecordingFolders.rename(target.folder, to: name, root: target.root) }
                try RecordingFolders.trash(target.folder, root: target.root)
                return nil
            }.value
            for url in affected { transcriber.forget(url) }
            selectionBox.value.subtract(affected)
            await library.reload()
            if let selectedFolder, selectedFolder == target.folder || selectedFolder.hasPrefix(target.folder + "/") {
                folderBox.value = replacement.map { $0 + selectedFolder.dropFirst(target.folder.count) }
            }
        } catch {
            DiagnosticLog.shared.record("App.error", error: error)
            await refresh()
            throw error
        }
    }

    private func createFolder(_ name: String, parent: String) async throws {
        let token = try location.beginOperation(exclusive: true)
        defer { location.endOperation(token) }
        let paths = location.paths
        let created = try await Task.detached {
            try paths.prepare(createRoot: false)
            return try RecordingFolders.create(name, parent: parent, root: paths.root)
        }.value
        await library.reload()
        folderBox.value = created
        NotificationCenter.default.post(name: RecordingTrash.didChange, object: nil)
    }

    private func moveSelection(to destination: String) async throws {
        try await moveRecordings(Array(selectionBox.value), root: location.root, to: destination)
    }

    private func moveRecordings(_ urls: [URL], root: URL, to destination: String) async throws {
        guard root.standardizedFileURL.path == location.root.standardizedFileURL.path else {
            throw RecordingFolderError.unavailable
        }
        let token = try location.beginOperation(exclusive: true)
        defer { location.endOperation(token) }
        DiagnosticLog.shared.record("library.move.requested", code: urls.count)
        NotificationCenter.default.post(name: RecordingTrash.willChange, object: nil)
        defer { NotificationCenter.default.post(name: RecordingTrash.didChange, object: nil) }
        _ = try await Task.detached { try RecordingFolders.move(urls, to: destination, root: root) }.value
        for url in urls { transcriber.forget(url) }
        await library.reload()
        folderBox.value = destination
        selectionBox.value = []
    }

    private var sidebar: some View {
        Group {
            if library.items.isEmpty {
                ContentUnavailableView(L("Keine Aufnahmen"), systemImage: "waveform",
                                       description: Text(L("Starten Sie unten eine Aufnahme. Gespeicherte Aufnahmen erscheinen hier.")))
            } else {
                VStack(spacing: 0) {
                    searchAndFilters
                    HStack {
                        Text(L("\(selectionBox.value.count) ausgewählt", "\(selectionBox.value.count) selected")).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button { moveSheet.value = true } label: { Image(systemName: "folder") }
                            .help(L("Auswahl verschieben")).disabled(!canDelete)
                        Button(role: .destructive, action: requestDeletion) {
                            Label(L("Löschen"), systemImage: "trash")
                        }
                        .disabled(!canDelete)
                    }.padding(8)
                    HStack(spacing: 8) {
                        Menu {
                            ForEach(RecordingSort.allCases) { sort in
                                Button { sortPreference = sort.rawValue } label: {
                                    if sort.rawValue == sortPreference { Label(L(sort.title), systemImage: "checkmark") }
                                    else { Text(L(sort.title)) }
                                }
                            }
                        } label: {
                            Label(L((RecordingSort(rawValue: sortPreference) ?? .newest).title), systemImage: "arrow.up.arrow.down")
                        }.fixedSize().help(L("Sortieren: Name A–Z, längste oder neueste zuerst"))
                        Button(selectingBox.value ? L("Fertig") : L("Auswählen")) {
                            renamingBox.value = nil
                            selectingBox.value.toggle()
                            if !selectingBox.value {
                                selection = visible.items.first(where: { selectionBox.value.contains($0.url) })?.url
                            }
                        }
                        Spacer()
                        if selectingBox.value {
                            Button(L("Alle")) { selectionBox.value = visible.urls }
                                .help(L("Alle sichtbaren Aufnahmen auswählen"))
                                .disabled(visible.items.isEmpty)
                        }
                    }.padding(.horizontal, 8).padding(.bottom, 8)
                    List(visible.items, selection: Binding<URL?>(
                        get: { selectingBox.value ? nil : selection },
                        set: { if !selectingBox.value { selection = $0 } }
                    )) { item in
                        HStack(spacing: 0) {
                            if selectingBox.value {
                                Button {
                                    if selectionBox.value.contains(item.url) { selectionBox.value.remove(item.url) }
                                    else { selectionBox.value.insert(item.url) }
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: selectionBox.value.contains(item.url) ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(selectionBox.value.contains(item.url) ? Color.accentColor : Color.secondary)
                                        recordingRow(item)
                                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                    .accessibilityLabel(item.name)
                                    .accessibilityValue(selectionBox.value.contains(item.url) ? L("Ausgewählt", "Selected") : L("Nicht ausgewählt", "Not selected"))
                            } else { recordingRow(item) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .tag(item.url)
                        .onDrag { dragProvider(for: item.url) }
                        .simultaneousGesture(TapGesture().onEnded {
                            if !selectingBox.value { selection = item.url }
                        })
                        .contextMenu {
                            Button(L("Umbenennen")) { selection = item.url; renamingBox.value = item.url }
                                .disabled(location.isMutatingFiles || transcriber.statuses[item.url]?.isActive == true)
                            Button(L("Im Finder anzeigen")) { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                            if item.transcript != nil {
                                Button(L("Transkript im Finder anzeigen")) {
                                    NSWorkspace.shared.activateFileViewerSelecting([Storage.transcriptURL(for: item.url)])
                                }
                            }
                            Divider()
                            Button(L("Verschieben …")) {
                                if !selectionBox.value.contains(item.url) { selection = item.url }
                                moveSheet.value = true
                            }.disabled(location.activeOperations > 0 || location.isChanging)
                            Button(L("In den Papierkorb …"), role: .destructive) {
                                if !selectionBox.value.contains(item.url) { selection = item.url }
                                requestDeletion()
                            }
                            .disabled(location.activeOperations > 0 || location.isChanging || renamingBox.value != nil)

                        }
                    }
                    .overlay {
                        if visible.items.isEmpty && (filterBox.value.isActive || !searchQuery.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                            VStack(spacing: 8) {
                                Text(L("Keine passenden Aufnahmen", "No matching recordings")).foregroundStyle(.secondary)
                                Button(L("Alles zurücksetzen", "Clear all")) { resetSearchAndFilters() }
                            }
                        }
                    }
                    .disabled(location.isMutatingFiles)
                    .onDeleteCommand(perform: requestDeletion)
                    Text(selectingBox.value ? L("Aufnahmen zum Markieren anklicken") : L("Zum Verschieben auf einen Ordner ziehen · Mehrere: „Auswählen“"))
                        .font(.caption).foregroundStyle(.secondary).padding(8)
                }
            }
        }
        .navigationTitle(folderBox.value.map { $0.isEmpty ? L("Eingang") : $0.components(separatedBy: "/").last! } ?? L("Alle Aufnahmen"))
    }

    private var searchAndFilters: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(L("Aufnahmen suchen", "Search recordings"), text: $searchQuery.value)
                        .textFieldStyle(.plain)
                        .accessibilityLabel(L("Aufnahmen nach Namen suchen", "Search recordings by name"))
                    if !searchQuery.value.isEmpty {
                        Button { searchQuery.value = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(L("Suche löschen", "Clear search"))
                        .accessibilityLabel(L("Suche löschen", "Clear search"))
                    }
                }
                .padding(8)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                Button { showFilters.value = true } label: {
                    Label(L("Filter", "Filter"), systemImage: filterBox.value.isActive
                          ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                        .foregroundStyle(filterBox.value.isActive ? Color.accentColor : Color.primary)
                }
                .fixedSize()
                .help(L("Nach Datum und Dauer filtern", "Filter by date and duration"))
                .popover(isPresented: $showFilters.value, arrowEdge: .trailing) {
                    RecordingFilterPopover(filter: $filterBox.value, locale: interfaceLocale,
                        candidates: library.filterCandidates(folder: folderBox.value, search: searchQuery.value))
                }
            }
            if filterBox.value.isActive {
                RecordingFilterSummary(filter: $filterBox.value, count: visible.items.count, locale: interfaceLocale)
            }
        }
        .padding(8)
    }

    private func recordingRow(_ item: RecordingItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if renamingBox.value == item.url {
                RenameField(initial: item.name,
                            onCommit: { commitRename(item, $0) },
                            onCancel: { renamingBox.value = nil })
            } else {
                Text(item.name).lineLimit(1)
            }
            HStack {
                Text(item.date.formatted(.dateTime.day().month(.abbreviated).year().hour().minute().locale(interfaceLocale)))
                Spacer()
                Text(item.duration.map(formatTime) ?? "–")
            }
            .font(.caption).foregroundStyle(.secondary)
            transcriptStatus(for: item)
        }
        .padding(.vertical, 2)
    }


    @ViewBuilder private func transcriptStatus(for item: RecordingItem) -> some View {
        switch transcriber.statuses[item.url] {
        case .failed:
            Label(L("Transkription fehlgeschlagen"), systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.red)
        case .some(let status):
            TranscriptionProgress(status: status, compact: true)
        case nil:
            if item.transcript != nil {
                Label(L("Transkript vorhanden"), systemImage: "checkmark")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var detail: some View {
        if let selection, let item = library.item(at: selection) {
            PlayerView(item: item, player: player, transcriber: transcriber, locked: recorder.isBusy || location.isMutatingFiles) { newName in
                try rename(item, to: newName)
            }
            .id(item.url)
        } else if selectionBox.value.count > 1 {
            ContentUnavailableView(L("\(selectionBox.value.count) Aufnahmen ausgewählt", "\(selectionBox.value.count) recordings selected"), systemImage: "checkmark.circle",
                                   description: Text(L("Sie können die Auswahl gemeinsam verschieben oder löschen. Audio, Transkript und Notiz bleiben zusammen.")))
        } else {
            ContentUnavailableView(L("Keine Aufnahme ausgewählt"), systemImage: "play.circle",
                                   description: Text(L("Wählen Sie links eine Aufnahme aus, um sie anzuhören.")))
        }
    }
}

struct RenameField: View {
    @AppStorage(AppLanguage.preferenceKey) private var interfaceLanguage = AppLanguage.defaultValue.rawValue
    let initial: String
    let onCommit: (String) -> String?
    let onCancel: () -> Void
    @StateObject private var text = Box("")
    @StateObject private var error = Box<String?>(nil)
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            TextField(L("Name"), text: $text.value)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { error.value = onCommit(text.value) }
                .onExitCommand(perform: onCancel)
                .onAppear { text.value = initial; focused = true }
                .onChange(of: focused) { _, now in if !now { onCancel() } }
            if let e = error.value { Text(L(e)).font(.caption).foregroundStyle(.red) }
        }
    }
}

private struct TranscriptionProgress: View {
    let status: TranscriptionManager.Status
    var compact = false

    private var title: String {
        switch status {
        case .checkingModel: return L("Modell wird geprüft …", "Checking model…")
        case .loadingModel: return L("Modell wird geladen …")
        case .transcribing(percent: 100): return L("Transkript gespeichert", "Transcript saved")
        case .transcribing: return L("Wird transkribiert …")
        case .failed: return L("Transkription fehlgeschlagen")
        }
    }

    private var percent: Int? {
        if case .transcribing(let value) = status { return value }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                if compact && percent == nil { ProgressView().controlSize(.mini) }
                Text(title)
                if let percent {
                    if !compact { Spacer() }
                    Text(L("\(percent) %", "\(percent)%")).monospacedDigit()
                }
            }
            .font(compact ? .caption : .callout)
            .foregroundStyle(.secondary)
            if !compact {
                ProgressView(value: percent.map { Double($0) }, total: 100)
                    .progressViewStyle(.linear)
                    .accessibilityLabel(title)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PlayerView: View {
    @AppStorage(AppLanguage.preferenceKey) private var interfaceLanguage = AppLanguage.defaultValue.rawValue
    let item: RecordingItem
    @ObservedObject var player: PlayerModel
    @ObservedObject var transcriber: TranscriptionManager
    let locked: Bool
    let onRename: (String) throws -> Void
    @StateObject private var editingBox = Box(false)
    @StateObject private var nameBox = Box("")
    @StateObject private var renameErrorBox = Box<String?>(nil)
    @StateObject private var scrubbingBox = Box(false)
    @StateObject private var scrubValueBox = Box(0.0)
    @StateObject private var transcriptExpanded = Box(true)
    @StateObject private var transcriptEditor = TranscriptEditor()
    private var scrubbing: Bool { scrubbingBox.value }
    private var scrubValue: Double { scrubValueBox.value }

    var body: some View {
        VStack(spacing: 16) {
            playback
                .padding(24).frame(maxWidth: .infinity)
                .modifier(LibraryGlass())
                .disabled(locked || (player.video == nil && player.duration == 0))
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    transcriptSection
                        .sheet(isPresented: Binding(get: { transcriptEditor.audio != nil }, set: { if !$0 { transcriptEditor.close() } })) {
                            TranscriptEditSheet(model: transcriptEditor)
                                .environment(\.isEnabled, true) // The editor owns the lock that disables the underlying library.
                        }
                    RecordingNoteSection(audio: item.url)
                        .id(item.url)
                }
                .padding(2)
            }
        }
        .padding(32)
        .frame(maxWidth: 640, maxHeight: .infinity)
    }

    private var transcriptSection: some View {
        let status = transcriber.statuses[item.url]
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { transcriptExpanded.value.toggle() } label: {
                    Label(L("Transkript"), systemImage: transcriptExpanded.value ? "chevron.down" : "chevron.right")
                        .font(.headline)
                }
                .buttonStyle(.plain)
                .accessibilityValue(transcriptExpanded.value ? "Aufgeklappt" : "Zugeklappt")
                Spacer()
                Button {
                    NSWorkspace.shared.open(URL(string: "https://gemini.google.com/")!)
                } label: { Label("Gemini", systemImage: "arrow.up.right.square") }
                .help(L("Google Gemini im Browser öffnen", "Open Google Gemini in your browser"))
                .accessibilityLabel(L("Google Gemini im Browser öffnen", "Open Google Gemini in your browser"))
                if let text = item.transcript {
                    Button { transcriber.request(item.url) } label: { Image(systemName: "arrow.clockwise") }
                        .help(L("Erneut transkribieren"))
                        .accessibilityLabel(L("Erneut transkribieren"))
                        .disabled(transcriber.isBusy)
                    Button { Task { await transcriptEditor.open(item.url) } } label: { Image(systemName: "pencil") }
                        .buttonStyle(.borderless)
                        .help(L("Transkript bearbeiten"))
                        .accessibilityLabel(L("Transkript bearbeiten"))
                        .disabled(transcriber.isBusy || locked)
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless)
                    .help(L("Transkript kopieren"))
                    .accessibilityLabel(L("Transkript kopieren"))
                }
            }
            if let status, status.isActive {
                TranscriptionProgress(status: status)
            }
            if let message = transcriptEditor.error, transcriptEditor.audio == nil {
                Text(L(message)).foregroundStyle(.red)
            }
            if case .failed(let message)? = status {
                Text(L(message)).foregroundStyle(.red).textSelection(.enabled)
            }
            if transcriptExpanded.value {
                if let text = item.transcript {
                    Text(text).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                } else if status?.isActive != true {
                    ViewThatFits(in: .horizontal) {
                        HStack { transcriptActions }
                        VStack(alignment: .leading) { transcriptActions }
                    }
                }
            }
        }
    }

    @ViewBuilder private var transcriptActions: some View {
        Button(L("Transkribieren")) { transcriber.request(item.url) }
            .disabled(transcriber.isBusy)
        Button {
            Task { await transcriptEditor.open(item.url, allowCreation: true) }
        } label: {
            Label(L("Transkript einfügen"), systemImage: "doc.on.clipboard")
        }
        .disabled(transcriber.isBusy || locked)
    }

    @ViewBuilder private var renameHeader: some View {
        if editingBox.value {
            HStack {
                TextField(L("Name"), text: $nameBox.value)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(commitRename)
                Button(L("Speichern"), action: commitRename)
                    .keyboardShortcut(.defaultAction)
                Button(L("Abbrechen")) { editingBox.value = false; renameErrorBox.value = nil }
                    .keyboardShortcut(.cancelAction)
            }
        } else {
            HStack(spacing: 6) {
                Text(item.name).font(.title2.bold())
                Button {
                    nameBox.value = item.name
                    renameErrorBox.value = nil
                    editingBox.value = true
                } label: { Image(systemName: "pencil") }
                    .buttonStyle(.borderless)
                    .help(L("Umbenennen (Audio, Transkript und Notiz)"))
                    .disabled(transcriber.statuses[item.url]?.isActive == true)
            }
        }
        if let e = renameErrorBox.value { Text(L(e)).font(.callout).foregroundStyle(.red) }
    }

    private func commitRename() {
        do {
            try onRename(nameBox.value)
            editingBox.value = false
            renameErrorBox.value = nil
        } catch {
            DiagnosticLog.shared.record("App.error", error: error)
            renameErrorBox.value = error.localizedDescription
        }
    }

    private var playback: some View {
        VStack(spacing: 20) {
            VStack(spacing: 4) {
                renameHeader
                Text("\(item.date.formatted(date: .long, time: .shortened)) · \(formatTime(player.duration > 0 ? player.duration : item.duration ?? 0))")
                    .foregroundStyle(.secondary)
            }
            if let video = player.video {
                VideoPlayer(player: video)
                    .aspectRatio(16.0 / 9, contentMode: .fit)
                    .frame(maxHeight: 230)
                    .allowsHitTesting(!locked)
            } else {
                audioControls
            }
            if locked {
                Text(L("Wiedergabe ist während der Aufnahme gesperrt.")).font(.callout).foregroundStyle(.secondary)
            }
            if let e = player.errorMessage {
                Text(L(e)).foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder private var audioControls: some View {
        VStack(spacing: 4) {
            Slider(value: Binding(get: { scrubbing ? scrubValue : player.currentTime }, set: { scrubValueBox.value = $0 }),
                   in: 0...max(player.duration, 0.01)) { editing in
                scrubbingBox.value = editing
                if !editing { player.seek(to: scrubValue) }
            }
            HStack {
                Text(formatTime(scrubbing ? scrubValue : player.currentTime))
                Spacer()
                Text(formatTime(player.duration))
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        Button(action: player.togglePlay) {
            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.title).frame(width: 44, height: 32)
        }
        .controlSize(.large)
        .keyboardShortcut(.space, modifiers: [])
        .help(player.isPlaying ? L("Pause") : L("Wiedergabe"))
    }
}

struct SidebarRecordingControls: View {
    @AppStorage(AppLanguage.preferenceKey) private var interfaceLanguage = AppLanguage.defaultValue.rawValue
    @AppStorage(ManualRecordingMode.preferenceKey) private var manualMode: ManualRecordingMode = .audio
    @Binding var settingsVisible: Bool
    @ObservedObject private var close = CloseIntegration.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var confirmDiscard = Box(false)
    @ObservedObject private var location = RecordingLocation.shared
    @ObservedObject var model: RecorderViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                status
                if close.enabled && !close.message.isEmpty {
                    Text(L(close.message)).lineLimit(3).help(close.message)
                }
            }.font(.caption).frame(maxWidth: .infinity, alignment: .leading)
            Button(action: model.toggleSession) {
                HStack(spacing: 8) {
                    if model.sessionActive {
                        TimelineView(.animation(minimumInterval: 0.1, paused: reduceMotion)) { context in
                            Circle().fill(.red)
                                .frame(width: 9, height: 9)
                                .opacity(reduceMotion ? 1 : 0.65 + 0.35 * sin(context.date.timeIntervalSinceReferenceDate * .pi))
                        }.accessibilityHidden(true)
                    }
                    VStack(spacing: 2) {
                        Text(model.sessionActive ? L("Session beenden") : L("Session starten"))
                        if model.sessionActive {
                            Text(L(model.sessionStatus)).font(.caption2).lineLimit(2)
                        }
                    }
                }.frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityValue(model.sessionActive ? "Session aktiv: " + model.sessionStatus : "Session inaktiv")
            .disabled(!model.sessionActive && (model.isBusy || location.isChanging))
            .help(L("Erkennt Anruf-Audio von Telefon und FaceTime und nimmt es während dieser Session automatisch auf."))
            HStack(spacing: 4) {
                Button { model.toggle(mode: manualMode) } label: {
                    Label(title, systemImage: manualMode == .video && !model.isBusy ? "video" : "record.circle")
                        .frame(maxWidth: .infinity)
                }
                .disabled(model.buttonDisabled || location.isChanging)
                if !model.isBusy {
                    Menu {
                        Picker(L("Aufnahmemodus"), selection: $manualMode) {
                            Text(L("Nur Audio")).tag(ManualRecordingMode.audio)
                            Text(L("Meeting mit Video")).tag(ManualRecordingMode.video)
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } label: { Image(systemName: "chevron.down") }
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel(L("Aufnahmemodus"))
                    .help(L("Aufnahmemodus"))
                }
            }
            if model.state == .recording {
                Button(L("Abbrechen")) { confirmDiscard.value = true }
                    .frame(maxWidth: .infinity)
                    .help(L("Aufnahme beenden, ohne sie zu speichern"))
            }
            Button { settingsVisible.toggle() } label: {
                Label(L("Einstellungen"), systemImage: "gearshape").frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(AppVersion.displayVersion)
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                .help(AppVersion.fullVersion).accessibilityLabel(AppVersion.fullVersion)
        }
        .confirmationDialog(L("Aufnahme verwerfen?"), isPresented: $confirmDiscard.value) {
            Button(L("Aufnahme verwerfen"), role: .destructive) { model.cancel() }
            Button(L("Weiter aufnehmen"), role: .cancel) { }
        } message: { Text(L("Die laufende Aufnahme wird beendet und nicht gespeichert.")) }
    }

    private var title: String {
        switch model.state {
        case .recording: return L("Aufnahme stoppen")
        case .starting: return L("Abbrechen")
        case .cancelling: return L("Wird abgebrochen …")
        case .finalizing: return L("Wird gespeichert …")
        case .failed: return L("Erneut versuchen")
        default: return manualMode == .video ? L("Meeting mit Video") : L("Manuell aufnehmen")
        }
    }

    @ViewBuilder private var status: some View {
        switch model.state {
        case .ready: EmptyView()
        case .starting: Text(model.capturingVideo ? L("Fensteraufnahme wird vorbereitet …") : L("Warte auf Audiosignal …")).foregroundStyle(.secondary)
        case .cancelling: Text(L("Aufnahme wird abgebrochen …")).foregroundStyle(.secondary)
        case .recording:
            HStack(spacing: 6) {
                Image(systemName: "record.circle")
                Text(L("Aufnahme läuft"))
                TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
                    Text(formatTime(ctx.date.timeIntervalSince(model.recordingStart ?? ctx.date))).monospacedDigit()
                }
            }
            .foregroundStyle(.red)
            if model.capturingVideo, let label = model.windowLabel {
                Text(verbatim: label).lineLimit(2).help(label)
            }
        case .finalizing:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text(L("Wird gespeichert …")) }
        case .finished(.trashed):
            Label(L("Kurze Aufnahme in den Papierkorb verschoben.", "Short recording moved to Trash."), systemImage: "trash")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        case .finished(.saved(let url, let warning)):
            VStack(alignment: .leading, spacing: 4) {
                if let warning {
                    Label(L(warning), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                Text(L("Gespeichert: \(url.lastPathComponent)", "Saved: \(url.lastPathComponent)")).lineLimit(1).truncationMode(.middle)
                Button(L("Im Finder zeigen")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        case .failed(let message, let permission):
            VStack(alignment: .leading, spacing: 4) {
                ScrollView { Text(L(message)).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(height: 60)
                if permission {
                    Button(L("Systemeinstellungen öffnen")) {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy")!)
                    }
                }
            }
        }
    }
}

@main
@MainActor
struct Ready2RecordApp: App {
    @FocusedValue(\.settingsSidebar) private var settingsSidebar
    @AppStorage(AppLanguage.preferenceKey) private var language = AppLanguage.defaultValue.rawValue
    @NSApplicationDelegateAdaptor(NotesAppDelegate.self) private var notesDelegate
    @StateObject private var updateManager: UpdateManager
    @AppStorage(AppAppearance.preferenceKey) private var appearance = AppAppearance.system.rawValue

    init() {
        if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: iconURL) {
            NSApplication.shared.applicationIconImage = icon
        }
        _updateManager = StateObject(wrappedValue: UpdateManager())
        (AppAppearance(rawValue: UserDefaults.standard.string(forKey: AppAppearance.preferenceKey) ?? "") ?? .system).apply()
    }

    private func showAboutPanel() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        let credits = NSAttributedString(
            string: "GitHub: HephX",
            attributes: [
                .link: URL(string: "https://github.com/HephX")!,
                .paragraphStyle: paragraph,
                .font: NSFont.systemFont(ofSize: NSFont.systemFontSize)
            ]
        )
        NSApplication.shared.orderFrontStandardAboutPanel(options: [
            .applicationVersion: AppVersion.shortVersion,
            .version: "",
            .credits: credits
        ])
    }

    var body: some Scene {
        WindowGroup("Ready2Record") {
            ContentView(updateManager: updateManager)
                .environment(\.locale, Locale(identifier: language))
                .onChange(of: appearance) { _, value in
                    (AppAppearance(rawValue: value) ?? .system).apply()
                }
        }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button(L("Einstellungen …")) { settingsSidebar?.wrappedValue = true }
                        .keyboardShortcut(",", modifiers: .command)
                        .disabled(settingsSidebar == nil)
                }
                CommandGroup(replacing: .appInfo) {
                    Button(L("Über Ready2Record")) { showAboutPanel() }
                }
                CommandGroup(after: .appInfo) {
                    Button(L("Nach Updates suchen …")) {
                        updateManager.checkForUpdates()
                    }
                    .disabled(!updateManager.canCheckForUpdates)
                }
            }

    }
}

/// Use the system glass renderer where available and respect Reduce Transparency.
struct LibraryGlass: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewBuilder func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 20))
        } else if #available(macOS 26.0, *) {
            content.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20))
        } else {
            content.background(.regularMaterial, in: RoundedRectangle(cornerRadius: 20))
        }
    }
}

struct FolderActionSheet: View {
    @AppStorage(AppLanguage.preferenceKey) private var interfaceLanguage = AppLanguage.defaultValue.rawValue
    let folders: [String]
    let initial: String
    let creating: Bool
    let action: (String, String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var name = Box("")
    @StateObject private var destination = Box("")
    @StateObject private var busy = Box(false)
    @StateObject private var error = Box<String?>(nil)
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Label(creating ? L("Neuer Ordner") : L("Aufnahmen verschieben"), systemImage: "folder")
                .font(.title2.bold())
            if creating { TextField(L("Ordnername"), text: $name.value).textFieldStyle(.roundedBorder) }
            Picker(creating ? L("Übergeordneter Ordner") : L("Zielordner"), selection: $destination.value) {
                Text(creating ? L("Bibliothek") : L("Eingang")).tag("")
                ForEach(folders, id: \.self) { Text($0).tag($0) }
            }
            Text(creating ? L("Ordner können weitere Ordner enthalten.") : L("Audio, Transkripte und Notizen werden gemeinsam verschoben."))
                .foregroundStyle(.secondary)
            if let message = error.value { Text(L(message)).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                if busy.value { ProgressView().controlSize(.small) }
                Button(L("Abbrechen")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(creating ? L("Erstellen") : L("Verschieben")) {
                    busy.value = true
                    Task { @MainActor in
                        do { try await action(name.value, destination.value); dismiss() }
                        catch { DiagnosticLog.shared.record("App.error", error: error); self.error.value = error.localizedDescription }
                        busy.value = false
                    }
                }.keyboardShortcut(.defaultAction).disabled(creating && name.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(28).frame(width: 460).disabled(busy.value)
            .interactiveDismissDisabled(busy.value)
            .onAppear { destination.value = initial }
    }
}

struct FolderRenameSheet: View {
    @AppStorage(AppLanguage.preferenceKey) private var interfaceLanguage = AppLanguage.defaultValue.rawValue
    let initial: String
    let action: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var name = Box("")
    @StateObject private var busy = Box(false)
    @StateObject private var error = Box<String?>(nil)
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("Ordner umbenennen")).font(.title2.bold())
            TextField(L("Ordnername"), text: $name.value).textFieldStyle(.roundedBorder)
            Text(L("Audio, Transkripte, Notizen und Unterordner bleiben zusammen.")).foregroundStyle(.secondary)
            if let message = error.value { Text(L(message)).foregroundStyle(.red) }
            HStack {
                Spacer()
                if busy.value { ProgressView().controlSize(.small) }
                Button(L("Abbrechen")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("Umbenennen")) {
                    busy.value = true
                    Task { @MainActor in
                        do { try await action(name.value); dismiss() }
                        catch { DiagnosticLog.shared.record("App.error", error: error); self.error.value = error.localizedDescription }
                        busy.value = false
                    }
                }.keyboardShortcut(.defaultAction)
                    .disabled(name.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(28).frame(width: 440).disabled(busy.value)
            .interactiveDismissDisabled(busy.value).onAppear { name.value = initial }
    }
}


@MainActor
final class NotesAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let pending = RecordingNoteDraft.pending
        guard !pending.isEmpty || TranscriptEditor.hasUnsavedChanges else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = L("Ungespeicherte Änderungen", "Unsaved changes")
        alert.informativeText = L("Bitte speichern oder verwerfen Sie zuerst offene Transkript- und Notizänderungen. Notizen: ", "Please save or discard pending transcript and note changes first. Notes: ") + pending.map { $0.audio.deletingPathExtension().lastPathComponent }.joined(separator: ", ")
        alert.addButton(withTitle: L("Zurück zur App"))
        alert.runModal()
        return .terminateCancel
    }
}

struct RecordingNoteSection: View {
    @AppStorage(AppLanguage.preferenceKey) private var interfaceLanguage = AppLanguage.defaultValue.rawValue
    let audio: URL
    @StateObject private var expanded = Box(true)
    @ObservedObject private var model: RecordingNoteDraft
    @ObservedObject private var location = RecordingLocation.shared

    init(audio: URL) {
        self.audio = audio
        self.model = RecordingNoteDraft.forRecording(audio)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { expanded.value.toggle() } label: {
                    Label(L("Notiz"), systemImage: expanded.value ? "chevron.down" : "chevron.right").font(.headline)
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded.value ? "Aufgeklappt" : "Zugeklappt")
                Spacer()
                if model.dirty { Text(L("Ungespeichert")).font(.caption).foregroundStyle(.secondary) }
                if model.saving { ProgressView().controlSize(.small) }
                Button { Task { await model.save() } } label: { Image(systemName: "square.and.arrow.down") }
                    .buttonStyle(.borderless)
                    .help(L("Notiz speichern"))
                    .accessibilityLabel(L("Notiz speichern"))
                    .disabled(!model.dirty || model.saving)
                    .contextMenu {
                        Button(L("Änderungen verwerfen")) { model.discard() }.disabled(model.saving)
                    }
            }
            if let message = model.error { Text(L(message)).foregroundStyle(.red).textSelection(.enabled) }
            if expanded.value {
                TextEditor(text: Binding(get: { model.text }, set: { model.edit($0) }))
                    .font(.body).scrollContentBackground(.hidden).padding(8)
                    .frame(minHeight: 130, maxHeight: 220)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityLabel(L("Notiztext"))
                    .disabled(!model.loaded || model.saving || location.isChanging || location.isMutatingFiles)
            }
        }
        .task(id: audio) { await model.reload() }
        .onReceive(NotificationCenter.default.publisher(for: RecordingTrash.didChange)) { _ in
            Task { await model.reload() }
        }
    }
}

/// A whole sidebar row is a drop target, with feedback independent of its selection.
private struct RecordingFolderDropTarget<Content: View>: View {
    let enabled: Bool
    let receive: ([NSItemProvider]) -> Bool
    @ViewBuilder let content: () -> Content
    @StateObject private var targeted = Box(false)

    var body: some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(targeted.value && enabled ? Color.accentColor.opacity(0.2) : .clear))
            .onDrop(of: [RecordingDrag.typeIdentifier], isTargeted: $targeted.value) { providers in
                enabled && receive(providers)
            }
    }
}

struct TranscriptEditSheet: View {
    @AppStorage(AppLanguage.preferenceKey) private var interfaceLanguage = AppLanguage.defaultValue.rawValue
    @ObservedObject var model: TranscriptEditor
    @FocusState private var focused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.isCreating ? L("Transkript einfügen") : L("Transkript bearbeiten")).font(.headline)
            if model.isCreating {
                Text(L("Fügen Sie den Text mit ⌘V ein. Sie können ihn vor dem Speichern bearbeiten.",
                       "Paste the text with ⌘V. You can edit it before saving."))
                    .foregroundStyle(.secondary)
            }
            TextEditor(text: $model.text).font(.body)
                .accessibilityLabel(L("Transkripttext"))
                .focused($focused)
                .onAppear { focused = true }
                .disabled(model.saving)
            if let error = model.error { Text(L(error)).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button(L("Abbrechen")) { model.close() }.disabled(model.saving)
                Button(L("Speichern")) { Task { await model.save() } }
                    .keyboardShortcut(.defaultAction).disabled(!model.canSave)
            }
        }
        .padding(20).frame(width: 580, height: 420)
        .interactiveDismissDisabled()
    }
}

private struct SettingsSidebarKey: FocusedValueKey { typealias Value = Binding<Bool> }
extension FocusedValues {
    var settingsSidebar: Binding<Bool>? {
        get { self[SettingsSidebarKey.self] }
        set { self[SettingsSidebarKey.self] = newValue }
    }
}
