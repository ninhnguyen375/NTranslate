import CryptoKit
import Foundation

/// Pure diff logic, kept free of app types so a standalone check can compile it.
///
/// Only digests are diffed. The JSON of an entity is produced when it has to be sent and is
/// written straight into the push body on disk, so a full push (tens of MB) never sits in memory.
enum CompanionDelta {
    static let kinds = ["record", "card", "history", "passage", "summary"]

    struct State: Equatable {
        var entities: [String: [String: String]] = [:]
        var provider: String?
        var known: [String]?
        var skipped: [String]?
    }

    struct Snapshot {
        /// Digest per entity, keyed by kind then id.
        let entities: [String: [String: String]]
        let provider: Data
        let known: [String]
        let skipped: [String]

        var state: State {
            State(entities: entities, provider: CompanionDelta.digest(provider), known: known, skipped: skipped)
        }
    }

    struct Delta {
        /// Ids to send in full, sorted, keyed by kind.
        var upsert: [String: [String]] = [:]
        var remove: [String: [String]] = [:]
        var provider: Data?
        var known: [String]?
        var skipped: [String]?

        var isEmpty: Bool { upsert.values.allSatisfy(\.isEmpty) && remove.values.allSatisfy(\.isEmpty) && provider == nil && known == nil && skipped == nil }

        /// The small fields of the push body; entity JSON is spliced in by `writeBody`.
        func merge(into payload: inout [String: Any]) {
            payload["remove"] = remove
            if let provider, let object = try? JSONSerialization.jsonObject(with: provider) { payload["provider"] = object }
            if let known { payload["known"] = known }
            if let skipped { payload["skipped"] = skipped }
        }
    }

    static func digest(_ data: Data) -> String {
        hex(SHA256.hash(data: data))
    }

    static func hex(_ hash: SHA256.Digest) -> String {
        let hex = Array("0123456789abcdef".utf8)
        var out = [UInt8](); out.reserveCapacity(64)
        for byte in hash { out.append(hex[Int(byte >> 4)]); out.append(hex[Int(byte & 0xf)]) }
        return String(decoding: out, as: UTF8.self)
    }

    static func diff(from old: State, to new: Snapshot) -> Delta {
        var delta = Delta()
        for kind in kinds {
            let before = old.entities[kind] ?? [:]
            let after = new.entities[kind] ?? [:]
            delta.upsert[kind] = after.filter { before[$0.key] != $0.value }.keys.sorted()
            delta.remove[kind] = before.keys.filter { after[$0] == nil }.sorted()
        }
        if old.provider != digest(new.provider) { delta.provider = new.provider }
        if old.known != new.known { delta.known = new.known }
        if old.skipped != new.skipped { delta.skipped = new.skipped }
        return delta
    }

    /// Buffers small writes into ~256 KB chunks before they reach the file.
    struct BodyWriter {
        private let handle: FileHandle
        private var buffer = Data()

        init(handle: FileHandle) {
            self.handle = handle
            buffer.reserveCapacity(Self.chunk)
        }

        private static let chunk = 256 * 1024

        mutating func write(_ data: Data) throws {
            buffer.append(data)
            if buffer.count >= Self.chunk { try flush() }
        }

        mutating func write(_ text: String) throws { try write(Data(text.utf8)) }

        mutating func flush() throws {
            guard !buffer.isEmpty else { return }
            try handle.write(contentsOf: buffer)
            buffer.removeAll(keepingCapacity: true)
        }
    }

    /// Writes `head` plus `"upsert"` (each entity's JSON spliced in raw, never re-parsed) and,
    /// when given, `"vocabulary"` with its `"vocabularyHash"`. `entity` returns nil for an entity
    /// that vanished since its digest was taken; it is left out.
    static func writeBody(
        head: [String: Any],
        delta: Delta,
        entity: (String, String) throws -> Data?,
        vocabulary: ((inout BodyWriter) throws -> String)?,
        to handle: FileHandle
    ) throws {
        var writer = BodyWriter(handle: handle)
        var opening = try JSONSerialization.data(withJSONObject: head)
        opening.removeLast() // the closing brace; head always has fields, so a comma follows
        try writer.write(opening)
        try writer.write(",\"upsert\":{")
        for (kindIndex, kind) in kinds.enumerated() {
            if kindIndex > 0 { try writer.write(",") }
            try writer.write("\"\(kind)\":{")
            var first = true
            for id in delta.upsert[kind] ?? [] {
                guard let data = try entity(kind, id) else { continue }
                if !first { try writer.write(",") }
                first = false
                try writer.write(JSONSerialization.data(withJSONObject: id, options: .fragmentsAllowed))
                try writer.write(":")
                try writer.write(data)
            }
            try writer.write("}")
        }
        try writer.write("}")
        if let vocabulary {
            try writer.write(",\"vocabulary\":")
            let hash = try vocabulary(&writer)
            try writer.write(",\"vocabularyHash\":")
            try writer.write(JSONSerialization.data(withJSONObject: hash, options: .fragmentsAllowed))
        }
        try writer.write("}")
        try writer.flush()
    }
}
