// Read-only lookup table of pre-generated Learn cards for common words.
//
// A pack is produced offline by `Scripts/build-vocab-pack.swift` and shipped next to the app.
// On a hit, the caller materializes the entry into the history store and then follows the
// ordinary "reused record" path, so audio, Save Word, and SRS behave exactly as before.
//
// The JSON pack stays the source of truth (the generator and `vocab-daily.sh` write it), but the
// app never keeps it in memory: on first use it is imported into a SQLite file under Caches and
// every lookup is a query. Decoding the 10 MB pack into Swift strings used to pin ~20 MB of RAM
// for the whole session just to answer the occasional word lookup.
import Foundation
import SQLite3

struct VocabPackEntry: Codable, Sendable {
    let w: String
    let r: String
    /// CEFR band from the SQLite index (`a1`...`c2`, `unranked`). Entries listed from the index
    /// leave `r` empty to stay small; fetch the card with `VocabPack.card(for:)` when shown.
    var level: String? = nil
    /// Row id in the SQLite index, used to fetch the card of a listed entry.
    var seq: Int64? = nil

    enum CodingKeys: String, CodingKey { case w, r }
}

struct VocabPackFile: Codable, Sendable {
    let sourceLanguage: String
    let targetLanguage: String
    var model: String?
    var generatedAt: String?
    let entries: [VocabPackEntry]
}

/// SQLite copy of one pack file. Nonisolated and self-contained so a standalone check can build
/// and query it without the app.
final class VocabPackDatabase {
    static let schemaVersion = 1

    private var db: OpaquePointer?
    private var statements: [String: OpaquePointer] = [:]
    private(set) var sourceLanguage = ""
    private(set) var targetLanguage = ""

    private init(db: OpaquePointer) {
        self.db = db
        sourceLanguage = meta("sourceLanguage") ?? ""
        targetLanguage = meta("targetLanguage") ?? ""
    }

    deinit {
        for statement in statements.values { sqlite3_finalize(statement) }
        sqlite3_close(db)
    }

    /// Opens the index at `url`, rebuilding it first when it is missing or was built from a
    /// different pack file. The first readable pack in `packURLs` wins; a corrupt one is skipped
    /// so it can never break Learn. With no usable pack the index is empty, not missing.
    static func open(packURLs: [URL], at url: URL) -> VocabPackDatabase? {
        // Every candidate counts, so a skipped corrupt pack does not force a rebuild on each launch
        // and fixing or adding any candidate does.
        let wanted = packURLs.map { stamp(of: $0) }.joined(separator: "\n")
        if let existing = openReadOnly(url), existing.meta("source") == wanted { return existing }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Build beside the target and swap, so a reader never sees a half-built index.
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        var built = false
        for candidate in packURLs where FileManager.default.fileExists(atPath: candidate.path) {
            try? FileManager.default.removeItem(at: temporary)
            if build(from: candidate, stamp: wanted, at: temporary) { built = true; break }
            FileHandle.standardError.write(Data("VocabPack: ignoring \(candidate.lastPathComponent)\n".utf8))
        }
        if !built {
            try? FileManager.default.removeItem(at: temporary)
            guard build(from: nil, stamp: wanted, at: temporary) else { return nil }
        }
        guard (try? FileManager.default.replaceItemAt(url, withItemAt: temporary)) != nil
            || (try? FileManager.default.moveItem(at: temporary, to: url)) != nil else { return nil }
        return openReadOnly(url)
    }

    /// Size and mtime are enough: the generator always rewrites the whole file.
    static func stamp(of url: URL) -> String {
        // attributesOfItem, not URL.resourceValues: a URL instance caches its resource values.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return "v\(schemaVersion)|\(url.path)|none"
        }
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "v\(schemaVersion)|\(url.path)|\(size)|\(modified)"
    }

    private static func openReadOnly(_ url: URL) -> VocabPackDatabase? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return nil
        }
        // A tiny page cache: queries hit a handful of index pages, the OS file cache does the rest.
        sqlite3_exec(db, "PRAGMA cache_size = -256", nil, nil, nil)
        return VocabPackDatabase(db: db)
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Imports the pack with SQLite's own JSON reader, so the file is never decoded into Swift
    /// objects. Only the headword key and CEFR band are computed per row in Swift.
    private static func build(from pack: URL?, stamp: String, at url: URL) -> Bool {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return false
        }
        defer { sqlite3_close(db) }
        func exec(_ sql: String) -> Bool { sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK }
        guard exec("""
            PRAGMA journal_mode = OFF;
            PRAGMA synchronous = OFF;
            CREATE TABLE meta(name TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE entries(seq INTEGER PRIMARY KEY, w TEXT NOT NULL, key TEXT NOT NULL, level TEXT NOT NULL, r TEXT NOT NULL);
            BEGIN;
            """) else { return false }

        var sourceLanguage = "", targetLanguage = ""
        if let pack {
            guard let data = try? Data(contentsOf: pack, options: .mappedIfSafe) else { return false }
            var header: OpaquePointer?, rows: OpaquePointer?, insert: OpaquePointer?
            defer { sqlite3_finalize(header); sqlite3_finalize(rows); sqlite3_finalize(insert) }
            guard sqlite3_prepare_v2(db, "SELECT json_extract(?1, '$.sourceLanguage'), json_extract(?1, '$.targetLanguage'), json_type(?1, '$.entries')", -1, &header, nil) == SQLITE_OK,
                  sqlite3_prepare_v2(db, "SELECT CAST(key AS INTEGER) + 1, json_extract(value, '$.w'), json_extract(value, '$.r') FROM json_each(?1, '$.entries')", -1, &rows, nil) == SQLITE_OK,
                  sqlite3_prepare_v2(db, "INSERT INTO entries(seq, w, key, level, r) VALUES (?1, ?2, ?3, ?4, ?5)", -1, &insert, nil) == SQLITE_OK
            else { return false }
            let bound = data.withUnsafeBytes { raw -> Bool in
                let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self)
                guard sqlite3_bind_text(header, 1, base, Int32(raw.count), transient) == SQLITE_OK,
                      sqlite3_bind_text(rows, 1, base, Int32(raw.count), transient) == SQLITE_OK else { return false }
                return true
            }
            guard bound, sqlite3_step(header) == SQLITE_ROW,
                  let source = text(header, 0), let target = text(header, 1), text(header, 2) == "array" else { return false }
            sourceLanguage = source
            targetLanguage = target
            while true {
                let step = sqlite3_step(rows)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW, let w = text(rows, 1), let r = text(rows, 2) else { return false }
                sqlite3_reset(insert)
                sqlite3_bind_int64(insert, 1, sqlite3_column_int64(rows, 0))
                sqlite3_bind_text(insert, 2, w, -1, transient)
                sqlite3_bind_text(insert, 3, VocabPack.normalize(w), -1, transient)
                sqlite3_bind_text(insert, 4, VocabPack.band(of: r) ?? "unranked", -1, transient)
                sqlite3_bind_text(insert, 5, r, -1, transient)
                guard sqlite3_step(insert) == SQLITE_DONE else { return false }
            }
        }
        var meta: OpaquePointer?
        defer { sqlite3_finalize(meta) }
        guard sqlite3_prepare_v2(db, "INSERT INTO meta(name, value) VALUES (?1, ?2)", -1, &meta, nil) == SQLITE_OK else { return false }
        for (name, value) in [("source", stamp), ("sourceLanguage", sourceLanguage), ("targetLanguage", targetLanguage)] {
            sqlite3_reset(meta)
            sqlite3_bind_text(meta, 1, name, -1, transient)
            sqlite3_bind_text(meta, 2, value, -1, transient)
            guard sqlite3_step(meta) == SQLITE_DONE else { return false }
        }
        return exec("CREATE INDEX entries_key ON entries(key); COMMIT;")
    }

    private static func text(_ statement: OpaquePointer?, _ column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL, let raw = sqlite3_column_text(statement, column) else { return nil }
        return String(cString: raw)
    }

    /// Prepared once and reused; every query here runs on one thread at a time.
    private func query<T>(_ sql: String, bind: (OpaquePointer) -> Void = { _ in }, row: (OpaquePointer) -> T?) -> [T] {
        let statement: OpaquePointer
        if let cached = statements[sql] {
            statement = cached
        } else {
            var prepared: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else { return [] }
            statements[sql] = prepared
            statement = prepared
        }
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
        bind(statement)
        var result: [T] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let value = row(statement) { result.append(value) }
        }
        sqlite3_reset(statement)
        return result
    }

    private func meta(_ name: String) -> String? {
        query("SELECT value FROM meta WHERE name = ?1", bind: { sqlite3_bind_text($0, 1, name, -1, Self.transient) }) { Self.text($0, 0) }.first
    }

    /// The card for an already-normalized key. A later entry for the same key wins, matching the
    /// order the generator appends regenerated cards in; empty cards never answer.
    func card(forKey key: String) -> String? {
        guard !key.isEmpty else { return nil }
        return query("SELECT r FROM entries WHERE key = ?1 AND r <> '' ORDER BY seq DESC LIMIT 1",
                     bind: { sqlite3_bind_text($0, 1, key, -1, Self.transient) }) { Self.text($0, 0) }.first
    }

    func card(seq: Int64) -> String? {
        query("SELECT r FROM entries WHERE seq = ?1", bind: { sqlite3_bind_int64($0, 1, seq) }) { Self.text($0, 0) }.first
    }

    /// First entry, in pack order, whose headword normalizes to `key`.
    func entry(forKey key: String) -> VocabPackEntry? {
        query("SELECT seq, w, level, r FROM entries WHERE key = ?1 ORDER BY seq LIMIT 1",
              bind: { sqlite3_bind_text($0, 1, key, -1, Self.transient) }) { statement in
            Self.text(statement, 1).map {
                VocabPackEntry(w: $0, r: Self.text(statement, 3) ?? "", level: Self.text(statement, 2), seq: sqlite3_column_int64(statement, 0))
            }
        }.first
    }

    var hasCards: Bool {
        !query("SELECT 1 FROM entries WHERE key <> '' AND r <> '' LIMIT 1") { _ in true }.isEmpty
    }

    /// Every headword in pack order, without its card.
    func words() -> [VocabPackEntry] {
        query("SELECT seq, w, level FROM entries ORDER BY seq") { statement in
            Self.text(statement, 1).map {
                VocabPackEntry(w: $0, r: "", level: Self.text(statement, 2), seq: sqlite3_column_int64(statement, 0))
            }
        }
    }

    /// Streams every entry with its card, one row in memory at a time.
    func forEachEntry(_ body: (VocabPackEntry) throws -> Void) rethrows {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT seq, w, level, r FROM entries ORDER BY seq", -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let w = Self.text(statement, 1) else { continue }
            try body(VocabPackEntry(w: w, r: Self.text(statement, 3) ?? "", level: Self.text(statement, 2), seq: sqlite3_column_int64(statement, 0)))
        }
    }
}

@MainActor
final class VocabPack {
    static let shared = VocabPack()

    static let fileName = "vocab-en-vi"

    private var database: VocabPackDatabase?
    private var opened = false

    /// Lowercased, whitespace-collapsed, edge-punctuation-free form used as the lookup key on both sides.
    nonisolated static func normalize(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// CEFR band written into every generated card as `Mức dùng: ... · B1 ...`, lowercased, or nil
    /// for cards generated before the prompt asked for a band.
    nonisolated static func band(of rendered: String) -> String? {
        guard let line = rendered.split(separator: "\n").first(where: { $0.hasPrefix("Mức dùng:") }) else { return nil }
        // The band sits on that line either bare or prefixed: "· A1" and "· CEFR A1" both occur.
        let bands: Set<String> = ["a1", "a2", "b1", "b2", "c1", "c2"]
        for part in line.split(separator: "·") {
            for word in part.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) where bands.contains(String(word)) {
                return String(word)
            }
        }
        return nil
    }

    /// Search order: the copy inside the app bundle, then Application Support so a pack can be
    /// dropped in without rebuilding (this is also the path a debug build finds).
    static func packURLs() -> [URL] {
        var urls: [URL] = []
        if let bundled = Bundle.main.url(forResource: fileName, withExtension: "json") {
            urls.append(bundled)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NTranslate", isDirectory: true)
            .appendingPathComponent("\(fileName).json")
        urls.append(support)
        return urls
    }

    static var databaseURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NTranslate", isDirectory: true)
            .appendingPathComponent("\(fileName).sqlite")
    }

    nonisolated static func decode(_ data: Data) throws -> VocabPackFile {
        try JSONDecoder().decode(VocabPackFile.self, from: data)
    }

    nonisolated static func buildIndex(_ file: VocabPackFile) -> [String: String] {
        var index: [String: String] = [:]
        index.reserveCapacity(file.entries.count)
        for entry in file.entries {
            let key = normalize(entry.w)
            guard !key.isEmpty, !entry.r.isEmpty else { continue }
            index[key] = entry.r
        }
        return index
    }

    /// Same rule the history store uses: the target must match exactly, and the source must
    /// match unless it was never determined.
    nonisolated static func languagesMatch(
        packSource: String,
        packTarget: String,
        requestedSource: String,
        requestedTarget: String,
        sourceIsAutoDetect: Bool
    ) -> Bool {
        guard requestedTarget == packTarget else { return false }
        return sourceIsAutoDetect || requestedSource == packSource
    }

    /// Builds the SQLite index off the main thread when the pack changed, so the first Learn
    /// click does not pay for the import.
    func warm() async {
        guard !opened else { return }
        let urls = Self.packURLs()
        let url = Self.databaseURL
        await Task.detached(priority: .utility) {
            _ = VocabPackDatabase.open(packURLs: urls, at: url)
        }.value
        openIfNeeded()
    }

    private func openIfNeeded() {
        guard !opened else { return }
        opened = true
        database = VocabPackDatabase.open(packURLs: Self.packURLs(), at: Self.databaseURL)
    }

    /// The pre-generated Learn card for `text`, or nil when the pack has no answer for this
    /// word or this language pair. `sourceIsAutoDetect` mirrors the history-store rule: an
    /// undetermined source language is allowed to match the pack's own source language.
    func lookup(
        _ text: String,
        sourceLanguage requestedSource: String,
        targetLanguage requestedTarget: String,
        sourceIsAutoDetect: Bool
    ) -> String? {
        openIfNeeded()
        guard let database else { return nil }
        guard Self.languagesMatch(
            packSource: database.sourceLanguage,
            packTarget: database.targetLanguage,
            requestedSource: requestedSource,
            requestedTarget: requestedTarget,
            sourceIsAutoDetect: sourceIsAutoDetect
        ) else { return nil }
        return database.card(forKey: Self.normalize(text))
    }

    /// The pack's own source language, used as the stored language when the request was auto-detect.
    var packSourceLanguage: String {
        openIfNeeded()
        return database?.sourceLanguage ?? ""
    }

    var isEmpty: Bool {
        openIfNeeded()
        return !(database?.hasCards ?? false)
    }

    /// Every headword in pack order, for screens that browse the pack instead of looking one word
    /// up. Cards are left out; read one with `card(for:)` when it is shown.
    func allEntries() -> [VocabPackEntry] {
        openIfNeeded()
        return database?.words() ?? []
    }

    /// The card of an entry listed by `allEntries()`.
    func card(for entry: VocabPackEntry) -> String {
        if !entry.r.isEmpty { return entry.r }
        openIfNeeded()
        return entry.seq.flatMap { database?.card(seq: $0) } ?? ""
    }

    /// The first pack entry, with its card, whose headword normalizes to the same key as `word`.
    func entry(matching word: String) -> VocabPackEntry? {
        openIfNeeded()
        return database?.entry(forKey: Self.normalize(word))
    }

    /// Every entry with its card, streamed so the whole pack is never held at once.
    func forEachEntry(_ body: (VocabPackEntry) throws -> Void) rethrows {
        openIfNeeded()
        try database?.forEachEntry(body)
    }
}
