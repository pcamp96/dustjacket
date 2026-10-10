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

    func testWishlistRowsComeFromTheNamedList() async throws {
        let (manager, service, _) = try configured()
        service.userListsResults = [[
            makeList(id: 9, name: "Something Else", listBooks: [makeListRow(id: 5, bookId: 3, editionId: 30)]),
            makeList(id: 10, name: HardcoverService.wishlistName, listBooks: [makeListRow(id: 6, bookId: 2, editionId: 20)])
        ]]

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
        // The server has the new row once the add has run, so the reload that follows keeps it.
        service.ownedListEntriesResult = [makeListRow(id: 321, bookId: 8, editionId: 80)]
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.markEditionOwnedCalls, [80])
        XCTAssertEqual(manager.listBookId(kind: .owned, bookId: 8, editionId: 80), 321)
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
}
