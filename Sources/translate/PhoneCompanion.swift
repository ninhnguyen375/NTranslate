import Foundation

/// Keeps the phone companion (Companion/server.mjs) current with two cheap channels:
/// a push of only the entities that changed, sent when the local store changes, and a long poll
/// that hands phone actions to the Mac the moment they happen. Idle costs one open request.
@MainActor
enum PhoneCompanion {
    static var origin: String { UserDefaults.standard.string(forKey: "phoneCompanionOrigin") ?? "" }
    static var publicOrigin: String { UserDefaults.standard.string(forKey: "phoneStudyPublicOrigin") ?? "" }
    static var lastError: String?

    private static var timer: Timer?
    private static var pushing = false
    private static var lastStamp: [AnyHashable]?
    /// What the companion holds, as digests per kind and id. Empty means send everything.
    private static var sent = CompanionDelta.State()
    private static var epoch = UUID().uuidString
    private static var full = true
    private static var forceVocabulary = false
    private static var unsentReceipts: Set<String> = []
    private static var lastSeq = 0
    private static var retryAt = Date.distantPast
    private static var retryDelay: TimeInterval = 2

    static func start(_ server: PhoneStudyServer) {
        guard timer == nil, !origin.isEmpty else { return }
        server.loadCompanionReceipts()
        // Local stat check only; no network unless something changed.
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak server] _ in
            Task { @MainActor in if let server { await push(server) } }
        }
        Task { await push(server) }
        Task { await pollOperations(server) }
    }

    private static func request(_ path: String, query: String = "", post: Bool = false, timeout: TimeInterval) -> URLRequest? {
        guard let url = URL(string: origin + path + "?t=" + PhoneStudyServer.token + query) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue(UserDefaults.standard.string(forKey: "phoneCompanionSyncKey") ?? "", forHTTPHeaderField: "X-Companion-Key")
        if post {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    static func push(_ server: PhoneStudyServer) async {
        guard !pushing else { return }
        let stamp = server.companionStamp()
        guard full || stamp != lastStamp || !unsentReceipts.isEmpty || forceVocabulary else { return }
        // Back off while the companion is unreachable; each attempt hashes every entity.
        guard Date() >= retryAt else { return }
        pushing = true
        defer { pushing = false }
        // The body goes to a temporary file and is uploaded from there: a full push is tens of MB
        // and used to stay in memory for the whole upload.
        let bodyURL = FileManager.default.temporaryDirectory.appendingPathComponent("ntranslate-companion-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: bodyURL) }
        do {
            // Incremental pushes keep the few entities they just encoded; a full push re-encodes
            // while writing instead of holding every entity at once.
            let current = CompanionDelta.Snapshot(entities: try server.companionDigests(stash: !full), provider: try server.companionProvider(),
                                                  known: VocabProgressStore.shared.progress.known.sorted(),
                                                  skipped: VocabProgressStore.shared.progress.skipped.sorted())
            let wasFull = full
            let base = full ? CompanionDelta.State() : sent
            let delta = CompanionDelta.diff(from: base, to: current)
            let vocabularyHash = UserDefaults.standard.string(forKey: "phoneCompanionVocabularyHash")
            let sendVocabulary = forceVocabulary || vocabularyHash == nil
            var payload: [String: Any] = ["epoch": epoch, "full": full, "generatedAt": ISO8601DateFormatter().string(from: Date())]
            if !sendVocabulary { payload["vocabularyHash"] = vocabularyHash }
            let receipts = full ? server.companionReceipts : server.companionReceipts.filter { unsentReceipts.contains($0.key) }
            payload["receipts"] = receipts
            let sentReceipts = Set(receipts.keys)
            delta.merge(into: &payload)
            guard FileManager.default.createFile(atPath: bodyURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let handle = try FileHandle(forWritingTo: bodyURL)
            var sentVocabularyHash: String?
            do {
                try CompanionDelta.writeBody(
                    head: payload, delta: delta, entity: server.companionEntityWriter(),
                    vocabulary: sendVocabulary ? { writer in
                        let hash = try server.writeCompanionVocabulary(to: &writer)
                        sentVocabularyHash = hash
                        return hash
                    } : nil,
                    to: handle
                )
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            guard let request = request("/companion/changes", post: true, timeout: 120) else { return }
            let (data, response) = try await URLSession.shared.upload(for: request, fromFile: bodyURL)
            let status = (response as? HTTPURLResponse)?.statusCode
            if status == 409 {
                let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                if reply?["needVocabulary"] as? Bool == true { forceVocabulary = true }
                if reply?["resync"] as? Bool == true { full = true; epoch = UUID().uuidString; lastSeq = 0 }
                throw URLError(.resourceUnavailable)
            }
            guard status == 200 else { throw URLError(.badServerResponse) }
            if let sentVocabularyHash { UserDefaults.standard.set(sentVocabularyHash, forKey: "phoneCompanionVocabularyHash") }
            sent = current.state
            full = false
            forceVocabulary = false
            lastStamp = stamp
            unsentReceipts.subtract(sentReceipts)
            // A full push encodes every record once; give those pages back afterwards.
            if wasFull { MemoryRelief.release() }
            lastError = nil
            retryDelay = 2
            retryAt = .distantPast
        } catch {
            lastError = error.localizedDescription
            retryAt = Date().addingTimeInterval(retryDelay)
            retryDelay = min(retryDelay * 2, 300)
        }
    }

    private static func pollOperations(_ server: PhoneStudyServer) async {
        while true {
            do {
                guard let request = request("/companion/ops", query: "&after=\(lastSeq)", timeout: 60) else { return }
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                let seqs = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["operations"] as? [[String: Any]] ?? []
                guard !seqs.isEmpty else { continue }
                let before = server.companionReceipts
                try server.applyCompanionChanges(data)
                unsentReceipts.formUnion(server.companionReceipts.keys.filter { before[$0] == nil })
                // Ops already settled before (a restart) still need their receipt re-sent.
                for op in seqs { if let id = op["operationID"] as? String, server.companionReceipts[id] != nil { unsentReceipts.insert(id) } }
                lastSeq = max(lastSeq, seqs.compactMap { $0["seq"] as? Int }.max() ?? 0)
                retryAt = .distantPast // server just answered, so receipts go out now
                await push(server)
            } catch {
                lastError = error.localizedDescription
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }
}
