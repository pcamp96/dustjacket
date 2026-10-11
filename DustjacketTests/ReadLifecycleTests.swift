import XCTest
import SwiftData
@testable import Dustjacket

private let today = "2026-10-10"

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
            editionId: 10,
            pageCount: pages,
            audioSeconds: audioSeconds,
            isAudiobook: isAudiobook
        )
    }

    func testStartFromWantToReadOpensARead() {
        let plan = ReadLifecyclePlanner.start(state: state(status: 1), today: today)
        XCTAssertEqual(plan, [
            .setStatus(2),
            .insertRead(editionId: 10, startedAt: today, finishedAt: nil, progressPages: nil, progressSeconds: nil)
        ])
    }

    func testStartWhileAReadIsOpenOnlyFixesStatus() {
        XCTAssertEqual(
            ReadLifecyclePlanner.start(state: state(status: 4, openRead: true), today: today),
            [.setStatus(2)]
        )
        XCTAssertEqual(
            ReadLifecyclePlanner.start(state: state(status: 2, openRead: true), today: today),
            []
        )
    }

    func testRereadAfterFinishingOpensANewRead() {
        // Finished books have status 3 and no open read.
        let plan = ReadLifecyclePlanner.start(state: state(status: 3, openRead: false), today: today)
        XCTAssertEqual(plan.first, .setStatus(2))
        XCTAssertEqual(plan.last, .insertRead(editionId: 10, startedAt: today, finishedAt: nil, progressPages: nil, progressSeconds: nil))
    }

    func testProgressUpdatesTheOpenReadAndNeverInsertsASecondOne() throws {
        let plan = try ReadLifecyclePlanner.updateProgress(
            .pages(120),
            state: state(status: 2, openRead: true),
            today: today
        )
        XCTAssertEqual(plan, [.updateOpenRead(startedAt: nil, finishedAt: nil, progressPages: 120, progressSeconds: nil)])
        XCTAssertFalse(plan.contains { if case .insertRead = $0 { true } else { false } })
    }

    func testProgressWithNoOpenReadInsertsOneWithTheProgress() throws {
        let plan = try ReadLifecyclePlanner.updateProgress(
            .pages(12),
            state: state(status: 2, openRead: false),
            today: today
        )
        XCTAssertEqual(plan, [
            .insertRead(editionId: 10, startedAt: today, finishedAt: nil, progressPages: 12, progressSeconds: nil)
        ])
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

    func testFinishSetsFinishedAtOnTheOpenReadAndMarksRead() {
        let plan = ReadLifecyclePlanner.finish(state: state(status: 2, openRead: true), today: today)
        XCTAssertEqual(plan, [
            .setStatus(3),
            .updateOpenRead(startedAt: nil, finishedAt: today, progressPages: nil, progressSeconds: nil)
        ])
    }

    func testFinishWithoutAnOpenReadRecordsAFinishedRead() {
        let plan = ReadLifecyclePlanner.finish(state: state(status: 2, openRead: false), today: today)
        // The start date is unknown, so none is invented.
        XCTAssertEqual(plan, [
            .setStatus(3),
            .insertRead(editionId: 10, startedAt: nil, finishedAt: today, progressPages: nil, progressSeconds: nil)
        ])
    }

    func testFinishingAlreadyReadBookOnlyTouchesTheRead() {
        let plan = ReadLifecyclePlanner.finish(state: state(status: 3, openRead: true), today: today)
        XCTAssertEqual(plan.count, 1)
    }

    func testMarkingAnAlreadyReadBookAgainFabricatesNoRead() {
        // Repeated "Read" taps (status menu, intent, Home sheet) must not add a finished read each time.
        XCTAssertEqual(ReadLifecyclePlanner.finish(state: state(status: 3, openRead: false), today: today), [])
        XCTAssertEqual(ReadLifecyclePlanner.finish(state: state(status: 3, openRead: false), today: today), [])
    }

    func testFinishingFromAnotherStatusStillRecordsARead() {
        let plan = ReadLifecyclePlanner.finish(state: state(status: 1, openRead: false), today: today)
        XCTAssertEqual(plan, [
            .setStatus(3),
            .insertRead(editionId: 10, startedAt: nil, finishedAt: today, progressPages: nil, progressSeconds: nil)
        ])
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

    func testStartingABookInsertsTheLibraryEntryAndOneRead() async throws {
        let service = TestHardcoverService()
        service.insertUserBookResult = makeUserBook(id: 21, bookId: 1)
        service.insertReadResult = 301
        _ = try configured(service)

        ReadingProgressManager.shared.start(book: Book(from: makeBookModel(id: 1)))
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.insertUserBookCalls.map(\.statusId), [2])
        XCTAssertEqual(service.insertReadCalls.count, 1)
        XCTAssertEqual(service.insertReadCalls.first?.userBookId, 21)
        XCTAssertEqual(service.insertReadCalls.first?.read.startedAt, HardcoverDateFormat.string(from: .now))
    }

    func testRepeatedProgressUpdatesReuseTheOpenReadAndCoalesce() async throws {
        let service = TestHardcoverService()
        _ = try configured(service)
        let book = Book(from: makeBookModel(id: 2))
            .with(statusId: .some(2), userBookId: .some(5), openReadId: .some(700))
        LibraryManager.shared.addBookOptimistically(book)

        try ReadingProgressManager.shared.updateProgress(book: book, update: .pages(50))
        try ReadingProgressManager.shared.updateProgress(book: book, update: .percent(50))
        await MutationQueue.shared.processQueue()

        XCTAssertTrue(service.insertReadCalls.isEmpty, "Progress must not open a second read")
        XCTAssertEqual(service.updateReadCalls.count, 1)
        XCTAssertEqual(service.updateReadCalls.first?.id, 700)
        // The fixture book has 320 pages, so 50% is 160.
        XCTAssertEqual(service.updateReadCalls.first?.read.progressPages, 160)
    }

    func testFinishingClosesTheReadAndSetsStatusRead() async throws {
        let service = TestHardcoverService()
        service.insertUserBookResult = makeUserBook(id: 5, bookId: 2)
        _ = try configured(service)
        let book = Book(from: makeBookModel(id: 2))
            .with(statusId: .some(2), userBookId: .some(5), openReadId: .some(700))
        LibraryManager.shared.addBookOptimistically(book)

        ReadingProgressManager.shared.finish(book: book)
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.updateUserBookCalls.map(\.statusId), [3])
        XCTAssertEqual(service.updateReadCalls.first?.id, 700)
        XCTAssertEqual(service.updateReadCalls.first?.read.finishedAt, HardcoverDateFormat.string(from: .now))
        XCTAssertFalse(LibraryManager.shared.hasOpenRead(bookId: 2))
    }

    func testRereadAfterFinishingInsertsANewRead() async throws {
        let service = TestHardcoverService()
        _ = try configured(service)
        let book = Book(from: makeBookModel(id: 2)).with(statusId: .some(3), userBookId: .some(5))
        LibraryManager.shared.addBookOptimistically(book)

        ReadingProgressManager.shared.start(book: book)
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.updateUserBookCalls.map(\.statusId), [2])
        XCTAssertEqual(service.insertReadCalls.count, 1)
        XCTAssertNil(service.insertReadCalls.first?.read.finishedAt)
    }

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
