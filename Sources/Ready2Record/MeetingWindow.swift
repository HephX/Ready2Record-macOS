import AppKit
import ScreenCaptureKit

/// Only recognize meeting-specific titles. An ordinary Teams or browser window can contain anything.
enum MeetingWindowMatcher {
    static func matches(bundleID: String, title: String) -> Bool {
        let id = bundleID.lowercased()
        let teams = ["com.microsoft.teams", "com.microsoft.teams2"].contains(id)
        let browser = ["com.apple.safari", "com.apple.safaritechnologypreview", "com.google.chrome",
                       "com.microsoft.edgemac", "org.mozilla.firefox", "com.brave.browser",
                       "company.thebrowser.browser", "com.vivaldi.vivaldi", "com.operasoftware.opera"].contains(id)
        guard teams || browser else { return false }
        let parts = title.lowercased().components(separatedBy: CharacterSet(charactersIn: "|–—"))
            .flatMap { $0.components(separatedBy: " - ") }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let first = parts.first, !first.isEmpty else { return false }
        if browser, parts.count > 1, first == "meet" {
            let homeTitles = ["google chrome", "microsoft edge", "mozilla firefox", "brave", "safari", "google meet", "home", "startseite"]
            return !parts[1].isEmpty && !homeTitles.contains(parts[1])
        }
        if browser, title.range(of: #"\b[a-z]{3}-[a-z]{4}-[a-z]{3}\b"#, options: .regularExpression) != nil,
           parts.contains("google meet") { return true }
        guard teams || parts.contains("microsoft teams") else { return false }
        if parts.contains(where: { ["chat", "calendar", "kalender", "activity", "aktivität", "channels", "kanäle"].contains($0) }) {
            return false
        }
        return parts.contains { part in
            ["meeting", "besprechung", "call", "anruf", "meet now", "meeting now", "sofortbesprechung"].contains(part)
                || ["meeting with ", "meeting in ", "besprechung mit ", "besprechung in ", "call with ", "anruf mit "].contains(where: part.hasPrefix)
        }
    }
}

struct MeetingWindow {
    let window: SCWindow
    var label: String { [window.owningApplication?.applicationName, window.title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ") }

    @MainActor static func select() async throws -> MeetingWindow {
        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) }
        catch let error as NSError where error.domain == SCStreamErrorDomain && error.code == SCStreamError.Code.userDeclined.rawValue {
            throw RecorderError.screenCaptureDenied
        }
        try Task.checkCancellation()
        let windows = content.windows.filter {
            $0.windowLayer == 0 && $0.owningApplication != nil
                && $0.owningApplication?.processID != ProcessInfo.processInfo.processIdentifier
                && $0.frame.width > 1 && $0.frame.height > 1
        }
        let matches = windows.filter {
            MeetingWindowMatcher.matches(bundleID: $0.owningApplication?.bundleIdentifier ?? "", title: $0.title ?? "")
        }
        if matches.count == 1 { return MeetingWindow(window: matches[0]) }
        if #available(macOS 15.2, *) {
            let picker = MeetingWindowPicker()
            return try await picker.select()
        }
        // Earlier system pickers do not expose the selected window ID. Keep an explicit
        // selection on these versions so we can label it and save when that exact window closes.
        guard let parent = NSApp.keyWindow ?? NSApp.mainWindow, !windows.isEmpty else { throw RecorderError.noMeetingWindow }
        let alert = NSAlert()
        alert.messageText = L("Meeting-Fenster auswählen", "Choose a meeting window")
        let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 28))
        let choices = (matches + windows.filter { candidate in !matches.contains { $0.windowID == candidate.windowID } })
            .map(MeetingWindow.init)
        for choice in choices {
            menu.menu?.addItem(NSMenuItem(title: choice.label, action: nil, keyEquivalent: ""))
        }
        alert.accessoryView = menu
        alert.addButton(withTitle: L("Aufnehmen", "Record"))
        alert.addButton(withTitle: L("Abbrechen"))
        let response = await withTaskCancellationHandler {
            await alert.beginSheetModal(for: parent)
        } onCancel: {
            Task { @MainActor in parent.endSheet(alert.window, returnCode: .abort) }
        }
        try Task.checkCancellation()
        guard response == .alertFirstButtonReturn, choices.indices.contains(menu.indexOfSelectedItem) else { throw CancellationError() }
        return choices[menu.indexOfSelectedItem]
    }
}

@available(macOS 15.2, *)
@MainActor private final class MeetingWindowPicker: NSObject, SCContentSharingPickerObserver {
    private var pending: CheckedContinuation<MeetingWindow, Error>?

    func select() async throws -> MeetingWindow {
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow]
        configuration.excludedBundleIDs = Bundle.main.bundleIdentifier.map { [$0] } ?? []
        configuration.allowsChangingSelectedContent = false
        picker.defaultConfiguration = configuration
        picker.add(self)
        picker.isActive = true
        defer { picker.remove(self); picker.isActive = false }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                picker.present(using: .window)
            }
        } onCancel: { Task { @MainActor in self.finish(.failure(CancellationError())) } }
    }

    private func finish(_ result: Result<MeetingWindow, Error>) {
        let continuation = pending
        pending = nil
        continuation?.resume(with: result)
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        guard stream == nil else { return }
        Task { @MainActor in
            guard filter.includedWindows.count == 1, let window = filter.includedWindows.first else {
                finish(.failure(RecorderError.noMeetingWindow)); return
            }
            finish(.success(MeetingWindow(window: window)))
        }
    }
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        guard stream == nil else { return }
        Task { @MainActor in finish(.failure(CancellationError())) }
    }
    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in finish(.failure(error)) }
    }
}
