import Foundation

/// A finished read, reduced to what the stats need. `finishedDate` is Hardcover's `yyyy-MM-dd` date text.
struct FinishedReadRecord: Equatable, Sendable {
    let userBookId: Int
    let finishedDate: String
    let pages: Int?
}

/// Pure summary of the signed-in user's reading, used by the You tab charts.
struct ReadingStats: Equatable, Sendable {
    struct MonthCount: Identifiable, Equatable, Sendable {
        let month: Int
        let count: Int
        var id: Int { month }
    }

    struct FormatCount: Identifiable, Equatable, Sendable {
        let format: BookFormat
        let count: Int
        var id: BookFormat { format }
    }

    struct StatusCount: Identifiable, Equatable, Sendable {
        let status: ReadingStatus
        let count: Int
        var id: Int { status.rawValue }
    }

    let year: Int
    /// Distinct library entries with at least one read finished in `year`.
    let booksFinishedThisYear: Int
    /// Pages of every read finished in `year`, using the edition's page count and falling back to the book's.
    let pagesFinishedThisYear: Int
    /// One entry per month of `year` (1 through 12), with the number of reads finished that month.
    let finishesByMonth: [MonthCount]
    /// Owned copies per format. Copies whose format is unknown are counted in `ownedCopiesTotal` only.
    let ownedCopiesByFormat: [FormatCount]
    let ownedCopiesTotal: Int
    /// One entry per reading status (1 through 6), including zeros, in status order.
    let booksByStatus: [StatusCount]
    let libraryCount: Int

    static func make(
        year: Int,
        books: [Book],
        ownedEditions: [EditionListEntry],
        finishedReads: [FinishedReadRecord]
    ) -> ReadingStats {
        let inYear = finishedReads.filter { yearOf($0.finishedDate) == year }

        let distinctBooks = Set(inYear.map(\.userBookId)).count
        let pages = inYear.reduce(0) { $0 + ($1.pages ?? 0) }

        var monthTotals = [Int: Int]()
        for read in inYear {
            if let month = monthOf(read.finishedDate) {
                monthTotals[month, default: 0] += 1
            }
        }
        let months = (1...12).map { MonthCount(month: $0, count: monthTotals[$0] ?? 0) }

        var formatTotals = [BookFormat: Int]()
        for entry in ownedEditions where !entry.pendingRemoval {
            if let format = entry.format {
                formatTotals[format, default: 0] += 1
            }
        }
        let formats = BookFormat.allCases.compactMap { format -> FormatCount? in
            guard let count = formatTotals[format], count > 0 else { return nil }
            return FormatCount(format: format, count: count)
        }

        var statusTotals = [Int: Int]()
        for book in books {
            if let statusId = book.statusId {
                statusTotals[statusId, default: 0] += 1
            }
        }
        let statuses = ReadingStatus.allCases.map {
            StatusCount(status: $0, count: statusTotals[$0.rawValue] ?? 0)
        }

        return ReadingStats(
            year: year,
            booksFinishedThisYear: distinctBooks,
            pagesFinishedThisYear: pages,
            finishesByMonth: months,
            ownedCopiesByFormat: formats,
            ownedCopiesTotal: ownedEditions.filter { !$0.pendingRemoval }.count,
            booksByStatus: statuses,
            libraryCount: books.count
        )
    }

    /// The year of a `yyyy-MM-dd` string, or nil when it is malformed.
    static func yearOf(_ date: String) -> Int? {
        guard date.count >= 4 else { return nil }
        return Int(date.prefix(4))
    }

    /// The month (1 through 12) of a `yyyy-MM-dd` string, or nil when it is malformed.
    static func monthOf(_ date: String) -> Int? {
        let parts = date.split(separator: "-")
        guard parts.count >= 2, let month = Int(parts[1]), (1...12).contains(month) else { return nil }
        return month
    }
}
