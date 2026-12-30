import XCTest
import SwiftData
@testable import Dustjacket

/// Regression tests for the offline queue: connectivity, removal, dependents, sign-out, and the writes
/// that used to go straight to Hardcover (notes, privacy, read history, goals).
@MainActor
final class OfflineQueueTests: XCTestCase {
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

    private func persisted(_ context: ModelContext) throws -> [PendingMutation] {
        try context.fetch(FetchDescriptor<PendingMutation>(sortBy: [SortDescriptor(\.createdAt)]))
    }

    private func libraryBook(id: Int, userBookId: Int?, openReadId: Int? = nil, status: Int = 2) -> Book {
        Book(from: makeBookModel(id: id)).with(statusId: .some(status), userBookId: .some(userBookId), openReadId: .some(openReadId))
    }

    // MARK: - Connectivity

    func testOfflineEditsDoNotSpendTheHeadRowsRetries() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }

        SyncManager.shared.enqueueSetStatus(bookId: 3, statusId: 2)
        for page in 1...6 {
            SyncManager.shared.enqueueInsertReadingJournal(bookId: 3, event: "progress", entry: "\(page)", privacySettingId: 3)
            await MutationQueue.shared.processQueue()
        }

        XCTAssertTrue(service.insertUserBookCalls.isEmpty, "Nothing is sent while offline")
        XCTAssertTrue(try persisted(context).allSatisfy { $0.status == "pending" && $0.retryCount == 0 })

        // Back online, the whole session drains in order.
        MutationQueue.shared.connectivityCheck = { true }
        service.insertUserBookResult = makeUserBook(id: 40, bookId: 3)
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.insertUserBookCalls.count, 1)
        XCTAssertEqual(service.insertJournalCalls.count, 6)
        XCTAssertTrue(try persisted(context).isEmpty)
    }

    func testANotConnectedErrorKeepsTheRowPendingWithoutCountingAnAttempt() async throws {
        let service = TestHardcoverService()
        service.insertJournalError = URLError(.notConnectedToInternet)
        let context = try configured(service)

        SyncManager.shared.enqueueInsertReadingJournal(bookId: 1, event: "note", entry: nil, privacySettingId: 3)
        for _ in 0..<(MutationQueue.maxTransientAttempts + 2) {
            await MutationQueue.shared.processQueue(userInitiated: true)
        }

        let row = try XCTUnwrap(try persisted(context).first)
        XCTAssertEqual(row.status, "pending")
        XCTAssertEqual(row.retryCount, 0)
    }

    func testCancellationBeforeSendingLeavesTheRowPending() async throws {
        let service = TestHardcoverService()
        service.insertJournalError = CancellationError()
        let context = try configured(service)

        SyncManager.shared.enqueueInsertReadingJournal(bookId: 1, event: "note", entry: nil, privacySettingId: 3)
        await MutationQueue.shared.processQueue()

        let row = try XCTUnwrap(try persisted(context).first)
        XCTAssertEqual(row.status, "pending")
        XCTAssertEqual(row.retryCount, 0)
    }

    func testACountedFailureWaitsForBackoffUnlessTheUserRetries() async throws {
        let service = TestHardcoverService()
        service.insertJournalError = GraphQLClientError.rateLimited(retryAfter: nil)
        _ = try configured(service)

        SyncManager.shared.enqueueInsertReadingJournal(bookId: 1, event: "note", entry: nil, privacySettingId: 3)
        await MutationQueue.shared.processQueue()
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.insertJournalCalls.count, 1, "An automatic trigger waits for the backoff")

        await MutationQueue.shared.processQueue(userInitiated: true)
        XCTAssertEqual(service.insertJournalCalls.count, 2)
    }

    // MARK: - Removing something whose add may have been sent

    /// The queue holds a write that may have been sent for two seconds, then tries by itself.
    private func waitForTheRetry(in context: ModelContext) async {
        for _ in 0..<100 where (try? persisted(context).isEmpty) != true {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    func testRemovingABookAfterItsAddTimedOutRemovesItFromHardcover() async throws {
        let service = TestHardcoverService()
        service.insertUserBookError = URLError(.timedOut)
        let context = try configured(service)
        MutationQueue.shared.readLagRetryDelay = 0
        defer { MutationQueue.shared.readLagRetryDelay = 15 }
        SyncManager.shared.enqueueSetStatus(bookId: 3, statusId: 1)
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.insertUserBookCalls.count, 1)

        // It did reach Hardcover.
        service.insertUserBookError = nil
        service.userBookDetailResult = makeUserBook(id: 77, bookId: 3, status: 1)
        SyncManager.shared.enqueueDeleteUserBook(bookId: 3)
        await waitForTheRetry(in: context)

        XCTAssertEqual(service.deleteUserBookCalls, [77])
        XCTAssertTrue(try persisted(context).isEmpty)
    }

    func testUndoingAnOwnedCopyAfterItsAddTimedOutRemovesItFromHardcover() async throws {
        let service = TestHardcoverService()
        service.markEditionOwnedError = URLError(.timedOut)
        let context = try configured(service)
        MutationQueue.shared.readLagRetryDelay = 0
        defer { MutationQueue.shared.readLagRetryDelay = 15 }
        let entry = EditionListEntry(bookId: 3, editionId: 30)
        LibraryManager.shared.setEditionOwned(entry, owned: true)
        await MutationQueue.shared.processQueue()

        service.markEditionOwnedError = nil
        service.ownedListEntriesResult = [makeListRow(id: 4000, bookId: 3, editionId: 30)]
        LibraryManager.shared.setEditionOwned(entry, owned: false)
        XCTAssertFalse(LibraryManager.shared.isEditionOwned(bookId: 3, editionId: 30))
        await waitForTheRetry(in: context)

        XCTAssertEqual(service.removeBookFromListCalls, [4000])
        XCTAssertEqual(service.markEditionOwnedCalls.count, 1, "Marking it again would toggle it")
    }

    func testAnAddThatNeverLeftThePhoneIsStillJustCancelled() async throws {
        let service = TestHardcoverService()
        service.insertUserBookError = URLError(.notConnectedToInternet)
        let context = try configured(service)
        SyncManager.shared.enqueueSetStatus(bookId: 3, statusId: 1)
        await MutationQueue.shared.processQueue()
        SyncManager.shared.enqueueDeleteUserBook(bookId: 3)
        XCTAssertTrue(try persisted(context).isEmpty)
    }

    func testARemovalWithNoRowIdAsksHardcover() async throws {
        let service = TestHardcoverService()
        service.wishlistEntriesResult = [makeListRow(id: 4100, bookId: 3, editionId: 30)]
        _ = try configured(service)
        SyncManager.shared.enqueueDeleteListRow(kind: .wish, bookId: 3, editionId: 30, listBookId: nil)
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.removeBookFromListCalls, [4100])
    }

    /// The queue's table as versions before 1.0 saved it.
    enum OldStore {
        @Model
        final class PendingMutation {
            var id: UUID
            var mutationType: String
            var payload: Data
            var createdAt: Date
            var status: String
            var retryCount: Int
            var lastError: String?

            init(mutationType: String, payload: Data) {
                id = UUID()
                self.mutationType = mutationType
                self.payload = payload
                createdAt = .now
                status = "pending"
                retryCount = 2
            }
        }
    }

    func testAStoreFromAnOlderVersionOpensWithItsQueuedChanges() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "old-\(UUID().uuidString).store")
        defer {
            for suffix in ["", "-shm", "-wal"] { try? FileManager.default.removeItem(atPath: file.path + suffix) }
        }
        do {
            let schema = Schema([OldStore.PendingMutation.self])
            let old = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: file))
            old.mainContext.insert(OldStore.PendingMutation(mutationType: "update_user_book", payload: Data("{}".utf8)))
            try old.mainContext.save()
        }
        let schema = Schema(AppEnvironment.schemaModels)
        let opened = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, url: file))
        let rows = try opened.mainContext.fetch(FetchDescriptor<PendingMutation>())
        XCTAssertEqual(rows.map(\.mutationType), ["update_user_book"])
        XCTAssertEqual(rows.first?.retryCount, 2)
        XCTAssertEqual(rows.first?.mayHaveBeenSent, false)
    }

    // MARK: - Removing a book

    func testRemovingASyncedBookSendsTheDeleteAfterTheOptimisticRemoval() async throws {
        let service = TestHardcoverService()
        _ = try configured(service)
        let library = LibraryManager.shared
        library.addBookOptimistically(libraryBook(id: 4, userBookId: 90))

        // The detail screen enqueues, then removes the book from the library at once.
        SyncManager.shared.enqueueDeleteUserBook(bookId: 4)
        library.removeBookOptimistically(id: 4)
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.deleteUserBookCalls, [90])
    }

    func testDeleteQueuedWhileTheInsertIsInFlightUsesTheInsertedId() async throws {
        let service = TestHardcoverService()
        service.insertUserBookResult = makeUserBook(id: 555, bookId: 4)
        service.insertUserBookDelay = .milliseconds(200)
        _ = try configured(service)
        let library = LibraryManager.shared
        library.addBookOptimistically(libraryBook(id: 4, userBookId: nil, status: 1))

        SyncManager.shared.enqueueSetStatus(bookId: 4, statusId: 1)
        let drain = Task { await MutationQueue.shared.processQueue() }
        await waitUntil { !service.insertUserBookCalls.isEmpty }

        // The insert is running, so it cannot be cancelled. The delete is queued behind it.
        SyncManager.shared.enqueueDeleteUserBook(bookId: 4)
        library.removeBookOptimistically(id: 4)
        await drain.value
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.deleteUserBookCalls, [555])
        XCTAssertNil(library.book(withID: 4), "The finished insert must not bring the removed book back")
    }

    func testDeleteFindsTheEntryOnHardcoverWhenLocalStateHasNoId() async throws {
        let service = TestHardcoverService()
        service.userBookDetailByBookId[4] = makeUserBook(id: 77, bookId: 4)
        let context = try configured(service)
        context.insert(PendingMutation(mutationType: "delete_user_book", payload: try JSONEncoder().encode(MutationPayload(bookId: 4))))
        try context.save()

        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.deleteUserBookCalls, [77])
    }

    func testRemovingABookDropsItsQueuedEdits() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }
        LibraryManager.shared.addBookOptimistically(libraryBook(id: 4, userBookId: 90))

        SyncManager.shared.enqueueUpdateUserBook(bookId: 4, rating: 4)
        SyncManager.shared.enqueueUpdatePrivacy(bookId: 4, privateNotes: "x")
        SyncManager.shared.enqueueDeleteUserBook(bookId: 4)

        XCTAssertEqual(try persisted(context).map(\.mutationType), ["delete_user_book"])
    }

    // MARK: - Dependents of a failed parent

    func testDependentsWaitBehindAFailedInsertAndRunAfterItsRetry() async throws {
        let service = TestHardcoverService()
        service.insertUserBookError = GraphQLClientError.graphQLErrors(["Temporarily refused"])
        service.insertUserBookResult = makeUserBook(id: 555, bookId: 3)
        let context = try configured(service)

        SyncManager.shared.enqueueSetStatus(bookId: 3, statusId: 2)
        SyncManager.shared.enqueueUpdateUserBook(bookId: 3, rating: 4)
        SyncManager.shared.enqueueUpdateUserBookReview(bookId: 3, reviewText: "Great", hasSpoilers: false)
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(try persisted(context).map(\.status), ["failed", "pending", "pending"],
                       "Dependents wait instead of failing with an unresolved id")
        XCTAssertTrue(service.updateUserBookCalls.isEmpty)

        service.insertUserBookError = nil
        let failed = try XCTUnwrap(MutationQueue.shared.failedMutations().first)
        await MutationQueue.shared.retryFailedMutation(id: failed.id)

        XCTAssertTrue(try persisted(context).isEmpty)
        XCTAssertEqual(service.updateUserBookCalls.first?.id, 555)
        XCTAssertEqual(service.updateReviewCalls.first?.id, 555)
    }

    func testInterruptedInsertThatReconcilesIsReplayedOnLaunch() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        context.insert(PendingMutation(mutationType: "insert_user_book", payload: try JSONEncoder().encode(
            MutationPayload(bookId: 3, statusId: 2)
        ), status: "processing"))
        context.insert(PendingMutation(mutationType: "mark_edition_owned", payload: try JSONEncoder().encode(
            MutationPayload(bookId: 3, editionId: 30)
        ), status: "processing"))
        try context.save()

        MutationQueue.shared.configure(service: service, context: context)

        XCTAssertEqual(try persisted(context).map(\.status), ["pending", "pending"])
    }

    // MARK: - Ordering and sign-out

    func testAConnectionThatComesBackWhileTheQueueWindsUpSendsTheRest() async throws {
        let service = TestHardcoverService()
        service.insertJournalDelay = .milliseconds(100)
        service.fetchAllUserBooksDelay = .milliseconds(1_000)
        let context = try configured(service)
        for (bookId, event) in [(1, "a"), (2, "b")] {
            let payload = MutationPayload(bookId: bookId, journalEvent: event, privacySettingId: 1)
            context.insert(PendingMutation(mutationType: "insert_reading_journal", payload: try JSONEncoder().encode(payload)))
        }
        try context.save()

        let first = Task { await MutationQueue.shared.processQueue() }
        await waitUntil { service.insertJournalCalls.count == 1 }
        MutationQueue.shared.connectivityCheck = { false }
        // "a" goes through, the queue stops, and it reloads the library.
        try await Task.sleep(for: .milliseconds(800))
        MutationQueue.shared.connectivityCheck = { true }
        await MutationQueue.shared.processQueue(userInitiated: true)
        await first.value

        XCTAssertEqual(service.insertJournalCalls.map(\.event), ["a", "b"])
        XCTAssertTrue(try persisted(context).isEmpty)
    }

    func testAWriteQueuedDuringADrainIsNotStranded() async throws {
        let service = TestHardcoverService()
        service.insertJournalDelay = .milliseconds(150)
        let context = try configured(service)

        SyncManager.shared.enqueueInsertReadingJournal(bookId: 1, event: "a", entry: nil, privacySettingId: 3)
        let first = Task { await MutationQueue.shared.processQueue() }
        await waitUntil { service.insertJournalCalls.count == 1 }

        context.insert(PendingMutation(mutationType: "insert_reading_journal", payload: try JSONEncoder().encode(
            MutationPayload(bookId: 1, journalEvent: "b", privacySettingId: 1)
        )))
        try context.save()
        await MutationQueue.shared.processQueue()
        await first.value

        XCTAssertEqual(service.insertJournalCalls.map(\.event), ["a", "b"])
    }

    func testSignOutDuringAnInFlightInsertDoesNotLeakIntoTheNextSession() async throws {
        let service = TestHardcoverService()
        service.insertUserBookResult = makeUserBook(id: 555, bookId: 3)
        service.insertUserBookDelay = .milliseconds(200)
        _ = try configured(service)

        SyncManager.shared.enqueueSetStatus(bookId: 3, statusId: 2)
        let drain = Task { await MutationQueue.shared.processQueue() }
        await waitUntil { !service.insertUserBookCalls.isEmpty }

        MutationQueue.shared.resetState()
        LibraryManager.shared.resetState()
        await drain.value

        XCTAssertNil(LibraryManager.shared.book(withID: 3), "The old account's insert must not write into the reset library")
        XCTAssertNil(LibraryManager.shared.knownUserBookId(for: 3))
    }

    func testTheQueueAcceptsWritesAfterBeingReconfigured() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }

        // Sign-out clears the configuration. The next sign-in configures it again.
        MutationQueue.shared.resetState(clearConfiguration: true)
        MutationQueue.shared.configure(service: service, context: context)
        SyncManager.shared.enqueueInsertReadingJournal(bookId: 1, event: "note", entry: nil, privacySettingId: 3)

        XCTAssertEqual(try persisted(context).count, 1)
    }

    // MARK: - Reads

    func testALegacyFinishedReadInsertSendsNothing() async throws {
        // Older builds queued a finished read after the Read status. Hardcover finishes the read itself
        // when the status changes, so the row has nothing left to do.
        let service = TestHardcoverService()
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 3, reads: [makeRead(id: 808, finished: "2026-10-10")], status: 3)
        let context = try configured(service)
        LibraryManager.shared.addBookOptimistically(libraryBook(id: 3, userBookId: 5, status: 3))

        context.insert(PendingMutation(mutationType: "insert_user_book_read", payload: try JSONEncoder().encode(
            MutationPayload(bookId: 3, finishedAt: "2026-10-10")
        )))
        try context.save()
        await MutationQueue.shared.processQueue()

        XCTAssertTrue(service.insertReadCalls.isEmpty)
        XCTAssertTrue(service.updateReadCalls.isEmpty)
        XCTAssertTrue(try persisted(context).isEmpty)
    }

    func testALegacyFinishUpdateWithNoOpenReadLeftSendsNothing() async throws {
        let service = TestHardcoverService()
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 3, reads: [makeRead(id: 808, finished: "2026-10-10")], status: 3)
        let context = try configured(service)
        LibraryManager.shared.addBookOptimistically(libraryBook(id: 3, userBookId: 5, status: 3))

        context.insert(PendingMutation(mutationType: "update_user_book_read", payload: try JSONEncoder().encode(
            MutationPayload(bookId: 3, finishedAt: "2026-10-10")
        )))
        try context.save()
        await MutationQueue.shared.processQueue()

        XCTAssertTrue(service.insertReadCalls.isEmpty)
        XCTAssertTrue(service.updateReadCalls.isEmpty)
        XCTAssertTrue(try persisted(context).isEmpty)
    }

    func testAQueuedOpenReadIsStillKnownAfterARelaunch() throws {
        let service = TestHardcoverService()
        _ = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }
        let book = libraryBook(id: 3, userBookId: 5, status: 1)
        LibraryManager.shared.addBookOptimistically(book)

        ReadingProgressManager.shared.start(book: book)
        // A relaunch loses in-memory flags. The queue still says a read is open.
        LibraryManager.shared.resetState()
        LibraryManager.shared.addBookOptimistically(book.with(statusId: .some(2)))
        XCTAssertTrue(LibraryManager.shared.hasOpenRead(bookId: 3))

        ReadingProgressManager.shared.finish(book: book)
        let readWrites = MutationQueue.shared.pendingReadWrites(bookId: 3)
        XCTAssertEqual(readWrites.map(\.type), ["update_user_book", "update_user_book"],
                       "Only status changes: Hardcover opens and finishes the read itself")
        XCTAssertEqual(readWrites.map(\.payload.statusId), [2, 3])
        XCTAssertFalse(MutationQueue.shared.hasPending(type: "insert_user_book_read"))
        XCTAssertFalse(LibraryManager.shared.hasOpenRead(bookId: 3))
    }

    func testReadHistoryEditIsQueuedWithExplicitNulls() async throws {
        let service = TestHardcoverService()
        _ = try configured(service)

        SyncManager.shared.enqueueEditRead(bookId: 3, readId: 70, input: HardcoverReadInput(
            startedAt: "2026-01-02", progressPages: 40, clearing: [.finishedAt]
        ))
        await MutationQueue.shared.processQueue()

        let call = try XCTUnwrap(service.updateReadCalls.first)
        XCTAssertEqual(call.id, 70)
        XCTAssertEqual(call.read.startedAt, "2026-01-02")
        XCTAssertEqual(call.read.progressPages, 40)
        XCTAssertTrue(call.read.variables["finished_at"] is NSNull)
    }

    func testEditsOfOneReadAreMergedAndADeleteDropsThem() throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }

        SyncManager.shared.enqueueEditRead(bookId: 3, readId: 70, input: HardcoverReadInput(startedAt: "2026-01-02"))
        SyncManager.shared.enqueueEditRead(bookId: 3, readId: 70, input: HardcoverReadInput(progressPages: 9))
        XCTAssertEqual(try persisted(context).count, 1)
        let merged = try XCTUnwrap(MutationQueue.shared.pendingPayloads(type: "update_user_book_read_by_id", bookId: 3).first)
        XCTAssertEqual(merged.startedAt, "2026-01-02")
        XCTAssertEqual(merged.progressPages, 9)

        SyncManager.shared.enqueueDeleteRead(bookId: 3, readId: 70)
        XCTAssertEqual(try persisted(context).map(\.mutationType), ["delete_user_book_read"])
    }

    func testMergingReadEditsKeepsClearsAndLatestValues() {
        let first = MutationPayload(startedAt: "2026-01-01", finishedAt: "2026-02-01", readId: 1)
        let second = MutationPayload(readId: 1, clearFields: ["finished_at"])
        let merged = MutationQueue.mergeReadEdit(first, second)
        XCTAssertEqual(merged.startedAt, "2026-01-01")
        XCTAssertNil(merged.finishedAt)
        XCTAssertEqual(merged.clearFields, ["finished_at"])

        let third = MutationPayload(finishedAt: "2026-03-01", readId: 1)
        let again = MutationQueue.mergeReadEdit(merged, third)
        XCTAssertEqual(again.finishedAt, "2026-03-01")
        XCTAssertNil(again.clearFields)
    }

    func testDeletingAReadThatIsAlreadyGoneSucceeds() async throws {
        let service = TestHardcoverService()
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 3, reads: [makeRead(id: 1, finished: "2026-01-01")])
        let context = try configured(service)

        SyncManager.shared.enqueueDeleteRead(bookId: 3, readId: 70)
        await MutationQueue.shared.processQueue()

        XCTAssertTrue(service.deleteReadCalls.isEmpty)
        XCTAssertTrue(try persisted(context).isEmpty)
    }

    func testAPastReadIsInsertedEvenWhileAnotherReadIsOpen() async throws {
        let service = TestHardcoverService()
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 3, reads: [makeRead(id: 808, finished: nil)])
        service.allUserBooksResult = [makeUserBook(id: 5, bookId: 3, reads: [makeRead(id: 808, finished: nil)])]
        _ = try configured(service)
        LibraryManager.shared.addBookOptimistically(libraryBook(id: 3, userBookId: 5, openReadId: 808))

        SyncManager.shared.enqueueAddPastRead(bookId: 3, editionId: nil, input: HardcoverReadInput(
            startedAt: "2020-01-01", finishedAt: "2020-02-01"
        ))
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.insertReadCalls.first?.read.finishedAt, "2020-02-01")
        XCTAssertTrue(service.updateReadCalls.isEmpty, "A past read never closes the current one")
        XCTAssertEqual(LibraryManager.shared.openReadId(for: 3), 808)
    }

    // MARK: - The saved library

    /// Saves a library with two owned copies and a book on the wishlist only, then forgets it, as a relaunch does.
    private func relaunch(after service: TestHardcoverService) async throws -> ModelContext {
        service.allUserBooksResult = [makeUserBook(id: 11, bookId: 1, title: "Mine")]
        service.ownedListEntriesResult = [makeListRow(id: 1000, bookId: 1, editionId: 10), makeListRow(id: 1001, bookId: 1, editionId: 11)]
        service.wishlistEntriesResult = [makeListRow(id: 1002, bookId: 2, editionId: 20, title: "Wanted")]
        let context = try configured(service)
        let loaded = await LibraryManager.shared.refreshAll()
        XCTAssertTrue(loaded)
        LibraryManager.shared.resetState()
        return context
    }

    func testTheSavedLibraryShowsBeforeHardcoverAnswers() async throws {
        _ = try await relaunch(after: TestHardcoverService())
        let library = LibraryManager.shared
        library.loadCachedLibraryIfNeeded()

        XCTAssertEqual(library.book(withID: 1)?.title, "Mine")
        XCTAssertEqual(library.anyBook(withID: 2)?.title, "Wanted", "A book only on the wishlist keeps its title")
        XCTAssertNil(library.book(withID: 2), "It is still not a library entry")
        XCTAssertNil(library.lastSuccessfulLoad, "Not counted as a load, so the real one still runs")
    }

    func testAChangeBeforeTheFirstLoadKeepsTheOtherSavedCopies() async throws {
        let service = TestHardcoverService()
        let context = try await relaunch(after: service)
        MutationQueue.shared.connectivityCheck = { false }
        let library = LibraryManager.shared
        // Nothing loaded yet, not even the saved copy.
        library.setEditionOwned(EditionListEntry(bookId: 3, editionId: 30), owned: true)
        XCTAssertEqual(try context.fetch(FetchDescriptor<CachedListEdition>()).count, 4)

        // The load fails, and the app is closed and opened again.
        library.resetState()
        library.loadCachedLibraryIfNeeded()
        XCTAssertTrue(library.isEditionOwned(bookId: 1, editionId: 10))
        XCTAssertTrue(library.isEditionOwned(bookId: 1, editionId: 11))
        XCTAssertTrue(library.isEditionWanted(bookId: 2, editionId: 20))
        XCTAssertTrue(library.isEditionOwned(bookId: 3, editionId: 30), "The new copy is still queued")
    }

    func testQueuedChangesStayOnTopOfTheSavedLibraryAndServerValuesReplaceTheRest() async throws {
        let service = TestHardcoverService()
        _ = try await relaunch(after: service)
        MutationQueue.shared.connectivityCheck = { false }
        let library = LibraryManager.shared
        library.loadCachedLibraryIfNeeded()
        let first = try XCTUnwrap(library.ownedEditionsByBook[1]?.first { $0.editionId == 10 })
        library.setEditionOwned(first, owned: false)

        // Meanwhile the title and the other copy changed on Hardcover.
        service.allUserBooksResult = [makeUserBook(id: 11, bookId: 1, title: "Mine, Renamed")]
        service.ownedListEntriesResult = [makeListRow(id: 1000, bookId: 1, editionId: 10)]
        let loaded = await library.refreshAll()
        XCTAssertTrue(loaded)
        XCTAssertFalse(library.isEditionOwned(bookId: 1, editionId: 10), "The queued removal still counts")
        XCTAssertFalse(library.isEditionOwned(bookId: 1, editionId: 11), "Removed on Hardcover")
        XCTAssertEqual(library.book(withID: 1)?.title, "Mine, Renamed")
    }

    func testSigningOutLeavesNoSavedLibrary() async throws {
        let context = try await relaunch(after: TestHardcoverService())
        SessionCleanup.signOut(context: context)
        LibraryManager.shared.configure(service: TestHardcoverService(), context: context)
        LibraryManager.shared.loadCachedLibraryIfNeeded()
        XCTAssertTrue(LibraryManager.shared.books.isEmpty)
        XCTAssertTrue(LibraryManager.shared.ownedEditionsByBook.isEmpty)
        XCTAssertNil(LibraryManager.shared.anyBook(withID: 2))
    }

    /// Adding a shelf to a large collection. The limit is generous: it's there to catch work done once per copy again.
    func testAddingManyCopiesToALargeCollectionIsQuick() async throws {
        let service = TestHardcoverService()
        service.ownedListEntriesResult = (1...1_000).map { makeListRow(id: 10_000 + $0, bookId: $0, editionId: $0) }
        let context = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }
        let library = LibraryManager.shared
        let loaded = await library.refreshAll()
        XCTAssertTrue(loaded)

        let started = ContinuousClock.now
        for id in 2_001...2_080 {
            library.setEditionOwned(EditionListEntry(bookId: id, editionId: id), owned: true, book: Book(from: makeBookModel(id: id)))
        }
        let took = ContinuousClock.now - started
        print("Added 80 books to 1,000 copies in \(took)")
        XCTAssertLessThan(took, .seconds(5))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<CachedListEdition>()), 1_080)
    }

    // MARK: - Newer local edits

    func testAStatusChosenAfterAddingABookSurvivesTheSync() async throws {
        let service = TestHardcoverService()
        // The add's reply still has the first status and no rating.
        service.insertUserBookResult = makeUserBook(id: 555, bookId: 3, status: 1)
        service.updateUserBookResult = makeUserBook(id: 555, bookId: 3, status: 5)
        service.allUserBooksResult = [makeUserBook(id: 555, bookId: 3, status: 1)]
        _ = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }
        let library = LibraryManager.shared

        library.upsertBook(libraryBook(id: 3, userBookId: nil, status: 1))
        SyncManager.shared.enqueueSetStatus(bookId: 3, statusId: 1)
        library.upsertBook(libraryBook(id: 3, userBookId: nil, status: 5).with(rating: .some(4)))
        SyncManager.shared.enqueueUpdateUserBook(bookId: 3, rating: 4)
        SyncManager.shared.enqueueSetStatus(bookId: 3, statusId: 5)

        MutationQueue.shared.connectivityCheck = { true }
        await MutationQueue.shared.processQueue()

        let book = try XCTUnwrap(library.book(withID: 3))
        XCTAssertEqual(book.userBookId, 555)
        XCTAssertEqual(book.statusId, 5, "The add's reply and a lagging reload don't undo the newer status")
        XCTAssertEqual(book.rating, 4)
    }

    func testServerDetailsDoNotReplaceAQueuedChange() async throws {
        _ = try configured(TestHardcoverService())
        MutationQueue.shared.connectivityCheck = { false }
        let library = LibraryManager.shared
        library.upsertBook(libraryBook(id: 3, userBookId: 555, status: 5))
        SyncManager.shared.enqueueSetStatus(bookId: 3, statusId: 5)

        library.upsertServerBook(libraryBook(id: 3, userBookId: 555, status: 1))
        XCTAssertEqual(library.book(withID: 3)?.statusId, 5)
    }

    func testServerDetailsAreTakenWhenNothingIsQueued() async throws {
        _ = try configured(TestHardcoverService())
        let library = LibraryManager.shared
        library.upsertBook(libraryBook(id: 3, userBookId: 555, status: 1))
        library.upsertServerBook(libraryBook(id: 3, userBookId: 555, status: 3))
        XCTAssertEqual(library.book(withID: 3)?.statusId, 3)
    }

    // MARK: - Notes and privacy

    func testNotesAndVisibilityAreQueuedMergedAndSentAfterTheAdd() async throws {
        let service = TestHardcoverService()
        service.insertUserBookResult = makeUserBook(id: 555, bookId: 3)
        let context = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }

        SyncManager.shared.enqueueSetStatus(bookId: 3, statusId: 1)
        SyncManager.shared.enqueueUpdatePrivacy(bookId: 3, privateNotes: "First")
        SyncManager.shared.enqueueUpdatePrivacy(bookId: 3, privacySettingId: 3)
        SyncManager.shared.enqueueUpdatePrivacy(bookId: 3, privateNotes: "Second")
        XCTAssertEqual(try persisted(context).map(\.mutationType), ["insert_user_book", "update_user_book_privacy"])

        MutationQueue.shared.connectivityCheck = { true }
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.updatePrivacyCalls.count, 1)
        XCTAssertEqual(service.updatePrivacyCalls.first?.id, 555)
        XCTAssertEqual(service.updatePrivacyCalls.first?.privateNotes, "Second")
        XCTAssertEqual(service.updatePrivacyCalls.first?.privacySettingId, 3)
    }

    func testQueuedNotesShowOverTheServerCopyAfterAReload() async throws {
        let service = TestHardcoverService()
        var detail = makeUserBook(id: 5, bookId: 3)
        detail.private_notes = "Old"
        detail.privacy_setting_id = 1
        service.userBookDetailResult = detail
        _ = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }

        SyncManager.shared.enqueueUpdatePrivacy(bookId: 3, privateNotes: "New", privacySettingId: 3)
        let model = BookDetailModel()
        await model.load(bookId: 3, service: service)

        XCTAssertEqual(model.privateNotes, "New")
        XCTAssertEqual(model.privacySettingId, 3)
    }

    func testAReviewOnANewlyAddedBookStaysAfterItSyncs() async throws {
        let service = TestHardcoverService()
        service.insertUserBookResult = makeUserBook(id: 555, bookId: 3, status: 1)
        _ = try configured(service)
        let model = BookDetailModel()
        await model.load(bookId: 3, service: service)
        XCTAssertNil(model.userBookId, "Not in the library yet")

        SyncManager.shared.enqueueSetStatus(bookId: 3, statusId: 1)
        SyncManager.shared.enqueueUpdateUserBookReview(bookId: 3, reviewText: "Loved it", hasSpoilers: false)
        model.applyReview(text: "Loved it", hasSpoilers: false)
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.updateReviewCalls.count, 1)

        // Any later save rebuilds the overlays, with nothing left in the queue.
        model.refreshQueuedOverlays(bookId: 3)
        XCTAssertEqual(model.reviewText, "Loved it", "The editor must not open empty over a real review")
    }

    func testAReviewStaysAfterRemovingAndAddingTheBookAgain() async throws {
        let service = TestHardcoverService()
        var detail = makeUserBook(id: 5, bookId: 3)
        detail.review_raw = "Old review"
        service.userBookDetailResult = detail
        _ = try configured(service)
        let model = BookDetailModel()
        await model.load(bookId: 3, service: service)

        model.markRemovedFromLibrary()
        XCTAssertEqual(model.reviewText, "")
        model.applyReview(text: "New review", hasSpoilers: false)
        model.refreshQueuedOverlays(bookId: 3)
        XCTAssertEqual(model.reviewText, "New review")
    }

    func testSyncedJournalEntriesStayOnTheScreenAndAreNotShownTwice() async throws {
        let service = TestHardcoverService()
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 3)
        _ = try configured(service)
        let model = BookDetailModel()
        await model.load(bookId: 3, service: service)

        SyncManager.shared.enqueueInsertReadingJournal(bookId: 3, event: "note", entry: "First", privacySettingId: 3)
        await MutationQueue.shared.processQueue()
        MutationQueue.shared.connectivityCheck = { false }
        SyncManager.shared.enqueueInsertReadingJournal(bookId: 3, event: "note", entry: "Second", privacySettingId: 3)
        model.refreshQueuedOverlays(bookId: 3)
        XCTAssertEqual(model.journal.map(\.entry), ["Second", "First"])

        var reloaded = makeUserBook(id: 5, bookId: 3)
        reloaded.reading_journals = [HardcoverReadingJournal(
            id: 1, event: "note", entry: "First", created_at: nil, privacy_setting_id: nil, edition_id: nil
        )]
        service.userBookDetailResult = reloaded
        await model.load(bookId: 3, service: service)
        XCTAssertEqual(model.journal.map(\.entry), ["Second", "First"])
    }

    func testAFailedDetailLoadKeepsWholeFieldEditorsOffWithoutACache() async throws {
        let service = FailingDetailService()
        _ = try configured(TestHardcoverService())
        let model = BookDetailModel()
        await model.load(bookId: 3, service: service)

        XCTAssertTrue(model.hasLoaded)
        XCTAssertFalse(model.loadSucceeded)
        XCTAssertFalse(model.canEditUserText, "An empty editor must never replace text that could not be loaded")
    }

    // MARK: - Goals

    /// Rows queued by a version that didn't record who can see them.
    func testAQueuedGoalOrEntryWithNoPrivacyIsSentAsPrivate() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        let goal = MutationPayload(localGoalId: -1, goalMetric: "books", goalTarget: 3, goalStartDate: "2026-01-01", goalEndDate: "2026-12-31")
        let entry = MutationPayload(bookId: 1, journalEvent: "note")
        for (type, payload) in [("insert_goal", goal), ("insert_reading_journal", entry)] {
            context.insert(PendingMutation(mutationType: type, payload: try JSONEncoder().encode(payload)))
        }
        try context.save()
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.insertGoalPrivacy, [3])
        XCTAssertEqual(service.insertJournalCalls.map(\.privacySettingId), [3])
    }

    func testAGoalCreatedOfflineSyncsAndDeletingItBeforeSyncSendsNothing() async throws {
        let service = TestHardcoverService()
        service.insertGoalResult = 42
        let context = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }
        let goals = GoalManager.shared

        await goals.createGoal(metric: "books", target: 12, startDate: "2026-01-01", endDate: "2026-12-31", description: "Year", privacySettingId: 3)
        let localId = try XCTUnwrap(goals.goals.first?.id)
        XCTAssertLessThan(localId, 0)
        await goals.deleteGoal(id: localId)
        XCTAssertTrue(try persisted(context).isEmpty, "Deleting an unsynced goal cancels its create")

        await goals.createGoal(metric: "books", target: 10, startDate: "2026-01-01", endDate: "2026-12-31", description: "Again", privacySettingId: 2)
        MutationQueue.shared.connectivityCheck = { true }
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.insertGoalCalls.count, 1)
        XCTAssertEqual(service.insertGoalPrivacy, [2])
        XCTAssertTrue(service.deleteGoalCalls.isEmpty)
    }

    func testDeletingASyncedGoalIsQueued() async throws {
        let service = TestHardcoverService()
        _ = try configured(service)

        await GoalManager.shared.deleteGoal(id: 9)
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.deleteGoalCalls, [9])
    }
}

/// A service whose user-book detail read always fails, as when the device is offline.
private final class FailingDetailService: HardcoverServiceProtocol, @unchecked Sendable {
    private let base = TestHardcoverService()

    func fetchUserBookDetail(bookId: Int) async throws -> HardcoverUserBook? { throw URLError(.notConnectedToInternet) }
    func getBookSynopsis(bookId: Int) async throws -> BookSynopsis { throw URLError(.notConnectedToInternet) }

    func validateToken() async throws -> HardcoverUser { try await base.validateToken() }
    func searchBooks(query: String, page: Int, perPage: Int) async throws -> [HardcoverSearchResult] { [] }
    func getBookDetails(bookId: Int) async throws -> Book { try await base.getBookDetails(bookId: bookId) }
    func getEditionByISBN(_ isbn: String) async throws -> [HardcoverEdition] { [] }
    func upsertBookByISBN(_ isbn: String) async throws -> ISBNImportSubmissionResult { try await base.upsertBookByISBN(isbn) }
    func getEditionsByBookId(_ bookId: Int) async throws -> [HardcoverEdition] { [] }
    func getTrendingBooks(from: String, to: String, limit: Int, offset: Int) async throws -> [HardcoverTrendingBook] { [] }
    func getFinishedReads(since: String) async throws -> [HardcoverFinishedUserBook] { [] }
    func getUserBooks(statusId: Int?, limit: Int, offset: Int) async throws -> [HardcoverUserBook] { [] }
    func fetchAllUserBooks(pageSize: Int) async throws -> [HardcoverUserBook] { [] }
    func insertUserBook(bookId: Int, statusId: Int, editionId: Int?) async throws -> HardcoverUserBook { throw URLError(.notConnectedToInternet) }
    func updateUserBook(id: Int, statusId: Int?, rating: Double?, editionId: Int?) async throws -> HardcoverUserBook { throw URLError(.notConnectedToInternet) }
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
    func getSeriesVolumes(seriesId: Int, limit: Int) async throws -> [HardcoverSeriesVolume] { [] }
    func getUserGoals() async throws -> [HardcoverGoal] { [] }
    func insertGoal(metric: String, goal: Int, startDate: String, endDate: String, description: String, privacySettingId: Int) async throws -> Int { 0 }
    func deleteGoal(id: Int) async throws {}
    func resetSessionCaches() {}
}
