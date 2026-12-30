import XCTest
import SwiftData
@testable import Dustjacket

/// Regression tests for the final sync check: re-adding a book inside the settle window, detail edits that
/// outlive their queue rows, the offline detail cache, server checks that run while Hardcover's reads lag,
/// a migration interrupted by sign-out, and retries when Hardcover is unreachable on a live connection.
@MainActor
final class FinalCheckTests: XCTestCase {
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

    private func newBook(id: Int, status: Int = 1) -> Book {
        Book(from: makeBookModel(id: id)).with(statusId: .some(status))
    }

    private func read(id: Int, started: String, finished: String?, pages: Int? = nil) -> HardcoverUserBookRead {
        HardcoverUserBookRead(id: id, progress: nil, progress_pages: pages, progress_seconds: nil, started_at: started, finished_at: finished)
    }

    // MARK: - Re-adding a removed book

    func testABookReAddedInsideTheSettleWindowStaysAfterReloads() async throws {
        let service = TestHardcoverService()
        service.allUserBooksResult = [makeUserBook(id: 100, bookId: 3)]
        _ = try configured(service)
        let library = LibraryManager.shared
        await library.refreshAll()

        // Removed while online: the delete syncs.
        SyncManager.shared.enqueueDeleteUserBook(bookId: 3)
        library.removeBookOptimistically(id: 3)
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.deleteUserBookCalls, [100])

        // Added back seconds later. Hardcover's reads still return the deleted entry.
        service.userBookDetailResult = makeUserBook(id: 100, bookId: 3)
        service.insertUserBookResult = makeUserBook(id: 200, bookId: 3)
        SyncManager.shared.enqueueSetStatus(bookId: 3, statusId: 1)
        library.upsertBook(newBook(id: 3))
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.insertUserBookCalls.count, 1, "The deleted entry must not be adopted as the re-add")
        XCTAssertEqual(library.book(withID: 3)?.userBookId, 200)

        // A reload while the snapshot still has the deleted row and not the new one.
        await library.refreshAll()
        XCTAssertEqual(library.book(withID: 3)?.userBookId, 200, "The re-added book stays in the library")

        // Hardcover catches up.
        service.allUserBooksResult = [makeUserBook(id: 200, bookId: 3)]
        await library.refreshAll()
        XCTAssertEqual(library.book(withID: 3)?.userBookId, 200)
    }

    func testABookRemovedAndReAddedOfflineShowsAfterARelaunchFromTheCache() async throws {
        let service = TestHardcoverService()
        service.allUserBooksResult = [makeUserBook(id: 100, bookId: 3)]
        _ = try configured(service)
        let library = LibraryManager.shared
        await library.refreshAll()

        MutationQueue.shared.connectivityCheck = { false }
        SyncManager.shared.enqueueDeleteUserBook(bookId: 3)
        library.removeBookOptimistically(id: 3)
        SyncManager.shared.enqueueSetStatus(bookId: 3, statusId: 1)
        library.upsertBook(newBook(id: 3))

        library.resetState()
        library.loadCachedLibraryIfNeeded()

        XCTAssertNotNil(library.book(withID: 3), "The add queued after the removal wins")
    }

    // MARK: - Detail edits after their queue rows sync

    func testSavedNotesAndReadEditsStayAfterTheySyncAndAcrossALaggingReload() async throws {
        let service = TestHardcoverService()
        var detail = makeUserBook(id: 5, bookId: 3, reads: [
            read(id: 2, started: "2026-09-01", finished: "2026-09-20"),
            read(id: 1, started: "2026-08-01", finished: "2026-10-01", pages: 100)
        ])
        detail.private_notes = "A"
        service.userBookDetailResult = detail
        _ = try configured(service)
        LibraryManager.shared.addBookOptimistically(newBook(id: 3).with(userBookId: .some(5)))

        let model = BookDetailModel()
        await model.load(bookId: 3, service: service)

        SyncManager.shared.enqueueUpdatePrivacy(bookId: 3, privateNotes: "B")
        model.applyNotes("B", privacySettingId: nil)
        let finishDate = HardcoverReadInput(finishedAt: "2026-10-05")
        SyncManager.shared.enqueueEditRead(bookId: 3, readId: 1, input: finishDate)
        model.applyReadEdit(bookId: 3, readId: 1, input: finishDate)
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.updatePrivacyCalls.map(\.privateNotes), ["B"])

        // Another change rebuilds the overlays after the rows are gone.
        SyncManager.shared.enqueueInsertReadingJournal(bookId: 3, event: "note", entry: "Hi", privacySettingId: 3)
        model.refreshQueuedOverlays(bookId: 3)
        XCTAssertEqual(model.privateNotes, "B", "Synced notes must not fall back to the copy loaded before the save")
        XCTAssertEqual(model.reads.first { $0.id == 1 }?.finished_at, "2026-10-05")

        // A reload while Hardcover still returns the old copy.
        await model.load(bookId: 3, service: service)
        XCTAssertEqual(model.privateNotes, "B")
        XCTAssertEqual(model.reads.first { $0.id == 1 }?.finished_at, "2026-10-05")
        XCTAssertEqual(model.reads.first { $0.id == 1 }?.progress_pages, 100)
    }

    func testADeletedReadStaysGoneAfterItsDeleteSyncs() async throws {
        let service = TestHardcoverService()
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 3, reads: [
            read(id: 2, started: "2026-09-01", finished: "2026-09-20"),
            read(id: 1, started: "2026-08-01", finished: "2026-08-20")
        ])
        _ = try configured(service)
        LibraryManager.shared.addBookOptimistically(newBook(id: 3).with(userBookId: .some(5)))
        let model = BookDetailModel()
        await model.load(bookId: 3, service: service)

        SyncManager.shared.enqueueDeleteRead(bookId: 3, readId: 2)
        model.applyReadDeleted(bookId: 3, readId: 2)
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.deleteReadCalls, [2])

        model.refreshQueuedOverlays(bookId: 3)
        XCTAssertEqual(model.reads.map(\.id), [1])
        await model.load(bookId: 3, service: service)
        XCTAssertEqual(model.reads.map(\.id), [1], "A lagging reload does not bring the deleted read back")
    }

    // MARK: - Offline detail cache

    func testTheOfflineCopyIsTheLastSavedTextAndIncludesReads() async throws {
        let service = TestHardcoverService()
        var detail = makeUserBook(id: 5, bookId: 3, reads: [read(id: 1, started: "2026-08-01", finished: "2026-08-20")])
        detail.private_notes = "A"
        service.allUserBooksResult = [detail]
        service.userBookDetailResult = detail
        _ = try configured(service)
        await LibraryManager.shared.refreshAll()

        let online = BookDetailModel()
        await online.load(bookId: 3, service: service)
        SyncManager.shared.enqueueUpdatePrivacy(bookId: 3, privateNotes: "B")
        online.applyNotes("B", privacySettingId: nil)
        SyncManager.shared.enqueueUpdateUserBookReview(bookId: 3, reviewText: "Great", hasSpoilers: false)
        online.applyReview(text: "Great", hasSpoilers: false)
        await MutationQueue.shared.processQueue()

        // Reopened inside the lag window: Hardcover still has "A", which must not replace the cached "B".
        let reopened = BookDetailModel()
        await reopened.load(bookId: 3, service: service)
        XCTAssertEqual(reopened.privateNotes, "B")

        // Later, offline.
        service.fetchUserBookDetailError = URLError(.notConnectedToInternet)
        let offline = BookDetailModel()
        await offline.load(bookId: 3, service: service)
        XCTAssertTrue(offline.canEditUserText)
        XCTAssertEqual(offline.privateNotes, "B", "The editor starts from the user's last saved notes")
        XCTAssertEqual(offline.reviewText, "Great")
        XCTAssertEqual(offline.reads.map(\.id), [1], "Reads can be seen offline")

        // A read edited offline syncs later.
        MutationQueue.shared.connectivityCheck = { false }
        let input = HardcoverReadInput(finishedAt: "2026-08-22")
        SyncManager.shared.enqueueEditRead(bookId: 3, readId: 1, input: input)
        offline.applyReadEdit(bookId: 3, readId: 1, input: input)
        XCTAssertEqual(offline.reads.first?.finished_at, "2026-08-22")
        MutationQueue.shared.connectivityCheck = { true }
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.updateReadCalls.map(\.id), [1])
    }

    // MARK: - Server checks during read lag

    func testStartingAgainAfterDeletingTheOpenReadDoesNotReuseTheDeletedRead() async throws {
        let service = TestHardcoverService()
        // Hardcover's reads still list the deleted open read.
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 3, reads: [makeRead(id: 7, finished: nil)])
        service.insertReadResult = 8
        _ = try configured(service)
        LibraryManager.shared.addBookOptimistically(newBook(id: 3, status: 2).with(userBookId: .some(5), openReadId: .some(7)))

        SyncManager.shared.enqueueDeleteRead(bookId: 3, readId: 7)
        SyncManager.shared.enqueueUpdateUserBookRead(bookId: 3, progressPages: 10)
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.deleteReadCalls, [7])
        XCTAssertTrue(service.updateReadCalls.isEmpty, "The deleted read is never updated")
        XCTAssertEqual(service.insertReadCalls.count, 1, "The book is still Currently Reading, so a read is opened")
        XCTAssertEqual(service.insertReadCalls.first?.read.progressPages, 10)
        XCTAssertEqual(LibraryManager.shared.openReadId(for: 3), 8)
    }

    func testAnOpenReadInsertThatMayHaveAppliedIsNotReplayedBeforeReadsCatchUp() async throws {
        let service = TestHardcoverService()
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 3, reads: [])
        service.insertReadError = URLError(.timedOut)
        _ = try configured(service)
        LibraryManager.shared.addBookOptimistically(newBook(id: 3, status: 2).with(userBookId: .some(5)))

        SyncManager.shared.enqueueUpdateUserBookRead(bookId: 3, progressPages: 10)
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.insertReadCalls.count, 1)

        // A pull to refresh straight away would see no read yet and insert a second one.
        service.insertReadError = nil
        await MutationQueue.shared.processQueue(userInitiated: true)
        XCTAssertEqual(service.insertReadCalls.count, 1, "The replay waits for Hardcover's reads to catch up")
    }

    func testAnEditionReAddedAfterItsRemovalSyncedIsNotAdoptedFromALaggingRead() async throws {
        let service = TestHardcoverService()
        service.ownedListEntriesResult = [makeListRow(id: 77, bookId: 3, editionId: 500)]
        service.markEditionOwnedResult = 88
        _ = try configured(service)
        let library = LibraryManager.shared
        await library.refreshAll()
        let entry = try XCTUnwrap(library.ownedEditions(for: 3).first)

        library.setEditionOwned(entry, owned: false)
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.removeBookFromListCalls, [77])

        // The Owned-list read still returns row 77.
        library.setEditionOwned(EditionListEntry(bookId: 3, editionId: 500, format: .hardback), owned: true)
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.markEditionOwnedCalls, [500], "The removed row is not adopted, so the edition is owned again")
        XCTAssertEqual(library.listBookId(kind: .owned, bookId: 3, editionId: 500), 88)
    }

    // MARK: - Unreachable on a live connection

    func testAWriteThatCouldNotReachHardcoverIsRetriedWhileStillConnected() async throws {
        let service = TestHardcoverService()
        service.updatePrivacyError = URLError(.cannotFindHost)
        _ = try configured(service)
        MutationQueue.shared.unreachableRetryDelay = 0.1
        LibraryManager.shared.addBookOptimistically(newBook(id: 3).with(userBookId: .some(5)))

        SyncManager.shared.enqueueUpdatePrivacy(bookId: 3, privateNotes: "Notes")
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.updatePrivacyCalls.count, 1)

        service.updatePrivacyError = nil
        await waitUntil { service.updatePrivacyCalls.count == 2 }
        await waitForQueueToSettle()
        XCTAssertEqual(service.updatePrivacyCalls.count, 2, "The queue retries on its own")
        XCTAssertEqual(MutationQueue.shared.pendingCount(), 0)
    }

    // MARK: - [DJ] migration and sign-out

    func testSigningOutDuringTheMigrationStopsItBeforeTheNextWrite() async throws {
        let service = TestHardcoverService()
        service.userListsResults = [[
            makeList(id: 50, name: "[DJ] Want · Hardback", listBooks: [makeListBook(id: 1, bookId: 3)])
        ]]
        service.editionsByBookResult = [makeEdition(id: 500, bookId: 3)]
        service.insertUserBookResult = makeUserBook(id: 200, bookId: 3)
        _ = try configured(service)
        let migration = DJListMigrationManager.shared
        await migration.prepareMigration()
        XCTAssertEqual(migration.phase, .ready)
        XCTAssertEqual(migration.plan.actions.count, 2)

        service.insertUserBookDelay = .milliseconds(300)
        let run = Task { await migration.runMigration() }
        await waitUntil { !service.insertUserBookCalls.isEmpty }
        // Sign-out resets the managers while the first write is in flight.
        migration.reset()
        LibraryManager.shared.resetState()
        await run.value

        XCTAssertTrue(service.addEditionToListCalls.isEmpty, "The old plan's remaining writes are not sent")
        XCTAssertNil(LibraryManager.shared.book(withID: 3), "The old account's book is not put in the new session")
        XCTAssertEqual(migration.phase, .idle)
    }

    // MARK: - Migration progress shown to the user

    func testMigrationReportsEachStepAndClearsItsStatusWhenDone() async throws {
        let service = TestHardcoverService()
        service.userListsResults = [[
            makeList(id: 50, name: "[DJ] Want · Hardback", listBooks: [
                makeListBook(id: 1, bookId: 3),
                makeListBook(id: 2, bookId: 4),
            ])
        ]]
        service.editionsByBookResult = [makeEdition(id: 500, bookId: 3)]
        service.insertUserBookResult = makeUserBook(id: 200, bookId: 3)
        _ = try configured(service)
        let migration = DJListMigrationManager.shared

        await migration.prepareMigration()
        XCTAssertEqual(migration.phase, .ready)
        XCTAssertEqual(migration.stepTotal, 2, "One edition lookup per book is counted")
        XCTAssertEqual(migration.stepCompleted, 2)
        XCTAssertNil(migration.statusText, "No status line once the preview is ready")
        XCTAssertNil(migration.currentItem)
        XCTAssertFalse(migration.isDetecting)

        service.insertUserBookDelay = .milliseconds(300)
        let run = Task { await migration.runMigration() }
        await waitUntil { !service.insertUserBookCalls.isEmpty }
        XCTAssertEqual(migration.phase, .running)
        XCTAssertEqual(migration.statusText, "Applying changes")
        XCTAssertNotNil(migration.currentItem, "The book being migrated is named")
        await run.value

        XCTAssertEqual(migration.phase, .finished)
        XCTAssertNil(migration.statusText)
        XCTAssertNil(migration.currentItem)
    }
}
