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

    /// The user's text and reads as the screen knows them: the last load (or the device cache when the load
    /// failed), with the user's own saves and synced writes applied. Queued writes are laid over it.
    private struct Base {
        var notes: String
        var privacy: Int
        var reviewText: String
        var reviewHasSpoilers: Bool
        var reads: [HardcoverUserBookRead]
        /// Journal entries that synced after the user's details were read, oldest first.
        var newJournal: [ReadingJournal] = []

        /// A book with no library entry yet. The first review or note written for it is kept here.
        static let empty = Base(notes: "", privacy: 1, reviewText: "", reviewHasSpoilers: false, reads: [])
    }
    private var base: Base?
    /// When `base` was read from Hardcover or the cache. Writes that synced less than `settleWindow` before
    /// it may be missing from it (Hardcover's reads lag), so they are applied again.
    private var baseReadAt: Date = .distantPast
    private var bookId: Int?

    /// Queued values not yet on Hardcover. They win over the base copy.
    private var localNotes: String?
    private var localPrivacy: Int?
    private var localReview: (text: String, hasSpoilers: Bool)?
    private var readEdits: [Int: HardcoverUserBookRead] = [:]
    private var deletedReadIds: Set<Int> = []
    private var addedReads: [HardcoverUserBookRead] = []

    /// The user's id for this book, or nil when the book is not in the library.
    var userBookId: Int? { userBook?.id }

    var reviewText: String {
        localReview?.text ?? base?.reviewText ?? ""
    }

    var reviewHasSpoilers: Bool {
        localReview?.hasSpoilers ?? base?.reviewHasSpoilers ?? false
    }

    var privateNotes: String {
        localNotes ?? base?.notes ?? ""
    }

    var privacySettingId: Int {
        knownPrivacySettingId ?? 1
    }

    /// Nil until the book's details have loaded, here or on this device before.
    var knownPrivacySettingId: Int? {
        localPrivacy ?? base?.privacy
    }

    /// Reads, newest first, as Hardcover returns them, with queued edits, deletes and added past reads applied.
    var reads: [HardcoverUserBookRead] {
        let known = (base?.reads ?? [])
            .filter { !deletedReadIds.contains($0.id) }
            .map { readEdits[$0.id] ?? $0 }
        return addedReads + known
    }

    /// Journal entries, newest first: pending local entries, those synced since the load, then the server's.
    var journal: [ReadingJournal] {
        let serverRows = userBook?.reading_journals ?? []
        let newEntries = (base?.newJournal ?? []).reversed().filter { new in
            !serverRows.contains { $0.id == new.id || ($0.event ?? "note", $0.entry) == (new.event, new.entry) }
        }
        let serverEntries = serverRows.map { row in
            ReadingJournal(
                id: row.id,
                bookId: userBook?.book.id ?? 0,
                event: row.event ?? "note",
                entry: row.entry,
                actionAt: row.created_at,
                createdAt: row.created_at
            )
        }
        return pendingJournal + newEntries + serverEntries
    }

    /// The user's own edition record, when they have one.
    var currentEdition: HardcoverEdition? {
        userBook?.edition
    }

    func load(bookId: Int, service: HardcoverServiceProtocol?) async {
        guard let service else { return }
        self.bookId = bookId
        isLoading = true
        defer { isLoading = false }

        do {
            async let detail = service.fetchUserBookDetail(bookId: bookId)
            async let extras = service.getBookSynopsis(bookId: bookId)
            let readAt = Date.now
            let fetchedDetail = try await detail
            userBook = fetchedDetail
            loadError = nil
            loadSucceeded = true
            cachedDetail = nil
            base = fetchedDetail.map { fetched in
                Base(
                    notes: fetched.private_notes ?? "",
                    privacy: fetched.privacy_setting_id ?? 1,
                    reviewText: ReviewSlate.reviewText(raw: fetched.review_raw, slate: fetched.review_slate) ?? "",
                    reviewHasSpoilers: fetched.review_has_spoilers ?? false,
                    reads: fetched.user_book_reads ?? []
                )
            } ?? .empty
            baseReadAt = readAt
            refreshQueuedOverlays(bookId: bookId)
            // Cached after synced writes are applied, so a copy read during the lag never replaces newer text.
            if fetchedDetail != nil { storeBaseInCache() }
            // The synopsis and rating are secondary. If they fail, the rest of the screen still works.
            if let fetched = try? await extras {
                synopsis = fetched.text
                communityRating = fetched.rating
                ratingsCount = fetched.ratingsCount
            }
        } catch {
            if !loadSucceeded {
                cachedDetail = LibraryManager.shared.cachedDetail(bookId: bookId)
                if let cachedDetail {
                    base = Base(
                        notes: cachedDetail.privateNotes,
                        privacy: cachedDetail.privacySettingId,
                        reviewText: cachedDetail.reviewText,
                        reviewHasSpoilers: cachedDetail.reviewHasSpoilers,
                        reads: cachedDetail.reads
                    )
                    baseReadAt = cachedDetail.cachedAt
                }
            }
            if loadSucceeded {
                loadError = "Couldn't refresh your details for this book. Pull to retry."
            } else if cachedDetail != nil {
                loadError = "Showing your notes, review and reads as last loaded on this device. Changes are sent when you are back online."
            } else {
                loadError = "Couldn't load your details for this book, so editing notes and the review is off until it loads. Pull to retry."
            }
            refreshQueuedOverlays(bookId: bookId)
        }
        hasLoaded = true
    }

    /// Rebuilds the local layer: writes that synced since the base copy was read are applied to it, and
    /// whatever is still queued is shown over it.
    func refreshQueuedOverlays(bookId: Int) {
        self.bookId = bookId
        applySyncedWrites(bookId: bookId)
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
        let knownReads = Dictionary(
            (base?.reads ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        for payload in queue.pendingPayloads(type: "update_user_book_read_by_id", bookId: bookId) {
            guard let readId = payload.readId, let read = edits[readId] ?? knownReads[readId] else { continue }
            edits[readId] = Self.applying(payload, to: read)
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

    /// Applies writes that reached Hardcover after (or just before) the base copy was read. Applying a
    /// write the copy already has changes nothing, so this is safe to repeat.
    private func applySyncedWrites(bookId: Int) {
        guard base != nil else { return }
        let since = baseReadAt.addingTimeInterval(-LibraryManager.settleWindow)
        for write in LibraryManager.shared.syncedDetailWrites(bookId: bookId, since: since) {
            apply(type: write.type, payload: write.payload)
        }
    }

    private func apply(type: String, payload: MutationPayload) {
        guard var current = base else { return }
        switch type {
        case "update_user_book_privacy":
            if let notes = payload.privateNotes { current.notes = notes }
            if let privacy = payload.privacySettingId { current.privacy = privacy }
        case "update_user_book_review":
            if let text = payload.reviewText { current.reviewText = text }
            if let spoilers = payload.hasSpoilers { current.reviewHasSpoilers = spoilers }
        case "update_user_book_read_by_id":
            guard let readId = payload.readId else { return }
            current.reads = current.reads.map { $0.id == readId ? Self.applying(payload, to: $0) : $0 }
        case "delete_user_book_read":
            guard let readId = payload.readId else { return }
            current.reads.removeAll { $0.id == readId }
        case "insert_user_book_read":
            guard payload.isPastRead == true, let readId = payload.readId,
                  !current.reads.contains(where: { $0.id == readId }) else { return }
            current.reads.insert(HardcoverUserBookRead(
                id: readId,
                progress: nil,
                progress_pages: payload.progressPages,
                progress_seconds: payload.progressSeconds,
                started_at: payload.startedAt,
                finished_at: payload.finishedAt,
                edition_id: payload.editionId
            ), at: 0)
        case "insert_reading_journal":
            guard let id = payload.journalId, !current.newJournal.contains(where: { $0.id == id }) else { return }
            current.newJournal.append(ReadingJournal(
                id: id,
                bookId: payload.bookId ?? 0,
                event: payload.journalEvent ?? "note",
                entry: payload.journalEntry,
                actionAt: nil,
                createdAt: nil
            ))
        default:
            return
        }
        base = current
    }

    /// Saves the base copy as the device's offline copy, so text edited offline later starts from the
    /// user's latest saved version.
    private func storeBaseInCache() {
        guard let bookId, let base else { return }
        LibraryManager.shared.storeCachedDetail(
            bookId: bookId,
            privateNotes: base.notes,
            privacySettingId: base.privacy,
            reviewText: base.reviewText,
            reviewHasSpoilers: base.reviewHasSpoilers,
            reads: base.reads
        )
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
        // Ready for a review written after adding the book again. Writes from before the removal stay out.
        base = loadSucceeded ? .empty : nil
        baseReadAt = .now.addingTimeInterval(LibraryManager.settleWindow)
        pendingJournal = []
        localNotes = nil
        localPrivacy = nil
        localReview = nil
        readEdits = [:]
        deletedReadIds = []
        addedReads = []
    }

    // MARK: - Local saves
    //
    // Each save is queued by the caller, then applied here to the base copy as well as the overlay. Once the
    // queued row syncs and goes away, the screen keeps showing the saved value instead of the copy loaded
    // before it, and editors are seeded with it. The offline cache is updated too.

    /// Reflects a queued review save straight away.
    func applyReview(text: String, hasSpoilers: Bool) {
        localReview = (text, hasSpoilers)
        apply(type: "update_user_book_review", payload: MutationPayload(reviewText: text, hasSpoilers: hasSpoilers))
        storeBaseInCache()
    }

    /// Reflects queued notes or visibility straight away. A nil value leaves that field as it is.
    func applyNotes(_ notes: String?, privacySettingId: Int?) {
        if let notes { localNotes = notes }
        if let privacySettingId { localPrivacy = privacySettingId }
        apply(type: "update_user_book_privacy", payload: MutationPayload(privacySettingId: privacySettingId, privateNotes: notes))
        storeBaseInCache()
    }

    /// Reflects a queued read-history edit straight away.
    func applyReadEdit(bookId: Int, readId: Int, input: HardcoverReadInput) {
        apply(type: "update_user_book_read_by_id", payload: MutationPayload(
            bookId: bookId,
            progressPages: input.progressPages,
            progressSeconds: input.progressSeconds,
            startedAt: input.startedAt,
            finishedAt: input.finishedAt,
            readId: readId,
            clearFields: input.clearing.isEmpty ? nil : input.clearing.map(\.rawValue).sorted()
        ))
        refreshQueuedOverlays(bookId: bookId)
        storeBaseInCache()
    }

    /// Reflects a queued read deletion straight away.
    func applyReadDeleted(bookId: Int, readId: Int) {
        apply(type: "delete_user_book_read", payload: MutationPayload(bookId: bookId, readId: readId))
        refreshQueuedOverlays(bookId: bookId)
        storeBaseInCache()
    }
}
