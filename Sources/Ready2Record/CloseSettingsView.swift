import SwiftUI

struct CloseSettingsSection: View {
    @AppStorage(AppLanguage.preferenceKey) private var interfaceLanguage = AppLanguage.defaultValue.rawValue
    @ObservedObject private var close: CloseIntegration
    @MainActor init(close: CloseIntegration? = nil) { self.close = close ?? .shared }
    @StateObject private var key = Box("")
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {

            if close.connected {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: close.connectionVerified ? "checkmark.circle.fill" : "exclamationmark.circle")
                        .foregroundStyle(close.connectionVerified ? Color.green : Color.orange)
                        .accessibilityLabel(close.connectionVerified ? L("Verbunden", "Connected") : L("Verbindung prüfen", "Check connection"))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(close.userName ?? L("Name nicht verfügbar", "Name unavailable")).font(.headline)
                        Text(L("Close-Benutzer", "Close user")).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button(L("Verbindung testen", "Test connection")) { Task { await close.testConnection() } }
                    .disabled(close.busy)
                if !close.connectionMessage.isEmpty {
                    Text(L(close.connectionMessage)).font(.caption).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(L("Aufnahmen benennen: Lead – Kontakt – Datum und Uhrzeit"))
            SecureField(L("Close-API-Schlüssel"), text: $key.value)
                .textFieldStyle(.roundedBorder).disabled(close.busy)
            VStack(alignment: .leading, spacing: 8) {
                Button(close.connected ? L("Verbindung erneuern") : L("Verbinden")) {
                    let value = key.value
                    key.value = ""
                    Task { await close.connect(value) }
                }.disabled(key.value.isEmpty || close.busy)
                if close.connected {
                    Button(L("Verbindung entfernen")) { close.disconnect() }.disabled(close.busy)
                }
                if close.busy { ProgressView().controlSize(.small) }
            }
            Toggle(L("Close-Namen für neue Aufnahmen übernehmen"), isOn: Binding(
                get: { close.enabled }, set: { close.setEnabled($0) }
            )).disabled(!close.connected || close.busy)
            if !close.message.isEmpty {
                Text(L(close.message)).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Text(L("Erstelle in Close unter Einstellungen → Developer → API Keys einen eigenen Schlüssel für Ready2Record. Er wird im macOS-Schlüsselbund gespeichert. Verwende den Schlüssel deines eigenen Close-Benutzers."))
                .font(.caption).foregroundStyle(.secondary)
            Link(L("API-Schlüssel in Close einrichten"), destination: URL(string: "https://help.close.com/integrations/api-keys-oauth")!)
            Text(L("Ordnet neue ausgehende Anrufeinträge aus „Andere Anruf-App verwenden“ zeitlich zu. Ready2Record liest Namen, überträgt aber keine Aufnahmen, Transkripte oder Notizen. Fehlt der Kontakt, erscheint nach dem Speichern eine Auswahl. Bei mehreren möglichen Anrufen oder Verbindungsproblemen bleibt der Datumsname erhalten. Die Anruferkennung und Aufnahme laufen unabhängig davon weiter."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .task { await close.refreshIdentityIfNeeded() }
    }
}


struct CloseContactSheet: View {
    @StateObject private var confirmDeletion = Box(false)
    @AppStorage(AppLanguage.preferenceKey) private var interfaceLanguage = AppLanguage.defaultValue.rawValue
    let choice: CloseContactChoice
    @ObservedObject var close: CloseIntegration
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("Kontakt auswählen")).font(.title2.bold())
            Text(choice.name.lead).font(.headline)
            Text(L("Die Aufnahme ist gespeichert. Close hat keinen eindeutigen Kontakt übermittelt."))
                .foregroundStyle(.secondary)
            if choice.name.choices.isEmpty {
                Text(L("Dieser Lead enthält keine benannten Kontakte. Du kannst die Aufnahme später in der Bibliothek umbenennen."))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(choice.name.choices) { contact in
                            Button { close.select(contact, for: choice) } label: {
                                VStack(alignment: .leading) {
                                    Text(contact.name ?? L("Kontakt"))
                                    if let phone = contact.phones?.first?.phone { Text(phone).font(.caption).foregroundStyle(.secondary) }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }.frame(maxHeight: 240)
            }
            if let error = close.choiceError { Text(L(error)).foregroundStyle(.red) }
            HStack {
                Button(role: .destructive) { confirmDeletion.value = true } label: {
                    Label(L("Aufnahme löschen", "Delete recording"), systemImage: "trash")
                }
                Spacer()
                Button(L("Ohne Kontakt behalten")) { close.skip(choice) }
            }
        }.padding(24).frame(width: 460)
            .disabled(close.deletingRecording)
            .interactiveDismissDisabled()
            .confirmationDialog(L("Aufnahme löschen?", "Delete recording?"), isPresented: $confirmDeletion.value) {
                Button(L("In den Papierkorb", "Move to Trash"), role: .destructive) {
                    Task { await close.deleteRecording(choice) }
                }
                Button(L("Abbrechen"), role: .cancel) { }
            } message: {
                Text(L("Audio, Transkript und Notiz werden gemeinsam in den Papierkorb verschoben.",
                       "Audio, transcript and note will be moved to Trash together."))
            }
    }
}
