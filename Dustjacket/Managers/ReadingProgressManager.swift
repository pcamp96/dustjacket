import Foundation

/// Applies the reading lifecycle to a book. `ReadLifecyclePlanner` decides the steps. This type queues
/// each step and updates the local state straight away, so the UI does not wait for the network.
@MainActor
final class ReadingProgressManager {
    static let shared = ReadingProgressManager()

    private init() {}

    /// Starts reading: status becomes Currently Reading, and a read opens if none is open.
    func start(book: Book) {
        let state = lifecycleState(for: book)
        apply(ReadLifecyclePlanner.start(state: state, today: today()), book: book)
    }

    /// Records progress on the open read. Percentages are converted to pages (or seconds for audiobooks).
    /// Throws `ReadLifecycleError.unknownTotal` when a percentage cannot be converted.
    func updateProgress(book: Book, update: ReadProgressUpdate) throws {
        let state = lifecycleState(for: book)
        let plan = try ReadLifecyclePlanner.updateProgress(update, state: state, today: today())
        apply(plan, book: book)
    }

    /// Finishes the book: sets finished_at on the open read (or records a finished read), then status Read.
    func finish(book: Book) {
        let state = lifecycleState(for: book)
        apply(ReadLifecyclePlanner.finish(state: state, today: today()), book: book)
    }

    /// The facts the planner needs, using the library's latest copy of the book.
    func lifecycleState(for book: Book) -> ReadLifecycleState {
        let current = LibraryManager.shared.anyBook(withID: book.id) ?? book
        return ReadLifecycleState(
            statusId: current.statusId,
            hasOpenRead: LibraryManager.shared.hasOpenRead(bookId: book.id),
            editionId: current.editionId,
            pageCount: current.effectivePageCount,
            audioSeconds: current.editionAudioSeconds,
            isAudiobook: current.isAudiobook
        )
    }

    private func apply(_ plan: [ReadMutation], book: Book) {
        let library = LibraryManager.shared
        let bookId = book.id

        for step in plan {
            switch step {
            case .setStatus(let statusId):
                let current = library.anyBook(withID: bookId) ?? book
                SyncManager.shared.enqueueSetStatus(bookId: bookId, statusId: statusId, editionId: current.editionId)
                library.upsertBook(current.with(statusId: .some(statusId)))

            case .insertRead(let editionId, let startedAt, let finishedAt, let pages, let seconds):
                SyncManager.shared.enqueueInsertUserBookRead(
                    bookId: bookId,
                    editionId: editionId,
                    startedAt: startedAt,
                    finishedAt: finishedAt,
                    progressPages: pages,
                    progressSeconds: seconds
                )
                if finishedAt == nil {
                    library.markReadOpenedLocally(bookId: bookId)
                    // A new read starts from its own progress (often none), not the previous read's.
                    library.updateBookProgressOptimistically(bookId: bookId, currentProgress: pages, progressSeconds: seconds)
                } else {
                    library.markReadClosedLocally(bookId: bookId)
                    reflectProgress(bookId: bookId, pages: pages, seconds: seconds)
                }

            case .updateOpenRead(let startedAt, let finishedAt, let pages, let seconds):
                SyncManager.shared.enqueueUpdateUserBookRead(
                    bookId: bookId,
                    startedAt: startedAt,
                    finishedAt: finishedAt,
                    progressPages: pages,
                    progressSeconds: seconds
                )
                if finishedAt != nil {
                    library.markReadClosedLocally(bookId: bookId)
                }
                reflectProgress(bookId: bookId, pages: pages, seconds: seconds)
            }
        }
    }

    private func reflectProgress(bookId: Int, pages: Int?, seconds: Int?) {
        guard pages != nil || seconds != nil else { return }
        LibraryManager.shared.updateBookProgressOptimistically(
            bookId: bookId,
            currentProgress: pages,
            progressSeconds: seconds
        )
    }

    private func today() -> String {
        HardcoverDateFormat.string(from: .now)
    }
}
