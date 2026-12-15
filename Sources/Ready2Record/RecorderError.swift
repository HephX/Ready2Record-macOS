import Foundation

enum RecorderError: LocalizedError {
    case screenCaptureDenied, noMeetingWindow, noVideoFrames, videoTiming
    case microphoneDenied
    case systemAudioFailed(String)
    case noMicrophone
    case microphoneLost
    case sourceTimeout(String)
    case sourceFailed(String)
    case sourceError(source: String, message: String)
    case noAudioReceived
    case invalidAudioBuffer(String)
    case writerSetup
    case writerClosed
    case exportFailed(String)
    case alreadyActive

    var isPermissionProblem: Bool {
        switch self { case .microphoneDenied, .screenCaptureDenied: return true; default: return false }
    }

    var errorDescription: String? {
        switch self {
        case .screenCaptureDenied: return "Bitte Ready2Record in den Systemeinstellungen die Bildschirmaufnahme erlauben."
        case .noMeetingWindow: return "Kein aufnehmbares Fenster gefunden. Bitte das Meeting-Fenster öffnen und erneut versuchen."
        case .noVideoFrames: return "Das Fenster hat kein Videobild geliefert."
        case .videoTiming: return "Die Zeitstempel der Fensteraufnahme sind ungültig."
        case .microphoneDenied:
            return "Kein Zugriff auf das Mikrofon. Bitte in den Systemeinstellungen unter „Datenschutz & Sicherheit › Mikrofon“ Ready2Record erlauben."
        case .noMicrophone: return "Das Mikrofon konnte nicht gestartet werden. Ist ein Eingabegerät angeschlossen?"
        case .systemAudioFailed(let m): return "Systemaudio konnte nicht gestartet werden: \(m)"
        case .microphoneLost: return "Die Mikrofonaufnahme wurde unterbrochen."
        case .sourceTimeout(let s): return "\(s) lieferte nach dem Start kein Audio. Die Aufnahme wurde nicht gestartet."
        case .sourceFailed(let s): return "\(s) ist während der Aufnahme ausgefallen. Die Aufnahme ist unvollständig."
        case .sourceError(let source, let message): return "Fehler bei \(source): \(message)"
        case .noAudioReceived: return "Es wurde kein Audio aufgezeichnet."
        case .invalidAudioBuffer(let message): return "Ungültiger Audiopuffer: \(message)"
        case .writerSetup: return "Die Aufnahmedatei konnte nicht geschrieben werden."
        case .writerClosed: return "Die Aufnahmedatei wird bereits geschlossen oder ist geschlossen."
        case .exportFailed(let m): return "Die Aufnahme konnte nicht zusammengeführt werden: \(m)"
        case .alreadyActive: return "Es läuft bereits eine Aufnahme."
        }
    }
}
