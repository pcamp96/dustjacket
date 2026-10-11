import XCTest
@testable import Dustjacket

final class ReadingStatsTests: XCTestCase {
    private func book(_ id: Int, status: Int?) -> Book {
        Book(from: makeBookModel(id: id, title: "Book \(id)"), statusId: status)
    }

    func testFinishedCountsDistinctLibraryEntriesInTheYear() {
        let reads = [
            FinishedReadRecord(userBookId: 1, finishedDate: "2026-02-10", pages: 300),
            FinishedReadRecord(userBookId: 1, finishedDate: "2026-06-01", pages: 300), // re-read, same book
            FinishedReadRecord(userBookId: 2, finishedDate: "2025-12-31", pages: 200), // last year, excluded
            FinishedReadRecord(userBookId: 3, finishedDate: "2026-03-05", pages: nil)
        ]
        let stats = ReadingStats.make(year: 2026, books: [], ownedEditions: [], finishedReads: reads)

        XCTAssertEqual(stats.booksFinishedThisYear, 2)
        XCTAssertEqual(stats.pagesFinishedThisYear, 600)
        XCTAssertEqual(stats.finishesByMonth.count, 12)
        XCTAssertEqual(stats.finishesByMonth.first { $0.month == 2 }?.count, 1)
        XCTAssertEqual(stats.finishesByMonth.first { $0.month == 6 }?.count, 1)
        XCTAssertEqual(stats.finishesByMonth.first { $0.month == 12 }?.count, 0)
    }

    func testMalformedDatesAreIgnored() {
        let reads = [FinishedReadRecord(userBookId: 1, finishedDate: "", pages: 100)]
        let stats = ReadingStats.make(year: 2026, books: [], ownedEditions: [], finishedReads: reads)

        XCTAssertEqual(stats.booksFinishedThisYear, 0)
        XCTAssertEqual(stats.finishesByMonth.reduce(0) { $0 + $1.count }, 0)
    }

    func testOwnedCopiesGroupByFormatAndSkipPendingRemovals() {
        let entries = [
            EditionListEntry(bookId: 1, editionId: 10, format: .hardback),
            EditionListEntry(bookId: 1, editionId: 11, format: .audiobook),
            EditionListEntry(bookId: 2, editionId: 20, format: .hardback),
            EditionListEntry(bookId: 3, editionId: 30, format: nil),
            EditionListEntry(bookId: 4, editionId: 40, format: .ebook, pendingRemoval: true)
        ]
        let stats = ReadingStats.make(year: 2026, books: [], ownedEditions: entries, finishedReads: [])

        XCTAssertEqual(stats.ownedCopiesTotal, 4)
        XCTAssertEqual(stats.ownedCopiesByFormat.first { $0.format == .hardback }?.count, 2)
        XCTAssertEqual(stats.ownedCopiesByFormat.first { $0.format == .audiobook }?.count, 1)
        XCTAssertNil(stats.ownedCopiesByFormat.first { $0.format == .ebook })
    }

    func testBooksByStatusIncludesEveryStatusInOrder() {
        let books = [book(1, status: 1), book(2, status: 2), book(3, status: 2), book(4, status: nil)]
        let stats = ReadingStats.make(year: 2026, books: books, ownedEditions: [], finishedReads: [])

        XCTAssertEqual(stats.booksByStatus.map(\.status), ReadingStatus.allCases)
        XCTAssertEqual(stats.booksByStatus.first { $0.status == .currentlyReading }?.count, 2)
        XCTAssertEqual(stats.booksByStatus.first { $0.status == .paused }?.count, 0)
        XCTAssertEqual(stats.libraryCount, 4)
    }

    func testDateHelpersParseYearAndMonth() {
        XCTAssertEqual(ReadingStats.yearOf("2026-10-10"), 2026)
        XCTAssertEqual(ReadingStats.monthOf("2026-10-10"), 10)
        XCTAssertNil(ReadingStats.monthOf("2026-13-01"))
        XCTAssertNil(ReadingStats.yearOf("20"))
    }
}
