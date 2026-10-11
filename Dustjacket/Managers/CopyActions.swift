import Foundation

/// Actions on one copy under "Your Copies": move it between the Owned list and the wishlist, change its edition,
/// or remove it. Every change goes through `LibraryManager`, so the UI updates at once and the writes are queued
/// (offline-safe, in order).
///
/// A move is one logical action made of two queued writes, in this order:
/// 1. the add to the new list (`mark_edition_owned` or `insert_wish_edition`; both check Hardcover first, so a
///    retry never adds a second row), then
/// 2. the removal of the old row (`delete_list_book`; a row that is already gone counts as removed).
/// The removal names the add it follows, so it waits while that add has failed instead of leaving the user with
/// neither row.
@MainActor
enum CopyActions {
    /// "I Own This Now": a wanted edition becomes an owned one.
    static func ownNow(_ entry: EditionListEntry, book: Book?, library: LibraryManager = .shared) {
        move(entry, from: .wish, book: book, library: library)
    }

    /// "Move to Wishlist": an owned edition becomes a wanted one.
    static func moveToWishlist(_ entry: EditionListEntry, book: Book?, library: LibraryManager = .shared) {
        move(entry, from: .owned, book: book, library: library)
    }

    /// Moves a copy to the other list. Repeating it does nothing, because the copy has already left `kind`.
    static func move(_ entry: EditionListEntry, from kind: EditionListKind, book: Book?, library: LibraryManager = .shared) {
        guard isPresent(kind, bookId: entry.bookId, editionId: entry.editionId, library: library) else { return }
        let target = kind.other
        let alreadyThere = isPresent(target, bookId: entry.bookId, editionId: entry.editionId, library: library)
        if !alreadyThere {
            library.setEdition(entry.asNewRow(), kind: target, present: true, book: book)
        }
        library.setEdition(
            entry,
            kind: kind,
            present: false,
            book: book,
            after: alreadyThere ? nil : ListRowRef(kind: target, editionId: entry.editionId)
        )
    }

    /// The result of replacing a copy's edition.
    struct EditionChange: Equatable {
        /// The replaced edition was the book's reading edition, so the UI offers to switch that too.
        let replacedReadingEdition: Bool
    }

    /// Replaces a copy with another edition in the same list: adds the new edition, then removes the old row.
    /// Returns nil when nothing changes (the same edition was picked, or the copy is gone).
    @discardableResult
    static func changeEdition(
        _ entry: EditionListEntry,
        kind: EditionListKind,
        to edition: Edition,
        book: Book?,
        library: LibraryManager = .shared,
        guesses: GuessedCopyStore = .shared
    ) -> EditionChange? {
        guard edition.id != entry.editionId,
              isPresent(kind, bookId: entry.bookId, editionId: entry.editionId, library: library) else { return nil }
        let replacement = EditionListEntry(edition: edition, bookId: entry.bookId)
        let alreadyThere = isPresent(kind, bookId: entry.bookId, editionId: edition.id, library: library)
        if !alreadyThere {
            library.setEdition(replacement, kind: kind, present: true, book: book)
        }
        library.setEdition(
            entry,
            kind: kind,
            present: false,
            book: book,
            after: alreadyThere ? nil : ListRowRef(kind: kind, editionId: edition.id)
        )
        // The user chose this edition, so it is no longer a guess.
        guesses.clear(bookId: entry.bookId, editionId: entry.editionId)
        let readingEditionId = book?.editionId ?? library.anyBook(withID: entry.bookId)?.editionId
        return EditionChange(replacedReadingEdition: readingEditionId == entry.editionId)
    }

    /// Removes a copy from its list.
    static func remove(_ entry: EditionListEntry, kind: EditionListKind, book: Book?, library: LibraryManager = .shared,
                       guesses: GuessedCopyStore = .shared) {
        library.setEdition(entry, kind: kind, present: false, book: book)
        if !isPresent(kind.other, bookId: entry.bookId, editionId: entry.editionId, library: library) {
            guesses.clear(bookId: entry.bookId, editionId: entry.editionId)
        }
    }

    static func isPresent(_ kind: EditionListKind, bookId: Int, editionId: Int, library: LibraryManager = .shared) -> Bool {
        kind == .owned
            ? library.isEditionOwned(bookId: bookId, editionId: editionId)
            : library.isEditionWanted(bookId: bookId, editionId: editionId)
    }
}
