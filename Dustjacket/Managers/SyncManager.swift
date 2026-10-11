import Foundation
import SwiftData
import Combine

/// Entry point for every write that goes through the offline queue. Views and managers call this,
/// not `MutationQueue` directly. Ids are resolved when each write runs.
@MainActor
final class SyncManager: ObservableObject {
    static let shared = SyncManager()

    @Published var hasPendingMutations = false
    @Published var pendingCount = 0
    @Published var failedCount = 0
    @Published private(set) var failedMutations: [FailedMutation] = []
    /// True when Hardcover rejected the token. Writes stay queued until the user signs in again.
    @Published private(set) var isPausedForAuthorization = false

    private var networkMonitor = NetworkMonitor.shared
    private var cancellables = Set<AnyCancellable>()

    private init() {
        // Watch for network reconnection
        networkMonitor.$isConnected
            .removeDuplicates()
            .sink { [weak self] isConnected in
                if isConnected {
                    Task { @MainActor in
                        await self?.drainQueue()
                    }
                }
            }
            .store(in: &cancellables)
    }

    func configure(service: HardcoverServiceProtocol, context: ModelContext) {
        MutationQueue.shared.configure(service: service, context: context)
        refreshStateFromQueue()
    }

    func resetState() {
        hasPendingMutations = false
        pendingCount = 0
        failedCount = 0
        failedMutations = []
        isPausedForAuthorization = false
    }

    func drainQueue() async {
        guard networkMonitor.isConnected else { return }
        await MutationQueue.shared.processQueue()
        refreshStateFromQueue()
    }

    // MARK: - Library (user_books)

    /// Sets a book's status. Inserts the library entry when it does not exist yet, otherwise updates it.
    func enqueueSetStatus(bookId: Int, statusId: Int, editionId: Int? = nil) {
        let hasUserBook = LibraryManager.shared.userBookId(for: bookId) != nil
        let insertQueued = MutationQueue.shared.hasPending(type: "insert_user_book") { $0.bookId == bookId }
        if !hasUserBook && !insertQueued {
            enqueue("insert_user_book", MutationPayload(bookId: bookId, statusId: statusId, editionId: editionId))
        } else {
            enqueue("update_user_book", MutationPayload(bookId: bookId, statusId: statusId))
        }
    }

    func enqueueUpdateUserBook(bookId: Int, rating: Double? = nil, editionId: Int? = nil) {
        enqueue("update_user_book", MutationPayload(bookId: bookId, rating: rating, editionId: editionId))
    }

    /// Removes a book from the library. If its insert has not synced yet, both are cancelled and nothing is sent.
    func enqueueDeleteUserBook(bookId: Int) {
        if MutationQueue.shared.cancelUnsyncedUserBook(bookId: bookId) {
            refreshStateFromQueue()
            return
        }
        enqueue("delete_user_book", MutationPayload(bookId: bookId))
    }

    func enqueueInsertUserBookRead(
        bookId: Int,
        editionId: Int? = nil,
        startedAt: String? = nil,
        finishedAt: String? = nil,
        progressPages: Int? = nil,
        progressSeconds: Int? = nil
    ) {
        enqueue("insert_user_book_read", MutationPayload(
            bookId: bookId,
            editionId: editionId,
            progressPages: progressPages,
            progressSeconds: progressSeconds,
            startedAt: startedAt,
            finishedAt: finishedAt
        ))
    }

    /// Updates the open read. Consecutive updates for one book are merged by the queue.
    func enqueueUpdateUserBookRead(
        bookId: Int,
        startedAt: String? = nil,
        finishedAt: String? = nil,
        progressPages: Int? = nil,
        progressSeconds: Int? = nil
    ) {
        enqueue("update_user_book_read", MutationPayload(
            bookId: bookId,
            progressPages: progressPages,
            progressSeconds: progressSeconds,
            startedAt: startedAt,
            finishedAt: finishedAt
        ))
    }

    func enqueueUpdateUserBookReview(bookId: Int, reviewText: String, hasSpoilers: Bool) {
        enqueue("update_user_book_review", MutationPayload(
            bookId: bookId,
            reviewText: reviewText,
            hasSpoilers: hasSpoilers
        ))
    }

    func enqueueInsertReadingJournal(bookId: Int, event: String, entry: String?, privacySettingId: Int = 1) {
        enqueue("insert_reading_journal", MutationPayload(
            bookId: bookId,
            journalEvent: event,
            journalEntry: entry,
            privacySettingId: privacySettingId
        ))
    }

    // MARK: - Editions (Owned list and wishlist)

    func enqueueMarkEditionOwned(bookId: Int, editionId: Int) {
        enqueue("mark_edition_owned", MutationPayload(bookId: bookId, editionId: editionId))
    }

    func enqueueWishEdition(bookId: Int, editionId: Int) {
        enqueue("insert_wish_edition", MutationPayload(bookId: bookId, editionId: editionId))
    }

    /// Removes an edition from the Owned list or the wishlist. Pass `listBookId` if it is known; otherwise it is resolved when the removal runs.
    func enqueueDeleteListRow(kind: EditionListKind, bookId: Int, editionId: Int, listBookId: Int?) {
        enqueue("delete_list_book", MutationPayload(
            bookId: bookId,
            editionId: editionId,
            listBookId: listBookId,
            listKind: kind.rawValue
        ))
    }

    // MARK: - Failures

    func retryFailed(id: UUID) async {
        await MutationQueue.shared.retryFailedMutation(id: id)
        refreshStateFromQueue()
    }

    func discardFailed(id: UUID) {
        MutationQueue.shared.discardFailedMutation(id: id)
        refreshStateFromQueue()
    }

    func refreshStateFromQueue() {
        pendingCount = MutationQueue.shared.pendingCount()
        failedMutations = MutationQueue.shared.failedMutations()
        failedCount = failedMutations.count
        hasPendingMutations = pendingCount > 0
        isPausedForAuthorization = MutationQueue.shared.isPausedForAuthorization
    }

    private func enqueue(_ type: String, _ payload: MutationPayload) {
        MutationQueue.shared.enqueue(mutationType: type, payload: payload)
        refreshStateFromQueue()
    }
}
