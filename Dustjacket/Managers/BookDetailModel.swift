import Foundation
import Observation

/// Server-side details for one book that the detail screen shows and edits: review, journal, reads,
/// private notes, privacy and the synopsis. Loaded before any editor opens, so existing text is never overwritten blindly.
@MainActor
@Observable
final class BookDetailModel {
    private(set) var userBook: HardcoverUserBook?
    private(set) var synopsis: String?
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
            async let text = service.getBookDescription(bookId: bookId)
            let fetchedDetail = try await detail
            userBook = fetchedDetail
            loadError = nil
            // The synopsis is secondary. If it fails, the rest of the screen still works.
            synopsis = (try? await text) ?? synopsis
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

    /// Reflects a queued review save straight away.
    func applyReview(text: String, hasSpoilers: Bool) {
        userBook?.review_raw = text
        userBook?.review_slate = nil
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
