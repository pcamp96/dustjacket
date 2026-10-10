import XCTest
import SwiftData
@testable import Dustjacket

@MainActor
final class MutationQueueTests: XCTestCase {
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

    private func configured(_ service: TestHardcoverService) throws -> ModelContext {
        let made = try makeInMemoryModelContainer()
        container = made
        let context = made.mainContext
        MutationQueue.shared.configure(service: service, context: context)
        LibraryManager.shared.configure(service: service, context: context)
        return context
    }

    private func persisted(_ context: ModelContext) throws -> [PendingMutation] {
        try context.fetch(FetchDescriptor<PendingMutation>(sortBy: [SortDescriptor(\.createdAt)]))
    }

    // MARK: - Permanent and transient failures

    func testPermanentFailureIsNotRetriedAndDoesNotStopTheQueue() async throws {
        let service = TestHardcoverService()
        service.addBookToListError = GraphQLClientError.graphQLErrors(["Validation failed"])
        let context = try configured(service)

        let payload = try JSONEncoder().encode(MutationPayload(bookId: 1, listId: 2))
        context.insert(PendingMutation(mutationType: "insert_list_book", payload: payload))
        context.insert(PendingMutation(mutationType: "insert_reading_journal", payload: try JSONEncoder().encode(
            MutationPayload(bookId: 1, journalEvent: "started_reading", journalEntry: nil, privacySettingId: 1)
        )))
        try context.save()

        await MutationQueue.shared.processQueue()

        let rows = try persisted(context)
        XCTAssertEqual(rows.map(\.mutationType), ["insert_list_book"])
        XCTAssertEqual(rows.first?.status, "failed")
        XCTAssertEqual(rows.first?.retryCount, 0)
        XCTAssertEqual(service.addBookToListCalls.count, 1)
        XCTAssertEqual(service.insertJournalCalls.count, 1)
    }

    func testTransientFailureStaysPendingUntilRetriesRunOut() async throws {
        let service = TestHardcoverService()
        service.addBookToListError = URLError(.notConnectedToInternet)
        let context = try configured(service)

        let payload = try JSONEncoder().encode(MutationPayload(bookId: 1, listId: 2))
        context.insert(PendingMutation(mutationType: "insert_list_book", payload: payload))
        try context.save()

        await MutationQueue.shared.processQueue()
        XCTAssertEqual(try persisted(context).first?.status, "pending")
        XCTAssertEqual(try persisted(context).first?.retryCount, 1)

        for _ in 1..<MutationQueue.maxTransientAttempts {
            await MutationQueue.shared.processQueue()
        }

        let row = try persisted(context).first
        XCTAssertEqual(row?.status, "failed")
        XCTAssertEqual(row?.retryCount, MutationQueue.maxTransientAttempts)
        XCTAssertEqual(service.addBookToListCalls.count, MutationQueue.maxTransientAttempts)
    }

    func testTransientFailureStopsTheQueueToKeepOrder() async throws {
        let service = TestHardcoverService()
        service.insertJournalError = URLError(.timedOut)
        let context = try configured(service)

        context.insert(PendingMutation(mutationType: "insert_reading_journal", payload: try JSONEncoder().encode(
            MutationPayload(bookId: 1, journalEvent: "started_reading", journalEntry: nil, privacySettingId: 1)
        )))
        context.insert(PendingMutation(mutationType: "insert_list_book", payload: try JSONEncoder().encode(
            MutationPayload(bookId: 1, listId: 2)
        )))
        try context.save()

        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.addBookToListCalls.count, 0, "Later writes must wait behind a transient failure")
        XCTAssertEqual(try persisted(context).map(\.status), ["pending", "pending"])
    }

    func testClassificationSeparatesRetryableErrors() {
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.httpError(statusCode: 503)), .transient)
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.httpError(statusCode: 429)), .transient)
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.rateLimited), .transient)
        XCTAssertEqual(MutationQueue.classify(URLError(.notConnectedToInternet)), .transient)
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.httpError(statusCode: 400)), .permanent)
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.graphQLErrors(["bad"])), .permanent)
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.noData), .permanent)
        XCTAssertEqual(MutationQueue.classify(MutationError.missingFields), .permanent)
    }

    func testFailedMutationsCanBeRetriedOrDiscarded() async throws {
        let service = TestHardcoverService()
        service.addBookToListError = GraphQLClientError.graphQLErrors(["nope"])
        let context = try configured(service)

        context.insert(PendingMutation(mutationType: "insert_list_book", payload: try JSONEncoder().encode(
            MutationPayload(bookId: 1, listId: 2)
        )))
        try context.save()
        await MutationQueue.shared.processQueue()

        let failed = try XCTUnwrap(MutationQueue.shared.failedMutations().first)
        XCTAssertEqual(failed.lastError, "nope")

        // Retrying the write resets it and runs it again, which fails again here.
        service.addBookToListError = nil
        await MutationQueue.shared.retryFailedMutation(id: failed.id)
        XCTAssertTrue(MutationQueue.shared.failedMutations().isEmpty)
        XCTAssertEqual(service.addBookToListCalls.count, 2)
    }

    func testDiscardRemovesAFailedMutation() async throws {
        let service = TestHardcoverService()
        service.addBookToListError = GraphQLClientError.graphQLErrors(["nope"])
        let context = try configured(service)
        context.insert(PendingMutation(mutationType: "insert_list_book", payload: try JSONEncoder().encode(
            MutationPayload(bookId: 1, listId: 2)
        )))
        try context.save()
        await MutationQueue.shared.processQueue()

        let failed = try XCTUnwrap(MutationQueue.shared.failedMutations().first)
        MutationQueue.shared.discardFailedMutation(id: failed.id)

        XCTAssertTrue(try persisted(context).isEmpty)
    }

    // MARK: - Id write-back and lazy resolution

    func testDependentWriteResolvesUserBookIdWrittenBackByItsInsert() async throws {
        let service = TestHardcoverService()
        service.insertUserBookResult = makeUserBook(id: 555, bookId: 3)
        _ = try configured(service)

        // Both writes are queued before the insert has run, so neither knows the server id.
        SyncManager.shared.enqueueSetStatus(bookId: 3, statusId: 2, editionId: nil)
        SyncManager.shared.enqueueUpdateUserBook(bookId: 3, rating: 4)
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.insertUserBookCalls.count, 1)
        XCTAssertEqual(service.updateUserBookCalls.count, 1)
        XCTAssertEqual(service.updateUserBookCalls.first?.id, 555)
        XCTAssertEqual(service.updateUserBookCalls.first?.rating, 4)
    }

    func testReadInsertWritesBackReadIdForLaterUpdates() async throws {
        let service = TestHardcoverService()
        service.insertUserBookResult = makeUserBook(id: 555, bookId: 3)
        service.insertReadResult = 808
        _ = try configured(service)

        SyncManager.shared.enqueueSetStatus(bookId: 3, statusId: 2, editionId: nil)
        SyncManager.shared.enqueueInsertUserBookRead(bookId: 3, startedAt: "2026-10-01")
        SyncManager.shared.enqueueUpdateUserBookRead(bookId: 3, progressPages: 40)
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.insertReadCalls.first?.userBookId, 555)
        XCTAssertEqual(service.updateReadCalls.first?.id, 808)
        XCTAssertEqual(service.updateReadCalls.first?.read.progressPages, 40)
    }

    func testLegacyUserBookIdPayloadStillRuns() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)

        context.insert(PendingMutation(mutationType: "update_user_book", payload: try JSONEncoder().encode(
            MutationPayload(statusId: 3, userBookId: 44)
        )))
        try context.save()
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.updateUserBookCalls.first?.id, 44)
    }

    // MARK: - Coalescing and cancel-on-undo

    func testConsecutiveProgressUpdatesCollapseIntoOne() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        LibraryManager.shared.addBookOptimistically(
            Book(from: makeBookModel(id: 3)).with(userBookId: .some(5), openReadId: .some(900))
        )

        SyncManager.shared.enqueueUpdateUserBookRead(bookId: 3, progressPages: 10)
        SyncManager.shared.enqueueUpdateUserBookRead(bookId: 3, progressPages: 20)
        SyncManager.shared.enqueueUpdateUserBookRead(bookId: 3, progressPages: 30)

        XCTAssertEqual(try persisted(context).count, 1, "Consecutive progress writes should be merged")

        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.updateReadCalls.count, 1)
        XCTAssertEqual(service.updateReadCalls.first?.id, 900)
        XCTAssertEqual(service.updateReadCalls.first?.read.progressPages, 30)
    }

    func testProgressUpdatesAreNotMergedAcrossAnotherWrite() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)

        SyncManager.shared.enqueueUpdateUserBookRead(bookId: 3, progressPages: 10)
        SyncManager.shared.enqueueUpdateUserBookReview(bookId: 3, reviewText: "Good", hasSpoilers: false)
        SyncManager.shared.enqueueUpdateUserBookRead(bookId: 3, progressPages: 20)

        XCTAssertEqual(try persisted(context).count, 3)
    }

    func testRemovingAnUnsyncedBookCancelsItsAddWithoutSendingAnything() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)

        SyncManager.shared.enqueueSetStatus(bookId: 4, statusId: 1, editionId: nil)
        SyncManager.shared.enqueueUpdateUserBookRead(bookId: 4, progressPages: 5)
        SyncManager.shared.enqueueDeleteUserBook(bookId: 4)

        XCTAssertTrue(try persisted(context).isEmpty, "The add, its dependents and the delete should all be dropped")

        await MutationQueue.shared.processQueue()

        XCTAssertTrue(service.insertUserBookCalls.isEmpty)
        XCTAssertTrue(service.deleteUserBookCalls.isEmpty)
    }

    func testRemovingASyncedBookQueuesADelete() async throws {
        let service = TestHardcoverService()
        _ = try configured(service)
        LibraryManager.shared.addBookOptimistically(
            Book(from: makeBookModel(id: 4)).with(userBookId: .some(90))
        )

        SyncManager.shared.enqueueDeleteUserBook(bookId: 4)
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.deleteUserBookCalls, [90])
    }

    // MARK: - Existing behaviour

    func testQueuedProgressMutationCallsServiceAndIsRemoved() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)

        let payload = try JSONEncoder().encode(
            MutationPayload(userBookId: 44, progressPages: 55, startedAt: "2026-10-01")
        )
        context.insert(PendingMutation(mutationType: "insert_user_book_read", payload: payload))
        try context.save()

        await MutationQueue.shared.processQueue()

        XCTAssertTrue(try persisted(context).isEmpty)
        XCTAssertEqual(service.insertReadCalls.count, 1)
        XCTAssertEqual(service.insertReadCalls.first?.userBookId, 44)
        XCTAssertEqual(service.insertReadCalls.first?.read.progressPages, 55)
    }
}
