import XCTest
import SwiftData
@testable import Dustjacket

/// Rating rules verified live (docs/LIVE_RESULTS.md, "A rating changes the status; a review does not").
final class RatingRuleTests: XCTestCase {
    func testRatingMarksWantToReadAndCurrentlyReadingAsRead() {
        XCTAssertEqual(ReadLifecyclePlanner.statusAfterRating(4, statusId: 1), 3)
        XCTAssertEqual(ReadLifecyclePlanner.statusAfterRating(0.5, statusId: 2), 3)
    }

    func testRatingLeavesOtherStatusesAlone() {
        for status in [3, 4, 5, 6] {
            XCTAssertNil(ReadLifecyclePlanner.statusAfterRating(4, statusId: status), "status \(status)")
        }
        XCTAssertNil(ReadLifecyclePlanner.statusAfterRating(4, statusId: nil))
    }

    func testClearingARatingNeverChangesTheStatus() {
        XCTAssertNil(ReadLifecyclePlanner.statusAfterRating(0, statusId: 1))
        XCTAssertNil(ReadLifecyclePlanner.statusAfterRating(0, statusId: 2))
    }

    func testConfirmationText() {
        XCTAssertEqual(ReadLifecyclePlanner.ratingConfirmation(rating: 3, statusId: 1), "Rating marks this book as Read.")
        XCTAssertEqual(ReadLifecyclePlanner.ratingConfirmation(rating: 3, statusId: 2),
                       "Rating marks this book as Read and finishes your current read.")
        XCTAssertNil(ReadLifecyclePlanner.ratingConfirmation(rating: 3, statusId: 4))
        XCTAssertNil(ReadLifecyclePlanner.ratingConfirmation(rating: 0, statusId: 2))
    }
}

@MainActor
final class RatingQueueTests: XCTestCase {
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

    private func persistedPayloads(_ context: ModelContext) throws -> [(String, MutationPayload)] {
        try context.fetch(FetchDescriptor<PendingMutation>(sortBy: [SortDescriptor(\.createdAt)])).map {
            ($0.mutationType, try JSONDecoder().decode(MutationPayload.self, from: $0.payload))
        }
    }

    private func libraryBook(id: Int, status: Int?, openReadId: Int? = nil) -> Book {
        Book(from: makeBookModel(id: id)).with(statusId: .some(status), userBookId: .some(5), openReadId: .some(openReadId))
    }

    private func open(_ id: Int) -> HardcoverUserBookRead {
        HardcoverUserBookRead(id: id, progress: nil, progress_pages: nil, progress_seconds: nil, started_at: "2026-10-11", finished_at: nil)
    }

    private func finished(_ id: Int) -> HardcoverUserBookRead {
        HardcoverUserBookRead(id: id, progress: nil, progress_pages: 320, progress_seconds: nil, started_at: "2026-10-01", finished_at: "2026-10-11")
    }

    func testAClearedRatingDoesNotComeBackWhileHardcoverCatchesUp() async throws {
        _ = try configured(TestHardcoverService())
        let library = LibraryManager.shared
        let rated = libraryBook(id: 2, status: 3).with(rating: .some(4))
        library.addBookOptimistically(rated.with(rating: .some(nil)))
        library.noteUserBookWriteSynced(bookId: 2)

        library.upsertServerBook(rated)
        XCTAssertNil(try XCTUnwrap(library.book(withID: 2)).rating)
    }

    /// The book is already on Hardcover, rated there. The app didn't know.
    func testAddingABookRatedOnHardcoverKeepsThatRating() async throws {
        _ = try configured(TestHardcoverService())
        let library = LibraryManager.shared
        library.addBookOptimistically(libraryBook(id: 2, status: 1))
        let onHardcover = makeUserBook(id: 5, bookId: 2, status: 1, rating: 4)
        library.applyUserBookInserted(bookId: 2, userBook: onHardcover)
        library.noteUserBookWriteSynced(bookId: 2)
        XCTAssertEqual(library.book(withID: 2)?.rating, 4)
    }

    func testRatingAWantToReadBookMarksItReadLocallyAndInTheQueuedWrite() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }
        let book = libraryBook(id: 2, status: 1)
        LibraryManager.shared.addBookOptimistically(book)

        ReadingProgressManager.shared.rate(book: book, rating: 4)

        let current = try XCTUnwrap(LibraryManager.shared.book(withID: 2))
        XCTAssertEqual(current.statusId, 3)
        XCTAssertEqual(current.rating, 4)
        XCTAssertFalse(LibraryManager.shared.hasOpenRead(bookId: 2))
        let rows = try persistedPayloads(context)
        XCTAssertEqual(rows.map(\.0), ["update_user_book"])
        XCTAssertEqual(rows.first?.1.statusId, 3, "The status Hardcover sets is sent with the rating")
        XCTAssertEqual(rows.first?.1.rating, 4)

        MutationQueue.shared.connectivityCheck = { true }
        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.updateUserBookCalls.map(\.statusId), [3])
        XCTAssertEqual(service.updateUserBookCalls.map(\.rating), [4])
        XCTAssertTrue(service.insertReadCalls.isEmpty)
        XCTAssertTrue(service.updateReadCalls.isEmpty)
    }

    func testRatingACurrentlyReadingBookFinishesItsOpenRead() async throws {
        let service = TestHardcoverService()
        _ = try configured(service)
        let book = libraryBook(id: 2, status: 2, openReadId: 700).with(currentProgress: .some(90))
        LibraryManager.shared.addBookOptimistically(book)

        ReadingProgressManager.shared.rate(book: book, rating: 3.5)

        let current = try XCTUnwrap(LibraryManager.shared.book(withID: 2))
        XCTAssertEqual(current.statusId, 3)
        XCTAssertEqual(current.currentProgress, 320, "Hardcover sets the finished read's progress to the page count")
        XCTAssertFalse(LibraryManager.shared.hasOpenRead(bookId: 2))
        XCTAssertTrue(LibraryManager.shared.currentlyReading().isEmpty, "Home and widgets drop it from Reading Now")

        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.updateUserBookCalls.map(\.statusId), [3])
        XCTAssertTrue(service.updateReadCalls.isEmpty, "No finished_at write: Hardcover finishes the read")
        XCTAssertNil(LibraryManager.shared.openReadId(for: 2))
        XCTAssertFalse(LibraryManager.shared.isUsableOpenRead(700), "The server-finished read is never adopted as open")
    }

    func testRatingPausedOrDidNotFinishSendsOnlyTheRating() throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }
        for (id, status) in [(4, 4), (5, 5), (6, 3)] {
            let book = libraryBook(id: id, status: status, openReadId: status == 3 ? nil : 800 + id)
            LibraryManager.shared.addBookOptimistically(book)
            ReadingProgressManager.shared.rate(book: book, rating: 2)
            XCTAssertEqual(LibraryManager.shared.book(withID: id)?.statusId, status)
        }
        XCTAssertTrue(LibraryManager.shared.hasOpenRead(bookId: 4), "Paused keeps its open read")
        XCTAssertTrue(LibraryManager.shared.hasOpenRead(bookId: 5), "Did Not Finish keeps its open read")
        XCTAssertEqual(try persistedPayloads(context).map(\.1.statusId), [nil, nil, nil])
    }

    func testClearingARatingDoesNotRevertTheStatus() throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }
        let book = libraryBook(id: 2, status: 1)
        LibraryManager.shared.addBookOptimistically(book)

        ReadingProgressManager.shared.rate(book: book, rating: 4)
        ReadingProgressManager.shared.rate(book: book, rating: 0)

        XCTAssertEqual(LibraryManager.shared.book(withID: 2)?.statusId, 3)
        XCTAssertNil(LibraryManager.shared.book(withID: 2)?.rating)
        XCTAssertEqual(try persistedPayloads(context).map(\.1.statusId), [3, nil])
    }

    func testRatingIsOrderedWithProgressAndARereadAdoptsOnlyTheNewRead() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        MutationQueue.shared.connectivityCheck = { false }
        let book = libraryBook(id: 2, status: 2, openReadId: 700)
        LibraryManager.shared.addBookOptimistically(book)

        // Progress on the open read, then a rating (finishes it), then progress again (a re-read).
        try ReadingProgressManager.shared.updateProgress(book: book, update: .pages(100))
        ReadingProgressManager.shared.rate(book: book, rating: 5)
        try ReadingProgressManager.shared.updateProgress(book: book, update: .pages(10))
        XCTAssertEqual(try persistedPayloads(context).map(\.0),
                       ["update_user_book_read", "update_user_book", "update_user_book", "update_user_book_read"],
                       "Kept in order: the second progress write is not merged across the rating")

        // Hardcover's reads still list read 700 as open for a moment, then the re-read's read 901.
        service.userBookDetailSequence = [
            makeUserBook(id: 5, bookId: 2, reads: [open(700)]),
            makeUserBook(id: 5, bookId: 2, reads: [open(700)])
        ]
        service.userBookDetailResult = makeUserBook(id: 5, bookId: 2, reads: [open(901), finished(700)])
        MutationQueue.shared.connectivityCheck = { true }
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.updateUserBookCalls.map(\.statusId), [3, 2])
        XCTAssertEqual(service.updateReadCalls.map(\.id), [700, 901], "Progress before the rating on 700, after it on the new read")
        XCTAssertTrue(service.insertReadCalls.isEmpty)
    }

    func testARatingQueuedByAnOlderBuildStillClosesTheServerFinishedRead() async throws {
        let service = TestHardcoverService()
        service.updateUserBookResult = makeUserBook(id: 5, bookId: 2, reads: [finished(700)], status: 3)
        _ = try configured(service)
        LibraryManager.shared.addBookOptimistically(libraryBook(id: 2, status: 2, openReadId: 700))

        // An older build queued the rating alone.
        SyncManager.shared.enqueueUpdateUserBook(bookId: 2, rating: 4)
        await MutationQueue.shared.processQueue()

        XCTAssertNil(LibraryManager.shared.openReadId(for: 2))
        XCTAssertFalse(LibraryManager.shared.isUsableOpenRead(700))
    }
}

/// Hardcover stores slate paragraphs in `review_raw` joined by a blank line. The editor maps blank-line-separated
/// blocks to paragraphs, so the slate, `review_raw` and the editor text agree and re-saving never grows.
final class ReviewRoundTripTests: XCTestCase {
    /// What Hardcover stores in `review_raw` for a slate (docs/LIVE_RESULTS.md).
    private func serverRaw(for text: String) -> String {
        ReviewSlate.document(from: text)
            .compactMap { (($0["children"] as? [[String: Any]])?.first?["text"]) as? String }
            .joined(separator: "\n\n")
    }

    private func decodedSlate(for text: String) throws -> HardcoverJSONValue {
        let data = try JSONSerialization.data(withJSONObject: ReviewSlate.document(from: text))
        return try JSONDecoder().decode(HardcoverJSONValue.self, from: data)
    }

    private func readBack(_ text: String, preferSlate: Bool) throws -> String? {
        try ReviewSlate.reviewText(
            raw: serverRaw(for: text),
            slate: preferSlate ? decodedSlate(for: text) : nil
        )
    }

    func testBlankLineSeparatedBlocksAreParagraphs() {
        XCTAssertEqual(ReviewSlate.paragraphs(of: "Probe one.\n\nProbe two."), ["Probe one.", "Probe two."])
        XCTAssertEqual(ReviewSlate.paragraphs(of: "Line one\nline two\n\n\n\nNext"), ["Line one\nline two", "Next"])
        XCTAssertEqual(ReviewSlate.paragraphs(of: "\n\n  \nOnly\n\n"), ["Only"])
        XCTAssertEqual(ReviewSlate.paragraphs(of: "   \n"), [])
    }

    func testTheLiveExampleReadsBackTheSameFromSlateOrRaw() throws {
        let text = "Probe one.\n\nProbe two."
        XCTAssertEqual(serverRaw(for: text), "Probe one.\n\nProbe two.", "Matches what Hardcover stored live")
        XCTAssertEqual(try readBack(text, preferSlate: true), text)
        XCTAssertEqual(try readBack(text, preferSlate: false), text)
    }

    func testResavingAnUnchangedReviewNeverGrows() throws {
        let inputs = [
            "One line",
            "Single\nline breaks\nkept",
            "Para one\n\nPara two\n\n\nPara three",
            "\nLeading and trailing\n\n",
            "Windows\r\n\r\nline endings",
            "Quotes \"and\" \\ backslashes\n\n🙂 emoji"
        ]
        for input in inputs {
            for preferSlate in [true, false] {
                var text = input
                var previous: String?
                for _ in 0..<4 {
                    text = try XCTUnwrap(readBack(text, preferSlate: preferSlate))
                    if let previous {
                        XCTAssertEqual(text, previous, "Stable after the first save: \(input.debugDescription)")
                    }
                    previous = text
                }
                XCTAssertEqual(text, ReviewSlate.normalized(input))
            }
        }
    }

    func testOldOneLinePerParagraphSlatesReadAsBlocks() {
        // Earlier builds saved every line as a paragraph, including empty ones for blank lines.
        let old = HardcoverJSONValue.array(["A", "", "B", "C"].map { line in
            .object(["type": .string("paragraph"), "children": .array([.object(["text": .string(line)])])])
        })
        XCTAssertEqual(ReviewSlate.reviewText(raw: "A\n\n\n\nB\n\nC", slate: old), "A\n\nB\n\nC")
    }

    func testAClearedReviewStaysCleared() throws {
        XCTAssertEqual(ReviewSlate.document(from: "").count, 1, "A clear is sent as one empty paragraph, as before")
        XCTAssertEqual(try readBack("", preferSlate: true), "")
        XCTAssertNil(try readBack("  \n\n", preferSlate: false))
    }

    func testOptimisticSlateMatchesTheSavedForm() {
        let value = ReviewSlate.jsonValue(from: "a\n\n\nb")
        XCTAssertEqual(ReviewSlate.reviewText(raw: nil, slate: value), "a\n\nb")
    }
}
