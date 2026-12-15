import SwiftUI

struct TranscriptionSetupView: View {
    @AppStorage(AppLanguage.preferenceKey) private var interfaceLanguage = AppLanguage.defaultValue.rawValue
    @ObservedObject var manager: TranscriptionManager

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(L("Lokale Transkription einrichten")).font(.title2).bold()
            Text(L("Ready2Record kann Aufnahmen vollständig lokal auf diesem Mac transkribieren. Dafür muss einmalig das Sprachmodell heruntergeladen und eingerichtet werden. Dabei werden mehrere hundert MB heruntergeladen. Die Audiodateien werden nicht an einen externen Transkriptionsdienst übertragen."))
                .fixedSize(horizontal: false, vertical: true)
            if manager.setupState == .installing {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(L(manager.setupStep))
                }
                .accessibilityElement(children: .combine)
            }
            if case .failed(let reason) = manager.setupState {
                Text(L("Die Transkription konnte nicht eingerichtet werden.")).bold()
                Text(L(reason)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(L("Abbrechen")) { manager.cancelSetup() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(manager.cancelling)
                Spacer()
                Button(retry ? L("Erneut versuchen") : L("Einrichten und transkribieren")) {
                    manager.installAndTranscribe()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(manager.setupState == .installing)
            }
        }
        .padding(28)
        .frame(width: 480)
        .interactiveDismissDisabled()
    }

    private var retry: Bool {
        if case .failed = manager.setupState { return true }
        return false
    }
}
