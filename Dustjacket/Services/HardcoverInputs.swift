import Foundation

// MARK: - Read input (DatesReadInput)

/// Input for `insert_user_book_read`, `update_user_book_read`.
///
/// `DatesReadInput` has no percent field. Callers convert percentages to pages or seconds first
/// (see `ReadProgress`). Only the fields that are set are sent. Use `clearing` to send an explicit null on update.
struct HardcoverReadInput: Sendable, Equatable {
    enum Field: String, Sendable, CaseIterable {
        case editionId = "edition_id"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case progressPages = "progress_pages"
        case progressSeconds = "progress_seconds"
        case readingFormatId = "reading_format_id"
    }

    var editionId: Int?
    var startedAt: String?
    var finishedAt: String?
    var progressPages: Int?
    var progressSeconds: Int?
    var readingFormatId: Int?
    /// Fields to send as explicit nulls (for example, clearing `finished_at` when reopening a book).
    var clearing: Set<Field> = []

    init(
        editionId: Int? = nil,
        startedAt: String? = nil,
        finishedAt: String? = nil,
        progressPages: Int? = nil,
        progressSeconds: Int? = nil,
        readingFormatId: Int? = nil,
        clearing: Set<Field> = []
    ) {
        self.editionId = editionId
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.progressPages = progressPages
        self.progressSeconds = progressSeconds
        self.readingFormatId = readingFormatId
        self.clearing = clearing
    }

    /// The `DatesReadInput` object used as the GraphQL variable.
    var variables: [String: Any] {
        var object: [String: Any] = [:]
        if let editionId { object[Field.editionId.rawValue] = editionId }
        if let startedAt { object[Field.startedAt.rawValue] = startedAt }
        if let finishedAt { object[Field.finishedAt.rawValue] = finishedAt }
        if let progressPages { object[Field.progressPages.rawValue] = progressPages }
        if let progressSeconds { object[Field.progressSeconds.rawValue] = progressSeconds }
        if let readingFormatId { object[Field.readingFormatId.rawValue] = readingFormatId }
        for field in clearing where object[field.rawValue] == nil {
            object[field.rawValue] = NSNull()
        }
        return object
    }
}

// MARK: - Date strings

private extension String {
    func leftPadded(to length: Int) -> String {
        count >= length ? self : String(repeating: "0", count: length - count) + self
    }
}

enum HardcoverDateFormat {
    /// Hardcover dates are Gregorian. The device's own calendar may be Buddhist or Japanese, whose years differ.
    /// The time zone is the device's, so "today" is the user's local day.
    static var gregorian: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        return calendar
    }

    /// Formats a date as `yyyy-MM-dd` (Gregorian, device time zone), for Hardcover `date` fields.
    static func string(from date: Date, calendar: Calendar = HardcoverDateFormat.gregorian) -> String {
        var calendar = calendar
        calendar.timeZone = TimeZone.current
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        let year = String(components.year ?? 1970)
        let month = String(components.month ?? 1).leftPadded(to: 2)
        let day = String(components.day ?? 1).leftPadded(to: 2)
        return "\(year)-\(month)-\(day)"
    }
}

extension HardcoverDateFormat {
    /// Parses a Hardcover `date` (`yyyy-MM-dd`, Gregorian) in the device's time zone. Returns nil for anything else.
    static func date(from string: String?, calendar: Calendar = HardcoverDateFormat.gregorian) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        let parts = string.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var components = DateComponents()
        components.year = parts[0]
        components.month = parts[1]
        components.day = parts[2]
        return calendar.date(from: components)
    }
}

extension HardcoverDateFormat {
    /// Parses an ISO 8601 timestamp (with or without fractional seconds) for display. Returns nil when it does not parse.
    static func isoDate(from string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        let withFractions = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        if let date = try? withFractions.parse(string) { return date }
        return try? Date.ISO8601FormatStyle().parse(string)
    }
}

// MARK: - Pagination

enum HardcoverPagination {
    static let defaultPageSize = 100

    /// Pages through an offset/limit endpoint until a short page arrives.
    /// `maxPages` is a safety bound against a server that never returns a short page.
    static func collectAll<T: Sendable>(
        pageSize: Int = defaultPageSize,
        maxPages: Int = 500,
        fetchPage: @Sendable (_ limit: Int, _ offset: Int) async throws -> [T]
    ) async throws -> [T] {
        var results: [T] = []
        var offset = 0
        for _ in 0..<maxPages {
            let page = try await fetchPage(pageSize, offset)
            results.append(contentsOf: page)
            if page.count < pageSize { break }
            offset += pageSize
        }
        return results
    }
}
