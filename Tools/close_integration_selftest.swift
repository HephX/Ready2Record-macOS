import Foundation

@main struct CloseIntegrationChecks {
    @MainActor static func main() async throws {
        func check(_ value: Bool, _ reason: String) throws {
            if !value { throw NSError(domain: reason, code: 1) }
        }
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let iso = ISO8601DateFormatter()
        func call(_ id: String = "acti_1", user: String = "user_1", offset: Double = -2,
                  source: String = "External", direction: String = "outbound", activityOffset: Double? = nil) -> CloseCall {
            CloseCall(id: id, user_id: user, lead_id: "lead_1", contact_id: nil, direction: direction,
                      source: source, call_method: nil, remote_phone: nil,
                      date_created: iso.string(from: start.addingTimeInterval(offset)),
                      activity_at: iso.string(from: start.addingTimeInterval(activityOffset ?? offset)))
        }
        try check(try CloseCallMatching.candidate([call(),call()], user: "user_1", start: start, used: [])?.id == "acti_1", "Deduplicate snapshots")
        for candidate in [call(user: "user_2"), call(offset: -91), call(offset: 6), call(source: "Close.io"), call(direction: "inbound"), call(activityOffset: -1000)] {
            try check(try CloseCallMatching.candidate([candidate], user: "user_1", start: start, used: []) == nil, "Unsafe candidate matched")
        }
        try check(try CloseCallMatching.candidate([call()], user: "user_1", start: start, used: ["acti_1"]) == nil, "Consumed call reused")
        do { _ = try CloseCallMatching.candidate([call(),call("acti_2")], user: "user_1", start: start, used: []); throw NSError(domain: "Ambiguous call selected", code: 1) }
        catch CloseIntegrationError.ambiguous { }
        let contacts = [CloseLeadContact(id: "cont_1", name: "Müller", phones: [.init(phone: "+49 123 456789")])]
        try check(try CloseCallMatching.contactName(phone: "0049 (123) 456789", contacts: contacts) == "Müller", "Phone normalization")
        try check(try CloseCallMatching.contactName(phone: "0123456789", contacts: contacts) == nil, "Local ambiguous number matched")
        do { _ = try CloseCallMatching.contactName(phone: "+49123456789", contacts: contacts + contacts); throw NSError(domain: "Duplicate number matched", code: 1) }
        catch CloseIntegrationError.ambiguous { }
        let safeName = CloseRecordingName(callID: "acti_1", lead: String(repeating: "Ä/:\n", count: 200), contact: "../A/B")
        let filename = safeName.filename(at: start)
        try check(filename.utf8.count < 240 && !filename.contains("/") && !filename.contains(":"), "Unsafe filename")
        var requests: [URLRequest] = []
        var failureStatus = 200
        var ambiguous = false
        let transport: CloseClient.Transport = { request in
            requests.append(request)
            let path = request.url!.path
            var body: String
            if path.hasSuffix("me/") || path.hasSuffix("me") { body = "{\"id\":\"user_1\",\"first_name\":\"Anna\",\"last_name\":\"Beispiel\"}" }
            else if path.contains("activity/call") {
                let entries = [call()] + (ambiguous ? [call("acti_2")] : [])
                let rows = entries.map { c in ["id":c.id,"user_id":"user_1","lead_id":"lead_1","direction":"outbound","call_method":"external","date_created":c.date_created,"activity_at":c.activity_at!] }
                let data = try JSONSerialization.data(withJSONObject: ["data": rows,"has_more": false])
                body = String(decoding: data, as: UTF8.self)
            } else { body = "{\"id\":\"lead_1\",\"name\":\"Musterfirma\",\"contacts\":[{\"id\":\"cont_1\",\"name\":\"Müller\",\"phones\":[{\"phone\":\"+49123456789\"}]}]}" }
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: failureStatus, httpVersion: nil, headerFields: nil)!)
        }
        let suite = "r2r-close-test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var secret: String?
        let model = CloseIntegration(defaults: defaults, readKey: { secret }, saveKey: { secret = $0 }, removeKey: { secret = nil },
                                     makeClient: { CloseClient(key: $0, transport: transport) }, waitForSecondSnapshot: {})
        try check(model.begin(at: start) == nil && requests.isEmpty, "Disabled made request")
        await model.connect("test-secret")
        try check(model.connected && model.enabled && secret == "test-secret", "Connect failed")
        try check(!defaults.dictionaryRepresentation().values.contains { String(describing: $0).contains("test-secret") }, "Secret persisted outside keychain")
        try check(model.userName == "Anna Beispiel" && model.connectionVerified, "Connected name missing")
        let enabledBeforeTest = model.enabled
        await model.testConnection()
        try check(model.connectionVerified && model.enabled == enabledBeforeTest, "Connection test altered preferences")
        failureStatus = 401
        await model.testConnection()
        try check(!model.connectionVerified && model.connected && secret != nil, "Failed test must retain credentials but remove green status")
        try check(!CloseIntegration(defaults: defaults).connectionVerified, "Failed status lost on restart")
        failureStatus = 200
        await model.testConnection()
        try check(model.connectionVerified && model.userName == "Anna Beispiel", "Retry did not restore badge")
        let restored = CloseIntegration(defaults: defaults, readKey: { secret }, makeClient: { CloseClient(key: $0, transport: transport) })
        try check(restored.userName == "Anna Beispiel", "Name did not persist")
        defaults.removeObject(forKey: "close.userName.v1")
        let legacy = CloseIntegration(defaults: defaults, readKey: { secret }, makeClient: { CloseClient(key: $0, transport: transport) })
        await legacy.refreshIdentityIfNeeded()
        try check(legacy.userName == "Anna Beispiel" && legacy.connectionVerified, "Existing connection did not load its name")
        let countBeforeRefresh = requests.count
        await legacy.refreshIdentityIfNeeded()
        try check(requests.count == countBeforeRefresh, "Repeated view appearance repeats refresh")
        let lookup = model.begin(at: start)
        let result = await model.finish(lookup)
        try check(result?.lead == "Musterfirma" && result?.contact == nil && result?.choices.count == 1, "Missing contact must offer selection")
        try check(requests.allSatisfy { $0.httpMethod == "GET" && $0.url?.host == "api.close.com" && $0.url?.scheme == "https" && $0.httpBody == nil }, "Not read only")
        let query = URLComponents(url: requests.first { $0.url!.path.contains("activity/call") }!.url!, resolvingAgainstBaseURL: false)!.queryItems!
        try check(query.contains { $0.name == "user_id" && $0.value == "user_1" }, "Missing user filter")
        ambiguous = true
        let ambiguousResult = await model.finish(model.begin(at: start))
        try check(ambiguousResult == nil, "Ambiguous lookup succeeded")
        ambiguous = false
        failureStatus = 429
        let failed = await model.finish(model.begin(at: start))
        try check(failed == nil && model.message.contains("begrenzt"), "Rate limit not handled")
        failureStatus = 200
        let shortLookup = model.begin(at: start)
        let shortName = await model.finish(shortLookup)
        model.shortRecordingTrashed(shortName, lookup: shortLookup)
        try check(shortName != nil && model.pendingContacts.isEmpty && model.message.isEmpty, "Short call left a contact prompt")
        let nextName = await model.finish(model.begin(at: start))
        try check(nextName == nil, "Short call was assigned to the next recording")
        let cancelled = model.begin(at: start)
        model.setEnabled(false)
        let cancelledResult = await model.finish(cancelled)
        try check(cancelledResult == nil, "Disable did not invalidate lookup")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("r2r-close-files-" + UUID().uuidString)
        setenv("R2R_RECORDINGS_DIR", root.path, 1)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = RecordingPaths(root: root)
        try paths.prepare(createRoot: true)
        let audio = paths.audio.appendingPathComponent("initial.m4a")
        try Data("audio".utf8).write(to: audio)
        try "transcript".write(to: paths.transcript(for: audio), atomically: true, encoding: .utf8)
        try RecordingNotes.save("note", for: audio)
        model.recordingSaved(result!, audio: audio, date: start)
        let choice = model.pendingContacts[0]
        let lock = try RecordingLocation.shared.beginOperation()
        model.select(result!.choices[0], for: choice)
        try check(model.pendingContacts.count == 1 && FileManager.default.fileExists(atPath: audio.path), "Busy rename was not blocked")
        RecordingLocation.shared.endOperation(lock)
        model.select(result!.choices[0], for: choice)
        let named = paths.audio.appendingPathComponent(CloseRecordingName(callID: "acti_1", lead: "Musterfirma", contact: "Müller").filename(at: start) + ".m4a")
        try check(model.pendingContacts.isEmpty && FileManager.default.fileExists(atPath: named.path), "Contact rename failed")
        try check(try RecordingNotes.read(for: named) == "note" && String(contentsOf: paths.transcript(for: named), encoding: .utf8) == "transcript", "Sidecars uncoupled")
        model.recordingSaved(result!, audio: named, date: start)
        let deletion = model.pendingContacts[0]
        let trashDir = root.appendingPathComponent("TestTrash")
        try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)
        let fakeTrash: (URL) throws -> URL = { url in
            let destination = trashDir.appendingPathComponent(UUID().uuidString + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }
        let busyToken = try RecordingLocation.shared.beginOperation()
        await model.deleteRecording(deletion, trash: fakeTrash)
        try check(model.pendingContacts.count == 1 && FileManager.default.fileExists(atPath: named.path), "Busy deletion was allowed")
        RecordingLocation.shared.endOperation(busyToken)
        await model.deleteRecording(deletion, trash: { _ in throw CocoaError(.fileWriteNoPermission) })
        try check(model.pendingContacts.count == 1 && model.choiceError != nil && !model.deletingRecording, "Failed deletion dismissed choice")
        await model.deleteRecording(deletion, trash: fakeTrash)
        try check(model.pendingContacts.isEmpty && !FileManager.default.fileExists(atPath: named.path), "Delete did not remove recording")
        try check(!FileManager.default.fileExists(atPath: paths.transcript(for: named).path) && !FileManager.default.fileExists(atPath: paths.note(for: named).path), "Deletion left sidecars behind")
        try check(try FileManager.default.contentsOfDirectory(atPath: trashDir.path).count == 3, "All paired files must reach Trash")
        model.disconnect()
        try check(!model.connected && !model.enabled && secret == nil && model.userName == nil && !model.connectionVerified, "Disconnect failed")
        print("PASS Close: user/time/external filtering, duplicate/ambiguous/used calls, contact fallback, safe names, read-only HTTP, credential isolation, cancellation, rate limits, paired selection rename and operation lock")
    }
}
