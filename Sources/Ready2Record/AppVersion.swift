import Foundation

enum AppVersion {
    static var shortVersion: String {
        bundleValue(for: "CFBundleShortVersionString") ?? "–"
    }

    static var build: String {
        bundleValue(for: "CFBundleVersion") ?? "–"
    }

    static var displayVersion: String {
        "v\(shortVersion)"
    }

    static var fullVersion: String {
        "Ready2Record \(shortVersion) (Build \(build))"
    }

    private static func bundleValue(for key: String) -> String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) as? String else {
            return nil
        }

        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
