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

    // MARK: - Outages and rate limits

    private func insert(_ type: String, _ payload: MutationPayload, into context: ModelContext) throws {
        context.insert(PendingMutation(mutationType: type, payload: try JSONEncoder().encode(payload)))
        try context.save()
    }

    private func drain(times: Int) async {
        // User-initiated runs skip the wait between attempts.
        for _ in 0..<times { await MutationQueue.shared.processQueue(userInitiated: true) }
    }

    func testAnOutageFailsNothing() async throws {
        let service = TestHardcoverService()
        service.updateUserBookError = GraphQLClientError.httpError(statusCode: 503)
        service.updateReviewError = GraphQLClientError.httpError(statusCode: 503)
        let context = try configured(service)
        try insert("update_user_book", MutationPayload(bookId: 1, statusId: 1, userBookId: 11), into: context)
        try insert("update_user_book_review", MutationPayload(bookId: 2, userBookId: 12, reviewText: "Good", hasSpoilers: false), into: context)

        await drain(times: 12)
        XCTAssertEqual(try persisted(context).map(\.status), ["pending", "pending"], "Hardcover is down, so neither change is at fault")

        service.updateUserBookError = nil
        service.updateReviewError = nil
        await drain(times: 1)
        XCTAssertTrue(try persisted(context).isEmpty, "Both are sent once Hardcover is back")
    }

    func testAWriteThatAloneKeepsFailingIsReportedAndDoesNotBlockTheRest() async throws {
        let service = TestHardcoverService()
        service.updateUserBookError = GraphQLClientError.httpError(statusCode: 500)
        let context = try configured(service)
        try insert("update_user_book", MutationPayload(bookId: 1, statusId: 1, userBookId: 11), into: context)
        try insert("update_user_book_review", MutationPayload(bookId: 1, userBookId: 11, reviewText: "Same book", hasSpoilers: false), into: context)
        try insert("update_user_book_review", MutationPayload(bookId: 2, userBookId: 12, reviewText: "Other book", hasSpoilers: false), into: context)

        await drain(times: MutationQueue.maxTransientAttempts - 1)
        XCTAssertTrue(service.updateReviewCalls.isEmpty, "Order is kept while the first write is retried")
        await drain(times: 1)

        let rows = try persisted(context)
        XCTAssertEqual(rows.map(\.mutationType), ["update_user_book"])
        XCTAssertEqual(rows.first?.status, "failed")
        XCTAssertEqual(service.updateReviewCalls.map(\.reviewText), ["Other book", "Same book"], "The other book goes first, to show Hardcover is up")
    }

    func testAWriteWithNothingToCompareItWithFailsInTheEnd() async throws {
        let service = TestHardcoverService()
        service.updateUserBookError = GraphQLClientError.httpError(statusCode: 500)
        let context = try configured(service)
        try insert("update_user_book", MutationPayload(bookId: 1, statusId: 1, userBookId: 11), into: context)

        await drain(times: MutationQueue.maxOutageAttempts - 1)
        XCTAssertEqual(try persisted(context).first?.status, "pending")
        await drain(times: 1)
        XCTAssertEqual(try persisted(context).first?.status, "failed")
    }

    func testARateLimitNeverUsesUpAttempts() async throws {
        let service = TestHardcoverService()
        service.addBookToListError = GraphQLClientError.rateLimited(retryAfter: 7200)
        let context = try configured(service)
        try insert("insert_list_book", MutationPayload(bookId: 1, listId: 2), into: context)

        await drain(times: MutationQueue.maxOutageAttempts + 5)
        XCTAssertEqual(try persisted(context).first?.status, "pending")
        XCTAssertEqual(try persisted(context).first?.retryCount, 0)
    }

    func testRateLimitWaits() {
        func wait(_ retryAfter: TimeInterval?, _ streak: Int) -> TimeInterval {
            MutationQueue.rateLimitWait(after: GraphQLClientError.rateLimited(retryAfter: retryAfter), streak: streak)
        }
        XCTAssertEqual(wait(nil, 1), 15)
        XCTAssertEqual(wait(nil, 3), 60)
        XCTAssertEqual(wait(nil, 40), 900)
        XCTAssertEqual(wait(300, 1), 300, "Hardcover's own wait is used")
        XCTAssertEqual(wait(86_400, 1), MutationQueue.maxRateLimitWait)
    }

    // MARK: - A newer change replaces a failed one

    private func fail(_ type: String, _ payload: MutationPayload, into context: ModelContext) throws {
        let row = PendingMutation(mutationType: type, payload: try JSONEncoder().encode(payload), status: "failed", lastError: "no")
        context.insert(row)
        try context.save()
    }

    func testRatingAgainReplacesTheFailedRating() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }
        try fail("update_user_book", MutationPayload(bookId: 1, rating: 3), into: context)
        try fail("update_user_book", MutationPayload(bookId: 2, rating: 1), into: context)

        MutationQueue.shared.enqueue(mutationType: "update_user_book", payload: MutationPayload(bookId: 1, rating: 5))

        XCTAssertEqual(MutationQueue.shared.failedMutations().count, 1, "The other book's failure is not touched")
        XCTAssertEqual(MutationQueue.shared.pendingPayloads(type: "update_user_book", bookId: 1).map(\.rating), [5])
    }

    func testOnlyTheChangedPartOfAFailedChangeIsReplaced() async throws {
        let context = try configured(TestHardcoverService())
        MutationQueue.shared.connectivityCheck = { false }
        try fail("update_user_book", MutationPayload(bookId: 1, statusId: 3, rating: 3), into: context)
        try fail("update_user_book_privacy", MutationPayload(bookId: 1, privacySettingId: 3, privateNotes: "Old"), into: context)

        MutationQueue.shared.enqueue(mutationType: "update_user_book", payload: MutationPayload(bookId: 1, rating: 5))
        MutationQueue.shared.enqueue(mutationType: "update_user_book_privacy", payload: MutationPayload(bookId: 1, privateNotes: "New"))

        let left = try persisted(context).filter { $0.status == "failed" }.map { try JSONDecoder().decode(MutationPayload.self, from: $0.payload) }
        XCTAssertEqual(left.compactMap(\.statusId), [3])
        XCTAssertEqual(left.compactMap(\.privacySettingId), [3], "A failed \"make it private\" is not lost")
        XCTAssertTrue(left.allSatisfy { $0.rating == nil && $0.privateNotes == nil })
    }

    func testOwningAgainPutsTheFailedAddBackAheadOfTheRemovalThatWaitsForIt() async throws {
        let context = try configured(TestHardcoverService())
        MutationQueue.shared.connectivityCheck = { false }
        try fail("mark_edition_owned", MutationPayload(bookId: 1, editionId: 10), into: context)
        try insert("delete_list_book", MutationPayload(
            bookId: 1, editionId: 10, listBookId: 7, listKind: "wish", afterListKind: "owned", afterEditionId: 10
        ), into: context)

        MutationQueue.shared.enqueue(mutationType: "mark_edition_owned", payload: MutationPayload(bookId: 1, editionId: 10))

        let rows = try persisted(context)
        XCTAssertEqual(rows.map(\.mutationType), ["mark_edition_owned", "delete_list_book"])
        XCTAssertEqual(rows.map(\.status), ["pending", "pending"])
    }

    func testRemovingABookDropsItsFailedChanges() async throws {
        let context = try configured(TestHardcoverService())
        MutationQueue.shared.connectivityCheck = { false }
        try fail("update_user_book", MutationPayload(bookId: 1, rating: 3), into: context)
        try fail("update_user_book_review", MutationPayload(bookId: 1, reviewText: "Old", hasSpoilers: false), into: context)
        MutationQueue.shared.enqueue(mutationType: "delete_user_book", payload: MutationPayload(bookId: 1, userBookId: 11))
        XCTAssertEqual(MutationQueue.shared.failedCount(), 0)
    }

    func testAFailedAddDoesNotHoldUpABookThatIsInTheLibrary() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        LibraryManager.shared.configure(service: service, context: context)
        LibraryManager.shared.addBookOptimistically(Book(from: makeBookModel(id: 1)).with(statusId: .some(1), userBookId: .some(11)))
        try fail("insert_user_book", MutationPayload(bookId: 1, statusId: 1), into: context)
        try insert("update_user_book_review", MutationPayload(bookId: 1, reviewText: "Good", hasSpoilers: false), into: context)
        await drain(times: 1)
        XCTAssertEqual(service.updateReviewCalls.map(\.id), [11])
    }

    func testAFailedChangeSaysWhatItIs() async throws {
        let service = TestHardcoverService()
        service.updateReviewError = GraphQLClientError.graphQLErrors(["no"])
        let context = try configured(service)
        LibraryManager.shared.configure(service: service, context: context)
        LibraryManager.shared.addBookOptimistically(Book(from: makeBookModel(id: 2, title: "Furia")))
        try insert("update_user_book_review", MutationPayload(bookId: 2, userBookId: 12, reviewText: "Loved it", hasSpoilers: false), into: context)
        await drain(times: 1)

        let failed = try XCTUnwrap(MutationQueue.shared.failedMutations().first)
        XCTAssertEqual(failed.bookTitle, "Furia")
        XCTAssertEqual(failed.changeLine, "Review: Loved it")
        XCTAssertEqual(MutationQueue.detail(for: "update_user_book", payload: MutationPayload(statusId: 3, rating: 4.5)), "Read, 4.5 out of 5")
        XCTAssertNil(MutationQueue.detail(for: "mark_edition_owned", payload: MutationPayload(bookId: 1)))
    }

    func testTransientFailureStopsTheQueueToKeepOrder() async throws {
        let service = TestHardcoverService()
        service.insertJournalError = URLError(.notConnectedToInternet)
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
        let add = "insert_list_book"
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.rateLimited(retryAfter: nil), mutationType: add), .transient)
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.httpError(statusCode: 429), mutationType: add), .transient)
        // Offline: the request never left the device, so it is not an attempt.
        XCTAssertEqual(MutationQueue.classify(URLError(.notConnectedToInternet), mutationType: add), .notSent)
        XCTAssertEqual(MutationQueue.classify(URLError(.cannotConnectToHost), mutationType: add), .notSent)
        XCTAssertEqual(MutationQueue.classify(CancellationError(), mutationType: add), .notSent)
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.httpError(statusCode: 400), mutationType: add), .permanent)
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.graphQLErrors(["bad"]), mutationType: add), .permanent)
        // The server processed the request but the reply could not be read: the write may have applied.
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.noData, mutationType: add), .ambiguous)
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.decodingFailed(URLError(.badServerResponse)), mutationType: "insert_reading_journal"), .ambiguous)
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.noData, mutationType: "update_user_book"), .permanent)
        XCTAssertEqual(MutationQueue.classify(MutationError.missingFields, mutationType: add), .permanent)
    }

    func testAmbiguousFailuresAreNeverRetriedForNonIdempotentWrites() {
        // A timeout or 5xx after sending may have applied the write. Only idempotent writes may retry.
        XCTAssertEqual(MutationQueue.classify(URLError(.timedOut), mutationType: "insert_user_book_read"), .ambiguous)
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.httpError(statusCode: 503), mutationType: "insert_reading_journal"), .ambiguous)
        // These check Hardcover before writing, so running them again cannot duplicate or toggle anything.
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.httpError(statusCode: 503), mutationType: "mark_edition_owned"), .transient)
        XCTAssertEqual(MutationQueue.classify(URLError(.timedOut), mutationType: "insert_user_book"), .transient)
        XCTAssertEqual(MutationQueue.classify(URLError(.timedOut), mutationType: "insert_user_book_read", payload: MutationPayload(bookId: 1, startedAt: "2026-10-01")), .transient)
        XCTAssertEqual(MutationQueue.classify(URLError(.timedOut), mutationType: "insert_user_book_read", payload: MutationPayload(bookId: 1, finishedAt: "2026-10-01")), .ambiguous)
        XCTAssertEqual(MutationQueue.classify(URLError(.timedOut), mutationType: "update_user_book"), .transient)
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.httpError(statusCode: 503), mutationType: "update_user_book_read"), .transient)
        XCTAssertEqual(MutationQueue.classify(GraphQLClientError.unauthorized, mutationType: "update_user_book"), .unauthorized)
    }

    func testTimedOutNonIdempotentWriteFailsForReviewInsteadOfRunningTwice() async throws {
        let service = TestHardcoverService()
        service.addBookToListError = URLError(.timedOut)
        let context = try configured(service)
        context.insert(PendingMutation(mutationType: "insert_list_book", payload: try JSONEncoder().encode(
            MutationPayload(bookId: 1, listId: 2)
        )))
        try context.save()

        await MutationQueue.shared.processQueue()
        await MutationQueue.shared.processQueue()

        let row = try XCTUnwrap(try persisted(context).first)
        XCTAssertEqual(row.status, "failed")
        XCTAssertEqual(service.addBookToListCalls.count, 1, "An ambiguous write must not be sent again")
        XCTAssertTrue(row.lastError?.hasPrefix(MutationQueue.ambiguousMessage) ?? false)
    }

    func testRejectedTokenPausesTheQueueAndKeepsRows() async throws {
        let service = TestHardcoverService()
        service.insertJournalError = GraphQLClientError.unauthorized
        let context = try configured(service)
        context.insert(PendingMutation(mutationType: "insert_reading_journal", payload: try JSONEncoder().encode(
            MutationPayload(bookId: 1, journalEvent: "started_reading", journalEntry: nil, privacySettingId: 1)
        )))
        context.insert(PendingMutation(mutationType: "insert_list_book", payload: try JSONEncoder().encode(
            MutationPayload(bookId: 1, listId: 2)
        )))
        try context.save()

        await MutationQueue.shared.processQueue()

        XCTAssertEqual(try persisted(context).map(\.status), ["pending", "pending"])
        XCTAssertEqual(try persisted(context).first?.retryCount, 0)
        XCTAssertTrue(MutationQueue.shared.isPausedForAuthorization)
        XCTAssertTrue(service.addBookToListCalls.isEmpty)
    }

    func testOwnedEditionIsNotToggledWhenTheServerAlreadyHasIt() async throws {
        let service = TestHardcoverService()
        service.ownedListEntriesResult = [makeListRow(id: 77, bookId: 3, editionId: 500)]
        _ = try configured(service)

        SyncManager.shared.enqueueMarkEditionOwned(bookId: 3, editionId: 500)
        await MutationQueue.shared.processQueue()

        XCTAssertTrue(service.markEditionOwnedCalls.isEmpty, "edition_owned is a toggle and must not run for an owned edition")
        XCTAssertEqual(LibraryManager.shared.listBookId(kind: .owned, bookId: 3, editionId: 500), 77)
    }

    func testExistingUserBookIsAdoptedInsteadOfInsertedAgain() async throws {
        let service = TestHardcoverService()
        service.userBookDetailResult = makeUserBook(id: 321, bookId: 3)
        // The server still has the entry when the library reloads after the queue runs.
        service.allUserBooksResult = [makeUserBook(id: 321, bookId: 3)]
        _ = try configured(service)

        SyncManager.shared.enqueueSetStatus(bookId: 3, statusId: 2, editionId: nil)
        await MutationQueue.shared.processQueue()

        XCTAssertTrue(service.insertUserBookCalls.isEmpty)
        XCTAssertEqual(LibraryManager.shared.userBookId(for: 3), 321)
    }

    func testALegacyOpenReadInsertReusesTheServerReadInsteadOfOpeningASecond() async throws {
        let service = TestHardcoverService()
        service.insertUserBookResult = makeUserBook(id: 555, bookId: 3)
        service.userBookDetailResult = makeUserBook(id: 555, bookId: 3, reads: [makeRead(id: 808, finished: nil)])
        let context = try configured(service)
        LibraryManager.shared.addBookOptimistically(Book(from: makeBookModel(id: 3)).with(userBookId: .some(555)))

        // Queued by an older build, which opened reads itself.
        context.insert(PendingMutation(mutationType: "insert_user_book_read", payload: try JSONEncoder().encode(
            MutationPayload(bookId: 3, progressPages: 12, startedAt: "2026-10-01")
        )))
        try context.save()
        await MutationQueue.shared.processQueue()

        XCTAssertTrue(service.insertReadCalls.isEmpty)
        XCTAssertEqual(service.updateReadCalls.first?.id, 808)
        XCTAssertEqual(service.updateReadCalls.first?.read.progressPages, 12)
    }

    func testInterruptedNonIdempotentWriteIsNotReplayedOnLaunch() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        context.insert(PendingMutation(mutationType: "insert_list_book", payload: try JSONEncoder().encode(
            MutationPayload(bookId: 1, listId: 2)
        )))
        context.insert(PendingMutation(mutationType: "update_user_book", payload: try JSONEncoder().encode(
            MutationPayload(statusId: 3, userBookId: 44)
        )))
        try context.save()
        let rows = try persisted(context)
        rows[0].status = "processing"
        rows[1].status = "processing"
        try context.save()

        MutationQueue.shared.configure(service: service, context: context)

        XCTAssertEqual(try persisted(context).map(\.status), ["failed", "pending"])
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

    func testTheReadHardcoverOpensIsWrittenBackForLaterUpdates() async throws {
        let service = TestHardcoverService()
        service.insertUserBookResult = makeUserBook(id: 555, bookId: 3)
        // Not on Hardcover before the insert; afterwards it lists the read Hardcover opened.
        service.userBookDetailSequence = [nil]
        service.userBookDetailResult = makeUserBook(id: 555, bookId: 3, reads: [makeRead(id: 808, finished: nil)])
        _ = try configured(service)

        SyncManager.shared.enqueueSetStatus(bookId: 3, statusId: 2, editionId: nil)
        SyncManager.shared.enqueueUpdateUserBookRead(bookId: 3, progressPages: 40)
        await MutationQueue.shared.processQueue()

        XCTAssertTrue(service.insertReadCalls.isEmpty)
        XCTAssertEqual(LibraryManager.shared.openReadId(for: 3), 808)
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
