import XCTest
@testable import Dustjacket

/// Read-only checks against the real Hardcover API. Safe on any account: nothing is written.
/// Each one proves that a query the app sends is accepted by Hardcover and decodes into the app's models.
@MainActor
final class LiveReadTests: LiveTestCase {
    // MARK: - Account

    /// `me` accepts the token and returns the account (the sign-in check).
    func testValidateTokenReturnsTheAccount() async throws {
        let me = try await service.validateToken()
        XCTAssertGreaterThan(me.id, 0)
        XCTAssertFalse(me.username.isEmpty)
        record("Account", "Token accepted. books_count \(me.books_count ?? -1)")
    }

    // MARK: - Ownership

    /// The native Owned list is found by slug and its rows decode with edition ids.
    func testOwnedListDiscoveryAndRowsDecode() async throws {
        let owned = try await myLists(where: ["slug": ["_eq": "owned"]])
        let entries = try await service.fetchOwnedListEntries()
        if let list = owned.first {
            record("Owned list", "Found list \(list.id) (\(list.name ?? "?")), books_count \(list.books_count ?? -1), rows decoded \(entries.count)")
            XCTAssertEqual(owned.count, 1, "Exactly one Owned list per account is expected")
        } else {
            record("Owned list", "No list with slug 'owned' yet. Hardcover may create it on the first edition_owned call.")
            XCTAssertTrue(entries.isEmpty)
        }
        let missingEdition = entries.filter { $0.edition_id == nil }.count
        record("Owned rows without edition_id", "\(missingEdition) of \(entries.count)")
    }

    // MARK: - Library

    /// `me.user_books` pages with limit and offset, the open-read alias is accepted, and pages do not overlap.
    func testLibraryPagingDecodes() async throws {
        let first = try await service.getUserBooks(statusId: nil, limit: 5, offset: 0)
        let second = try await service.getUserBooks(statusId: nil, limit: 5, offset: 5)
        let overlap = Set(first.map(\.id)).intersection(second.map(\.id))
        XCTAssertTrue(overlap.isEmpty, "Offset paging returned the same user_book twice: \(overlap)")

        let all = try await service.fetchAllUserBooks(pageSize: 25)
        XCTAssertGreaterThanOrEqual(all.count, first.count + second.count)
        let withOpenRead = all.filter { !($0.open_reads ?? []).isEmpty }.count
        let editionFormatEmpty = all.filter { $0.edition?.edition_format == "" }.count
        record("Library", "user_books \(all.count), with an open read \(withOpenRead), editions with empty edition_format \(editionFormatEmpty)")
    }

    /// The finished-reads query used by Stats decodes.
    func testFinishedReadsForStatsDecode() async throws {
        let year = Calendar(identifier: .gregorian).component(.year, from: .now)
        let finished = try await service.getFinishedReads(since: "\(year)-01-01")
        record("Finished reads this year", "\(finished.count) library entries")
    }

    /// Goals decode.
    func testGoalsDecode() async throws {
        let goals = try await service.getUserGoals()
        record("Goals", "\(goals.count) goals")
    }

    // MARK: - Catalogue

    /// Search returns a well-known book with a numeric id.
    func testSearchFindsAWellKnownBook() async throws {
        let results = try await service.searchBooks(query: "Project Hail Mary", page: 1, perPage: 5)
        XCTAssertFalse(results.isEmpty)
        XCTAssertNotNil(results.first?.id, "Search hits must carry a numeric book id")
        record("Search", "\(results.count) hits, first: \(results.first?.title ?? "?")")
    }

    /// Editions by book decode, including `audio_seconds`, the three format fields and `users_count` ordering.
    func testEditionsByBookDecodeIncludingAudioAndFormat() async throws {
        let ids = try await searchBookIds(["Project Hail Mary"])
        let bookId = try XCTUnwrap(ids.first)
        let editions = try await service.getEditionsByBookId(bookId)
        XCTAssertFalse(editions.isEmpty)

        let audio = editions.filter { ($0.audio_seconds ?? 0) > 0 }
        let emptyFormat = editions.filter { ($0.edition_format ?? "").isEmpty }.count
        let detected = Dictionary(grouping: editions, by: { BookFormat.detect($0)?.rawValue ?? "unknown" }).mapValues(\.count)
        let counts = editions.compactMap(\.users_count)
        XCTAssertEqual(counts, counts.sorted(by: >), "Editions should come back most popular first")
        XCTAssertFalse(audio.isEmpty, "A popular audiobook should have at least one edition with audio_seconds")
        record(
            "Editions of book \(bookId)",
            "\(editions.count) editions, \(audio.count) with audio_seconds, \(emptyFormat) with empty edition_format, detected formats \(detected.sorted { $0.key < $1.key })"
        )
    }

    /// The detail header's synopsis and community rating (`books.rating`, `books.ratings_count`) decode.
    func testBookSynopsisAndCommunityRatingDecode() async throws {
        let ids = try await searchBookIds(["Project Hail Mary"])
        let bookId = try XCTUnwrap(ids.first)
        let synopsis = try await service.getBookSynopsis(bookId: bookId)
        XCTAssertNotNil(synopsis.text)
        record("Synopsis", "description \(synopsis.text == nil ? "missing" : "present"), rating \(synopsis.rating.map { String($0) } ?? "nil"), ratings_count \(synopsis.ratingsCount ?? -1)")
    }

    /// Series volumes (`book_series` by `series_id`) decode for a well-known series.
    func testSeriesVolumesDecode() async throws {
        let ids = try await searchBookIds(["Dune Frank Herbert"])
        let bookId = try XCTUnwrap(ids.first)
        let book = try await service.getBookDetails(bookId: bookId)
        guard let seriesId = book.seriesID else {
            record("Series", "Book \(bookId) has no series on Hardcover; nothing to check")
            return
        }
        let volumes = try await service.getSeriesVolumes(seriesId: seriesId, limit: 50)
        XCTAssertFalse(volumes.isEmpty)
        record("Series \(seriesId)", "\(volumes.count) volumes")
    }

    // MARK: - Discover

    /// Featured and popular public lists decode, and a list's detail page decodes its books.
    func testFeaturedAndPopularListsDecode() async throws {
        let featured = try await service.getPublicLists(featuredOnly: true, limit: 5, offset: 0)
        let popular = try await service.getPublicLists(featuredOnly: false, limit: 5, offset: 0)
        XCTAssertFalse(popular.isEmpty)
        let sample = try XCTUnwrap(featured.first ?? popular.first)
        let detail = try await service.getPublicListDetail(listId: sample.id, limit: 10, offset: 0)
        XCTAssertNotNil(detail)
        record("Public lists", "featured \(featured.count), popular \(popular.count), list \(sample.id) detail rows \(detail?.list_books?.count ?? 0)")
    }

    /// `books_trending` returns ids, and the books are fetched by id in trending order.
    func testTrendingBooksDecode() async throws {
        let to = HardcoverDateFormat.string(from: .now)
        let from = HardcoverDateFormat.string(from: Date.now.addingTimeInterval(-30 * 24 * 3600))
        let trending = try await service.getTrendingBooks(from: from, to: to, limit: 5, offset: 0)
        record("Trending", "\(trending.count) books for \(from) to \(to)")
    }
}
