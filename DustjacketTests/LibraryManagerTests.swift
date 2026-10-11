import XCTest
import SwiftData
@testable import Dustjacket

@MainActor
final class LibraryManagerTests: XCTestCase {
    /// Kept alive for the whole test. The contexts handed out must not outlive their container.
    private var container: ModelContainer?

    override func setUp() async throws {
        try await super.setUp()
        resetSharedState()
    }

    override func tearDown() async throws {
        await waitForQueueToSettle()
        resetSharedState()
        container = nil
        try await super.tearDown()
    }

    private func configured() throws -> (LibraryManager, TestHardcoverService, ModelContext) {
        let made = try makeInMemoryModelContainer()
        container = made
        let context = made.mainContext
        let service = TestHardcoverService()
        let manager = LibraryManager.shared
        manager.configure(service: service, context: context)
        MutationQueue.shared.configure(service: service, context: context)
        return (manager, service, context)
    }

    // MARK: - Ownership per edition

    func testOwnershipIsTrackedPerEdition() async throws {
        let (manager, service, _) = try configured()
        service.ownedListEntriesResult = [
            makeListRow(id: 1, bookId: 7, editionId: 70, editionFormat: "Hardcover"),
            makeListRow(id: 2, bookId: 7, editionId: 71, editionFormat: "Ebook")
        ]

        await manager.refreshAll()

        XCTAssertEqual(manager.ownedEditions(for: 7).count, 2)
        XCTAssertTrue(manager.isEditionOwned(bookId: 7, editionId: 70))
        XCTAssertTrue(manager.isEditionOwned(bookId: 7, editionId: 71))
        XCTAssertFalse(manager.isEditionOwned(bookId: 7, editionId: 72))
        XCTAssertEqual(
            Set(manager.ownedEditions(for: 7).compactMap(\.format)),
            [.hardback, .ebook]
        )
        XCTAssertEqual(manager.listBookId(kind: .owned, bookId: 7, editionId: 70), 1)
        XCTAssertTrue(manager.isBookOwned(7))
        // A book that is only owned appears in the Owned segment even without a user_book.
        XCTAssertEqual(manager.filteredBooks(ownership: .owned, format: .ebook).map(\.id), [7])
        XCTAssertTrue(manager.filteredBooks(ownership: .owned, format: .audiobook).isEmpty)
    }

    func testWishlistRowsComeFromTheWishlistFetch() async throws {
        let (manager, service, _) = try configured()
        service.wishlistEntriesResult = [makeListRow(id: 6, bookId: 2, editionId: 20)]

        await manager.refreshAll()

        XCTAssertTrue(manager.isEditionWanted(bookId: 2, editionId: 20))
        XCTAssertFalse(manager.isEditionWanted(bookId: 3, editionId: 30))
        XCTAssertTrue(manager.isBookWanted(2))
        XCTAssertEqual(manager.filteredBooks(ownership: .want, format: nil).map(\.id), [2])
    }

    func testOwnedRowsWithoutAnEditionAreIgnored() async throws {
        let (manager, service, _) = try configured()
        service.ownedListEntriesResult = [makeListRow(id: 1, bookId: 4, editionId: nil)]

        await manager.refreshAll()

        XCTAssertTrue(manager.ownedEditions(for: 4).isEmpty)
    }

    // MARK: - Cache

    func testRepeatedLoadsUpsertCacheWithoutDuplicates() async throws {
        let (manager, service, context) = try configured()
        service.allUserBooksResult = [makeUserBook(id: 1, bookId: 1), makeUserBook(id: 2, bookId: 2)]
        service.ownedListEntriesResult = [makeListRow(id: 3, bookId: 1, editionId: 10)]

        await manager.refreshAll()
        await manager.refreshAll()

        XCTAssertEqual(try context.fetch(FetchDescriptor<CachedBook>()).count, 2)
        XCTAssertEqual(try context.fetch(FetchDescriptor<CachedListEdition>()).count, 1)
    }

    func testRemovedBooksAreRemovedFromCache() async throws {
        let (manager, service, context) = try configured()
        service.allUserBooksResult = [makeUserBook(id: 1, bookId: 1), makeUserBook(id: 2, bookId: 2)]
        await manager.refreshAll()

        service.allUserBooksResult = [makeUserBook(id: 1, bookId: 1)]
        await manager.refreshAll()

        let cached = try context.fetch(FetchDescriptor<CachedBook>())
        XCTAssertEqual(cached.map(\.hardcoverID), [1])
    }

    // MARK: - Queued ownership changes

    func testUnownAddThatIsStillQueuedIsCancelled() async throws {
        let (manager, service, _) = try configured()
        let entry = EditionListEntry(bookId: 5, editionId: 50, format: .hardback)

        manager.setEditionOwned(entry, owned: true, book: Book(from: makeBookModel(id: 5)))
        XCTAssertTrue(manager.isEditionOwned(bookId: 5, editionId: 50))

        manager.setEditionOwned(entry, owned: false)
        XCTAssertFalse(manager.isEditionOwned(bookId: 5, editionId: 50))

        await MutationQueue.shared.processQueue()

        XCTAssertTrue(service.markEditionOwnedCalls.isEmpty)
        XCTAssertTrue(service.removeBookFromListCalls.isEmpty)
    }

    func testUnownSyncedEditionQueuesRemovalOfItsListRow() async throws {
        let (manager, service, _) = try configured()
        service.ownedListEntriesResult = [makeListRow(id: 77, bookId: 6, editionId: 60)]
        await manager.refreshAll()

        manager.setEditionOwned(EditionListEntry(bookId: 6, editionId: 60), owned: false)
        XCTAssertFalse(manager.isEditionOwned(bookId: 6, editionId: 60))

        // The server no longer has the row once the removal has run.
        service.ownedListEntriesResult = []
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.removeBookFromListCalls, [77])
        XCTAssertTrue(manager.ownedEditions(for: 6).isEmpty)
    }

    func testOwnEditionCallsEditionOwnedOnceAndStoresTheRowId() async throws {
        let (manager, service, _) = try configured()
        service.markEditionOwnedResult = 321

        manager.setEditionOwned(EditionListEntry(bookId: 8, editionId: 80, format: .paperback), owned: true)
        manager.setEditionOwned(EditionListEntry(bookId: 8, editionId: 80, format: .paperback), owned: true)
        // The server does not have the edition yet, so the queue must add it (edition_owned) exactly once.
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.markEditionOwnedCalls, [80])
    }

    func testWishlistAddIsQueuedAndCancelledOnUndo() async throws {
        let (manager, service, _) = try configured()
        let entry = EditionListEntry(bookId: 9, editionId: 90, format: .audiobook)

        manager.setEditionWanted(entry, wanted: true, book: Book(from: makeBookModel(id: 9)))
        manager.setEditionWanted(entry, wanted: false)
        await MutationQueue.shared.processQueue()

        XCTAssertTrue(service.addEditionToListCalls.isEmpty)
        XCTAssertFalse(manager.isEditionWanted(bookId: 9, editionId: 90))
    }

    func testSetStatusInsertsTheLibraryEntryWhenNoneExists() async throws {
        let (_, service, _) = try configured()
        service.insertUserBookResult = makeUserBook(id: 555, bookId: 12)
        service.allUserBooksResult = [makeUserBook(id: 555, bookId: 12)]

        SyncManager.shared.enqueueSetStatus(bookId: 12, statusId: 2, editionId: nil)
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.insertUserBookCalls.map(\.bookId), [12])
        XCTAssertEqual(service.insertUserBookCalls.map(\.statusId), [2])
        XCTAssertEqual(LibraryManager.shared.userBookId(for: 12), 555)
    }

    // MARK: - Reload overlay (regression: keyed by user_book id instead of book id)

    func testReloadKeepsQueuedEditsWhenUserBookIdDiffersFromBookId() async throws {
        let (manager, service, _) = try configured()
        MutationQueue.shared.connectivityCheck = { false }
        // user_book 9876 for book 123. The server still has the old state.
        service.allUserBooksResult = [makeUserBook(id: 9876, bookId: 123, reads: [makeRead(id: 50, finished: nil)])]
        await manager.refreshAll()

        manager.updateBookStatusOptimistically(bookId: 123, statusId: 3)
        manager.updateBookRatingOptimistically(bookId: 123, rating: 4.5)
        SyncManager.shared.enqueueUpdateUserBook(bookId: 123, rating: 4.5)
        manager.updateBookProgressOptimistically(bookId: 123, currentProgress: 300)
        SyncManager.shared.enqueueUpdateUserBookRead(bookId: 123, progressPages: 300)

        await manager.refreshAll()

        let book = try XCTUnwrap(manager.book(withID: 123))
        XCTAssertEqual(book.statusId, 3)
        XCTAssertEqual(book.rating, 4.5)
        XCTAssertEqual(book.currentProgress, 300)
    }

    func testReloadDoesNotBringBackABookWhoseRemovalIsQueued() async throws {
        let (manager, service, _) = try configured()
        MutationQueue.shared.connectivityCheck = { false }
        service.allUserBooksResult = [makeUserBook(id: 90, bookId: 4)]
        await manager.refreshAll()

        SyncManager.shared.enqueueDeleteUserBook(bookId: 4)
        manager.removeBookOptimistically(id: 4)
        await manager.refreshAll()

        XCTAssertNil(manager.book(withID: 4))
    }

    func testDuplicateServerRowsAreMergedIntoOneBook() async throws {
        let (manager, service, _) = try configured()
        // Offset paging can return the same row on two pages when rows are added between them.
        service.allUserBooksResult = [makeUserBook(id: 1, bookId: 7), makeUserBook(id: 1, bookId: 7)]

        await manager.refreshAll()

        XCTAssertEqual(manager.books.map(\.id), [7])
    }

    func testARefreshDuringALoadWaitsAndLoadsAgain() async throws {
        let (manager, service, _) = try configured()
        service.fetchAllUserBooksDelay = .milliseconds(150)
        service.allUserBooksResult = [makeUserBook(id: 1, bookId: 1)]

        let first = Task { await manager.refreshAll() }
        await waitUntil { service.fetchAllUserBooksCalls == 1 }
        service.allUserBooksResult = [makeUserBook(id: 1, bookId: 1), makeUserBook(id: 2, bookId: 2)]
        let second = await manager.refreshAll()
        _ = await first.value

        XCTAssertTrue(second)
        XCTAssertEqual(service.fetchAllUserBooksCalls, 2, "The second call must not be dropped")
        XCTAssertEqual(Set(manager.books.map(\.id)), [1, 2])
    }

    func testRefreshReportsAFailedLoad() async throws {
        let (manager, _, _) = try configured()
        manager.configure(service: FailingLibraryService(), context: try XCTUnwrap(container?.mainContext))

        let loaded = await manager.refreshAll()

        XCTAssertFalse(loaded)
    }

    // MARK: - Read-after-write lag (docs/LIVE_RESULTS.md)

    func testASyncedOwnedEditionSurvivesALaggingReload() async throws {
        let (manager, service, _) = try configured()
        // The Owned list read straight after the write does not show the new row yet.
        service.ownedListEntriesResult = []
        service.markEditionOwnedResult = 321

        manager.setEditionOwned(EditionListEntry(bookId: 8, editionId: 80, format: .paperback), owned: true, book: Book(from: makeBookModel(id: 8)))
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.markEditionOwnedCalls, [80])
        XCTAssertTrue(manager.isEditionOwned(bookId: 8, editionId: 80))
        XCTAssertEqual(manager.listBookId(kind: .owned, bookId: 8, editionId: 80), 321)
    }

    func testASyncedStatusSurvivesALaggingReload() async throws {
        let (manager, service, _) = try configured()
        service.allUserBooksResult = [makeUserBook(id: 9, bookId: 4)]
        await manager.refreshAll()

        SyncManager.shared.enqueueSetStatus(bookId: 4, statusId: 3)
        manager.updateBookStatusOptimistically(bookId: 4, statusId: 3)
        // The reload after the drain still returns the old status (2).
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.updateUserBookCalls.first?.statusId, 3)
        XCTAssertEqual(manager.book(withID: 4)?.statusId, 3)
    }

    func testASyncedAddSurvivesALaggingReload() async throws {
        let (manager, service, _) = try configured()
        service.insertUserBookResult = makeUserBook(id: 555, bookId: 12)
        service.allUserBooksResult = []

        manager.addBookOptimistically(Book(from: makeBookModel(id: 12)).with(statusId: .some(1)))
        SyncManager.shared.enqueueSetStatus(bookId: 12, statusId: 1)
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(manager.userBookId(for: 12), 555)
    }

    func testAudiobookEditionWithoutEditionFormatIsTreatedAsAudio() {
        var userBook = makeUserBook(id: 1, bookId: 1)
        userBook = HardcoverUserBook(
            id: 1, status_id: 2, rating: nil, created_at: nil, edition_id: 5,
            edition: HardcoverEdition(
                id: 5, title: nil, isbn_13: nil, isbn_10: nil, edition_format: nil, pages: nil,
                release_date: nil, image: nil, book: nil,
                audio_seconds: 36_000, physical_format: "Audio CD"
            ),
            user_book_reads: nil,
            book: userBook.book
        )
        let book = Book(from: userBook)
        XCTAssertTrue(book.isAudiobook)
        XCTAssertEqual(book.editionAudioSeconds, 36_000)
    }
}

/// Fails every library read, as when Hardcover cannot be reached.
private final class FailingLibraryService: HardcoverServiceProtocol, @unchecked Sendable {
    private let base = TestHardcoverService()
    func fetchAllUserBooks(pageSize: Int) async throws -> [HardcoverUserBook] { throw URLError(.timedOut) }

    func validateToken() async throws -> HardcoverUser { try await base.validateToken() }
    func searchBooks(query: String, page: Int, perPage: Int) async throws -> [HardcoverSearchResult] { [] }
    func getBookDetails(bookId: Int) async throws -> Book { try await base.getBookDetails(bookId: bookId) }
    func getBookSynopsis(bookId: Int) async throws -> BookSynopsis { BookSynopsis() }
    func getEditionByISBN(_ isbn: String) async throws -> [HardcoverEdition] { [] }
    func upsertBookByISBN(_ isbn: String) async throws -> ISBNImportSubmissionResult { try await base.upsertBookByISBN(isbn) }
    func getEditionsByBookId(_ bookId: Int) async throws -> [HardcoverEdition] { [] }
    func getTrendingBooks(from: String, to: String, limit: Int, offset: Int) async throws -> [HardcoverTrendingBook] { [] }
    func getFinishedReads(since: String) async throws -> [HardcoverFinishedUserBook] { [] }
    func getUserBooks(statusId: Int?, limit: Int, offset: Int) async throws -> [HardcoverUserBook] { [] }
    func fetchUserBookDetail(bookId: Int) async throws -> HardcoverUserBook? { nil }
    func insertUserBook(bookId: Int, statusId: Int, editionId: Int?) async throws -> HardcoverUserBook { throw URLError(.timedOut) }
    func updateUserBook(id: Int, statusId: Int?, rating: Double?, editionId: Int?) async throws -> HardcoverUserBook { throw URLError(.timedOut) }
    func updateUserBookPrivacy(id: Int, privacySettingId: Int?, privateNotes: String?) async throws {}
    func deleteUserBook(id: Int) async throws {}
    func insertUserBookRead(userBookId: Int, read: HardcoverReadInput) async throws -> Int { 0 }
    func updateUserBookRead(id: Int, read: HardcoverReadInput) async throws {}
    func deleteUserBookRead(id: Int) async throws {}
    func updateUserBookReview(id: Int, reviewText: String, hasSpoilers: Bool) async throws {}
    func insertReadingJournal(bookId: Int, event: String, entry: String?, privacySettingId: Int) async throws -> Int { 0 }
    func fetchOwnedListEntries() async throws -> [HardcoverListBook] { [] }
    func fetchWishlistEntries() async throws -> [HardcoverListBook] { [] }
    func ownedListRowId(editionId: Int) async throws -> Int? { nil }
    func wishlistRowId(bookId: Int, editionId: Int) async throws -> Int? { nil }
    func markEditionOwned(editionId: Int) async throws -> Int { 0 }
    func removeBookFromList(listBookId: Int) async throws {}
    func findOrCreateWishlistListId() async throws -> Int { 0 }
    func addEditionToList(bookId: Int, editionId: Int?, listId: Int) async throws -> Int { 0 }
    func addBookToList(bookId: Int, listId: Int) async throws {}
    func getUserLists() async throws -> [HardcoverList] { [] }
    func createList(name: String) async throws -> HardcoverList { makeList(id: 1, name: name) }
    func deleteList(id: Int) async throws {}
    func getPublicLists(featuredOnly: Bool, limit: Int, offset: Int) async throws -> [HardcoverPublicList] { [] }
    func getPublicListDetail(listId: Int, limit: Int, offset: Int) async throws -> HardcoverPublicList? { nil }
    func getSeriesVolumes(seriesId: Int, limit: Int) async throws -> [HardcoverSeriesVolume] { [] }
    func getUserGoals() async throws -> [HardcoverGoal] { [] }
    func insertGoal(metric: String, goal: Int, startDate: String, endDate: String, description: String) async throws -> Int { 0 }
    func deleteGoal(id: Int) async throws {}
    func resetSessionCaches() {}
}
