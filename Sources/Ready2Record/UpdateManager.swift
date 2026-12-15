import Foundation
import Combine
import Sparkle

/// Centralizes Sparkle setup so update handling stays out of the recorder path.
@MainActor
final class UpdateManager: ObservableObject {
    @Published private(set) var canCheckForUpdates = false
    private var availabilityObservation: NSKeyValueObservation?
    private(set) var updaterController: SPUStandardUpdaterController?

    var isConfigured: Bool { updaterController != nil }

    init() {
        guard Self.hasValidConfiguration else {
            print("R2R updates disabled: SUPublicEDKey is not configured yet.")
            return
        }

        let controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: nil,
            userDriverDelegate: nil
        )
        // This app checks at every launch, including when an older installation
        // persisted Sparkle's automatic-check preference as disabled.
        controller.updater.automaticallyChecksForUpdates = true
        do {
            try controller.updater.start()
            updaterController = controller
            availabilityObservation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
                let available = updater.canCheckForUpdates
                Task { @MainActor [weak self] in self?.canCheckForUpdates = available }
            }
            DiagnosticLog.shared.record("updates.launch.check")
            controller.updater.checkForUpdatesInBackground()
        } catch {
            DiagnosticLog.shared.record("UpdateManager.error", error: error)
            print("R2R updater could not start: \(error.localizedDescription)")
        }
    }

    func checkForUpdates() {
        guard updaterController?.updater.canCheckForUpdates == true else { return }
        DiagnosticLog.shared.record("updates.manual.check")
        updaterController?.checkForUpdates(nil)
    }

    private static var hasValidConfiguration: Bool {
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              let feedURL = URL(string: feed),
              let scheme = feedURL.scheme?.lowercased() else {
            return false
        }

        let localHosts = ["localhost", "127.0.0.1", "::1"]
        let isSecureFeed = scheme == "https"
        let isLocalTestFeed = scheme == "http" && localHosts.contains(feedURL.host?.lowercased() ?? "")
        guard isSecureFeed || isLocalTestFeed else { return false }

        guard let publicKey = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String else {
            return false
        }

        let key = publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return !key.isEmpty && key != "__R2R_SPARKLE_PUBLIC_KEY__"
    }
}
