import Foundation
import Observation

/// Server-side details for one book that the detail screen shows and edits: review, journal, reads,
/// private notes, privacy and the synopsis. Loaded before any editor opens, so existing text is never overwritten blindly.
@MainActor
@Observable
final class BookDetailModel {
    private(set) var userBook: HardcoverUserBook?
    private(set) var synopsis: String?
    /// Hardcover's community average (out of 5) and the number of ratings behind it.
    private(set) var communityRating: Double?
    private(set) var ratingsCount: Int?
    private(set) var hasLoaded = false
    private(set) var isLoading = false
    private(set) var loadError: String?
    /// Journal entries added on this device before the server confirms them. Shown until the next load.
    private(set) var pendingJournal: [ReadingJournal] = []

    /// The user's id for this book, or nil when the book is not in the library.
    var userBookId: Int? { userBook?.id }

    var reviewText: String {
        ReviewSlate.reviewText(raw: userBook?.review_raw, slate: userBook?.review_slate) ?? ""
    }

    var reviewHasSpoilers: Bool {
        userBook?.review_has_spoilers ?? false
    }

    var privateNotes: String {
        userBook?.private_notes ?? ""
    }

    var privacySettingId: Int {
        userBook?.privacy_setting_id ?? 1
    }

    /// Reads, newest first, as Hardcover returns them.
    var reads: [HardcoverUserBookRead] {
        userBook?.user_book_reads ?? []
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
            // The synopsis and rating are secondary. If they fail, the rest of the screen still works.
            if let fetched = try? await extras {
                synopsis = fetched.text
                communityRating = fetched.rating
                ratingsCount = fetched.ratingsCount
            }
            // A review saved offline has not reached the server yet. Keep showing it rather than the old text.
            if let queued = MutationQueue.shared.latestPendingPayload(type: "update_user_book_review", bookId: bookId),
               let text = queued.reviewText {
                applyReview(text: text, hasSpoilers: queued.hasSpoilers ?? false)
            }
        } catch {
            loadError = "Couldn't load your details for this book. Pull to retry."
        }
        hasLoaded = true
    }

    /// Called after the book leaves the library. Reviews, reads and journal are no longer shown.
    func markRemovedFromLibrary() {
        userBook = nil
        pendingJournal = []
    }

    /// Reflects a queued review save straight away. Writes the slate, the field the app saves to.
    func applyReview(text: String, hasSpoilers: Bool) {
        userBook?.review_slate = ReviewSlate.jsonValue(from: text)
        userBook?.review_has_spoilers = hasSpoilers
    }

    func applyNotes(_ notes: String, privacySettingId: Int) {
        userBook?.private_notes = notes
        userBook?.privacy_setting_id = privacySettingId
    }

    func addPendingJournal(event: String, entry: String?, bookId: Int) {
        let row = ReadingJournal(
            id: -(pendingJournal.count + 1),
            bookId: bookId,
            event: event,
            entry: entry,
            actionAt: nil,
            createdAt: nil
        )
        pendingJournal.insert(row, at: 0)
    }
}
