import Foundation

@main struct RecordingLocationSmoke {
    @MainActor static func main() async throws {
        if CommandLine.arguments.count == 5 && CommandLine.arguments[1] == "--restore" {
            let args = CommandLine.arguments
            let location = RecordingLocation(defaults: UserDefaults(suiteName: args[2])!,
                defaultRoot: URL(fileURLWithPath: args[3]), override: nil)
            let expected = URL(fileURLWithPath: args[4]).standardizedFileURL.resolvingSymlinksInPath().path
            precondition(location.root.standardizedFileURL.resolvingSymlinksInPath().path == expected)
            precondition(location.isCustom)
            _ = try await location.prepareForRecording()
            print("PASS real subprocess restart restores selected location")
            return
        }
        try await RecordingLocationChecks.run()
    }
}
