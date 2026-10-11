import Foundation
import Observation

/// Server-side details for one book that the detail screen shows and edits: review, journal, reads,
/// private notes, privacy and the synopsis. Loaded before any editor opens, so existing text is never overwritten blindly.
///
/// Edits go through the offline queue. Queued edits that have not synced are laid over the server copy
/// (here and after every reload), so the screen shows what the user saved even while offline.
@MainActor
@Observable
final class BookDetailModel {
    private(set) var userBook: HardcoverUserBook?
    private(set) var synopsis: String?
    /// Hardcover's community average (out of 5) and the number of ratings behind it.
    private(set) var communityRating: Double?
    private(set) var ratingsCount: Int?
    /// True after any load attempt finished, successful or not.
    private(set) var hasLoaded = false
    /// True only after the user's details were read from Hardcover. Editors that replace whole fields
    /// (review, notes, visibility) need it, so they never start from an empty copy of text that exists.
    private(set) var loadSucceeded = false
    private(set) var isLoading = false
    private(set) var loadError: String?
    /// Journal entries still in the offline queue, newest first. Rebuilt from the queue, so they survive
    /// reopening the screen offline and are not shown twice once Hardcover has them.
    private(set) var pendingJournal: [ReadingJournal] = []

    /// The last copy loaded on this device, used when Hardcover cannot be reached. Nil after a successful load.
    private(set) var cachedDetail: LibraryManager.CachedDetail?

    /// Whole-field editors (review, notes, visibility) need a known starting copy: this load, or the cache.
    var canEditUserText: Bool {
        loadSucceeded || cachedDetail != nil
    }

    /// Queued values not yet on Hardcover. They win over the server copy.
    private var localNotes: String?
    private var localPrivacy: Int?
    private var localReview: (text: String, hasSpoilers: Bool)?
    private var readEdits: [Int: HardcoverUserBookRead] = [:]
    private var deletedReadIds: Set<Int> = []
    private var addedReads: [HardcoverUserBookRead] = []

    /// The user's id for this book, or nil when the book is not in the library.
    var userBookId: Int? { userBook?.id }

    var reviewText: String {
        if let localReview { return localReview.text }
        if !loadSucceeded, let cachedDetail { return cachedDetail.reviewText }
        return ReviewSlate.reviewText(raw: userBook?.review_raw, slate: userBook?.review_slate) ?? ""
    }

    var reviewHasSpoilers: Bool {
        if let localReview { return localReview.hasSpoilers }
        if !loadSucceeded, let cachedDetail { return cachedDetail.reviewHasSpoilers }
        return userBook?.review_has_spoilers ?? false
    }

    var privateNotes: String {
        if let localNotes { return localNotes }
        if !loadSucceeded, let cachedDetail { return cachedDetail.privateNotes }
        return userBook?.private_notes ?? ""
    }

    var privacySettingId: Int {
        if let localPrivacy { return localPrivacy }
        if !loadSucceeded, let cachedDetail { return cachedDetail.privacySettingId }
        return userBook?.privacy_setting_id ?? 1
    }

    /// Reads, newest first, as Hardcover returns them, with queued edits, deletes and added past reads applied.
    var reads: [HardcoverUserBookRead] {
        let server = (userBook?.user_book_reads ?? [])
            .filter { !deletedReadIds.contains($0.id) }
            .map { readEdits[$0.id] ?? $0 }
        return addedReads + server
    }

    /// Journal entries, newest first: pending local entries, then the server's.
    var journal: [ReadingJournal] {
        let serverEntries = (userBook?.reading_journals ?? []).map { row in
            ReadingJournal(
                id: row.id,
                bookId: userBook?.book.id ?? 0,
                event: row.event ?? "note",
                entry: row.entry,
                actionAt: row.created_at,
                createdAt: row.created_at
            )
        }
        return pendingJournal + serverEntries
    }

    /// The user's own edition record, when they have one.
    var currentEdition: HardcoverEdition? {
        userBook?.edition
    }

    func load(bookId: Int, service: HardcoverServiceProtocol?) async {
        guard let service else { return }
        isLoading = true
        defer { isLoading = false }

        do {
            async let detail = service.fetchUserBookDetail(bookId: bookId)
            async let extras = service.getBookSynopsis(bookId: bookId)
            let fetchedDetail = try await detail
            userBook = fetchedDetail
            loadError = nil
            loadSucceeded = true
            cachedDetail = nil
            if let fetchedDetail {
                LibraryManager.shared.storeCachedDetail(
                    bookId: bookId,
                    privateNotes: fetchedDetail.private_notes ?? "",
                    privacySettingId: fetchedDetail.privacy_setting_id ?? 1,
                    reviewText: ReviewSlate.reviewText(raw: fetchedDetail.review_raw, slate: fetchedDetail.review_slate) ?? "",
                    reviewHasSpoilers: fetchedDetail.review_has_spoilers ?? false
                )
            }
            // The synopsis and rating are secondary. If they fail, the rest of the screen still works.
            if let fetched = try? await extras {
                synopsis = fetched.text
                communityRating = fetched.rating
                ratingsCount = fetched.ratingsCount
            }
        } catch {
            if !loadSucceeded {
                cachedDetail = LibraryManager.shared.cachedDetail(bookId: bookId)
            }
            if loadSucceeded {
                loadError = "Couldn't refresh your details for this book. Pull to retry."
            } else if cachedDetail != nil {
                loadError = "Showing your notes and review as last loaded on this device. Changes are sent when you are back online."
            } else {
                loadError = "Couldn't load your details for this book, so editing notes and the review is off until it loads. Pull to retry."
            }
        }
        refreshQueuedOverlays(bookId: bookId)
        hasLoaded = true
    }

    /// Rebuilds the local layer from the queue: whatever is still queued is shown over the server copy.
    func refreshQueuedOverlays(bookId: Int) {
        let queue = MutationQueue.shared

        if let queued = queue.latestPendingPayload(type: "update_user_book_review", bookId: bookId),
           let text = queued.reviewText {
            localReview = (text, queued.hasSpoilers ?? false)
        } else {
            localReview = nil
        }

        let privacyWrites = queue.pendingPayloads(type: "update_user_book_privacy", bookId: bookId)
        localNotes = privacyWrites.compactMap(\.privateNotes).last
        localPrivacy = privacyWrites.compactMap(\.privacySettingId).last

        var edits: [Int: HardcoverUserBookRead] = [:]
        let serverReads = Dictionary(
            (userBook?.user_book_reads ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for payload in queue.pendingPayloads(type: "update_user_book_read_by_id", bookId: bookId) {
            guard let readId = payload.readId, let base = edits[readId] ?? serverReads[readId] else { continue }
            edits[readId] = Self.applying(payload, to: base)
        }
        readEdits = edits
        pendingJournal = Array(queue.pendingPayloads(type: "insert_reading_journal", bookId: bookId)
            .enumerated()
            .map { index, payload in
                ReadingJournal(
                    id: -(index + 1),
                    bookId: bookId,
                    event: payload.journalEvent ?? "note",
                    entry: payload.journalEntry,
                    actionAt: nil,
                    createdAt: nil
                )
            }
            .reversed())
        deletedReadIds = Set(queue.pendingPayloads(type: "delete_user_book_read", bookId: bookId).compactMap(\.readId))
        addedReads = Array(queue.pendingPayloads(type: "insert_user_book_read", bookId: bookId)
            .filter { $0.isPastRead == true }
            .enumerated()
            .map { index, payload in
                HardcoverUserBookRead(
                    id: -(index + 1),
                    progress: nil,
                    progress_pages: payload.progressPages,
                    progress_seconds: payload.progressSeconds,
                    started_at: payload.startedAt,
                    finished_at: payload.finishedAt
                )
            }
            .reversed())
    }

    /// A read with a queued edit applied: set fields replace, cleared fields become nil.
    static func applying(_ payload: MutationPayload, to read: HardcoverUserBookRead) -> HardcoverUserBookRead {
        let clears = Set(payload.clearFields ?? [])
        func value<T>(_ new: T?, _ old: T?, _ field: HardcoverReadInput.Field) -> T? {
            if let new { return new }
            return clears.contains(field.rawValue) ? nil : old
        }
        return HardcoverUserBookRead(
            id: read.id,
            progress: (payload.progressPages != nil || payload.progressSeconds != nil
                || clears.contains(HardcoverReadInput.Field.progressPages.rawValue)) ? nil : read.progress,
            progress_pages: value(payload.progressPages, read.progress_pages, .progressPages),
            progress_seconds: value(payload.progressSeconds, read.progress_seconds, .progressSeconds),
            started_at: value(payload.startedAt, read.started_at, .startedAt),
            finished_at: value(payload.finishedAt, read.finished_at, .finishedAt),
            edition_id: read.edition_id
        )
    }

    /// Called after the book leaves the library. Reviews, reads and journal are no longer shown.
    func markRemovedFromLibrary() {
        userBook = nil
        pendingJournal = []
        localNotes = nil
        localPrivacy = nil
        localReview = nil
        readEdits = [:]
        deletedReadIds = []
        addedReads = []
    }

    /// Reflects a queued review save straight away.
    func applyReview(text: String, hasSpoilers: Bool) {
        localReview = (text, hasSpoilers)
        userBook?.review_slate = ReviewSlate.jsonValue(from: text)
        userBook?.review_has_spoilers = hasSpoilers
    }

    /// Reflects queued notes or visibility straight away. A nil value leaves that field as it is.
    func applyNotes(_ notes: String?, privacySettingId: Int?) {
        if let notes { localNotes = notes }
        if let privacySettingId { localPrivacy = privacySettingId }
    }

}
