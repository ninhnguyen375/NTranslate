import Foundation

@main
struct CompanionDeltaCheck {
    static func main() throws {
        let a = Data("{\"id\":\"a\"}".utf8), b = Data("{\"id\":\"b\"}".utf8), b2 = Data("{\"id\":\"b\",\"x\":1}".utf8)
        let d = CompanionDelta.digest
        let first = CompanionDelta.Snapshot(entities: ["record": ["a": d(a), "b": d(b)]], provider: Data("{}".utf8), known: ["x"], skipped: [])
        let full = CompanionDelta.diff(from: .init(), to: first)
        precondition(full.upsert["record"] == ["a", "b"] && full.provider != nil && full.known == ["x"])
        precondition(CompanionDelta.diff(from: first.state, to: first).isEmpty, "unchanged data must send nothing")
        let second = CompanionDelta.Snapshot(entities: ["record": ["b": d(b2)]], provider: Data("{}".utf8), known: ["x"], skipped: ["y"])
        let delta = CompanionDelta.diff(from: first.state, to: second)
        precondition(delta.upsert["record"] == ["b"])
        precondition(delta.remove["record"] == ["a"])
        precondition(delta.provider == nil && delta.known == nil && delta.skipped == ["y"])
        var payload: [String: Any] = ["epoch": "e", "full": false]
        delta.merge(into: &payload)
        precondition(JSONSerialization.isValidJSONObject(payload))

        // The streamed body must be one valid JSON object carrying the raw entity JSON.
        let entities = ["record/a": a, "record/b": b2, "passage/k\"q": Data("{\"key\":\"k\\\"q\"}".utf8)]
        let body = try writeBody(head: payload, delta: full, entities: entities, vocabulary: nil)
        let object = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        let upsert = object["upsert"] as! [String: [String: [String: Any]]]
        precondition(upsert["record"]?["a"]?["id"] as? String == "a")
        precondition(upsert["record"]?["b"]?["x"] as? Int == 1, "entity JSON comes from the writer, not the digest")
        precondition(upsert["card"]?.isEmpty == true, "every kind is present, empty when nothing changed")
        precondition(object["epoch"] as? String == "e" && object["vocabulary"] == nil)

        var withPassage = full
        withPassage.upsert["passage"] = ["k\"q", "gone"]
        let quoted = try JSONSerialization.jsonObject(with: try writeBody(head: payload, delta: withPassage, entities: entities, vocabulary: nil)) as! [String: Any]
        let passages = (quoted["upsert"] as! [String: [String: Any]])["passage"]!
        precondition(passages.keys.sorted() == ["k\"q"], "ids are escaped and vanished entities are skipped")

        // Vocabulary larger than one write buffer, with its hash written after it.
        let words = (0..<20_000).map { "{\"word\":\"w\($0)\"}" }
        let vocabulary = try JSONSerialization.jsonObject(with: try writeBody(head: payload, delta: delta, entities: entities, vocabulary: words)) as! [String: Any]
        precondition((vocabulary["vocabulary"] as? [Any])?.count == words.count)
        precondition(vocabulary["vocabularyHash"] as? String == "hash-\(words.count)")
        print("companion-delta-check: full, empty, upsert, remove, meta, streamed body passed")
    }

    static func writeBody(head: [String: Any], delta: CompanionDelta.Delta, entities: [String: Data], vocabulary: [String]?) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("companion-delta-check-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        try CompanionDelta.writeBody(
            head: head, delta: delta, entity: { entities[$0 + "/" + $1] },
            vocabulary: vocabulary.map { words in { writer in
                try writer.write("[" + words.joined(separator: ",") + "]")
                return "hash-\(words.count)"
            } },
            to: handle
        )
        try handle.close()
        return try Data(contentsOf: url)
    }
}
