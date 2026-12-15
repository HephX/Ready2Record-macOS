import AppKit
import SwiftUI

struct RecordingSettingsView: View {
    @AppStorage(AudioBitrate.preferenceKey) private var bitrate = AudioBitrate.defaultValue.rawValue
    @AppStorage(AppAppearance.preferenceKey) private var appearance = AppAppearance.system.rawValue
    @AppStorage(DiagnosticLog.preferenceKey) private var diagnosticsEnabled = false
    @StateObject private var diagnosticMessage = Box<String?>(nil)
    @ObservedObject var location: RecordingLocation
    @ObservedObject var updateManager: UpdateManager
    @StateObject private var error = Box<String?>(nil)
    @StateObject private var choosing = Box(false)

    let onClose: () -> Void
    @AppStorage(AppLanguage.preferenceKey) private var language = AppLanguage.defaultValue.rawValue

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(action: onClose) { Label(L("Zur Bibliothek"), systemImage: "chevron.left") }
                .buttonStyle(.plain).padding(.horizontal, 16).padding(.top, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SettingsSection(title: L("Allgemein"), icon: "slider.horizontal.3", initiallyExpanded: true) {
                        Picker(L("Sprache"), selection: $language) {
                            Text("Deutsch").tag(AppLanguage.german.rawValue)
                            Text("English").tag(AppLanguage.english.rawValue)
                        }
                        Picker(L("Darstellung"), selection: $appearance) {
                            ForEach(AppAppearance.allCases, id: \.rawValue) { value in
                                Text(L(value.label)).tag(value.rawValue)
                            }
                        }.onChange(of: appearance) { _, value in
                            (AppAppearance(rawValue: value) ?? .system).apply()
                        }
                        Text(L("„System“ übernimmt die Darstellung von macOS.")).font(.caption).foregroundStyle(.secondary)
                    }
                    SettingsSection(title: L("Aufnahme & Speicher"), icon: "waveform") {
                        Picker(L("Bitrate"), selection: $bitrate) {
                            ForEach(AudioBitrate.allCases, id: \.rawValue) { value in
                                Text(L(value.label)).tag(value.rawValue)
                            }
                        }
                        Text(L("64 kbit/s empfohlen. Höhere Werte benötigen mehr Speicher. Gilt für neue Aufnahmen.")).font(.caption).foregroundStyle(.secondary)
                        Divider()
                        ShortRecordingSettings()
                        Divider()
                        Text(L("Speicherort")).font(.subheadline.bold())
                        Text(location.root.path).font(.caption).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(L("Ordner auswählen …"), action: chooseFolder)
                            .disabled(!location.canChange || choosing.value)
                        Button(L("Standard wiederherstellen")) {
                            Task { await change { try await location.resetToDefault() } }
                        }.disabled(!location.canChange || !location.isCustom || choosing.value)
                        if location.isChanging { ProgressView().controlSize(.small) }
                        Text(L("Die Ordnerstruktur wird übernommen. Vorhandene Aufnahmen bleiben am bisherigen Speicherort.")).font(.caption).foregroundStyle(.secondary)
                        if location.activeOperations > 0 { Text(L("Speicherort nach Abschluss der laufenden Vorgänge ändern.")).font(.caption) }
                        if location.isOverridden { Text(L("Speicherort für diesen Test vorgegeben.")).font(.caption) }
                        if let message = error.value ?? location.availabilityMessage {
                            Text(L(message)).font(.caption).foregroundStyle(.red)
                        }
                    }
                    SettingsSection(title: L("Close-Verbindung"), icon: "link") {
                        CloseSettingsSection()
                    }
                    SettingsSection(title: L("Updates"), icon: "arrow.triangle.2.circlepath") {
                        Button(L("Nach Updates suchen …")) { updateManager.checkForUpdates() }
                            .disabled(!updateManager.canCheckForUpdates)
                        Text(L(updateManager.isConfigured ? "Beim App-Start wird automatisch nach Updates gesucht." : "Die Update-Prüfung ist in diesem Build nicht verfügbar."))
                            .font(.caption).foregroundStyle(.secondary)
                        Text(AppVersion.displayVersion).font(.caption).foregroundStyle(.secondary)
                    }
                    SettingsSection(title: L("Diagnose"), icon: "stethoscope") {
                        Toggle(L("Erweiterte Diagnose"), isOn: $diagnosticsEnabled)
                            .onChange(of: diagnosticsEnabled) { _, enabled in
                                DiagnosticLog.shared.setEnabled(enabled); diagnosticMessage.value = nil
                            }
                        Text(L("Bei Problemen aktivieren. Protokolle bleiben lokal (max. 2 MB), ohne Audio, Transkripte, Notizen oder Dateinamen. Nach dem Ausschalten werden keine neuen Einträge gespeichert."))
                            .font(.caption).foregroundStyle(.secondary)
                        Button(L("Protokoll exportieren …"), action: exportDiagnostics)
                        Button(L("Protokoll löschen")) {
                            do { try DiagnosticLog.shared.clear(); diagnosticMessage.value = L("Protokoll gelöscht.") }
                            catch { diagnosticMessage.value = L("Protokoll konnte nicht gelöscht werden.") }
                        }
                        if let message = diagnosticMessage.value { Text(L(message)).font(.caption).textSelection(.enabled) }
                    }
                }.padding(16)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await location.refreshAvailability() }
    }

    private func exportDiagnostics() {
        do {
            let data = try DiagnosticLog.shared.snapshot()
            guard !data.isEmpty else {
                diagnosticMessage.value = "Noch kein Protokoll vorhanden. Aktivieren Sie die Diagnose und wiederholen Sie den Vorgang."
                return
            }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = "Ready2Record-Diagnose.jsonl"
            panel.title = L("Diagnoseprotokoll exportieren")
            panel.begin { response in
                guard response == .OK, let url = panel.url else { return }
                do {
                    try data.write(to: url, options: .atomic)
                    diagnosticMessage.value = "Protokoll exportiert."
                } catch { diagnosticMessage.value = "Export fehlgeschlagen: \(error.localizedDescription)" }
            }
        } catch { diagnosticMessage.value = "Protokoll konnte nicht gelesen werden: \(error.localizedDescription)" }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = L("Speicherort für Aufnahmen auswählen")
        panel.message = L("Ready2Record legt hier Audio, Transkripte und Notizen samt Ihrer Ordnerstruktur an.")
        panel.prompt = L("Auswählen")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = location.root
        choosing.value = true
        panel.begin { response in
            Task { @MainActor in
                defer { choosing.value = false }
                guard response == .OK, let url = panel.url else { return }
                await change { try await location.select(url) }
            }
        }
    }

    @MainActor private func change(_ action: () async throws -> Void) async {
        error.value = nil
        do { try await action() }
        catch { self.error.value = error.localizedDescription }
    }
}

private struct ShortRecordingSettings: View {
    @AppStorage(ShortRecordingPolicy.enabledKey) private var enabled = false
    @AppStorage(ShortRecordingPolicy.secondsKey) private var storedSeconds = ShortRecordingPolicy.defaultSeconds

    var body: some View {
        let seconds = ShortRecordingPolicy.validSeconds(storedSeconds)
        let range = ShortRecordingPolicy.range
        let minutes = seconds / 60
        let remainder = seconds % 60
        let threshold = [
            minutes > 0 ? L("\(minutes) Min.", "\(minutes) min") : nil,
            remainder > 0 ? L("\(remainder) Sek.", "\(remainder) sec") : nil
        ].compactMap { $0 }.joined(separator: " ")
        VStack(alignment: .leading, spacing: 8) {
            Toggle(L("Kurze Aufnahmen automatisch löschen", "Auto-delete short recordings"), isOn: $enabled)
                .toggleStyle(.checkbox)
                .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 4) {
                HStack {
                    Text(L("Kürzer als", "Shorter than"))
                    Spacer()
                    Text(threshold).monospacedDigit().fontWeight(.semibold)
                }
                Slider(value: Binding(get: { Double(seconds) }, set: { storedSeconds = Int($0.rounded()) }),
                       in: Double(range.lowerBound)...Double(range.upperBound),
                       step: Double(ShortRecordingPolicy.step))
                    .accessibilityLabel(L("Mindestdauer zum Behalten", "Minimum duration to keep"))
                    .accessibilityValue(threshold)
                HStack {
                    Text(L("5 Sek.", "5 sec"))
                    Spacer()
                    Text(L("5 Min.", "5 min"))
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .disabled(!enabled)
            .foregroundStyle(enabled ? Color.primary : Color.secondary)
            Text(L("Neue Audio- und Videoaufnahmen unter dieser Grenze landen im Papierkorb. Bestehende Aufnahmen bleiben erhalten.",
                   "New audio and video recordings below this limit go to Trash. Existing recordings are kept."))
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SettingsSection<Content: View>: View {
    let title: String
    let icon: String
    @StateObject private var expanded: Box<Bool>
    let content: Content
    init(title: String, icon: String, initiallyExpanded: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title; self.icon = icon
        _expanded = StateObject(wrappedValue: Box(initiallyExpanded))
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { expanded.value.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: expanded.value ? "chevron.down" : "chevron.right")
                        .font(.caption).frame(width: 10)
                    Label(title, systemImage: icon).font(.headline)
                    Spacer(minLength: 0)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(expanded.value ? L("Aufgeklappt", "Expanded") : L("Zugeklappt", "Collapsed"))
            if expanded.value {
                VStack(alignment: .leading, spacing: 12) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .bottom], 12)
            }
        }
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }
}
