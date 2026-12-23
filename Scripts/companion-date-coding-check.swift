import Foundation

@main
struct CompanionDateCodingCheck {
    struct Record: Codable { let timestamp: Date; let updatedAt: Date; let dueDate: Date }

    static func main() throws {
        let date = Date(timeIntervalSince1970: 1_793_600_123.456)
        let records = Array(repeating: Record(timestamp: date, updatedAt: date, dueDate: date), count: 4_000)
        let legacy = JSONEncoder()
        legacy.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        let start = Date()
        let old = try legacy.encode(records)
        let oldTime = Date().timeIntervalSince(start)
        let fastStart = Date()
        let encoded = try CompanionDateCoding.encoder().encode(records)
        let fastTime = Date().timeIntervalSince(fastStart)
        let oldJSON = try JSONSerialization.jsonObject(with: old) as! NSArray
        let newJSON = try JSONSerialization.jsonObject(with: encoded) as! NSArray
        assert(oldJSON == newJSON, "Companion wire format changed")
        let decoded = try CompanionDateCoding.decoder().decode([Record].self, from: encoded)
        assert(abs(decoded[0].timestamp.timeIntervalSince(date)) < 0.001)
        let wholeSeconds = try CompanionDateCoding.decoder().decode(Date.self, from: Data("\"2026-11-02T03:00:00Z\"".utf8))
        assert(wholeSeconds == ISO8601DateFormatter().date(from: "2026-11-02T03:00:00Z"))
        do {
            _ = try CompanionDateCoding.decoder().decode(Date.self, from: Data("\"invalid\"".utf8))
            assertionFailure("Invalid date accepted")
        } catch is DecodingError {}
        print(String(format: "companion-date-coding: wire compatibility, round trip, whole seconds, invalid input passed; legacy %.3fs, optimized %.3fs", oldTime, fastTime))
    }
}
