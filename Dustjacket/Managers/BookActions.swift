import Foundation

/// Shared actions for a book from the library, used by context menus and swipe actions.
/// Each action goes through the managers, so it updates the UI at once and is queued when offline.
@MainActor
enum BookActions {
    /// Sets a status. Starting and finishing go through the reading lifecycle so reads stay consistent.
    static func setStatus(_ book: Book, to status: ReadingStatus) {
        switch status {
        case .currentlyReading:
            ReadingProgressManager.shared.start(book: book)
        case .read:
            ReadingProgressManager.shared.finish(book: book)
        default:
            SyncManager.shared.enqueueSetStatus(bookId: book.id, statusId: status.rawValue, editionId: book.editionId)
            LibraryManager.shared.upsertBook(book.with(statusId: .some(status.rawValue)))
        }
    }

    /// True when the book's selected edition is in the user's Owned list.
    static func isOwnedEdition(of book: Book) -> Bool {
        guard let editionId = book.editionId else { return false }
        return LibraryManager.shared.isEditionOwned(bookId: book.id, editionId: editionId)
    }

    /// True when the book's selected edition is on the wishlist.
    static func isWantedEdition(of book: Book) -> Bool {
        guard let editionId = book.editionId else { return false }
        return LibraryManager.shared.isEditionWanted(bookId: book.id, editionId: editionId)
    }

    /// Marks the selected edition owned, or removes it. Returns false when the book has no edition to act on.
    @discardableResult
    static func toggleOwned(_ book: Book) -> Bool {
        guard let entry = listEntry(for: book) else { return false }
        LibraryManager.shared.setEditionOwned(entry, owned: !isOwnedEdition(of: book), book: book)
        return true
    }

    /// Adds the selected edition to the wishlist, or removes it. Returns false when the book has no edition.
    @discardableResult
    static func toggleWanted(_ book: Book) -> Bool {
        guard let entry = listEntry(for: book) else { return false }
        LibraryManager.shared.setEditionWanted(entry, wanted: !isWantedEdition(of: book), book: book)
        return true
    }

    private static func listEntry(for book: Book) -> EditionListEntry? {
        guard let editionId = book.editionId else { return nil }
        return EditionListEntry(
            bookId: book.id,
            editionId: editionId,
            format: book.format,
            editionFormat: book.editionFormat,
            pageCount: book.editionPageCount ?? book.pageCount,
            audioSeconds: book.editionAudioSeconds,
            coverURL: book.coverURL
        )
    }
}
