import XCTest
import SwiftData
@testable import Dustjacket

/// Regression tests for the Stage 5d review: queued status for a known entry, re-adding an edition while
/// its removal runs, offline changes surviving a relaunch from the cache, queued journal entries, and
/// rows written by the `[DJ]` migration while Hardcover's reads lag.
@MainActor
final class SyncReviewTests: XCTestCase {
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

    private func configured(_ service: TestHardcoverService) throws -> ModelContext {
        let made = try makeInMemoryModelContainer()
        container = made
        let context = made.mainContext
        MutationQueue.shared.configure(service: service, context: context)
        LibraryManager.shared.configure(service: service, context: context)
        GoalManager.shared.configure(service: service)
        return context
    }

    private func libraryBook(id: Int, userBookId: Int?, status: Int = 1) -> Book {
        Book(from: makeBookModel(id: id)).with(statusId: .some(status), userBookId: .some(userBookId))
    }

    // MARK: - insert_user_book for an entry the library already knows

    func testAQueuedAddForAKnownEntrySendsTheChosenStatus() async throws {
        let service = TestHardcoverService()
        _ = try configured(service)
        LibraryManager.shared.addBookOptimistically(libraryBook(id: 3, userBookId: 321))

        // Queued before a reload found the entry (or replayed after an interrupted insert).
        MutationQueue.shared.enqueue(mutationType: "insert_user_book", payload: MutationPayload(bookId: 3, statusId: 4))
        await MutationQueue.shared.processQueue()

        XCTAssertTrue(service.insertUserBookCalls.isEmpty, "The entry exists, so nothing is inserted")
        XCTAssertEqual(service.updateUserBookCalls.count, 1, "The status the user chose must still reach Hardcover")
        XCTAssertEqual(service.updateUserBookCalls.first?.id, 321)
        XCTAssertEqual(service.updateUserBookCalls.first?.statusId, 4)
    }

    // MARK: - Re-adding an edition while its removal runs

    func testReAddingAnOwnedEditionWhileItsRemovalRunsKeepsTheNewCopy() async throws {
        let service = TestHardcoverService()
        service.ownedListEntriesResult = [makeListRow(id: 77, bookId: 3, editionId: 500)]
        _ = try configured(service)
        let library = LibraryManager.shared
        await library.refreshAll()
        let entry = try XCTUnwrap(library.ownedEditions(for: 3).first)

        // Hardcover's reads lag, so the server copy does not show the re-add for a while.
        service.ownedListEntriesResult = []
        service.removeBookFromListDelay = .milliseconds(200)
        service.markEditionOwnedResult = 88

        library.setEditionOwned(entry, owned: false)
        let drain = Task { await MutationQueue.shared.processQueue() }
        await waitUntil { !service.removeBookFromListCalls.isEmpty }

        // The removal is in flight, so it cannot be cancelled. The add is queued behind it.
        library.setEditionOwned(EditionListEntry(bookId: 3, editionId: 500, format: .hardback), owned: true)
        await drain.value
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.removeBookFromListCalls, [77])
        XCTAssertEqual(service.markEditionOwnedCalls, [500])
        XCTAssertTrue(library.isEditionOwned(bookId: 3, editionId: 500), "The finished removal must not erase the re-added copy")
        XCTAssertEqual(library.listBookId(kind: .owned, bookId: 3, editionId: 500), 88)
    }

    // MARK: - Offline changes after a relaunch from the cache

    func testOfflineEditionChangesAndARemovalSurviveARelaunchFromTheCache() async throws {
        let service = TestHardcoverService()
        service.ownedListEntriesResult = [makeListRow(id: 77, bookId: 5, editionId: 600)]
        service.allUserBooksResult = [makeUserBook(id: 90, bookId: 4)]
        _ = try configured(service)
        let library = LibraryManager.shared
        await library.refreshAll()
        XCTAssertNotNil(library.book(withID: 4))
        let ownedRow = try XCTUnwrap(library.ownedEditions(for: 5).first)

        MutationQueue.shared.connectivityCheck = { false }
        library.setEditionOwned(EditionListEntry(bookId: 3, editionId: 500, format: .ebook), owned: true)
        library.setEditionOwned(ownedRow, owned: false)
        SyncManager.shared.enqueueDeleteUserBook(bookId: 4)
        library.removeBookOptimistically(id: 4)

        // Relaunch while still offline: memory is gone, the store and the queue remain.
        library.resetState()
        library.loadCachedLibraryIfNeeded()

        XCTAssertTrue(library.isEditionOwned(bookId: 3, editionId: 500), "A copy added offline still shows")
        XCTAssertFalse(library.isEditionOwned(bookId: 5, editionId: 600), "A copy removed offline stays removed")
        XCTAssertEqual(library.listBookId(kind: .owned, bookId: 5, editionId: 600), 77, "The queued removal can still find its row")
        XCTAssertNil(library.book(withID: 4), "A book removed offline does not come back from the cache")

        // Back online, everything syncs in order.
        MutationQueue.shared.connectivityCheck = { true }
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.markEditionOwnedCalls, [500])
        XCTAssertEqual(service.removeBookFromListCalls, [77])
        XCTAssertEqual(service.deleteUserBookCalls, [90])
    }

    func testAnUnsyncedCachedAddWithNothingQueuedIsDropped() async throws {
        let service = TestHardcoverService()
        _ = try configured(service)
        let library = LibraryManager.shared
        MutationQueue.shared.connectivityCheck = { false }
        library.setEditionWanted(EditionListEntry(bookId: 3, editionId: 500), wanted: true)
        XCTAssertTrue(library.isEditionWanted(bookId: 3, editionId: 500))

        // The add failed and was discarded from the failed list, so nothing will send it.
        MutationQueue.shared.cancelPending(type: "insert_wish_edition")
        library.resetState()
        library.loadCachedLibraryIfNeeded()

        XCTAssertFalse(library.isEditionWanted(bookId: 3, editionId: 500))
    }

    // MARK: - Journal entries

    func testQueuedJournalEntriesSurviveReopeningAndAreNotShownTwiceAfterSync() async throws {
        let service = TestHardcoverService()
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 3)
        _ = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }

        SyncManager.shared.enqueueInsertReadingJournal(bookId: 3, event: "note", entry: "Loved chapter two", privacySettingId: 3)

        // The detail screen is opened again (a new model) while still offline.
        let reopened = BookDetailModel()
        await reopened.load(bookId: 3, service: service)
        XCTAssertEqual(reopened.journal.map(\.entry), ["Loved chapter two"])

        // Synced, and Hardcover now returns the entry.
        MutationQueue.shared.connectivityCheck = { true }
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.insertJournalCalls.count, 1)
        var detail = makeUserBook(id: 5, bookId: 3)
        detail.reading_journals = [HardcoverReadingJournal(
            id: 41, event: "note", entry: "Loved chapter two", created_at: "2026-10-10T12:00:00Z",
            privacy_setting_id: 1, edition_id: nil
        )]
        service.userBookDetailResult = detail
        await reopened.load(bookId: 3, service: service)

        XCTAssertEqual(reopened.journal.map(\.id), [41], "The entry is shown once, from Hardcover")
    }

    // MARK: - [DJ] migration

    func testMigratedOwnedEditionsShowWhileHardcoverReadsLag() async throws {
        let service = TestHardcoverService()
        service.userListsResults = [[
            makeList(id: 50, name: "[DJ] Owned · Hardback", listBooks: [makeListBook(id: 1, bookId: 3)])
        ]]
        service.editionsByBookResult = [makeEdition(id: 500, bookId: 3)]
        service.markEditionOwnedResult = 4321
        _ = try configured(service)
        let migration = DJListMigrationManager.shared

        await migration.prepareMigration()
        XCTAssertEqual(migration.phase, .ready)
        // The Owned list read straight after the write does not show the new row yet.
        await migration.runMigration()

        XCTAssertEqual(service.markEditionOwnedCalls, [500])
        XCTAssertTrue(LibraryManager.shared.isEditionOwned(bookId: 3, editionId: 500))
        XCTAssertEqual(LibraryManager.shared.listBookId(kind: .owned, bookId: 3, editionId: 500), 4321)
    }
}
