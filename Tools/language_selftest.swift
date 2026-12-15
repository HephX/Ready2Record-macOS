import Foundation
@main struct LanguageChecks {
    static func main() {
        let suite = "r2r-language-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        precondition(AppLanguage.selected(in: defaults) == .english)
        defaults.set("en", forKey: AppLanguage.preferenceKey)
        precondition(AppLanguage.selected(in: UserDefaults(suiteName: suite)!) == .english)
        defaults.set("unknown", forKey: AppLanguage.preferenceKey)
        precondition(AppLanguage.selected(in: defaults) == .english)
        defaults.set("de", forKey: AppLanguage.preferenceKey)
        precondition(AppLanguage.selected(in: defaults) == .german)
        precondition(L("Einstellungen", language: .english) == "Settings")
        precondition(L("Einstellungen", language: .german) == "Einstellungen")
        precondition(L("Transkript einfügen", language: .english) == "Paste transcript")
        precondition(L("3 ausgewählt", "3 selected", language: .english) == "3 selected")
        precondition(L("Unrecognized system message", language: .english) == "Unrecognized system message")
        print("PASS language defaults, persistence, invalid preference fallback, German/English labels and dynamic text")
    }
}
