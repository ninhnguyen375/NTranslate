import Foundation

struct AppConfig {
    var historyDirectoryURL: URL { URL(fileURLWithPath: NSTemporaryDirectory()) }
}

@main
struct StudyDayCheck {
    @MainActor static func main() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Ho_Chi_Minh")!
        func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: hour, minute: minute))!
        }
        func card(_ word: String) -> TranslationRecord {
            TranslationRecord(id: UUID(), timestamp: date(30, 15), mode: .learn,
                              sourceText: word, resultText: "meaning", sourceLanguage: "English",
                              targetLanguage: "Vietnamese", isSaved: true)
        }
        let before = date(31, 2, 59)
        let boundary = date(31, 3)
        assert(ReviewPlanner.studyDayStart(for: before, calendar: calendar) == date(30, 3))
        assert(ReviewPlanner.studyDayStart(for: boundary, calendar: calendar) == boundary)
        var fresh = card("fresh")
        fresh.startFreshSchedule(currentDate: date(30, 15), calendar: calendar)
        assert(fresh.dueDate == boundary)
        assert(!fresh.isDue(currentDate: before, calendar: calendar))
        assert(fresh.isDue(currentDate: boundary, calendar: calendar))
        fresh.startFreshSchedule(currentDate: before, calendar: calendar)
        assert(fresh.dueDate == boundary)
        fresh.applySRSGrade(.easy, currentDate: before, calendar: calendar, fuzz: 1)
        assert(fresh.dueDate == boundary)
        fresh.applySRSGrade(.easy, currentDate: boundary, calendar: calendar, fuzz: 1)
        assert(fresh.dueDate == calendar.date(byAdding: .day, value: 3, to: boundary))

        var legacy = card("legacy")
        assert(!legacy.isDue(currentDate: date(30, 16), calendar: calendar))
        assert(legacy.isDue(currentDate: boundary, calendar: calendar))
        legacy.dueDate = date(31, 0)
        assert(!legacy.isDue(currentDate: before, calendar: calendar))
        assert(legacy.isDue(currentDate: boundary, calendar: calendar))
        let stats = DeckStats.compute(records: [legacy], currentDate: before, calendar: calendar)
        assert(stats.dueToday == 0 && stats.dueTomorrow == 1)
        assert(DeckStats.compute(records: [legacy], currentDate: boundary, calendar: calendar).dueToday == 1)
        let week = DeckStats.last7Days(reviewDates: [date(30, 23), before, boundary],
                                      currentDate: boundary, calendar: calendar)
        assert(week.suffix(2) == [2, 1])
        var reviewed = card("reviewed")
        reviewed.lastReviewedAt = before
        reviewed.dueDate = boundary
        let streak = DeckStats.compute(records: [reviewed], currentDate: before, calendar: calendar)
        assert(streak.dayStreak == 1 && streak.last7Days.last == 1)

        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("study-day-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let store = TranslationHistoryStore(directoryURL: root, deviceID: "check")
        let appended = card("appended")
        try store.append(appended)
        assert(store.records.first?.dueDate != nil)
        assert(store.dueReviews(currentDate: Date()).isEmpty)
        let unsaved = TranslationRecord(id: UUID(), timestamp: Date(), sourceText: "toggle",
                                        resultText: "meaning", sourceLanguage: "English",
                                        targetLanguage: "Vietnamese", isSaved: false)
        try store.append(unsaved)
        try store.setSaved(true, recordID: unsaved.id)
        assert(store.records.first(where: { $0.id == unsaved.id })?.dueDate != nil)
        try store.toggleSaved(recordID: unsaved.id)
        try store.toggleSaved(recordID: unsaved.id)
        assert(store.dueReviews(currentDate: Date()).isEmpty)
        store.flush()

        // Simulate a legacy file without going through append's schedule guard.
        let file = root.appendingPathComponent("devices/check/2026-10.json")
        var broken = card("broken")
        broken.updatedAt = date(30, 15)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([broken, fresh]).write(to: file, options: .atomic)
        let loaded = TranslationHistoryStore(directoryURL: root, deviceID: "check")
        assert(loaded.records.first(where: { $0.id == broken.id })?.dueDate == boundary)
        assert(loaded.records.first(where: { $0.id == fresh.id })?.dueDate == fresh.dueDate)
        assert(loaded.dueCount(onDayAfter: before, calendar: calendar) == 1)
        assert(loaded.dueReviews(currentDate: before, calendar: calendar).isEmpty)
        assert(loaded.dueReviews(currentDate: boundary, calendar: calendar).count == 1)
        loaded.flush()
        let reloaded = TranslationHistoryStore(directoryURL: root, deviceID: "check")
        assert(reloaded.records.first(where: { $0.id == broken.id })?.dueDate == boundary)

        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        for day in [7, 8, 9] {
            let time = calendar.date(from: DateComponents(year: 2026, month: 3, day: day, hour: 12))!
            let next = ReviewPlanner.nextStudyDay(after: time, calendar: calendar)
            assert(calendar.component(.hour, from: next) == 3)
            assert(next > time)
        }
        print("study-day-check: all checks passed")
    }
}
