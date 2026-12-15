import Foundation
import Combine
import Security

struct CloseCall: Decodable {
    let id: String
    let user_id: String?
    let lead_id: String
    let contact_id: String?
    let direction: String?
    let source: String?
    let call_method: String?
    let remote_phone: String?
    let date_created: String
    let activity_at: String?
}
struct CloseCallPage: Decodable { let data: [CloseCall]; let has_more: Bool }
struct CloseIdentity: Decodable {
    let id: String
    let first_name: String?
    let last_name: String?
    var displayName: String? {
        let value = [first_name, last_name].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return value.isEmpty ? nil : value
    }
}
struct CloseNamedRecord: Decodable {
    let id: String
    let name: String?
    let display_name: String?
    let lead_id: String?
    let contacts: [CloseLeadContact]?
}
struct CloseLeadContact: Decodable, Equatable, Identifiable {
    let id: String
    let name: String?
    let phones: [ClosePhone]?
}
struct ClosePhone: Decodable, Equatable { let phone: String }
struct CloseRecordingName: Equatable {
    let callID: String
    let lead: String
    let contact: String?
    var choices: [CloseLeadContact] = []
    func filename(at date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        return ([Self.component(lead)] + (contact.map { [Self.component($0)] } ?? []) + [formatter.string(from: date)]).joined(separator: " – ")
    }
    static func component(_ value: String) -> String {
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:\\"))
        let clean = value.components(separatedBy: forbidden).joined(separator: " ")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        // Bound UTF-8 bytes, not character count, to leave room for timestamp and collision suffix.
        var result = ""
        for character in clean {
            if result.utf8.count + String(character).utf8.count > 80 { break }
            result.append(character)
        }
        return result.isEmpty ? "Unbenannt" : result
    }
}

enum CloseIntegrationError: LocalizedError {
    case authentication, response, network, rateLimit, ambiguous, missingNames, keychain
    var errorDescription: String? {
        switch self {
        case .authentication: return "Close-Zugang abgelehnt. Bitte den API-Schlüssel prüfen."
        case .response: return "Close hat keine verwendbare Antwort geliefert."
        case .network: return "Close ist momentan nicht erreichbar."
        case .rateLimit: return "Close begrenzt gerade die Anfragen. Bitte später erneut versuchen."
        case .ambiguous: return "Mehrere mögliche Close-Anrufe. Der Datumsname bleibt erhalten."
        case .missingNames: return "Lead oder Kontakt konnte nicht eindeutig ermittelt werden. Der Datumsname bleibt erhalten."
        case .keychain: return "Der Close-Schlüssel konnte nicht im macOS-Schlüsselbund gelesen oder gespeichert werden."
        }
    }
}

/// Credentials never enter UserDefaults, filenames or diagnostic logs.
enum CloseKeychain {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "de.ready2record.app") + ".close",
         kSecAttrAccount as String: "api-key"]
    }
    static func read() throws -> String? {
        var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let key = String(data: data, encoding: .utf8) else { throw CloseIntegrationError.keychain }
        return key
    }
    static func save(_ key: String) throws {
        let data = Data(key.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query; q[kSecValueData as String] = data
            q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(q as CFDictionary, nil) == errSecSuccess else { throw CloseIntegrationError.keychain }
        } else if status != errSecSuccess { throw CloseIntegrationError.keychain }
    }
    static func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw CloseIntegrationError.keychain }
    }
}

/// Fixed HTTPS origin, read-only requests, no cookies/cache or redirect credential forwarding.
private final class CloseRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
struct CloseClient {
    typealias Transport = (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let key: String
    private let transport: Transport
    init(key: String, transport: Transport? = nil) {
        self.key = key
        self.transport = transport ?? { request in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 8
            configuration.timeoutIntervalForResource = 12
            configuration.httpShouldSetCookies = false
            configuration.urlCache = nil
            let session = URLSession(configuration: configuration, delegate: CloseRedirectPolicy(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw CloseIntegrationError.response }
            return (data, response)
        }
    }
    func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        var components = URLComponents(string: "https://api.close.com/api/v1/" + path)!
        components.queryItems = query.isEmpty ? nil : query
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 8
        request.setValue("Basic " + Data((key + ":").utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await transport(request)
            try Task.checkCancellation()
            switch response.statusCode {
            case 200: break
            case 401, 403: throw CloseIntegrationError.authentication
            case 429: throw CloseIntegrationError.rateLimit
            default: throw CloseIntegrationError.response
            }
            guard data.count < 2_000_000 else { throw CloseIntegrationError.response }
            return try JSONDecoder().decode(T.self, from: data)
        } catch is CancellationError { throw CancellationError() }
        catch let error as CloseIntegrationError { throw error }
        catch is DecodingError { throw CloseIntegrationError.response }
        catch { throw CloseIntegrationError.network }
    }
    func identity() async throws -> CloseIdentity {
        try await get("me/", query: [.init(name: "_fields", value: "id,first_name,last_name")])
    }
    func calls(user: String, start: Date) async throws -> [CloseCall] {
        let iso = ISO8601DateFormatter()
        var result: [CloseCall] = []
        for page in 0..<3 {
            let response: CloseCallPage = try await get("activity/call/", query: [
                .init(name: "user_id", value: user),
                .init(name: "date_created__gte", value: iso.string(from: start.addingTimeInterval(-90))),
                .init(name: "date_created__lte", value: iso.string(from: start.addingTimeInterval(5))),
                .init(name: "_limit", value: "100"), .init(name: "_skip", value: String(page * 100)),
                .init(name: "_fields", value: "id,user_id,lead_id,contact_id,direction,source,call_method,remote_phone,date_created,activity_at")])
            result += response.data
            if !response.has_more { return result }
        }
        throw CloseIntegrationError.ambiguous
    }
    func name(for call: CloseCall) async throws -> CloseRecordingName {
        guard Self.validID(call.lead_id, prefix: "lead_") else { throw CloseIntegrationError.missingNames }
        let lead: CloseNamedRecord = try await get("lead/\(call.lead_id)/", query: [.init(name: "_fields", value: "id,name,display_name,contacts")])
        guard lead.id == call.lead_id, let leadName = lead.name ?? lead.display_name,
              !leadName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CloseIntegrationError.missingNames }
        let contactName: String?
        if let contactID = call.contact_id {
            guard Self.validID(contactID, prefix: "cont_") else { throw CloseIntegrationError.missingNames }
            let contact: CloseNamedRecord = try await get("contact/\(contactID)/", query: [.init(name: "_fields", value: "id,name,lead_id")])
            guard contact.id == contactID, contact.lead_id == lead.id else { throw CloseIntegrationError.missingNames }
            contactName = contact.name
        } else {
            contactName = try? CloseCallMatching.contactName(phone: call.remote_phone, contacts: lead.contacts ?? [])
        }
        let resolved = contactName.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        return CloseRecordingName(callID: call.id, lead: leadName, contact: resolved,
                                  choices: resolved == nil ? (lead.contacts ?? []).filter { !($0.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } : [])
    }
    static func validID(_ id: String, prefix: String) -> Bool {
        id.hasPrefix(prefix) && id.count > prefix.count && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 }
    }
}

enum CloseCallMatching {
    static func phone(_ value: String) -> String? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("+") || value.hasPrefix("00") else { return nil }
        guard value.allSatisfy({ $0.isNumber || "+ ()-.".contains($0) }) else { return nil }
        var digits = value.filter { $0.isASCII && $0.isNumber }
        if value.hasPrefix("00") { digits = String(digits.dropFirst(2)) }
        return (7...15).contains(digits.count) ? digits : nil
    }
    static func contactName(phone value: String?, contacts: [CloseLeadContact]) throws -> String? {
        guard let value, let number = phone(value) else { return nil }
        let matches = contacts.filter { contact in
            (contact.phones ?? []).contains { phone($0.phone) == number }
        }
        guard matches.count <= 1 else { throw CloseIntegrationError.ambiguous }
        return matches.first?.name
    }

    static func date(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }
    static func candidate(_ calls: [CloseCall], user: String, start: Date, used: Set<String>) throws -> CloseCall? {
        var candidates: [String: CloseCall] = [:]
        for call in calls {
            guard call.user_id == user, call.direction == "outbound", (call.call_method == "external" || call.source == "External"),
                  !used.contains(call.id), let created = date(call.date_created),
                  let activity = call.activity_at.flatMap(date),
                  (-90...5).contains(created.timeIntervalSince(start)),
                  abs(activity.timeIntervalSince(created)) <= 15 else { continue }
            candidates[call.id] = call
        }
        guard candidates.count <= 1 else { throw CloseIntegrationError.ambiguous }
        return candidates.values.first
    }
}

@MainActor
final class CloseIntegration: ObservableObject {
    static let shared = CloseIntegration()
    static let didDelete = Notification.Name("Ready2Record.closeDidDelete")
    @Published private(set) var deletingRecording = false
    static let didRename = Notification.Name("Ready2Record.closeDidRename")
    @Published private(set) var enabled: Bool
    @Published private(set) var connected: Bool
    @Published private(set) var userName: String?
    @Published private(set) var connectionVerified = false
    @Published private(set) var connectionMessage = ""
    private var attemptedNameRefresh = false
    @Published private(set) var busy = false
    @Published private(set) var message = ""
    @Published private(set) var pendingContacts: [CloseContactChoice] = []
    @Published private(set) var choiceError: String?

    private var generation = UUID()
    private let defaults: UserDefaults
    private let readKey: () throws -> String?
    private let saveKey: (String) throws -> Void
    private let removeKey: () throws -> Void
    private let makeClient: (String) -> CloseClient
    private let waitForSecondSnapshot: () async throws -> Void
    private var activeTasks: [UUID: Task<CloseRecordingName?, Never>] = [:]
    init(defaults: UserDefaults = .standard, readKey: @escaping () throws -> String? = CloseKeychain.read,
         saveKey: @escaping (String) throws -> Void = CloseKeychain.save,
         removeKey: @escaping () throws -> Void = CloseKeychain.remove,
         makeClient: @escaping (String) -> CloseClient = { CloseClient(key: $0) },
         waitForSecondSnapshot: @escaping () async throws -> Void = { try await Task.sleep(nanoseconds: 5_000_000_000) }) {
        self.defaults = defaults; self.readKey = readKey; self.saveKey = saveKey; self.removeKey = removeKey; self.makeClient = makeClient
        self.waitForSecondSnapshot = waitForSecondSnapshot
        enabled = defaults.bool(forKey: "close.enabled.v1")
        connected = defaults.string(forKey: "close.user.v1") != nil
        userName = connected ? defaults.string(forKey: "close.userName.v1") : nil
        connectionVerified = connected && defaults.bool(forKey: "close.connectionVerified.v1")
    }
    func connect(_ input: String) async {
        guard !busy else { return }
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, !key.contains(":"), !key.contains(where: { $0.isWhitespace }) else { message = "Bitte einen gültigen Close-API-Schlüssel eingeben."; return }
        busy = true; defer { busy = false }
        do {
            let identity = try await makeClient(key).identity()
            guard CloseClient.validID(identity.id, prefix: "user_") else { throw CloseIntegrationError.response }
            try saveKey(key)
            invalidate()
            defaults.set(identity.id, forKey: "close.user.v1")
            connected = true; setEnabled(true)
            saveIdentityName(identity)
            connectionVerified = true
            defaults.set(true, forKey: "close.connectionVerified.v1")
            connectionMessage = "Verbindung erfolgreich geprüft."
            message = "Close verbunden. Neue Aufnahmen können automatisch benannt werden."
        } catch { message = Self.friendly(error) }
    }
    private func saveIdentityName(_ identity: CloseIdentity) {
        userName = identity.displayName
        defaults.set(userName, forKey: "close.userName.v1")
    }
    func refreshIdentityIfNeeded() async {
        guard connected, userName == nil, !attemptedNameRefresh, !busy else { return }
        attemptedNameRefresh = true
        await testConnection()
    }
    func testConnection() async {
        guard connected, !busy else { return }
        busy = true; connectionMessage = "Verbindung wird geprüft …"
        defer { busy = false }
        do {
            guard let key = try readKey() else { throw CloseIntegrationError.authentication }
            let identity = try await makeClient(key).identity()
            guard identity.id == defaults.string(forKey: "close.user.v1") else { throw CloseIntegrationError.authentication }
            saveIdentityName(identity)
            connectionVerified = true
            defaults.set(true, forKey: "close.connectionVerified.v1")
            connectionMessage = "Verbindung erfolgreich geprüft."
        } catch {
            connectionVerified = false
            defaults.set(false, forKey: "close.connectionVerified.v1")
            connectionMessage = Self.friendly(error)
        }
    }
    func setEnabled(_ value: Bool) {
        invalidate(); enabled = value && connected
        defaults.set(enabled, forKey: "close.enabled.v1")
    }
    func disconnect() {
        guard !busy else { return }
        setEnabled(false)
        do {
            try removeKey(); connected = false
            userName = nil; connectionVerified = false; connectionMessage = ""
            attemptedNameRefresh = false
            defaults.removeObject(forKey: "close.userName.v1")
            defaults.removeObject(forKey: "close.connectionVerified.v1")
            defaults.removeObject(forKey: "close.user.v1")
            message = "Close-Verbindung entfernt."
        } catch { message = Self.friendly(error) }
    }
    private func invalidate() {
        generation = UUID()
        for task in activeTasks.values { task.cancel() }
        activeTasks.removeAll()
    }
    struct Lookup {
        let id: UUID
        let generation: UUID
        let task: Task<CloseRecordingName?, Never>
    }
    func begin(at start: Date) -> Lookup? {
        guard enabled, connected, let user = defaults.string(forKey: "close.user.v1") else { return nil }
        let client: CloseClient
        do {
            guard let key = try readKey() else { throw CloseIntegrationError.authentication }
            client = makeClient(key)
        } catch { message = Self.friendly(error); return nil }
        let current = generation, id = UUID()
        let used = Set(defaults.stringArray(forKey: "close.usedCalls.v1") ?? [])
        message = "Suche passenden Close-Anruf …"
        let wait = waitForSecondSnapshot
        let task = Task { [weak self] () -> CloseRecordingName? in
            do {
                // Two bounded snapshots include entries that appear shortly after capture starts.
                var calls = try await client.calls(user: user, start: start)
                try await wait()
                calls += try await client.calls(user: user, start: start)
                guard let call = try CloseCallMatching.candidate(calls, user: user, start: start, used: used) else {
                    if self?.generation == current { self?.message = "Kein passender Close-Anruf. Der Datumsname bleibt erhalten." }
                    return nil
                }
                let name = try await client.name(for: call)
                try Task.checkCancellation()
                guard self?.generation == current else { return nil }
                self?.message = name.contact.map { "Zugeordnet: \(name.lead) · \($0)" } ?? "Lead erkannt. Kontakt nach dem Speichern auswählen."
                return name
            } catch {
                if self?.generation == current && !Task.isCancelled { self?.message = Self.friendly(error) }
                return nil
            }
        }
        activeTasks[id] = task
        return Lookup(id: id, generation: current, task: task)
    }
    func finish(_ lookup: Lookup?) async -> CloseRecordingName? {
        guard let lookup else { return nil }
        let name = await lookup.task.value
        activeTasks.removeValue(forKey: lookup.id)
        guard lookup.generation == generation, enabled else { return nil }
        return name
    }
    func cancel(_ lookup: Lookup?) {
        guard let lookup else { return }
        lookup.task.cancel(); activeTasks.removeValue(forKey: lookup.id)
    }
    func recordingSaved(_ name: CloseRecordingName, audio: URL, date: Date) {
        consume(name)
        if name.contact == nil {
            pendingContacts.append(CloseContactChoice(id: UUID(), audio: audio, date: date, name: name))
        }
    }
    func shortRecordingTrashed(_ name: CloseRecordingName?, lookup: Lookup?) {
        guard let lookup, lookup.generation == generation, enabled else { return }
        // A matched call must not be assigned to the next recording in the matching window.
        if let name { consume(name) }
        message = ""
    }
    func skip(_ choice: CloseContactChoice) {
        guard !deletingRecording else { return }
        pendingContacts.removeAll { $0.id == choice.id }; choiceError = nil
    }
    func select(_ contact: CloseLeadContact, for choice: CloseContactChoice) {
        guard !deletingRecording, pendingContacts.contains(where: { $0.id == choice.id }),
              choice.name.choices.contains(contact), let contactName = contact.name else { return }
        do {
            let location = RecordingLocation.shared
            let token = try location.beginOperation(exclusive: true)
            defer { location.endOperation(token) }
            let paths = RecordingPaths.containing(choice.audio)
            guard paths.root.standardizedFileURL.path == location.root.standardizedFileURL.path else { throw RecordingFolderError.unavailable }
            NotificationCenter.default.post(name: RecordingTrash.willChange, object: nil)
            defer { NotificationCenter.default.post(name: RecordingTrash.didChange, object: nil) }
            let assigned = CloseRecordingName(callID: choice.name.callID, lead: choice.name.lead, contact: contactName)
            let base = assigned.filename(at: choice.date)
            var name = base, suffix = 2
            while !paths.isFree(name) { name = "\(base) (\(suffix))"; suffix += 1 }
            let renamed = try RecordingLibrary().rename(RecordingItem(url: choice.audio, date: choice.date), to: name)
            NotificationCenter.default.post(name: Self.didRename, object: choice.audio, userInfo: ["newURL": renamed])
            skip(choice)
            message = "Zugeordnet: \(assigned.lead) · \(contactName)"
        } catch {
            choiceError = "Die Aufnahme konnte noch nicht umbenannt werden. Bitte laufende Vorgänge beenden und erneut versuchen. Falls sie verschoben wurde, bitte überspringen und in der Bibliothek umbenennen."
        }
    }
    func deleteRecording(_ choice: CloseContactChoice,
                         trash: @escaping (URL) throws -> URL = RecordingTrash.moveToTrash) async {
        guard !deletingRecording, pendingContacts.contains(where: { $0.id == choice.id }) else { return }
        deletingRecording = true; choiceError = nil
        defer { deletingRecording = false }
        do {
            let location = RecordingLocation.shared
            let token = try location.beginOperation(exclusive: true)
            defer { location.endOperation(token) }
            guard RecordingPaths.containing(choice.audio).root.standardizedFileURL.path == location.root.standardizedFileURL.path else {
                throw RecordingFolderError.unavailable
            }
            NotificationCenter.default.post(name: RecordingTrash.willChange, object: nil)
            defer { NotificationCenter.default.post(name: RecordingTrash.didChange, object: nil) }
            let result = await Task.detached { RecordingTrash.remove([choice.audio], trash: trash) }.value
            guard result.removed.contains(choice.audio) else {
                choiceError = result.failures.joined(separator: "\n")
                return
            }
            pendingContacts.removeAll { $0.id == choice.id }
            NotificationCenter.default.post(name: Self.didDelete, object: choice.audio)
        } catch {
            choiceError = "Aufnahme konnte nicht gelöscht werden. Bitte laufende Vorgänge beenden und den Speicherort prüfen."
        }
    }
    private func consume(_ name: CloseRecordingName) {
        var used = defaults.stringArray(forKey: "close.usedCalls.v1") ?? []
        used.append(name.callID)
        defaults.set(Array(used.suffix(500)), forKey: "close.usedCalls.v1")
    }
    private static func friendly(_ error: Error) -> String {
        (error as? CloseIntegrationError)?.localizedDescription ?? CloseIntegrationError.network.localizedDescription
    }
}

struct CloseContactChoice: Identifiable {
    let id: UUID
    let audio: URL
    let date: Date
    let name: CloseRecordingName
}
