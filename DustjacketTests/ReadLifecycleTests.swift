import XCTest
import SwiftData
@testable import Dustjacket

/// Hardcover opens, finishes and reopens reads itself when the status changes (docs/LIVE_RESULTS.md,
/// "Hardcover manages reads itself"). The lifecycle sends the status and progress only.
final class ReadLifecyclePlannerTests: XCTestCase {
    private func state(
        status: Int? = 1,
        openRead: Bool = false,
        pages: Int? = 300,
        audioSeconds: Int? = nil,
        isAudiobook: Bool = false
    ) -> ReadLifecycleState {
        ReadLifecycleState(
            statusId: status,
            hasOpenRead: openRead,
            pageCount: pages,
            audioSeconds: audioSeconds,
            isAudiobook: isAudiobook
        )
    }

    func testStartSendsOnlyTheStatus() {
        XCTAssertEqual(ReadLifecyclePlanner.start(state: state(status: 1)), [.setStatus(2)])
        XCTAssertEqual(ReadLifecyclePlanner.start(state: state(status: nil)), [.setStatus(2)])
        // Resuming from Paused and re-reading after finishing are the same status change.
        XCTAssertEqual(ReadLifecyclePlanner.start(state: state(status: 4, openRead: true)), [.setStatus(2)])
        XCTAssertEqual(ReadLifecyclePlanner.start(state: state(status: 3)), [.setStatus(2)])
    }

    func testStartWhileReadingSendsNothing() {
        XCTAssertEqual(ReadLifecyclePlanner.start(state: state(status: 2, openRead: true)), [])
        XCTAssertEqual(ReadLifecyclePlanner.start(state: state(status: 2, openRead: false)), [])
    }

    func testProgressUpdatesTheOpenReadAndNeverInsertsOne() throws {
        for openRead in [true, false] {
            let plan = try ReadLifecyclePlanner.updateProgress(.pages(120), state: state(status: 2, openRead: openRead))
            XCTAssertEqual(plan, [.updateOpenRead(progressPages: 120, progressSeconds: nil)])
        }
    }

    func testProgressOnABookNotBeingReadSetsTheStatusFirst() throws {
        let plan = try ReadLifecyclePlanner.updateProgress(.pages(12), state: state(status: 1))
        XCTAssertEqual(plan, [.setStatus(2), .updateOpenRead(progressPages: 12, progressSeconds: nil)])
    }

    func testFinishSendsOnlyTheStatus() {
        XCTAssertEqual(ReadLifecyclePlanner.finish(state: state(status: 2, openRead: true)), [.setStatus(3)])
        XCTAssertEqual(ReadLifecyclePlanner.finish(state: state(status: 2, openRead: false)), [.setStatus(3)])
        XCTAssertEqual(ReadLifecyclePlanner.finish(state: state(status: 1)), [.setStatus(3)])
    }

    func testFinishingAnAlreadyReadBookSendsNothing() {
        // Repeated "Read" taps (status menu, intent, Home sheet) change nothing.
        XCTAssertEqual(ReadLifecyclePlanner.finish(state: state(status: 3, openRead: false)), [])
        XCTAssertEqual(ReadLifecyclePlanner.finish(state: state(status: 3, openRead: true)), [])
    }

    /// The live table in docs/LIVE_RESULTS.md.
    func testServerReadEffectMatchesTheLiveTable() {
        typealias Effect = ReadLifecyclePlanner.ServerReadEffect
        func effect(_ from: Int?, _ to: Int, open: Bool) -> Effect {
            ReadLifecyclePlanner.serverReadEffect(from: from, to: to, hasOpenRead: open)
        }
        XCTAssertEqual(effect(1, 2, open: false), .opensRead, "1 -> 2 opens a read")
        XCTAssertEqual(effect(nil, 2, open: false), .opensRead, "Adding as Currently Reading opens a read")
        XCTAssertEqual(effect(2, 3, open: true), .finishesOpenRead, "2 -> 3 finishes the open read")
        XCTAssertEqual(effect(3, 2, open: false), .opensRead, "3 -> 2 opens a new read")
        XCTAssertEqual(effect(2, 4, open: true), .none, "2 -> 4 leaves the read open")
        XCTAssertEqual(effect(4, 2, open: true), .none, "4 -> 2 reuses the open read")
        XCTAssertEqual(effect(2, 5, open: true), .none, "2 -> 5 leaves the read open")
        XCTAssertEqual(effect(5, 1, open: true), .none, "5 -> 1 changes nothing")
        XCTAssertEqual(effect(2, 2, open: true), .none)
    }

    func testPercentConvertsToPagesForPrintAndEbooks() throws {
        let fields = try ReadLifecyclePlanner.progressFields(for: .percent(50), state: state(pages: 300))
        XCTAssertEqual(fields.pages, 150)
        XCTAssertNil(fields.seconds)
    }

    func testPercentConvertsToSecondsForAudiobooks() throws {
        let fields = try ReadLifecyclePlanner.progressFields(
            for: .percent(25),
            state: state(pages: nil, audioSeconds: 3600, isAudiobook: true)
        )
        XCTAssertEqual(fields.seconds, 900)
        XCTAssertNil(fields.pages)
    }

    func testPercentWithoutATotalIsRejected() {
        XCTAssertThrowsError(
            try ReadLifecyclePlanner.progressFields(for: .percent(40), state: state(pages: nil))
        ) { error in
            XCTAssertEqual(error as? ReadLifecycleError, .unknownTotal)
        }
        XCTAssertThrowsError(
            try ReadLifecyclePlanner.progressFields(for: .percent(40), state: state(pages: nil, audioSeconds: nil, isAudiobook: true))
        )
    }

    func testPagesAndSecondsAreTakenAsEntered() throws {
        XCTAssertEqual(try ReadLifecyclePlanner.progressFields(for: .pages(7), state: state()).pages, 7)
        XCTAssertEqual(try ReadLifecyclePlanner.progressFields(for: .seconds(90), state: state()).seconds, 90)
    }
}

@MainActor
final class ReadingProgressManagerTests: XCTestCase {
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

    private func libraryBook(id: Int, status: Int?, userBookId: Int? = 5, openReadId: Int? = nil) -> Book {
        Book(from: makeBookModel(id: id)).with(statusId: .some(status), userBookId: .some(userBookId), openReadId: .some(openReadId))
    }

    private func open(_ id: Int, pages: Int? = nil) -> HardcoverUserBookRead {
        HardcoverUserBookRead(id: id, progress: nil, progress_pages: pages, progress_seconds: nil, started_at: "2026-10-11", finished_at: nil)
    }

    private func finished(_ id: Int) -> HardcoverUserBookRead {
        HardcoverUserBookRead(id: id, progress: nil, progress_pages: 320, progress_seconds: nil, started_at: "2026-10-01", finished_at: "2026-10-10")
    }

    // MARK: - Start

    func testStartingANewBookSendsOnlyTheStatusAndAdoptsTheServerRead() async throws {
        let service = TestHardcoverService()
        service.insertUserBookResult = makeUserBook(id: 21, bookId: 1)
        // Not in the library on Hardcover yet; after the insert, the read Hardcover opened is listed.
        service.userBookDetailSequence = [nil]
        service.userBookDetailResult = makeUserBook(id: 21, bookId: 1, reads: [open(301)])
        _ = try configured(service)

        ReadingProgressManager.shared.start(book: Book(from: makeBookModel(id: 1)))
        XCTAssertTrue(LibraryManager.shared.hasOpenRead(bookId: 1), "The read Hardcover will open shows at once")
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.insertUserBookCalls.map(\.statusId), [2])
        XCTAssertTrue(service.insertReadCalls.isEmpty, "Hardcover opens the read; the app must not insert one")
        XCTAssertTrue(service.updateReadCalls.isEmpty)
        XCTAssertEqual(LibraryManager.shared.openReadId(for: 1), 301)
    }

    func testTheReadInTheStatusReplyIsAdoptedWithoutAnotherLookUp() async throws {
        let service = TestHardcoverService()
        var reply = makeUserBook(id: 5, bookId: 2)
        reply.open_reads = [open(410)]
        service.updateUserBookResult = reply
        _ = try configured(service)
        LibraryManager.shared.addBookOptimistically(libraryBook(id: 2, status: 1))

        ReadingProgressManager.shared.start(book: libraryBook(id: 2, status: 1))
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.updateUserBookCalls.map(\.statusId), [2])
        XCTAssertEqual(LibraryManager.shared.openReadId(for: 2), 410)
        XCTAssertTrue(service.fetchUserBookDetailCalls.isEmpty)
    }

    func testTheServerReadIsAdoptedAfterTheReadLag() async throws {
        let service = TestHardcoverService()
        _ = try configured(service)
        LibraryManager.shared.addBookOptimistically(libraryBook(id: 2, status: 1))
        // The first two looks do not list the read yet.
        service.userBookDetailSequence = [makeUserBook(id: 5, bookId: 2, reads: []), makeUserBook(id: 5, bookId: 2, reads: [])]
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 2, reads: [open(411)])

        ReadingProgressManager.shared.start(book: libraryBook(id: 2, status: 1))
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.fetchUserBookDetailCalls.count, 3)
        XCTAssertEqual(LibraryManager.shared.openReadId(for: 2), 411)
        XCTAssertTrue(service.insertReadCalls.isEmpty)
    }

    // MARK: - Progress

    func testProgressQueuedOfflineBeforeTheServerReadExistsResolvesToIt() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }
        let book = libraryBook(id: 2, status: 1)
        LibraryManager.shared.addBookOptimistically(book)

        try ReadingProgressManager.shared.updateProgress(book: book, update: .pages(40))
        try ReadingProgressManager.shared.updateProgress(book: book, update: .pages(55))
        XCTAssertEqual(try persisted(context).map(\.mutationType), ["update_user_book", "update_user_book_read"],
                       "Status first, then one merged progress write; no read insert")

        // Back online. Hardcover opened read 808 when the status changed.
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 2, reads: [open(808)])
        MutationQueue.shared.connectivityCheck = { true }
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.updateUserBookCalls.map(\.statusId), [2])
        XCTAssertEqual(service.updateReadCalls.map(\.id), [808])
        XCTAssertEqual(service.updateReadCalls.first?.read.progressPages, 55)
        XCTAssertTrue(service.insertReadCalls.isEmpty)
    }

    func testRepeatedProgressUpdatesReuseTheOpenReadAndCoalesce() async throws {
        let service = TestHardcoverService()
        _ = try configured(service)
        let book = libraryBook(id: 2, status: 2, openReadId: 700)
        LibraryManager.shared.addBookOptimistically(book)

        try ReadingProgressManager.shared.updateProgress(book: book, update: .pages(50))
        try ReadingProgressManager.shared.updateProgress(book: book, update: .percent(50))
        await MutationQueue.shared.processQueue()

        XCTAssertTrue(service.insertReadCalls.isEmpty, "Progress must not open a second read")
        XCTAssertEqual(service.updateReadCalls.count, 1)
        XCTAssertEqual(service.updateReadCalls.first?.id, 700)
        // The fixture book has 320 pages, so 50% is 160.
        XCTAssertEqual(service.updateReadCalls.first?.read.progressPages, 160)
        XCTAssertNil(service.updateReadCalls.first?.read.finishedAt)
    }

    func testProgressOpensAReadOnlyWhenReadingAndNoneAppearsAfterTheLag() async throws {
        let service = TestHardcoverService()
        service.insertReadResult = 909
        // Status 2 on Hardcover with no open read, for example after its read was deleted in read history.
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 2, reads: [finished(700)])
        _ = try configured(service)
        let book = libraryBook(id: 2, status: 2)
        LibraryManager.shared.addBookOptimistically(book)

        try ReadingProgressManager.shared.updateProgress(book: book, update: .pages(30))
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.fetchUserBookDetailCalls.count, 1 + MutationQueue.shared.openReadLookupDelays.count,
                       "Looks for the whole lag window before opening a read")
        XCTAssertEqual(service.insertReadCalls.count, 1)
        XCTAssertEqual(service.insertReadCalls.first?.read.progressPages, 30)
        XCTAssertEqual(service.insertReadCalls.first?.read.startedAt, HardcoverDateFormat.string(from: .now))
        XCTAssertNil(service.insertReadCalls.first?.read.finishedAt)
        XCTAssertTrue(service.updateReadCalls.isEmpty)
        XCTAssertEqual(LibraryManager.shared.openReadId(for: 2), 909)
    }

    func testProgressNeverOpensAReadWhenHardcoverDoesNotHaveTheBookAsReading() async throws {
        let service = TestHardcoverService()
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 2, reads: [], status: 4)
        let context = try configured(service)
        LibraryManager.shared.addBookOptimistically(libraryBook(id: 2, status: 2))

        SyncManager.shared.enqueueUpdateUserBookRead(bookId: 2, progressPages: 30)
        await MutationQueue.shared.processQueue()

        XCTAssertTrue(service.insertReadCalls.isEmpty)
        XCTAssertEqual(try persisted(context).map(\.status), ["failed"])
    }

    func testProgressWaitsBehindAFailedStart() async throws {
        let service = TestHardcoverService()
        service.updateUserBookError = GraphQLClientError.graphQLErrors(["nope"])
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 2, reads: [])
        let context = try configured(service)
        let book = libraryBook(id: 2, status: 1)
        LibraryManager.shared.addBookOptimistically(book)

        try ReadingProgressManager.shared.updateProgress(book: book, update: .pages(30))
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(try persisted(context).map(\.status), ["failed", "pending"])
        XCTAssertTrue(service.insertReadCalls.isEmpty)
        XCTAssertTrue(service.updateReadCalls.isEmpty)
    }

    func testAnOpenedReadThatMayHaveAppliedIsFoundOnReplayInsteadOfOpeningASecond() async throws {
        let service = TestHardcoverService()
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 2, reads: [])
        service.insertReadError = URLError(.timedOut)
        let context = try configured(service)
        let savedDelay = MutationQueue.shared.readLagRetryDelay
        MutationQueue.shared.readLagRetryDelay = 0
        defer { MutationQueue.shared.readLagRetryDelay = savedDelay }
        LibraryManager.shared.addBookOptimistically(libraryBook(id: 2, status: 2))

        SyncManager.shared.enqueueUpdateUserBookRead(bookId: 2, progressPages: 30)
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.insertReadCalls.count, 1)
        XCTAssertEqual(try persisted(context).map(\.status), ["pending"], "Kept for a replay")

        // The timed-out insert did apply. The replay finds that read and updates it.
        service.insertReadError = nil
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 2, reads: [open(950)])
        try await Task.sleep(for: .seconds(2.2))
        await MutationQueue.shared.processQueue(userInitiated: true)

        XCTAssertEqual(service.insertReadCalls.count, 1, "No second read")
        XCTAssertEqual(service.updateReadCalls.map(\.id), [950])
        XCTAssertEqual(LibraryManager.shared.openReadId(for: 2), 950)
    }

    // MARK: - Finish and re-read

    func testFinishingSendsOnlyTheStatusAndMirrorsTheFinishedRead() async throws {
        let service = TestHardcoverService()
        _ = try configured(service)
        let book = libraryBook(id: 2, status: 2, openReadId: 700).with(currentProgress: .some(100))
        LibraryManager.shared.addBookOptimistically(book)

        ReadingProgressManager.shared.finish(book: book)
        XCTAssertFalse(LibraryManager.shared.hasOpenRead(bookId: 2))
        XCTAssertEqual(LibraryManager.shared.book(withID: 2)?.currentProgress, 320, "Hardcover sets the full page count")
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.updateUserBookCalls.map(\.statusId), [3])
        XCTAssertTrue(service.updateReadCalls.isEmpty, "No finished_at write")
        XCTAssertTrue(service.insertReadCalls.isEmpty)
        XCTAssertNil(LibraryManager.shared.openReadId(for: 2))
        XCTAssertFalse(LibraryManager.shared.hasOpenRead(bookId: 2))
    }

    func testMarkAsFinishedFromTheProgressSheetIsTheStatusOnly() async throws {
        // The progress sheet, Home and the Mark as Finished intent all call `finish`.
        let service = TestHardcoverService()
        let context = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }
        let book = libraryBook(id: 2, status: 2, openReadId: 700)
        LibraryManager.shared.addBookOptimistically(book)

        ReadingProgressManager.shared.finish(book: book)
        ReadingProgressManager.shared.finish(book: book)

        let rows = try persisted(context)
        XCTAssertEqual(rows.map(\.mutationType), ["update_user_book"])
        let payload = try JSONDecoder().decode(MutationPayload.self, from: rows[0].payload)
        XCTAssertEqual(payload.statusId, 3)
        XCTAssertNil(payload.finishedAt)
    }

    func testRereadAfterFinishingSendsOnlyTheStatusAndAdoptsTheNewRead() async throws {
        let service = TestHardcoverService()
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 2, reads: [open(900), finished(700)])
        _ = try configured(service)
        let book = libraryBook(id: 2, status: 3).with(currentProgress: .some(320))
        LibraryManager.shared.addBookOptimistically(book)

        ReadingProgressManager.shared.start(book: book)
        XCTAssertTrue(LibraryManager.shared.hasOpenRead(bookId: 2))
        XCTAssertNil(LibraryManager.shared.book(withID: 2)?.currentProgress, "A new read starts with no progress")
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.updateUserBookCalls.map(\.statusId), [2])
        XCTAssertTrue(service.insertReadCalls.isEmpty)
        XCTAssertEqual(LibraryManager.shared.openReadId(for: 2), 900)
    }

    func testARereadNeverAdoptsTheReadJustFinishedWhileReadsLag() async throws {
        let service = TestHardcoverService()
        _ = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }
        let book = libraryBook(id: 2, status: 2, openReadId: 700)
        LibraryManager.shared.addBookOptimistically(book)

        ReadingProgressManager.shared.finish(book: book)
        ReadingProgressManager.shared.start(book: book)
        try ReadingProgressManager.shared.updateProgress(book: book, update: .pages(5))

        // Hardcover's reads still list read 700 as open, then show the new read 901.
        service.userBookDetailSequence = [
            makeUserBook(id: 5, bookId: 2, reads: [open(700)]),
            makeUserBook(id: 5, bookId: 2, reads: [open(700)])
        ]
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 2, reads: [open(901), finished(700)])
        MutationQueue.shared.connectivityCheck = { true }
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.updateUserBookCalls.map(\.statusId), [3, 2])
        XCTAssertEqual(service.updateReadCalls.map(\.id), [901])
        XCTAssertTrue(service.insertReadCalls.isEmpty)
    }

    // MARK: - Paused and Did Not Finish

    func testDidNotFinishKeepsTheOpenRead() async throws {
        let service = TestHardcoverService()
        _ = try configured(service)
        let book = libraryBook(id: 2, status: 2, openReadId: 700).with(currentProgress: .some(80))
        LibraryManager.shared.addBookOptimistically(book)

        BookActions.setStatus(book, to: .didNotFinish)
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.updateUserBookCalls.map(\.statusId), [5])
        XCTAssertTrue(service.updateReadCalls.isEmpty)
        XCTAssertTrue(service.insertReadCalls.isEmpty)
        XCTAssertEqual(LibraryManager.shared.openReadId(for: 2), 700)
        XCTAssertTrue(LibraryManager.shared.hasOpenRead(bookId: 2))
        XCTAssertEqual(LibraryManager.shared.book(withID: 2)?.currentProgress, 80, "Not shown as finished")
    }

    func testResumingFromPausedReusesTheOpenRead() async throws {
        let service = TestHardcoverService()
        _ = try configured(service)
        let book = libraryBook(id: 2, status: 4, openReadId: 700).with(currentProgress: .some(80))
        LibraryManager.shared.addBookOptimistically(book)

        ReadingProgressManager.shared.start(book: book)
        XCTAssertEqual(LibraryManager.shared.book(withID: 2)?.currentProgress, 80, "Resuming keeps the read's progress")
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.updateUserBookCalls.map(\.statusId), [2])
        XCTAssertTrue(service.fetchUserBookDetailCalls.isEmpty, "The known open read is kept without a look-up")
        XCTAssertEqual(LibraryManager.shared.openReadId(for: 2), 700)
    }

    // MARK: - Errors

    func testPercentWithoutATotalIsReportedAndNothingIsQueued() throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        // A book with no page count at all, so a percentage cannot be converted.
        let noPages = HardcoverBook(
            id: 2, title: "No Pages", slug: nil, pages: nil, image: nil,
            cached_contributors: nil, contributions: nil, book_series: nil
        )
        let book = Book(from: noPages).with(statusId: .some(2), userBookId: .some(5), openReadId: .some(700))
        LibraryManager.shared.addBookOptimistically(book)

        XCTAssertThrowsError(try ReadingProgressManager.shared.updateProgress(book: book, update: .percent(30)))
        XCTAssertTrue(try context.fetch(FetchDescriptor<PendingMutation>()).isEmpty)
    }
}
