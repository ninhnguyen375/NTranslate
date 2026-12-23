// Self-check for the Learn vocabulary pack: lookup keys, language gating, and the resume
// bookkeeping the generator relies on when a run stops halfway.
// Run it with `./Scripts/check-all.sh`, which owns the file list it compiles against.
import Foundation

@main
struct VocabPackCheck {
    static func main() {
        checkNormalization()
        checkIndexBuild()
        checkBand()
        checkSQLiteIndex()
        checkLanguageGate()
        checkWordListParsing()
        checkResumeSkipsFinishedWords()
        checkTruncatedFinalLineIsDropped()
        checkLatestLineWinsPerWord()
        checkMissingWordsReported()
        print("vocab-pack-check: all checks passed")
    }

    static func checkNormalization() {
        assert(VocabPack.normalize("  Abandon ") == "abandon")
        assert(VocabPack.normalize("Look   Forward\tTo") == "look forward to", "collapses inner whitespace")
        assert(VocabPack.normalize("   ") == "")
        assert(VocabPack.normalize("\"Sewer.\"") == "sewer", "drops edge punctuation")
        assert(VocabPack.normalize("don't") == "don't", "keeps inner punctuation")
    }

    static func checkIndexBuild() {
        let file = VocabPackFile(
            sourceLanguage: "English",
            targetLanguage: "Vietnamese",
            model: nil,
            generatedAt: nil,
            entries: [
                VocabPackEntry(w: "Abandon", r: "card A"),
                VocabPackEntry(w: "abandon", r: "card B"),
                VocabPackEntry(w: "empty", r: ""),
                VocabPackEntry(w: "  ", r: "card C"),
            ]
        )
        let index = VocabPack.buildIndex(file)
        assert(index["abandon"] == "card B", "later entry wins for the same key")
        assert(index["empty"] == nil, "an entry with no card is dropped")
        assert(index.count == 1, "a blank headword is dropped")

        let data = try! JSONEncoder().encode(file)
        let decoded = try! VocabPack.decode(data)
        assert(decoded.entries.count == 4)
        assert(decoded.targetLanguage == "Vietnamese")
    }

    static func checkBand() {
        assert(VocabPack.band(of: "abandon\nMức dùng: phổ biến · B1") == "b1")
        assert(VocabPack.band(of: "x\nMức dùng: trang trọng · CEFR C2 · văn viết") == "c2")
        assert(VocabPack.band(of: "no band line") == nil)
        assert(VocabPack.band(of: "Mức dùng: unranked") == nil)
    }

    /// The SQLite index must answer exactly like the old in-memory index, rebuild when the pack
    /// file changes, and skip a corrupt pack for the next one.
    static func checkSQLiteIndex() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vocab-pack-check-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pack = dir.appendingPathComponent("pack.json")
        let broken = dir.appendingPathComponent("broken.json")
        let db = dir.appendingPathComponent("cache/pack.sqlite")
        func write(_ entries: [VocabPackEntry], to url: URL) {
            let file = VocabPackFile(sourceLanguage: "English", targetLanguage: "Vietnamese", model: nil, generatedAt: nil, entries: entries)
            try! JSONEncoder().encode(file).write(to: url)
        }
        write([
            VocabPackEntry(w: "Abandon", r: "card A\nMức dùng: x · A2"),
            VocabPackEntry(w: "abandon", r: "card B\nMức dùng: x · B2"),
            VocabPackEntry(w: "empty", r: ""),
            VocabPackEntry(w: "  ", r: "card C"),
            VocabPackEntry(w: "Phở \"bò\"", r: "card D"),
        ], to: pack)
        try! Data("{not json".utf8).write(to: broken)

        guard let index = VocabPackDatabase.open(packURLs: [broken, pack], at: db) else { fatalError("index did not open") }
        assert(index.sourceLanguage == "English" && index.targetLanguage == "Vietnamese")
        assert(index.card(forKey: "abandon") == "card B\nMức dùng: x · B2", "later entry wins for the same key")
        assert(index.card(forKey: "empty") == nil, "an entry with no card is dropped")
        assert(index.card(forKey: "") == nil, "a blank headword never answers")
        assert(index.card(forKey: VocabPack.normalize("phở \"BÒ\"")) == "card D", "unicode and quotes survive the import")
        assert(index.hasCards)
        let words = index.words()
        assert(words.map(\.w) == ["Abandon", "abandon", "empty", "  ", "Phở \"bò\""], "pack order is kept")
        assert(words.allSatisfy { $0.r.isEmpty }, "listing leaves cards out")
        assert(words[0].level == "a2" && words[1].level == "b2" && words[4].level == "unranked")
        assert(index.card(seq: words[0].seq!) == "card A\nMức dùng: x · A2")
        assert(index.entry(forKey: "abandon")?.r == "card A\nMức dùng: x · A2", "entry lookup returns the first match")
        var streamed = 0
        index.forEachEntry { _ in streamed += 1 }
        assert(streamed == 5)

        // Same file: reused, not rebuilt. Changed file: rebuilt.
        let built = try! FileManager.default.attributesOfItem(atPath: db.path)[.modificationDate] as! Date
        Thread.sleep(forTimeInterval: 1.1)
        _ = VocabPackDatabase.open(packURLs: [broken, pack], at: db)
        assert(try! FileManager.default.attributesOfItem(atPath: db.path)[.modificationDate] as! Date == built, "unchanged pack reuses the index")
        write([VocabPackEntry(w: "new", r: "card N")], to: pack)
        let rebuilt = VocabPackDatabase.open(packURLs: [broken, pack], at: db)!
        assert(rebuilt.card(forKey: "new") == "card N" && rebuilt.card(forKey: "abandon") == nil, "changed pack rebuilds the index")

        // No usable pack: an empty index, not a crash.
        let empty = VocabPackDatabase.open(packURLs: [broken, dir.appendingPathComponent("missing.json")], at: dir.appendingPathComponent("empty.sqlite"))!
        assert(!empty.hasCards && empty.words().isEmpty)
    }

    static func checkLanguageGate() {
        func gate(source: String, target: String, auto: Bool) -> Bool {
            VocabPack.languagesMatch(
                packSource: "English", packTarget: "Vietnamese",
                requestedSource: source, requestedTarget: target, sourceIsAutoDetect: auto
            )
        }
        assert(gate(source: "English", target: "Vietnamese", auto: false))
        assert(gate(source: "Auto detect", target: "Vietnamese", auto: true), "undetermined source may still match")
        assert(!gate(source: "Chinese", target: "Vietnamese", auto: false), "wrong source language")
        assert(!gate(source: "English", target: "English", auto: false), "wrong target language")
        assert(!gate(source: "Chinese", target: "English", auto: true), "auto-detect never relaxes the target")
    }

    static func checkWordListParsing() {
        let text = """
        # a comment
        the
        be,am,is,are

        The
        look forward to
        """
        let words = VocabWork.parseWordList(text)
        assert(words == ["the", "be", "look forward to"], "got \(words)")
    }

    static func checkResumeSkipsFinishedWords() {
        let lines = [
            line("the", ok: "card"),
            line("be", error: "HTTP 429"),
            line("be", error: "HTTP 429"),
        ]
        assert(VocabWork.completedWords(lines) == ["the"])
        assert(VocabWork.failureCounts(lines)["be"] == 2)
        assert(VocabWork.failureCounts(lines)["the"] == nil)
    }

    static func checkTruncatedFinalLineIsDropped() {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("vocab-work-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let good = String(data: try! JSONEncoder().encode(line("the", ok: "card")), encoding: .utf8)!
        try! (good + "\n" + #"{"w":"be","status":"ok","#).write(to: url, atomically: true, encoding: .utf8)

        let lines = WorkLog.read(url: url)
        assert(lines.count == 1, "a half-written final line is skipped, earlier lines survive")
        assert(lines[0].w == "the")
    }

    static func checkLatestLineWinsPerWord() {
        let lines = [
            line("the", ok: "old card"),
            line("be", error: "boom"),
            line("The", ok: "new card"),
            line("and", ok: ""),
        ]
        let entries = VocabWork.packEntries(lines)
        assert(entries.count == 1, "only successful, non-empty cards are packed; got \(entries.count)")
        assert(entries[0].r == "new card", "the latest line for a word wins")
    }

    static func checkMissingWordsReported() {
        let lines = [line("the", ok: "card")]
        assert(VocabWork.missingWords(list: ["the", "be", "and"], lines: lines) == ["be", "and"])
    }

    static func line(_ word: String, ok card: String? = nil, error: String? = nil) -> WorkLine {
        WorkLine(
            w: word,
            status: card != nil ? "ok" : "error",
            r: card,
            err: error,
            at: "2026-09-06T00:00:00Z",
            model: "test-model"
        )
    }
}
