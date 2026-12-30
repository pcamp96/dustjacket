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
    /// True when Hardcover rejected the token. Writes stay queued until a valid token is saved.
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

    /// Sends queued writes now, skipping any backoff wait. Used on reconnect and by intents.
    func drainQueue() async {
        guard networkMonitor.isConnected else { return }
        await MutationQueue.shared.processQueue(userInitiated: true)
        refreshStateFromQueue()
    }

    // MARK: - Library (user_books)

    /// Sets a book's status. Inserts the library entry when it does not exist yet, otherwise updates it.
    /// Hardcover opens or finishes the book's read itself; use `ReadingProgressManager` so the local reads match.
    func enqueueSetStatus(bookId: Int, statusId: Int, editionId: Int? = nil) {
        let hasUserBook = LibraryManager.shared.userBookId(for: bookId) != nil
        let insertQueued = MutationQueue.shared.hasPending(type: "insert_user_book") { $0.bookId == bookId }
        if !hasUserBook && !insertQueued {
            enqueue("insert_user_book", MutationPayload(bookId: bookId, statusId: statusId, editionId: editionId))
        } else {
            enqueue("update_user_book", MutationPayload(bookId: bookId, statusId: statusId))
        }
    }

    /// Updates the rating (0 clears it) or the reading edition. Ratings from the UI go through
    /// `ReadingProgressManager.rate`, which also mirrors the status Hardcover sets.
    func enqueueUpdateUserBook(bookId: Int, rating: Double? = nil, editionId: Int? = nil) {
        enqueue("update_user_book", MutationPayload(bookId: bookId, rating: rating, editionId: editionId))
    }

    /// A rating, with the status Hardcover sets because of it (`ReadLifecyclePlanner.statusAfterRating`).
    /// Sending that status in the same write keeps the queue in order with the book's other status and
    /// progress writes, and lets reloads and the read adoption see it as the Read change it is.
    func enqueueRating(bookId: Int, rating: Double, statusId: Int?) {
        enqueue("update_user_book", MutationPayload(bookId: bookId, statusId: statusId, rating: rating))
    }

    /// Removes a book from the library. If its insert has not synced yet, both are cancelled and nothing is sent.
    /// Call this before removing the book from `LibraryManager`, so the user_book id can be captured.
    func enqueueDeleteUserBook(bookId: Int) {
        let queue = MutationQueue.shared
        if queue.cancelUnsyncedUserBook(bookId: bookId) {
            refreshStateFromQueue()
            return
        }
        // Queued edits for a book that is being removed would only fail once it is gone.
        queue.cancelPending(types: MutationQueue.userBookChainTypes.subtracting(["delete_user_book"])) { $0.bookId == bookId }
        // Captured now: the view removes the book from the library straight after this call, so the id
        // could not be found when the delete runs.
        let userBookId = LibraryManager.shared.knownUserBookId(for: bookId)
        enqueue("delete_user_book", MutationPayload(bookId: bookId, userBookId: userBookId))
    }

    // MARK: - Notes and privacy

    /// Saves private notes, the book's visibility, or both. A nil value leaves that field unchanged.
    /// Queued writes for the same book are merged, so the latest values win.
    func enqueueUpdatePrivacy(bookId: Int, privateNotes: String? = nil, privacySettingId: Int? = nil) {
        guard privateNotes != nil || privacySettingId != nil else { return }
        enqueue("update_user_book_privacy", MutationPayload(
            bookId: bookId,
            privacySettingId: privacySettingId,
            privateNotes: privateNotes
        ))
    }

    // MARK: - Read history

    /// Edits one read's dates or progress. Fields in `input.clearing` are sent as explicit nulls.
    func enqueueEditRead(bookId: Int, readId: Int, input: HardcoverReadInput) {
        enqueue("update_user_book_read_by_id", MutationPayload(
            bookId: bookId,
            progressPages: input.progressPages,
            progressSeconds: input.progressSeconds,
            startedAt: input.startedAt,
            finishedAt: input.finishedAt,
            readId: readId,
            clearFields: input.clearing.isEmpty ? nil : input.clearing.map(\.rawValue).sorted()
        ))
    }

    /// Deletes one read. Queued edits of that read are dropped, since they would target a deleted row.
    func enqueueDeleteRead(bookId: Int, readId: Int) {
        MutationQueue.shared.cancelPending(type: "update_user_book_read_by_id") { $0.readId == readId }
        enqueue("delete_user_book_read", MutationPayload(bookId: bookId, readId: readId))
    }

    /// Records a finished read from the past. It is inserted as given and never touches the open read.
    func enqueueAddPastRead(bookId: Int, editionId: Int?, input: HardcoverReadInput) {
        enqueue("insert_user_book_read", MutationPayload(
            bookId: bookId,
            editionId: editionId,
            progressPages: input.progressPages,
            progressSeconds: input.progressSeconds,
            startedAt: input.startedAt,
            finishedAt: input.finishedAt,
            isPastRead: true
        ))
    }

    // MARK: - Goals

    func enqueueInsertGoal(localId: Int, metric: String, target: Int, startDate: String, endDate: String, description: String, privacySettingId: Int) {
        enqueue("insert_goal", MutationPayload(
            localGoalId: localId,
            goalMetric: metric,
            goalTarget: target,
            goalStartDate: startDate,
            goalEndDate: endDate,
            goalDescription: description,
            goalPrivacySettingId: privacySettingId
        ))
    }

    /// Deletes a goal. A goal that has not synced yet is cancelled instead, and nothing is sent.
    func enqueueDeleteGoal(id: Int) {
        if id < 0 {
            let cancelled = MutationQueue.shared.cancelPending(type: "insert_goal") { $0.localGoalId == id }
            if cancelled > 0 {
                refreshStateFromQueue()
                return
            }
            enqueue("delete_goal", MutationPayload(localGoalId: id))
        } else {
            enqueue("delete_goal", MutationPayload(goalId: id))
        }
    }

    /// Progress (or the reading edition) on the open read. Hardcover opens the read when the book becomes
    /// Currently Reading; the queue finds it when this runs. Consecutive updates for one book are merged.
    func enqueueUpdateUserBookRead(
        bookId: Int,
        editionId: Int? = nil,
        progressPages: Int? = nil,
        progressSeconds: Int? = nil
    ) {
        enqueue("update_user_book_read", MutationPayload(
            bookId: bookId,
            editionId: editionId,
            progressPages: progressPages,
            progressSeconds: progressSeconds
        ))
    }

    func enqueueUpdateUserBookReview(bookId: Int, reviewText: String, hasSpoilers: Bool) {
        enqueue("update_user_book_review", MutationPayload(
            bookId: bookId,
            // Saved in the form it reads back in (blank-line-separated paragraphs), so the screen, the offline
            // cache and Hardcover all show the same text.
            reviewText: ReviewSlate.normalized(reviewText),
            hasSpoilers: hasSpoilers
        ))
    }

    func enqueueInsertReadingJournal(bookId: Int, event: String, entry: String?, privacySettingId: Int) {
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
    /// `after` names the add this removal completes (a move between lists, or a changed edition). The removal
    /// then waits while that add has failed.
    func enqueueDeleteListRow(
        kind: EditionListKind,
        bookId: Int,
        editionId: Int,
        listBookId: Int?,
        after: ListRowRef? = nil
    ) {
        enqueue("delete_list_book", MutationPayload(
            bookId: bookId,
            editionId: editionId,
            listBookId: listBookId,
            listKind: kind.rawValue,
            afterListKind: after?.kind.rawValue,
            afterEditionId: after?.editionId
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
