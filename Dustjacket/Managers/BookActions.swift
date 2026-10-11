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

    /// What a quick owned or wishlist toggle did.
    enum ToggleResult: Equatable {
        case done
        /// Adding needs an edition, and the book has none selected.
        case needsEdition
        /// Several copies are owned (or wanted). The user picks which to remove on the book screen.
        case multipleCopies
    }

    /// True when any edition of the book is owned, including a list-only book with no reading edition.
    static func isOwnedEdition(of book: Book) -> Bool {
        LibraryManager.shared.isBookOwned(book.id)
    }

    /// True when any edition of the book is on the wishlist.
    static func isWantedEdition(of book: Book) -> Bool {
        LibraryManager.shared.isBookWanted(book.id)
    }

    /// Removes the owned copy when there is exactly one, otherwise marks the selected edition owned.
    @discardableResult
    static func toggleOwned(_ book: Book) -> ToggleResult {
        toggle(book, kind: .owned)
    }

    /// Removes the wishlisted edition when there is exactly one, otherwise wishlists the selected edition.
    @discardableResult
    static func toggleWanted(_ book: Book) -> ToggleResult {
        toggle(book, kind: .wish)
    }

    private static func toggle(_ book: Book, kind: EditionListKind) -> ToggleResult {
        let library = LibraryManager.shared
        let current = kind == .owned ? library.ownedEditions(for: book.id) : library.wishedEditions(for: book.id)
        if current.count > 1 { return .multipleCopies }
        if let only = current.first {
            if kind == .owned {
                library.setEditionOwned(only, owned: false, book: book)
            } else {
                library.setEditionWanted(only, wanted: false, book: book)
            }
            return .done
        }
        guard let entry = listEntry(for: book) else { return .needsEdition }
        if kind == .owned {
            library.setEditionOwned(entry, owned: true, book: book)
        } else {
            library.setEditionWanted(entry, wanted: true, book: book)
        }
        return .done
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
