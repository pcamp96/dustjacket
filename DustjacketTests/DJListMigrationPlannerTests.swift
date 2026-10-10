import XCTest
@testable import Dustjacket

final class DJListMigrationPlannerTests: XCTestCase {
    private func source(_ name: String, listId: Int = 1, bookIds: [Int]) -> LegacyDJSource {
        let parsed = LegacyDJList.parse(name)!
        return LegacyDJSource(listId: listId, name: name, ownership: parsed.ownership, format: parsed.format, bookIds: bookIds)
    }

    private func edition(_ id: Int, book: Int, format: BookFormat?, users: Int) -> MigrationEdition {
        MigrationEdition(editionId: id, bookId: book, format: format, usersCount: users)
    }

    // MARK: - Names and formats

    func testParsesLegacyListNames() throws {
        let owned = try XCTUnwrap(LegacyDJList.parse("[DJ] Owned · Hardback"))
        XCTAssertEqual(owned.ownership, .owned)
        XCTAssertEqual(owned.format, .hardback)

        let wanted = try XCTUnwrap(LegacyDJList.parse("[DJ] Want · eBook"))
        XCTAssertEqual(wanted.ownership, .want)
        XCTAssertEqual(wanted.format, .ebook)

        XCTAssertNil(LegacyDJList.parse("Owned · Hardback"))
        XCTAssertNil(LegacyDJList.parse("[DJ] Owned · Vinyl"))
        XCTAssertNil(LegacyDJList.parse("[DJ] Owned Hardback"))
    }

    func testDetectsFormatFromEditionFields() {
        XCTAssertEqual(BookFormat.detect(editionFormat: "Unabridged Audiobook", physicalFormat: nil, readingFormat: nil), .audiobook)
        XCTAssertEqual(BookFormat.detect(editionFormat: nil, physicalFormat: "Hardcover", readingFormat: nil), .hardback)
        XCTAssertEqual(BookFormat.detect(editionFormat: "Kindle", physicalFormat: nil, readingFormat: nil), .ebook)
        XCTAssertEqual(BookFormat.detect(editionFormat: nil, physicalFormat: nil, readingFormat: "Paperback"), .paperback)
        XCTAssertNil(BookFormat.detect(editionFormat: "Vinyl", physicalFormat: nil, readingFormat: nil))
    }

    // MARK: - Owned lists

    func testOwnedUsesTheUserBooksEditionWhenItMatchesTheFormat() {
        let plan = DJListMigrationPlanner.plan(
            sources: [source("[DJ] Owned · Hardback", bookIds: [1])],
            books: [1: MigrationBook(bookId: 1, inLibrary: true, userBookEditionId: 11, userBookEditionFormat: .hardback)],
            editions: [1: [edition(12, book: 1, format: .hardback, users: 900), edition(11, book: 1, format: .hardback, users: 5)]],
            owned: [],
            wanted: []
        )
        XCTAssertEqual(plan.actions, [.markOwned(EditionKey(bookId: 1, editionId: 11), list: "[DJ] Owned · Hardback")])
    }

    func testOwnedFallsBackToTheMostPopularEditionOfTheFormat() {
        let plan = DJListMigrationPlanner.plan(
            sources: [source("[DJ] Owned · Hardback", bookIds: [1])],
            books: [1: MigrationBook(bookId: 1, inLibrary: true, userBookEditionId: 99, userBookEditionFormat: .ebook)],
            editions: [1: [
                edition(20, book: 1, format: .ebook, users: 1000),
                edition(21, book: 1, format: .hardback, users: 40),
                edition(22, book: 1, format: .hardback, users: 80)
            ]],
            owned: [],
            wanted: []
        )
        XCTAssertEqual(plan.actions, [.markOwned(EditionKey(bookId: 1, editionId: 22), list: "[DJ] Owned · Hardback")])
    }

    func testOwnedSkipsEditionsAlreadyOwned() {
        let plan = DJListMigrationPlanner.plan(
            sources: [source("[DJ] Owned · Paperback", bookIds: [1])],
            books: [:],
            editions: [1: [edition(30, book: 1, format: .paperback, users: 10)]],
            owned: [EditionKey(bookId: 1, editionId: 30)],
            wanted: []
        )
        XCTAssertTrue(plan.actions.isEmpty)
        XCTAssertEqual(plan.skipped.map(\.reason), [.alreadyOwned])
    }

    func testOwnedWithNoEditionOfTheFormatIsSkipped() {
        let plan = DJListMigrationPlanner.plan(
            sources: [source("[DJ] Owned · Audiobook", bookIds: [2])],
            books: [:],
            editions: [2: [edition(40, book: 2, format: .ebook, users: 10)]],
            owned: [],
            wanted: []
        )
        XCTAssertTrue(plan.actions.isEmpty)
        XCTAssertEqual(plan.skipped.map(\.reason), [.noEditionForFormat])
    }

    // MARK: - Want lists

    func testWantAddsTheMostPopularEditionToTheWishlist() {
        let plan = DJListMigrationPlanner.plan(
            sources: [source("[DJ] Want · Audiobook", bookIds: [3])],
            books: [3: MigrationBook(bookId: 3, inLibrary: true, userBookEditionId: nil, userBookEditionFormat: nil)],
            editions: [3: [edition(50, book: 3, format: .audiobook, users: 7), edition(51, book: 3, format: .audiobook, users: 70)]],
            owned: [],
            wanted: []
        )
        XCTAssertEqual(plan.actions, [.addToWishlist(EditionKey(bookId: 3, editionId: 51), list: "[DJ] Want · Audiobook")])
        XCTAssertEqual(plan.wantToReadCount, 0)
    }

    func testWantSetsWantToReadOnlyForBooksWithoutAUserBook() {
        let plan = DJListMigrationPlanner.plan(
            sources: [
                source("[DJ] Want · Hardback", listId: 1, bookIds: [4]),
                source("[DJ] Want · Paperback", listId: 2, bookIds: [4])
            ],
            books: [4: MigrationBook(bookId: 4, inLibrary: false, userBookEditionId: nil, userBookEditionFormat: nil)],
            editions: [4: [
                edition(60, book: 4, format: .hardback, users: 5),
                edition(61, book: 4, format: .paperback, users: 5)
            ]],
            owned: [],
            wanted: []
        )
        XCTAssertEqual(plan.wantToReadCount, 1, "Two wish rows for one book should set Want to Read once")
        XCTAssertEqual(plan.wishlistCount, 2)
    }

    func testWantSkipsEditionsAlreadyWishlisted() {
        let plan = DJListMigrationPlanner.plan(
            sources: [source("[DJ] Want · eBook", bookIds: [5])],
            books: [5: MigrationBook(bookId: 5, inLibrary: true, userBookEditionId: nil, userBookEditionFormat: nil)],
            editions: [5: [edition(70, book: 5, format: .ebook, users: 1)]],
            owned: [],
            wanted: [EditionKey(bookId: 5, editionId: 70)]
        )
        XCTAssertTrue(plan.actions.isEmpty)
        XCTAssertEqual(plan.skipped.map(\.reason), [.alreadyWanted])
    }

    // MARK: - Popularity and stability

    func testPopularityTiesGoToTheLowerEditionId() {
        let winner = DJListMigrationPlanner.mostPopularEdition(
            for: .hardback,
            among: [edition(9, book: 1, format: .hardback, users: 10), edition(4, book: 1, format: .hardback, users: 10)]
        )
        XCTAssertEqual(winner?.editionId, 4)
    }

    func testIdenticalActionsAreOnlyPlannedOnce() {
        let plan = DJListMigrationPlanner.plan(
            sources: [
                source("[DJ] Owned · Hardback", listId: 1, bookIds: [6, 6]),
                source("[DJ] Owned · Hardback", listId: 2, bookIds: [6])
            ],
            books: [:],
            editions: [6: [edition(80, book: 6, format: .hardback, users: 3)]],
            owned: [],
            wanted: []
        )
        XCTAssertEqual(plan.ownedCount, 1)
    }
}
