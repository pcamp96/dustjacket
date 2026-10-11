import Foundation

/// Applies the reading lifecycle to a book. `ReadLifecyclePlanner` decides the steps. This type queues
/// each step and updates the local state straight away, so the UI does not wait for the network.
///
/// Hardcover opens, finishes and reopens reads itself when the status changes, so the local state mirrors
/// what the server will do (`ReadLifecyclePlanner.serverReadEffect`) and the queue adopts the server's read.
@MainActor
final class ReadingProgressManager {
    static let shared = ReadingProgressManager()

    private init() {}

    /// Starts reading: status becomes Currently Reading. Hardcover opens a read if none is open.
    func start(book: Book) {
        apply(ReadLifecyclePlanner.start(state: lifecycleState(for: book)), book: book)
    }

    /// Records progress on the open read. Percentages are converted to pages (or seconds for audiobooks).
    /// Throws `ReadLifecycleError.unknownTotal` when a percentage cannot be converted.
    func updateProgress(book: Book, update: ReadProgressUpdate) throws {
        let plan = try ReadLifecyclePlanner.updateProgress(update, state: lifecycleState(for: book))
        apply(plan, book: book)
    }

    /// Finishes the book: status becomes Read. Hardcover finishes the open read with the full page count.
    func finish(book: Book) {
        apply(ReadLifecyclePlanner.finish(state: lifecycleState(for: book)), book: book)
    }

    /// Sets any status through the same path, so the local reads mirror what Hardcover does.
    func setStatus(book: Book, statusId: Int) {
        apply([.setStatus(statusId)], book: book)
    }

    /// Rates the book (0 clears the rating). Hardcover marks a Want to Read or Currently Reading book as Read
    /// when it is rated, and finishes the open read of a Currently Reading one. The queued write carries that
    /// status explicitly, so the queue, reloads and the read adoption treat it as the status change it is, and
    /// the local state mirrors it now.
    func rate(book: Book, rating: Double) {
        let library = LibraryManager.shared
        let current = library.anyBook(withID: book.id) ?? book
        let impliedStatus = ReadLifecyclePlanner.statusAfterRating(rating, statusId: current.statusId)
        // Judged before the write is queued: the queued status change itself counts as closing the read.
        let effect = impliedStatus.map {
            ReadLifecyclePlanner.serverReadEffect(from: current.statusId, to: $0, hasOpenRead: library.hasOpenRead(bookId: book.id))
        } ?? .none
        SyncManager.shared.enqueueRating(bookId: book.id, rating: rating, statusId: impliedStatus)
        library.updateBookRatingOptimistically(bookId: book.id, rating: rating)
        if let impliedStatus {
            mirrorStatusChange(current: current, to: impliedStatus, effect: effect)
        }
    }

    /// The facts the planner needs, using the library's latest copy of the book.
    func lifecycleState(for book: Book) -> ReadLifecycleState {
        let current = LibraryManager.shared.anyBook(withID: book.id) ?? book
        return ReadLifecycleState(
            statusId: current.statusId,
            hasOpenRead: LibraryManager.shared.hasOpenRead(bookId: book.id),
            pageCount: current.effectivePageCount,
            audioSeconds: current.editionAudioSeconds,
            isAudiobook: current.isAudiobook
        )
    }

    /// Shows a status change and its effect on the reads locally, the way Hardcover will apply it.
    private func mirrorStatusChange(current: Book, to statusId: Int, effect: ReadLifecyclePlanner.ServerReadEffect) {
        let library = LibraryManager.shared
        let bookId = current.id
        // The latest copy, so a rating set just before is kept.
        let latest = library.anyBook(withID: bookId) ?? current
        library.upsertBook(latest.with(statusId: .some(statusId)))
        switch effect {
        case .none:
            break
        case .opensRead:
            library.markReadOpenedLocally(bookId: bookId)
            // A new read starts with no progress, not the previous read's.
            library.updateBookProgressOptimistically(bookId: bookId)
        case .finishesOpenRead:
            library.markReadClosedLocally(bookId: bookId)
            // Hardcover sets the finished read's progress to the full page count.
            if let pages = current.effectivePageCount, pages > 0 {
                library.updateBookProgressOptimistically(
                    bookId: bookId,
                    currentProgress: pages,
                    progressSeconds: current.progressSeconds
                )
            }
        }
    }

    private func apply(_ plan: [ReadMutation], book: Book) {
        let library = LibraryManager.shared
        let bookId = book.id

        for step in plan {
            switch step {
            case .setStatus(let statusId):
                let current = library.anyBook(withID: bookId) ?? book
                let effect = ReadLifecyclePlanner.serverReadEffect(
                    from: current.statusId,
                    to: statusId,
                    hasOpenRead: library.hasOpenRead(bookId: bookId)
                )
                SyncManager.shared.enqueueSetStatus(bookId: bookId, statusId: statusId, editionId: current.editionId)
                mirrorStatusChange(current: current, to: statusId, effect: effect)

            case .updateOpenRead(let pages, let seconds):
                SyncManager.shared.enqueueUpdateUserBookRead(
                    bookId: bookId,
                    progressPages: pages,
                    progressSeconds: seconds
                )
                if pages != nil || seconds != nil {
                    library.updateBookProgressOptimistically(
                        bookId: bookId,
                        currentProgress: pages,
                        progressSeconds: seconds
                    )
                }
            }
        }
    }
}
