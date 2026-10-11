import XCTest
@testable import Dustjacket

final class BookDetailSupportTests: XCTestCase {
    // MARK: - Recent searches

    func testRecordPutsNewestFirstAndDropsCaseInsensitiveDuplicates() {
        var recents = RecentSearches()
        recents.record("Dune")
        recents.record("Foundation")
        recents.record("  dune  ")

        XCTAssertEqual(recents.queries, ["dune", "Foundation"])
    }

    func testRecordIgnoresBlankQueries() {
        var recents = RecentSearches()
        recents.record("   ")
        recents.record("")

        XCTAssertTrue(recents.queries.isEmpty)
    }

    func testRecordKeepsOnlyTheLimit() {
        var recents = RecentSearches()
        for index in 0..<(RecentSearches.limit + 3) {
            recents.record("query \(index)")
        }

        XCTAssertEqual(recents.queries.count, RecentSearches.limit)
        XCTAssertEqual(recents.queries.first, "query \(RecentSearches.limit + 2)")
    }

    func testRecentSearchesRoundTripThroughDefaults() throws {
        let suiteName = "BookDetailSupportTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var recents = RecentSearches()
        recents.record("Hyperion")
        recents.record("Ubik")
        recents.save(to: defaults)

        XCTAssertEqual(RecentSearches.load(from: defaults).queries, ["Ubik", "Hyperion"])
    }

    func testLoadFromCorruptDefaultsReturnsEmpty() throws {
        let suiteName = "BookDetailSupportTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(Data([0x00, 0x01]), forKey: RecentSearches.defaultsKey)

        XCTAssertTrue(RecentSearches.load(from: defaults).queries.isEmpty)
    }

    // MARK: - Half-star ratings

    func testSnappingRoundsToNearestHalfStarAndClamps() {
        XCTAssertEqual(HalfStarRating.snapped(nil), 0)
        XCTAssertEqual(HalfStarRating.snapped(3.2), 3.0)
        XCTAssertEqual(HalfStarRating.snapped(3.3), 3.5)
        XCTAssertEqual(HalfStarRating.snapped(-1), 0)
        XCTAssertEqual(HalfStarRating.snapped(7), 5)
        XCTAssertEqual(HalfStarRating.snapped(.nan), 0)
    }

    func testTapOnLeftAndRightHalfOfAStar() {
        XCTAssertEqual(HalfStarRating.rating(forStar: 3, isHalf: true), 2.5)
        XCTAssertEqual(HalfStarRating.rating(forStar: 3, isHalf: false), 3.0)
        XCTAssertEqual(HalfStarRating.rating(forStar: 1, isHalf: true), 0.5)
    }

    func testAccessibilityAdjustmentMovesByHalfStarAndStaysInRange() {
        XCTAssertEqual(HalfStarRating.adjusted(3, by: 1), 3.5)
        XCTAssertEqual(HalfStarRating.adjusted(3, by: -1), 2.5)
        XCTAssertEqual(HalfStarRating.adjusted(5, by: 1), 5)
        XCTAssertEqual(HalfStarRating.adjusted(nil, by: -1), 0)
    }

    func testAccessibilityText() {
        XCTAssertEqual(HalfStarRating.accessibilityText(nil), "No rating")
        XCTAssertEqual(HalfStarRating.accessibilityText(4), "4 of 5 stars")
        XCTAssertEqual(HalfStarRating.accessibilityText(3.5), "3.5 of 5 stars")
    }

    // MARK: - Dates

    func testParsesHardcoverDateStrings() {
        let date = HardcoverDateFormat.date(from: "2026-03-14")
        XCTAssertNotNil(date)

        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date ?? .distantPast)
        XCTAssertEqual(parts.year, 2026)
        XCTAssertEqual(parts.month, 3)
        XCTAssertEqual(parts.day, 14)
    }

    func testRejectsMalformedDateStrings() {
        XCTAssertNil(HardcoverDateFormat.date(from: nil))
        XCTAssertNil(HardcoverDateFormat.date(from: ""))
        XCTAssertNil(HardcoverDateFormat.date(from: "March 2026"))
    }

    func testRoundTripsDateStringsWrittenByTheFormatter() throws {
        let date = try XCTUnwrap(HardcoverDateFormat.date(from: "2025-12-31"))
        XCTAssertEqual(HardcoverDateFormat.string(from: date), "2025-12-31")
    }

    // MARK: - Search results

    func testBookFromSearchResultKeepsTitleAuthorsAndCover() {
        let result = HardcoverSearchResult(
            id: 42,
            title: "Hyperion",
            slug: "hyperion",
            imageURL: "https://example.com/cover.jpg",
            authorNames: ["Dan Simmons"]
        )

        let book = Book(searchResult: result)

        XCTAssertEqual(book.id, 42)
        XCTAssertEqual(book.title, "Hyperion")
        XCTAssertEqual(book.authorNames, ["Dan Simmons"])
        XCTAssertEqual(book.coverURL, "https://example.com/cover.jpg")
        XCTAssertNil(book.userBookId)
    }
}
