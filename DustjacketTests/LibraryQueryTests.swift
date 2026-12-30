import XCTest
@testable import Dustjacket

final class LibraryQueryTests: XCTestCase {
    private func book(
        id: Int,
        title: String,
        author: String = "Author",
        status: ReadingStatus? = nil,
        rating: Double? = nil,
        userBookId: Int? = nil,
        series: String? = nil,
        position: Double? = nil,
        format: String? = nil
    ) -> Book {
        Book(
            id: id, title: title, authorNames: [author], coverURL: nil, slug: nil,
            pageCount: nil, isbn13: nil, seriesID: series == nil ? nil : 1,
            seriesName: series, seriesPosition: position,
            statusId: status?.rawValue, rating: rating, userBookId: userBookId,
            currentProgress: nil, progressPercent: nil, progressSeconds: nil,
            editionId: nil, editionPageCount: nil, editionFormat: format,
            editionAudioSeconds: nil, openReadId: nil, lastReadAt: nil
        )
    }

    private var sample: [Book] {
        [
            book(id: 1, title: "Dune", author: "Frank Herbert", status: .read, rating: 4.5, userBookId: 30, series: "Dune", position: 1, format: "Hardcover"),
            book(id: 2, title: "Children of Dune", author: "Frank Herbert", status: .currentlyReading, rating: nil, userBookId: 50, series: "Dune", position: 3, format: "Audiobook"),
            book(id: 3, title: "Emma", author: "Jane Austen", status: .wantToRead, rating: 3, userBookId: 10, format: "eBook"),
            book(id: 4, title: "Persuasion", author: "Jane Austen", status: nil, rating: nil, userBookId: nil),
            book(id: 5, title: "Dune Messiah", author: "Frank Herbert", status: .read, rating: 4, userBookId: 40, series: "Dune", position: 2, format: "Paperback")
        ]
    }

    func testSearchMatchesTitleAuthorAndSeries() {
        var query = LibraryQuery()
        query.searchText = "herbert"
        XCTAssertEqual(Set(LibraryQueryEngine.apply(sample, query: query).map(\.id)), [1, 2, 5])

        query.searchText = "emma"
        XCTAssertEqual(LibraryQueryEngine.apply(sample, query: query).map(\.id), [3])

        query.searchText = "  "
        XCTAssertEqual(LibraryQueryEngine.apply(sample, query: query).count, 5)
    }

    func testStatusAndSeriesFiltersCombine() {
        var query = LibraryQuery()
        query.status = .read
        query.series = "Dune"
        XCTAssertEqual(Set(LibraryQueryEngine.apply(sample, query: query).map(\.id)), [1, 5])
    }

    func testFormatFilterUsesSelectedEdition() {
        var query = LibraryQuery()
        query.format = .audiobook
        XCTAssertEqual(LibraryQueryEngine.apply(sample, query: query).map(\.id), [2])
    }

    func testRatingSortPutsUnratedLast() {
        let sorted = LibraryQueryEngine.sorted(sample, by: .rating).map(\.id)
        XCTAssertEqual(sorted, [1, 5, 3, 2, 4])
    }

    func testSeriesSortOrdersByNameThenPositionAndPutsStandaloneLast() {
        let sorted = LibraryQueryEngine.sorted(sample, by: .series).map(\.id)
        XCTAssertEqual(sorted, [1, 5, 2, 3, 4])
    }

    func testDateAddedSortUsesNewestUserBookFirst() {
        let sorted = LibraryQueryEngine.sorted(sample, by: .dateAdded).map(\.id)
        XCTAssertEqual(sorted, [2, 5, 1, 3, 4])
    }

    func testDateAddedSortPutsANewCopyAndAnUnsyncedBookFirst() {
        var older = book(id: 10, title: "Older", status: .read, userBookId: 90)
        older.addedAt = "2026-01-01T00:00:00+00:00"
        let copy = book(id: 11, title: "Scanned Copy")
        let unsynced = book(id: 12, title: "Just Added", status: .wantToRead)
        let copyDates = [11: HomeShelves.parseDate("2026-12-01")!, 10: HomeShelves.parseDate("2025-01-01")!]
        let sorted = LibraryQueryEngine.sorted([older, copy, unsynced], by: .dateAdded, copyDates: copyDates).map(\.id)
        XCTAssertEqual(sorted, [12, 11, 10])
    }

    func testStatusGroupsFollowStatusOrderAndKeepUnsetLast() {
        let groups = LibraryQueryEngine.statusGroups(sample)
        XCTAssertEqual(groups.map(\.title), ["Want to Read", "Currently Reading", "Read", "No Status"])
        XCTAssertEqual(groups.last?.books.map(\.id), [4])
    }

    func testSeriesGroupsOrderVolumes() {
        let groups = LibraryQueryEngine.seriesGroups(sample)
        XCTAssertEqual(groups.map(\.name), ["Dune"])
        XCTAssertEqual(groups.first?.books.map(\.id), [1, 5, 2])
        XCTAssertEqual(groups.first?.readCount, 2)
    }

    func testSeriesNamesAreSortedAndUnique() {
        XCTAssertEqual(LibraryQueryEngine.seriesNames(sample), ["Dune"])
    }
}

final class TokenInputTests: XCTestCase {
    func testTrimsWhitespaceAndNewlines() {
        XCTAssertEqual(TokenInput.normalized("  abc123\n"), "abc123")
    }

    func testRemovesCopiedBearerPrefix() {
        XCTAssertEqual(TokenInput.normalized("Bearer abc123"), "abc123")
        XCTAssertEqual(TokenInput.normalized("bearer   abc123 "), "abc123")
    }

    func testRejectsEmptyAndSpacedInput() {
        XCTAssertNil(TokenInput.normalized("   "))
        XCTAssertNil(TokenInput.normalized("Bearer "))
        XCTAssertNil(TokenInput.normalized("two words"))
    }
}
