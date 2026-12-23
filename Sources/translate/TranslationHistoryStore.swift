import Foundation

enum TranslationMode: String, Codable, Equatable, Sendable {
    case translate
    case learn
    case proofread

    var displayName: String {
        switch self {
        case .translate: "Translate"
        case .learn: "Learn"
        case .proofread: "Proofread"
        }
    }
}

struct TranslationRecord: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let timestamp: Date
    var updatedAt: Date
    var deletedAt: Date?
    let mode: TranslationMode
    let sourceText: String
    let resultText: String
    let sourceLanguage: String
    let targetLanguage: String
    var sourceAudioPath: String?
    var resultAudioPath: String?
    var isSaved: Bool

    // SRS Spaced Repetition fields
    var dueDate: Date?
    var interval: Int // days
    var ease: Double
    var repetitions: Int // consecutive successful reviews
    var lapses: Int // number of times graded Again
    var lastReviewedAt: Date?
    /// Last time the card was shown in the popup. A background prefetch stores `.distantPast`
    /// so it sinks below everything the learner actually opened in History.
    var openedAt: Date

    init(
        id: UUID,
        timestamp: Date,
        updatedAt: Date? = nil,
        deletedAt: Date? = nil,
        mode: TranslationMode = .translate,
        sourceText: String,
        resultText: String,
        sourceLanguage: String,
        targetLanguage: String,
        sourceAudioPath: String? = nil,
        resultAudioPath: String? = nil,
        isSaved: Bool,
        dueDate: Date? = nil,
        interval: Int = 0,
        ease: Double = 2.5,
        repetitions: Int = 0,
        lapses: Int = 0,
        lastReviewedAt: Date? = nil,
        openedAt: Date? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.updatedAt = updatedAt ?? timestamp
        self.deletedAt = deletedAt
        self.mode = mode
        self.sourceText = sourceText
        self.resultText = resultText
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.sourceAudioPath = sourceAudioPath
        self.resultAudioPath = resultAudioPath
        self.isSaved = isSaved
        self.dueDate = dueDate
        self.interval = interval
        self.ease = ease
        self.repetitions = repetitions
        self.lapses = lapses
        self.lastReviewedAt = lastReviewedAt
        self.openedAt = openedAt ?? timestamp
    }

    private enum CodingKeys: String, CodingKey {
        case id, timestamp, updatedAt, deletedAt, mode, sourceText, resultText, sourceLanguage, targetLanguage
        case sourceAudioPath, resultAudioPath, isSaved
        case dueDate, interval, ease
        case repetitions, lapses, lastReviewedAt, openedAt
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        let parsedTimestamp = try values.decode(Date.self, forKey: .timestamp)
        timestamp = parsedTimestamp
        updatedAt = try values.decodeIfPresent(Date.self, forKey: .updatedAt) ?? parsedTimestamp
        deletedAt = try values.decodeIfPresent(Date.self, forKey: .deletedAt)
        mode = values.contains(.mode)
            ? try values.decode(TranslationMode.self, forKey: .mode)
            : .translate
        sourceText = try values.decode(String.self, forKey: .sourceText)
        resultText = try values.decode(String.self, forKey: .resultText)
        sourceLanguage = try values.decode(String.self, forKey: .sourceLanguage)
        targetLanguage = try values.decode(String.self, forKey: .targetLanguage)
        sourceAudioPath = try values.decodeIfPresent(String.self, forKey: .sourceAudioPath)
        resultAudioPath = try values.decodeIfPresent(String.self, forKey: .resultAudioPath)
        isSaved = try values.decode(Bool.self, forKey: .isSaved)
        dueDate = try values.decodeIfPresent(Date.self, forKey: .dueDate)
        interval = try values.decodeIfPresent(Int.self, forKey: .interval) ?? 0
        ease = try values.decodeIfPresent(Double.self, forKey: .ease) ?? 2.5
        repetitions = try values.decodeIfPresent(Int.self, forKey: .repetitions) ?? 0
        lapses = try values.decodeIfPresent(Int.self, forKey: .lapses) ?? 0
        lastReviewedAt = try values.decodeIfPresent(Date.self, forKey: .lastReviewedAt)
        openedAt = try values.decodeIfPresent(Date.self, forKey: .openedAt) ?? parsedTimestamp
    }

    /// SM-2 simplified algorithm: 3 levels (again: 0, hard: 1, easy: 2)
    /// Applies one grade. The arithmetic lives in `ReviewPlanner.nextSchedule` so it can be
    /// checked without a store; `fuzz` is injected for the same reason.
    mutating func applySRSGrade(
        _ grade: SRSGrade,
        currentDate: Date = Date(),
        calendar: Calendar = .current,
        fuzz: Double = ReviewPlanner.randomFuzz()
    ) {
        let next = ReviewPlanner.nextSchedule(grade: grade, interval: interval, ease: ease, fuzz: fuzz)
        switch grade {
        case .again:
            repetitions = 0
            lapses += 1
        case .hard, .easy:
            repetitions += 1
        }

        self.lastReviewedAt = currentDate
        self.interval = next.interval
        self.ease = next.ease
        let startOfToday = ReviewPlanner.studyDayStart(for: currentDate, calendar: calendar)
        self.dueDate = calendar.date(byAdding: .day, value: next.interval, to: startOfToday)
            ?? currentDate.addingTimeInterval(Double(next.interval) * 86400)
    }

    func isDue(currentDate: Date = Date(), calendar: Calendar = .current) -> Bool {
        let due: Date
        if let dueDate {
            due = ReviewPlanner.dueDayStart(for: dueDate, calendar: calendar)
        } else if lastReviewedAt == nil {
            due = ReviewPlanner.nextStudyDay(after: updatedAt, calendar: calendar)
        } else {
            return true
        }
        return due <= ReviewPlanner.studyDayStart(for: currentDate, calendar: calendar)
    }

    /// Saving a word means the learner just met it, so the first review belongs to tomorrow
    /// instead of the same day's Study queue.
    mutating func startFreshSchedule(currentDate: Date = Date(), calendar: Calendar = .current) {
        self.dueDate = ReviewPlanner.nextStudyDay(after: currentDate, calendar: calendar)
        self.interval = 0
        self.ease = 2.5
    }
}

enum TranslationAudioKind: String, Sendable {
    case source
    case result
}

@MainActor
final class TranslationHistoryStore {
    enum StoreError: Error, LocalizedError {
        case locked(String)
        case invalidRecord
        case recordNotFound
        case invalidAudioPath(String)

        var errorDescription: String? {
            switch self {
            case let .locked(message): message
            case .invalidRecord: "Translation history records require non-empty text and languages."
            case .recordNotFound: "Translation history record was not found."
            case let .invalidAudioPath(path): "Audio path escapes the history audio directory: \(path)"
            }
        }
    }

    private let fileManager: FileManager
    let directoryURL: URL
    let historyURL: URL
    let devicesDirectoryURL: URL
    let audioDirectoryURL: URL
    let deviceID: String
    private(set) var records: [TranslationRecord] = [] {
        didSet { learnIndexCache = nil; revision &+= 1 }
    }
    /// Bumped on every change to `records` or tombstones; the phone companion pushes only then.
    private(set) var revision = 0
    /// Learn records keyed the ways `reusableRecord` matches them, built on the first lookup after
    /// `records` changes. Chip prefetch looks up a dozen words per card, and a linear scan
    /// re-parsed every stored card for each of them.
    private var learnIndexCache: LearnIndex?

    private struct LearnIndex {
        /// `lookupKey` of the stored term.
        var byTerm: [String: [TranslationRecord]] = [:]
        /// `lookupKey` of the whole stored text and of its encounter sentence.
        var byMatch: [String: [TranslationRecord]] = [:]
    }

    private var learnIndex: LearnIndex {
        if let learnIndexCache { return learnIndexCache }
        var index = LearnIndex()
        for record in records where record.mode == .learn {
            let parts = LearnCard.Encounter.split(record.sourceText)
            index.byTerm[LearnCard.lookupKey(parts.term), default: []].append(record)
            let whole = LearnCard.lookupKey(record.sourceText)
            index.byMatch[whole, default: []].append(record)
            if let context = parts.context.map(LearnCard.lookupKey), context != whole {
                index.byMatch[context, default: []].append(record)
            }
        }
        learnIndexCache = index
        return index
    }
    private var tombstonedRecords: [TranslationRecord] = [] {
        didSet { revision &+= 1 }
    }
    var companionRecords: [TranslationRecord] { records + tombstonedRecords }
    private(set) var loadError: String?
    private(set) var writeError: String?
    private(set) var syncWarning: String?
    private var migrationError: String?

    /// Decoded month files keyed by path, kept so a refresh only re-decodes what changed on disk.
    private struct CachedFile {
        let stamp: FileStamp
        let records: [TranslationRecord]
    }

    /// Cheap change detector for one file. Size guards against two writes landing in the same
    /// mtime second; the atomic writes here always replace the whole file, so size moves too.
    private struct FileStamp: Equatable, Sendable {
        let modified: Date
        let size: Int
    }

    private var fileCache: [String: CachedFile] = [:]
    private var lastScanSignature: [String: FileStamp]?
    /// Month files whose in-memory list is ahead of disk. Refresh must not reread these from disk.
    private var dirtyMonthPaths: Set<String> = []
    private let writeCoalescer = HistoryWriteCoalescer()
    /// Set when a device file could not be read; prune must not run or it would treat missing audio as orphaned.
    private var lastLoadHadUnreadableFile = false

    static func defaultDeviceID() -> String {
        let key = "syncDeviceID"
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let rawHost = Host.current().localizedName ?? "mac"
        let cleanHost = rawHost.components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
            .lowercased()
        let prefix = cleanHost.isEmpty ? "mac" : cleanHost
        let randomSuffix = String(UUID().uuidString.prefix(6)).lowercased()
        let newID = "\(prefix)-\(randomSuffix)"
        UserDefaults.standard.set(newID, forKey: key)
        return newID
    }

    convenience init(config: AppConfig, fileManager: FileManager = .default) {
        self.init(directoryURL: config.historyDirectoryURL, fileManager: fileManager)
    }

    convenience init(fileManager: FileManager = .default) {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NTranslate", isDirectory: true)
        self.init(directoryURL: base, fileManager: fileManager)
    }

    init(directoryURL: URL, deviceID: String? = nil, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        self.directoryURL = directoryURL.standardizedFileURL
        self.historyURL = self.directoryURL.appendingPathComponent("history.json")
        self.devicesDirectoryURL = self.directoryURL.appendingPathComponent("devices", isDirectory: true)
        self.audioDirectoryURL = self.directoryURL.appendingPathComponent("audio", isDirectory: true)
        self.deviceID = deviceID ?? Self.defaultDeviceID()
        migrateLegacyHistoryIfNeeded()
        load(pruning: false)
        writeCoalescer.onFinish = { [weak self] job, result, superseded in
            Task { @MainActor in
                self?.handleWriteFinish(job, result: result, superseded: superseded)
            }
        }
    }

    /// Tombstone/audio cleanup is safe only after a fully readable load, and does not need to finish before launch.
    func prunePendingIfNeeded() {
        guard !lastLoadHadUnreadableFile else { return }
        pruneTombstones()
        pruneOrphanAudio()
    }

    func append(_ record: TranslationRecord) throws {
        try validateForMutation(record)
        var newRecord = record
        if newRecord.isSaved && newRecord.dueDate == nil && newRecord.lastReviewedAt == nil {
            newRecord.startFreshSchedule()
        }
        if newRecord.updatedAt < newRecord.timestamp {
            newRecord.updatedAt = newRecord.timestamp
        }
        try persistRecordToMonthFile(newRecord)
        applyLocally(newRecord)
    }

    func reusableRecord(
        mode: TranslationMode,
        sourceText: String,
        sourceLanguage: String,
        targetLanguage: String,
        sourceIsAutoDetect: Bool
    ) -> TranslationRecord? {
        let sourceText = Self.trim(sourceText)
        let pairMatches = { (record: TranslationRecord) in
            record.targetLanguage == targetLanguage
                && (sourceIsAutoDetect || record.sourceLanguage == sourceLanguage)
        }
        // A Learn card is keyed by the term alone: the same word met in another sentence reuses the
        // card instead of paying for a second one. The encounter sentence still rides along in the
        // stored source text, it just no longer splits the cache.
        if mode == .learn {
            let index = learnIndex
            let key = LearnCard.lookupKey(LearnCard.Encounter.split(sourceText).term)
            if let exact = index.byTerm[key]?.first(where: pairMatches) { return exact }
            // Same rule as `sourceMatches` for Learn, answered from the index.
            // Chip and sub-pane cards carry the same encounter text as the card learned from it,
            // and they are always made after it. The oldest match is the card for this selection.
            // ponytail: timestamp heuristic, store an explicit selection key if it ever misfires.
            return index.byMatch[LearnCard.lookupKey(sourceText)]?.filter(pairMatches).min { $0.timestamp < $1.timestamp }
        }
        return records.first {
            $0.mode == mode && pairMatches($0) && Self.sourceMatches($0.sourceText, sourceText, mode: mode)
        }
    }

    @discardableResult
    func appendIfAbsent(_ record: TranslationRecord) throws -> TranslationRecord {
        try validateForMutation(record)
        if let existing = reusableRecord(
            mode: record.mode,
            sourceText: record.sourceText,
            sourceLanguage: record.sourceLanguage,
            targetLanguage: record.targetLanguage,
            sourceIsAutoDetect: false
        ) {
            return existing
        }
        try append(record)
        return record
    }

    @discardableResult
    func upsertRecord(_ record: TranslationRecord) throws -> TranslationRecord {
        try validateForMutation(record)
        if let existing = reusableRecord(
            mode: record.mode,
            sourceText: record.sourceText,
            sourceLanguage: record.sourceLanguage,
            targetLanguage: record.targetLanguage,
            sourceIsAutoDetect: false
        ) {
            try update(recordID: existing.id) { rec in
                rec = TranslationRecord(
                    id: rec.id,
                    timestamp: rec.timestamp,
                    updatedAt: Date(),
                    deletedAt: rec.deletedAt,
                    mode: rec.mode,
                    sourceText: rec.sourceText,
                    resultText: record.resultText,
                    sourceLanguage: rec.sourceLanguage,
                    targetLanguage: rec.targetLanguage,
                    sourceAudioPath: rec.sourceAudioPath,
                    resultAudioPath: rec.resultAudioPath,
                    isSaved: rec.isSaved,
                    dueDate: rec.dueDate,
                    interval: rec.interval,
                    ease: rec.ease,
                    repetitions: rec.repetitions,
                    lapses: rec.lapses,
                    lastReviewedAt: rec.lastReviewedAt,
                    openedAt: rec.openedAt
                )
            }
            return records.first(where: { $0.id == existing.id }) ?? record
        }
        try append(record)
        return record
    }

    /// Replaces the stored answer in place; id, schedule and audio stay with the card.
    @discardableResult
    func replaceResultText(_ text: String, recordID: UUID) throws -> TranslationRecord? {
        try update(recordID: recordID) { rec in
            rec = TranslationRecord(
                id: rec.id,
                timestamp: rec.timestamp,
                updatedAt: Date(),
                deletedAt: rec.deletedAt,
                mode: rec.mode,
                sourceText: rec.sourceText,
                resultText: text,
                sourceLanguage: rec.sourceLanguage,
                targetLanguage: rec.targetLanguage,
                sourceAudioPath: rec.sourceAudioPath,
                resultAudioPath: rec.resultAudioPath,
                isSaved: rec.isSaved,
                dueDate: rec.dueDate,
                interval: rec.interval,
                ease: rec.ease,
                repetitions: rec.repetitions,
                lapses: rec.lapses,
                lastReviewedAt: rec.lastReviewedAt,
                openedAt: rec.openedAt
            )
        }
        return records.first(where: { $0.id == recordID })
    }

    func setSaved(_ isSaved: Bool, recordID: UUID) throws {
        try update(recordID: recordID) { record in
            record.isSaved = isSaved
            record.updatedAt = Date()
            if isSaved && record.dueDate == nil {
                record.startFreshSchedule()
            }
        }
    }

    /// Bumps the record to the top of History; prefetched cards stay at the bottom until opened.
    func markOpened(recordID: UUID, at date: Date = Date()) throws {
        try update(recordID: recordID) { record in
            record.openedAt = date
            record.updatedAt = date
        }
    }

    func toggleSaved(recordID: UUID) throws {
        try update(recordID: recordID) { record in
            record.isSaved.toggle()
            record.updatedAt = Date()
            if record.isSaved && record.dueDate == nil {
                record.startFreshSchedule()
            }
        }
    }

    func updateSRS(recordID: UUID, grade: SRSGrade, currentDate: Date = Date(), calendar: Calendar = .current) throws {
        try update(recordID: recordID) { record in
            record.applySRSGrade(grade, currentDate: currentDate, calendar: calendar)
            record.updatedAt = currentDate
        }
    }

    /// Puts back the scheduling fields exactly as they were, so one mis-tap can be undone.
    func restoreSRS(from snapshot: TranslationRecord) throws {
        try update(recordID: snapshot.id) { record in
            record.dueDate = snapshot.dueDate
            record.interval = snapshot.interval
            record.ease = snapshot.ease
            record.repetitions = snapshot.repetitions
            record.lapses = snapshot.lapses
            record.lastReviewedAt = snapshot.lastReviewedAt
            record.updatedAt = Date()
        }
    }

    /// How many saved cards come due on the day after `currentDate`.
    func dueCount(onDayAfter currentDate: Date = Date(), calendar: Calendar = .current) -> Int {
        let tomorrow = ReviewPlanner.nextStudyDay(after: currentDate, calendar: calendar)
        return records.filter {
            $0.isSaved && !$0.isDue(currentDate: currentDate, calendar: calendar)
                && $0.isDue(currentDate: tomorrow, calendar: calendar)
        }.count
    }

    func dueReviews(currentDate: Date = Date(), calendar: Calendar = .current) -> [TranslationRecord] {
        records.filter { $0.isSaved && $0.isDue(currentDate: currentDate, calendar: calendar) }
    }

    struct LearningStats: Sendable {
        let totalSaved: Int
        let totalMastered: Int // interval >= 21 days
        let dayStreak: Int
        let dueCount: Int
    }

    func computeStats(currentDate: Date = Date(), calendar: Calendar = .current) -> LearningStats {
        let saved = records.filter { $0.isSaved }
        let mastered = saved.filter { $0.interval >= 21 }
        let due = dueReviews(currentDate: currentDate, calendar: calendar).count

        // Streak calculation based on translation timestamp days
        var activeDays = Set<Date>()
        for record in records {
            let dayStart = ReviewPlanner.studyDayStart(for: record.timestamp, calendar: calendar)
            activeDays.insert(dayStart)
        }

        var streak = 0
        var checkDay = ReviewPlanner.studyDayStart(for: currentDate, calendar: calendar)
        // If not active today yet, check if active yesterday to continue streak
        if !activeDays.contains(checkDay) {
            if let yesterday = calendar.date(byAdding: .day, value: -1, to: checkDay), activeDays.contains(yesterday) {
                checkDay = yesterday
            }
        }

        while activeDays.contains(checkDay) {
            streak += 1
            guard let prevDay = calendar.date(byAdding: .day, value: -1, to: checkDay) else { break }
            checkDay = prevDay
        }

        return LearningStats(
            totalSaved: saved.count,
            totalMastered: mastered.count,
            dayStreak: streak,
            dueCount: due
        )
    }

    func attachAudio(_ data: Data, kind: TranslationAudioKind, recordID: UUID) throws {
        try ensureWritable()
        guard var record = records.first(where: { $0.id == recordID }) else { throw StoreError.recordNotFound }
        try fileManager.createDirectory(at: audioDirectoryURL, withIntermediateDirectories: true)
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: audioDirectoryURL.path)
        let relativePath = "audio/\(recordID.uuidString.lowercased())-\(kind.rawValue)-\(UUID().uuidString.lowercased()).audio"
        let audioURL = try containedAudioURL(for: relativePath)
        try data.write(to: audioURL, options: .atomic)
        try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: audioURL.path)

        let previousPath: String?
        switch kind {
        case .source:
            previousPath = record.sourceAudioPath
            record.sourceAudioPath = relativePath
        case .result:
            previousPath = record.resultAudioPath
            record.resultAudioPath = relativePath
        }
        record.updatedAt = Date()

        do {
            try persistRecordToMonthFile(record)
            applyLocally(record)
            if let previousPath, let previousURL = try? containedAudioURL(for: previousPath) {
                try? fileManager.removeItem(at: previousURL)
            }
        } catch {
            try? fileManager.removeItem(at: audioURL)
            throw error
        }
    }

    /// Drops stored audio for one record so the next play re-fetches it from the current speech
    /// provider. Scoped to a single record on purpose: audio on other records stays valid until
    /// the user retries them.
    func removeAudio(recordID: UUID) throws {
        try ensureWritable()
        guard var record = records.first(where: { $0.id == recordID }) else { return }
        let previousPaths = [record.sourceAudioPath, record.resultAudioPath].compactMap { $0 }
        guard !previousPaths.isEmpty else { return }
        record.sourceAudioPath = nil
        record.resultAudioPath = nil
        record.updatedAt = Date()
        try persistRecordToMonthFile(record)
        applyLocally(record)
        for path in previousPaths {
            if let url = try? containedAudioURL(for: path) {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    func audioExists(for recordID: UUID, kind: TranslationAudioKind) throws -> Bool {
        guard let record = records.first(where: { $0.id == recordID }) else { throw StoreError.recordNotFound }
        let path = kind == .source ? record.sourceAudioPath : record.resultAudioPath
        guard let path else { return false }
        return fileManager.fileExists(atPath: try containedAudioURL(for: path).path)
    }

    func audioData(for recordID: UUID, kind: TranslationAudioKind) throws -> Data? {
        guard let url = try audioFileURL(for: recordID, kind: kind) else { return nil }
        return try Data(contentsOf: url)
    }

    /// Path only: callers that need to read bytes off the main actor take this and open the file themselves.
    func audioFileURL(for recordID: UUID, kind: TranslationAudioKind) throws -> URL? {
        guard let record = records.first(where: { $0.id == recordID }) else { throw StoreError.recordNotFound }
        let path = kind == .source ? record.sourceAudioPath : record.resultAudioPath
        guard let path else { return nil }
        let url = try containedAudioURL(for: path)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        return url
    }

    func refresh() {
        load(pruning: false)
    }

    /// Applies a record we just wrote to disk without rescanning every device file.
    private func applyLocally(_ record: TranslationRecord) {
        records.removeAll { $0.id == record.id }
        tombstonedRecords.removeAll { $0.id == record.id }
        if record.deletedAt == nil {
            records.append(record)
            records.sort(by: Self.newestFirst)
        } else {
            tombstonedRecords.append(record)
        }
    }

    private static func newestFirst(_ lhs: TranslationRecord, _ rhs: TranslationRecord) -> Bool {
        if lhs.timestamp != rhs.timestamp { return lhs.timestamp > rhs.timestamp }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private static let monthFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM"
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()

    func monthKey(_ date: Date) -> String {
        Self.monthFormatter.string(from: date)
    }

    /// Merges multiple groups of records (e.g. from different devices/files).
    /// Same record id resolves to highest updatedAt. Tie resolved deterministically by deviceID / stable criteria.
    func merge(_ groups: [[TranslationRecord]]) -> [TranslationRecord] {
        mergeWithDeviceIDs(groups.map { ($0, "") })
    }

    private struct DeviceRecordItem {
        let record: TranslationRecord
        let deviceID: String
    }

    func mergeWithDeviceIDs(_ groups: [([TranslationRecord], String)]) -> [TranslationRecord] {
        var itemsByID: [UUID: [DeviceRecordItem]] = [:]
        for (records, deviceID) in groups {
            for record in records {
                itemsByID[record.id, default: []].append(DeviceRecordItem(record: record, deviceID: deviceID))
            }
        }

        var merged: [TranslationRecord] = []
        for (_, items) in itemsByID {
            guard let winning = items.max(by: { lhs, rhs in
                if lhs.record.updatedAt != rhs.record.updatedAt {
                    return lhs.record.updatedAt < rhs.record.updatedAt
                }
                if lhs.deviceID != rhs.deviceID {
                    return lhs.deviceID > rhs.deviceID
                }
                // Same device, same updatedAt: pick by content so every machine agrees.
                return lhs.record.resultText > rhs.record.resultText
            }) else { continue }
            merged.append(winning.record)
        }

        return merged
    }

    private static func stamp(of fileURL: URL) -> FileStamp? {
        guard let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate,
              let size = values.fileSize
        else { return nil }
        return FileStamp(modified: modified, size: size)
    }

    private static func isMonthFileName(_ name: String) -> Bool {
        // Must match YYYY-MM.json exactly
        guard name.hasSuffix(".json"), name.count == 12 else { return false }
        let parts = name.dropLast(5).split(separator: "-")
        guard parts.count == 2, parts[0].count == 4, parts[1].count == 2 else { return false }
        return parts[0].allSatisfy(\.isNumber) && parts[1].allSatisfy(\.isNumber)
    }

    // ponytail: load() holds all records in memory (~48MB for 90k records). If RAM becomes an issue, upgrade to lazy loading the last 3 months only.
    // ponytail: pruning re-reads every own month file, so only do it at startup.
    private func load(pruning: Bool) {
        do {
            try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            let deviceFolder = devicesDirectoryURL.appendingPathComponent(deviceID, isDirectory: true)
            try fileManager.createDirectory(at: deviceFolder, withIntermediateDirectories: true)
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryURL.path)
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: devicesDirectoryURL.path)
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: deviceFolder.path)
        } catch {
            loadError = "Could not initialize directory: \(error.localizedDescription)"
            lastLoadHadUnreadableFile = true
            return
        }

        var groups: [([TranslationRecord], String)] = []
        var detectedError: String?
        var detectedWarning: String?

        guard let deviceDirs = try? fileManager.contentsOfDirectory(at: devicesDirectoryURL, includingPropertiesForKeys: nil) else {
            loadError = "Could not read history devices folder at \(devicesDirectoryURL.path)"
            lastLoadHadUnreadableFile = true
            return
        }

        var unreadableFile = false
        var scanSignature: [String: FileStamp] = [:]
        var nextCache: [String: CachedFile] = [:]

        for deviceDir in deviceDirs {
            if deviceDir.lastPathComponent.hasPrefix(".") { continue }
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: deviceDir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let devID = deviceDir.lastPathComponent
            guard let monthFiles = try? fileManager.contentsOfDirectory(at: deviceDir, includingPropertiesForKeys: [
                .ubiquitousItemDownloadingStatusKey,
                .isUbiquitousItemKey,
                .contentModificationDateKey,
                .fileSizeKey
            ]) else {
                unreadableFile = true
                continue
            }

            for fileURL in monthFiles {
                let filename = fileURL.lastPathComponent
                if filename.hasSuffix(".icloud") {
                    try? fileManager.startDownloadingUbiquitousItem(at: fileURL)
                    detectedWarning = "Some history files are in iCloud Drive and downloading in background."
                    unreadableFile = true
                    continue
                }

                guard Self.isMonthFileName(filename) else { continue }

                if let resourceValues = try? fileURL.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]) {
                    if resourceValues.isUbiquitousItem == true && resourceValues.ubiquitousItemDownloadingStatus != .current {
                        try? fileManager.startDownloadingUbiquitousItem(at: fileURL)
                        detectedWarning = "Some history files are in iCloud Drive and downloading in background."
                        unreadableFile = true
                        continue
                    }
                }

                let path = fileURL.path
                let stamp = Self.stamp(of: fileURL)
                if let stamp { scanSignature[path] = stamp }

                // In-memory list is newer than disk (write still queued). Reusing disk would drop it.
                if dirtyMonthPaths.contains(path), let cached = fileCache[path] {
                    groups.append((cached.records, devID))
                    nextCache[path] = cached
                    continue
                }

                // Unchanged since the last scan: reuse the decoded records, skip the read.
                if let stamp, let cached = fileCache[path], cached.stamp == stamp {
                    groups.append((cached.records, devID))
                    nextCache[path] = cached
                    continue
                }

                var fileRecords: [TranslationRecord]?
                autoreleasepool {
                    do {
                        let data = try Data(contentsOf: fileURL)
                        let decoded = try decodeMonthRecords(from: data)
                        fileRecords = decoded.records
                        if decoded.skipped > 0 {
                            detectedWarning = "Skipped \(decoded.skipped) unreadable history record(s) in \(fileURL.lastPathComponent)."
                        }
                    } catch {
                        detectedError = "Could not load history file \(fileURL.lastPathComponent): \(error.localizedDescription)"
                        unreadableFile = true
                    }
                }
                if let fileRecords {
                    groups.append((fileRecords, devID))
                    if let stamp {
                        nextCache[path] = CachedFile(stamp: stamp, records: fileRecords)
                    }
                }
            }
        }

        // A brand-new month is dirty before its file exists, so the scan above never saw it.
        for path in dirtyMonthPaths {
            guard nextCache[path] == nil, let cached = fileCache[path] else { continue }
            let url = URL(fileURLWithPath: path)
            groups.append((cached.records, url.deletingLastPathComponent().lastPathComponent))
            nextCache[path] = cached
        }

        fileCache = nextCache

        // Nothing on disk moved and nothing failed to read: `records` is already correct.
        // A file that produced no stamp is excluded from the signature, so it never
        // short-circuits the merge. Skip this while a write is outstanding: merge must
        // keep the dirty in-memory month, not an older scan.
        if !unreadableFile,
           dirtyMonthPaths.isEmpty,
           scanSignature.count == groups.count,
           let lastScanSignature,
           lastScanSignature == scanSignature {
            loadError = nil
            syncWarning = migrationError
            lastLoadHadUnreadableFile = false
            return
        }
        lastScanSignature = unreadableFile ? nil : scanSignature

        let allMerged = mergeWithDeviceIDs(groups)
        let now = Date()
        let oneYearAgo = now.addingTimeInterval(-365 * 24 * 3600)

        tombstonedRecords = allMerged.filter { record in
            guard let del = record.deletedAt else { return false }
            return del >= oneYearAgo
        }

        records = allMerged.filter { $0.deletedAt == nil }.sorted(by: Self.newestFirst)
        loadError = detectedError
        // Migration failure is not a lock: history.json is left untouched for recovery and
        // new records still land safely in this device's month files.
        syncWarning = migrationError ?? detectedWarning
        lastLoadHadUnreadableFile = unreadableFile

        // Repair saved cards created by older paths that skipped the first-review schedule.
        if !unreadableFile && loadError == nil {
            for index in records.indices where records[index].isSaved
                && records[index].dueDate == nil && records[index].lastReviewedAt == nil {
                var repaired = records[index]
                repaired.startFreshSchedule(currentDate: repaired.updatedAt)
                repaired.updatedAt = now
                do {
                    try persistRecordToMonthFile(repaired)
                    records[index] = repaired
                } catch {
                    writeError = "Could not repair study schedule: \(error.localizedDescription)"
                }
            }
        }

        // Never destroy data while any device file is unreadable: the records it holds
        // are missing from `records`, so their audio would look orphaned.
        guard pruning, !unreadableFile else { return }
        pruneTombstones()
        pruneOrphanAudio()
    }

    private func migrateLegacyHistoryIfNeeded() {
        guard fileManager.fileExists(atPath: historyURL.path) else { return }

        do {
            let data = try Data(contentsOf: historyURL)
            let decoded = try decodeMonthRecords(from: data)
            if decoded.skipped > 0 {
                migrationError = "Skipped \(decoded.skipped) unreadable record(s) during legacy history migration."
            }

            var monthly: [String: [TranslationRecord]] = [:]
            for record in decoded.records {
                let key = monthKey(record.timestamp)
                monthly[key, default: []].append(record)
            }

            let myDeviceDir = devicesDirectoryURL.appendingPathComponent(deviceID, isDirectory: true)
            try fileManager.createDirectory(at: myDeviceDir, withIntermediateDirectories: true)
            try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: myDeviceDir.path)

            for (key, list) in monthly {
                let monthFileURL = myDeviceDir.appendingPathComponent("\(key).json")
                var existing: [TranslationRecord] = []
                if fileManager.fileExists(atPath: monthFileURL.path), let existingData = try? Data(contentsOf: monthFileURL) {
                    existing = (try? decodeMonthRecords(from: existingData))?.records ?? []
                }
                var map: [UUID: TranslationRecord] = [:]
                for rec in existing { map[rec.id] = rec }
                for rec in list {
                    if let cur = map[rec.id] {
                        if rec.updatedAt >= cur.updatedAt { map[rec.id] = rec }
                    } else {
                        map[rec.id] = rec
                    }
                }
                let combined = Array(map.values).sorted { $0.timestamp > $1.timestamp }

                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let encoded = try encoder.encode(combined)
                try encoded.write(to: monthFileURL, options: .atomic)
                try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: monthFileURL.path)
            }

            let migratedURL = directoryURL.appendingPathComponent("history.json.migrated")
            try? fileManager.removeItem(at: migratedURL)
            try fileManager.moveItem(at: historyURL, to: migratedURL)
        } catch {
            migrationError = "Legacy migration failed: \(error.localizedDescription)"
        }
    }

    private func persistRecordToMonthFile(_ record: TranslationRecord) throws {
        try ensureWritable()
        let key = monthKey(record.timestamp)
        let myDeviceDir = devicesDirectoryURL.appendingPathComponent(deviceID, isDirectory: true)
        try fileManager.createDirectory(at: myDeviceDir, withIntermediateDirectories: true)
        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: myDeviceDir.path)
        let monthFileURL = myDeviceDir.appendingPathComponent("\(key).json")

        var list = try monthRecordsForWrite(url: monthFileURL)
        list.removeAll { $0.id == record.id }
        list.append(record)
        list.sort { $0.timestamp > $1.timestamp }

        let path = monthFileURL.path
        let stamp = fileCache[path]?.stamp ?? FileStamp(modified: .distantPast, size: -1)
        fileCache[path] = CachedFile(stamp: stamp, records: list)
        dirtyMonthPaths.insert(path)
        writeCoalescer.submit(HistoryMonthWriteJob(monthKey: key, url: monthFileURL, records: list))
    }

    /// Prefer the in-memory month list. Disk is the fallback so a cache miss cannot wipe a file.
    private func monthRecordsForWrite(url: URL) throws -> [TranslationRecord] {
        if let cached = fileCache[url.path] {
            return cached.records
        }
        guard fileManager.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        let records = (try? decodeMonthRecords(from: data))?.records ?? []
        if let stamp = Self.stamp(of: url) {
            fileCache[url.path] = CachedFile(stamp: stamp, records: records)
        }
        return records
    }

    private func handleWriteFinish(
        _ job: HistoryMonthWriteJob,
        result: Result<HistoryFileStamp, Error>,
        superseded: Bool
    ) {
        switch result {
        case let .success(stamp):
            // A write that lands clears the last failure; otherwise one bad write would keep
            // nagging from the refresh timer forever.
            writeError = nil
            guard !superseded else { return }
            fileCache[job.url.path] = CachedFile(
                stamp: FileStamp(modified: stamp.modified, size: stamp.size),
                records: fileCache[job.url.path]?.records ?? job.records
            )
            dirtyMonthPaths.remove(job.url.path)
        case let .failure(error):
            writeError = error.localizedDescription
        }
    }

    /// Blocks until every queued month write has hit disk. Used on quit so a just-graded card is not lost.
    func flush() {
        for path in dirtyMonthPaths {
            guard let cached = fileCache[path] else { continue }
            let url = URL(fileURLWithPath: path)
            writeCoalescer.submit(
                HistoryMonthWriteJob(
                    monthKey: url.deletingPathExtension().lastPathComponent,
                    url: url,
                    records: cached.records
                )
            )
        }
        writeCoalescer.flush()
    }

    private func pruneTombstones() {
        let now = Date()
        let oneYearAgo = now.addingTimeInterval(-365 * 24 * 3600)
        let myDeviceDir = devicesDirectoryURL.appendingPathComponent(deviceID, isDirectory: true)
        guard let monthFiles = try? fileManager.contentsOfDirectory(at: myDeviceDir, includingPropertiesForKeys: nil) else { return }

        for fileURL in monthFiles where Self.isMonthFileName(fileURL.lastPathComponent) {
            guard let data = try? Data(contentsOf: fileURL) else { continue }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard var list = try? decoder.decode([TranslationRecord].self, from: data) else { continue }

            let originalCount = list.count
            list.removeAll { record in
                if let del = record.deletedAt, del < oneYearAgo { return true }
                return false
            }

            if list.count != originalCount {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                if let encoded = try? encoder.encode(list) {
                    try? encoded.write(to: fileURL, options: .atomic)
                    try? fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
                }
            }
        }
    }

    private func pruneOrphanAudio() {
        guard let audioFiles = try? fileManager.contentsOfDirectory(
            at: audioDirectoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        var validPaths: Set<String> = []
        for record in records + tombstonedRecords {
            if let path = record.sourceAudioPath { validPaths.insert(path) }
            if let path = record.resultAudioPath { validPaths.insert(path) }
        }

        // ponytail: grace window, an audio file can land before the month file that
        // references it when another device is still syncing. Only sweep settled files.
        let graceCutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        for fileURL in audioFiles {
            let relativePath = "audio/\(fileURL.lastPathComponent)"
            guard !validPaths.contains(relativePath) else { continue }
            let modified = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            guard let modified, modified < graceCutoff else { continue }
            try? fileManager.removeItem(at: fileURL)
        }
    }

    private struct MonthFileDecode {
        let records: [TranslationRecord]
        let skipped: Int
    }

    /// Decodes a month-file JSON array one record at a time so one bad item cannot drop the month.
    private func decodeMonthRecords(from data: Data) throws -> MonthFileDecode {
        let json = try JSONSerialization.jsonObject(with: data)
        guard let items = json as? [Any] else { throw StoreError.invalidRecord }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var records: [TranslationRecord] = []
        var seen: Set<UUID> = []
        var skipped = 0
        for item in items {
            guard JSONSerialization.isValidJSONObject(item),
                  let itemData = try? JSONSerialization.data(withJSONObject: item),
                  let record = try? decoder.decode(TranslationRecord.self, from: itemData),
                  isValidLoadedRecord(record),
                  seen.insert(record.id).inserted
            else {
                skipped += 1
                continue
            }
            records.append(record)
        }
        return MonthFileDecode(records: records, skipped: skipped)
    }

    private func isValidLoadedRecord(_ record: TranslationRecord) -> Bool {
        guard Self.hasContent(record.sourceText), Self.hasContent(record.resultText),
              Self.hasContent(record.sourceLanguage), Self.hasContent(record.targetLanguage)
        else { return false }
        if let path = record.sourceAudioPath, (try? containedAudioURL(for: path)) == nil { return false }
        if let path = record.resultAudioPath, (try? containedAudioURL(for: path)) == nil { return false }
        return true
    }

    private func update(recordID: UUID, mutation: (inout TranslationRecord) -> Void) throws {
        try ensureWritable()
        guard var record = records.first(where: { $0.id == recordID }) else { throw StoreError.recordNotFound }
        mutation(&record)
        try persistRecordToMonthFile(record)
        applyLocally(record)
    }

    private func ensureWritable() throws {
        if let loadError { throw StoreError.locked(loadError) }
    }

    private func containedAudioURL(for relativePath: String) throws -> URL {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/"),
              relativePath.split(separator: "/", omittingEmptySubsequences: false).first == "audio"
        else { throw StoreError.invalidAudioPath(relativePath) }
        let root = audioDirectoryURL.standardizedFileURL.resolvingSymlinksInPath()
        let resolved = directoryURL.appendingPathComponent(relativePath).standardizedFileURL.resolvingSymlinksInPath()
        guard resolved.path.hasPrefix(root.path + "/") else { throw StoreError.invalidAudioPath(relativePath) }
        return resolved
    }

    private func validateForMutation(_ record: TranslationRecord) throws {
        try ensureWritable()
        guard Self.hasContent(record.sourceText), Self.hasContent(record.resultText),
              Self.hasContent(record.sourceLanguage), Self.hasContent(record.targetLanguage)
        else { throw StoreError.invalidRecord }
    }

    private static func trim(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Learn cards may store `term (context: sentence)`. Looking up the sentence must find that
    /// card; looking up a different word must not.
    private static func sourceMatches(_ stored: String, _ requested: String, mode: TranslationMode) -> Bool {
        let stored = trim(stored)
        let requested = trim(requested)
        if stored == requested { return true }
        guard mode == .learn else { return false }
        return LearnCard.Encounter.matches(stored, selection: requested)
    }

    private static func hasContent(_ text: String) -> Bool {
        !trim(text).isEmpty
    }

    func remove(recordID: UUID) throws {
        try remove(recordIDs: [recordID])
    }

    func remove(recordIDs: Set<UUID>) throws {
        try ensureWritable()
        let matching = records.filter { recordIDs.contains($0.id) }
        guard !matching.isEmpty else { throw StoreError.recordNotFound }

        let now = Date()
        for mutRecord in matching {
            var tombstone = mutRecord
            tombstone.deletedAt = now
            tombstone.updatedAt = now
            if let path = tombstone.sourceAudioPath, let url = try? containedAudioURL(for: path) {
                try? fileManager.removeItem(at: url)
            }
            if let path = tombstone.resultAudioPath, let url = try? containedAudioURL(for: path) {
                try? fileManager.removeItem(at: url)
            }
            tombstone.sourceAudioPath = nil
            tombstone.resultAudioPath = nil
            try persistRecordToMonthFile(tombstone)
            applyLocally(tombstone)
        }
    }
}

private struct HistoryMonthWriteJob: Sendable {
    let monthKey: String
    let url: URL
    let records: [TranslationRecord]
}

private struct HistoryFileStamp: Equatable, Sendable {
    let modified: Date
    let size: Int
}

private func historyFileStamp(of fileURL: URL) -> HistoryFileStamp? {
    guard let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
          let modified = values.contentModificationDate,
          let size = values.fileSize
    else { return nil }
    return HistoryFileStamp(modified: modified, size: size)
}

private func writeHistoryMonthFile(_ job: HistoryMonthWriteJob) -> Result<HistoryFileStamp, Error> {
    do {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let encoded = try encoder.encode(job.records)
        try encoded.write(to: job.url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: job.url.path)
        guard let stamp = historyFileStamp(of: job.url) else {
            return .failure(
                NSError(
                    domain: "TranslationHistoryStore",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Could not read stamp after history write"]
                )
            )
        }
        return .success(stamp)
    } catch {
        return .failure(error)
    }
}

/// Serial last-write-wins queue: one in-flight write per month file, newer snapshots replace queued ones.
private final class HistoryWriteCoalescer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.ninh.ntranslate.history.write")
    private let lock = NSLock()
    private var pending: [String: HistoryMonthWriteJob] = [:]
    private var running: Set<String> = []
    var onFinish: (@Sendable (HistoryMonthWriteJob, Result<HistoryFileStamp, Error>, Bool) -> Void)?

    func submit(_ job: HistoryMonthWriteJob) {
        lock.lock()
        pending[job.monthKey] = job
        let shouldStart = running.insert(job.monthKey).inserted
        lock.unlock()
        guard shouldStart else { return }
        queue.async { self.drain(job.monthKey) }
    }

    func drain(_ key: String) {
        while true {
            lock.lock()
            guard let job = pending.removeValue(forKey: key) else {
                running.remove(key)
                lock.unlock()
                return
            }
            lock.unlock()
            let result = writeHistoryMonthFile(job)
            lock.lock()
            let superseded = pending[key] != nil
            lock.unlock()
            onFinish?(job, result, superseded)
        }
    }

    func flush() {
        queue.sync {}
    }
}
