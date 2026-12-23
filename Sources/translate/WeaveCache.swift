// Disk cache for review reading passages.
//
// A passage is generated for one exact set of words, so reopening the same review session should
// not pay for it twice. The key folds in the prompt itself, so editing the prompt retires old
// passages instead of serving them. Folding in only the app's version number was not enough: a
// config that still holds an older prompt would stamp new passages with the new version and keep
// serving text the current prompt would never produce.
import CryptoKit
import Foundation

struct WeavePassage: Codable, Sendable {
    let words: [String]
    let text: String
    let promptVersion: String
    let generatedAt: Date
    /// Set once a title has been generated for a passage whose own text carries none.
    /// Absent in files written before titles existed, which is why it is optional.
    var title: String?
    /// Set when the learner marks the passage as read. Absent in files written before Done existed.
    var isDone: Bool?
    /// The scene the learner asked for, so reopening the passage can still show it and Regenerate
    /// can ask for the same setting. Absent in files written before scenarios were kept.
    var scenario: String?
    /// Free-text label to sort imported dialogues into sets. Absent for generated passages.
    var group: String?
    var tier: String?
    /// How many times the learner has opened the passage from the list.
    var count: Int?
}

@MainActor
enum WeaveCache {
    static func cacheKey(words: [String], promptVersion: String, prompt: String = "") -> String {
        let payload = ([promptVersion, prompt] + words.map { $0.lowercased() }.sorted()).joined(separator: "\n")
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Passages and their audio sit beside history, so pointing history at a synced folder takes
    /// the reading library along. Set from `AppConfig` at launch and whenever settings are saved.
    @MainActor private(set) static var root: URL = legacyRoot

    nonisolated static var legacyRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NTranslate", isDirectory: true)
    }

    @MainActor
    static func prepare(historyDirectory: URL, legacy: URL = legacyRoot) {
        root = historyDirectory.standardizedFileURL
        migrateLegacy(from: legacy)
    }

    /// Passages written before they followed the history folder stay readable: they are moved once,
    /// on the first launch that points somewhere else.
    @MainActor
    private static func migrateLegacy(from legacy: URL) {
        let progress = legacy.appendingPathComponent("vocab-progress.json").standardizedFileURL
        let progressTarget = root.appendingPathComponent("vocab-progress.json").standardizedFileURL
        if progress.path != progressTarget.path,
           FileManager.default.fileExists(atPath: progress.path),
           !FileManager.default.fileExists(atPath: progressTarget.path) {
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try? FileManager.default.moveItem(at: progress, to: progressTarget)
        }
        for name in ["weave", "weave-audio"] {
            let from = legacy.appendingPathComponent(name, isDirectory: true)
            let to = root.appendingPathComponent(name, isDirectory: true)
            guard from.standardizedFileURL != to.standardizedFileURL,
                  let files = try? FileManager.default.contentsOfDirectory(at: from, includingPropertiesForKeys: nil),
                  !files.isEmpty
            else { continue }
            try? FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
            for file in files {
                try? FileManager.default.moveItem(at: file, to: to.appendingPathComponent(file.lastPathComponent))
            }
        }
    }

    @MainActor
    static func directory() -> URL {
        root.appendingPathComponent("weave", isDirectory: true)
    }

    static func url(for key: String) -> URL {
        directory().appendingPathComponent("\(key).json")
    }

    /// A miss and a corrupt file are the same thing to the caller: generate it again.
    static func load(key: String) -> WeavePassage? {
        guard let data = try? Data(contentsOf: url(for: key)) else { return nil }
        return try? JSONDecoder().decode(WeavePassage.self, from: data)
    }

    /// Every passage still on disk, newest first, so a learner can reopen one instead of paying for
    /// a new one. Files that no longer decode are simply left out.
    static func all() -> [WeavePassage] {
        readEntries(from: directory()).map(\.passage)
    }

    /// Same as `all()`, but paired with the key each passage is filed under, so a row in the
    /// list can be deleted or retitled.
    static func entries() -> [(key: String, passage: WeavePassage)] {
        readEntries(from: directory())
    }

    /// Warms the OS page cache for the passage files. The decode itself is thrown away, so
    /// opening Passages still decodes, it just does not wait on the disk.
    static func warm() async {
        let dir = directory()
        await Task.detached(priority: .utility) {
            _ = readEntries(from: dir)
        }.value
    }

    nonisolated static func readEntries(from directory: URL) -> [(key: String, passage: WeavePassage)] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                guard let passage = try? JSONDecoder().decode(WeavePassage.self, from: Data(contentsOf: url)) else { return nil }
                return (url.deletingPathExtension().lastPathComponent, passage)
            }
            .sorted { studyOrder($0.passage, $1.passage) }
    }

    /// Imported lessons (with a group) follow their study path: `generatedAt` ascending is the
    /// business order the lesson generator assigns. Generated passages have no such order, so
    /// they stay newest first and sit above the lessons.
    nonisolated static func studyOrder(_ a: WeavePassage, _ b: WeavePassage) -> Bool {
        let aLesson = !(a.group ?? "").isEmpty, bLesson = !(b.group ?? "").isEmpty
        if aLesson != bLesson { return bLesson }
        return aLesson ? a.generatedAt < b.generatedAt : a.generatedAt > b.generatedAt
    }

    static func delete(key: String) {
        try? FileManager.default.removeItem(at: url(for: key))
    }

    /// Bulk import of hand-made dialogues: a JSON array shaped like `WeavePassage`, where only
    /// `text` is required. Keyed by the text, so importing the same file twice adds nothing.
    static func importPassages(from data: Data) throws -> Int {
        struct Item: Decodable {
            let text: String
            let words: [String]?
            let promptVersion: String?
            let generatedAt: Date?
            let title: String?
            let isDone: Bool?
            let scenario: String?
            let group: String?
            let tier: String?
            let count: Int?
        }
        let items = try JSONDecoder().decode([Item].self, from: data)
        let now = Date()
        for (index, item) in items.enumerated() {
            var passage = WeavePassage(
                words: item.words ?? [],
                text: item.text,
                promptVersion: item.promptVersion ?? "import",
                // Keeps file order in the newest-first list when the file gives no dates.
                generatedAt: item.generatedAt ?? now.addingTimeInterval(-Double(index)),
                title: item.title,
                isDone: item.isDone,
                scenario: item.scenario,
                group: item.group,
                tier: item.tier,
                count: item.count
            )
            let key = SHA256.hash(data: Data(item.text.utf8)).map { String(format: "%02x", $0) }.joined()
            // Re-importing the same file must not wipe progress already made in the app.
            if item.count == nil, let existing = load(key: key)?.count { passage.count = existing }
            store(passage, key: key)
        }
        return items.count
    }

    static func store(_ passage: WeavePassage, key: String) {
        do {
            try FileManager.default.createDirectory(at: directory(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(passage)
            try data.write(to: url(for: key), options: .atomic)
        } catch {
            // Losing the cache costs one extra request, never the passage itself.
            FileHandle.standardError.write(Data("WeaveCache: could not store passage: \(error)\n".utf8))
        }
    }
}


/// Spoken reading lines are not cards, so they have no record to hang audio on. They are cached by
/// their own text instead, next to the passages, so replaying a line costs nothing.
@MainActor
enum WeaveAudioCache {
    static func directory() -> URL {
        WeaveCache.root.appendingPathComponent("weave-audio", isDirectory: true)
    }

    static func url(text: String, model: String) -> URL {
        let digest = SHA256.hash(data: Data("\(model)\n\(text)".utf8))
        let name = digest.map { String(format: "%02x", $0) }.joined()
        return directory().appendingPathComponent("\(name).audio")
    }

    static func load(text: String, model: String) -> Data? {
        try? Data(contentsOf: url(text: text, model: model))
    }

    static func store(_ data: Data, text: String, model: String) {
        do {
            try FileManager.default.createDirectory(at: directory(), withIntermediateDirectories: true)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory().path)
            try data.write(to: url(text: text, model: model), options: .atomic)
        } catch {
            // Losing the cache costs one extra request, never the playback itself.
            FileHandle.standardError.write(Data("WeaveAudioCache: could not store audio: \(error)\n".utf8))
        }
    }
}
