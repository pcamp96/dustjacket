import Foundation

/// One edition in the user's native Hardcover "Owned" list, or in the private wishlist.
struct EditionListEntry: Identifiable, Hashable, Sendable {
    let bookId: Int
    let editionId: Int
    /// Hardcover's list-row id. Nil while the add is still queued.
    var listBookId: Int?
    var format: BookFormat?
    var editionFormat: String?
    var pageCount: Int?
    var audioSeconds: Int?
    var publisher: String?
    var releaseYear: Int?
    var coverURL: String?
    /// True while a queued removal is pending. Hidden from the UI but kept so the queued delete can find its row.
    var pendingRemoval = false

    var id: String { "\(bookId)-\(editionId)" }

    init(
        bookId: Int,
        editionId: Int,
        listBookId: Int? = nil,
        format: BookFormat? = nil,
        editionFormat: String? = nil,
        pageCount: Int? = nil,
        audioSeconds: Int? = nil,
        publisher: String? = nil,
        releaseYear: Int? = nil,
        coverURL: String? = nil,
        pendingRemoval: Bool = false
    ) {
        self.bookId = bookId
        self.editionId = editionId
        self.listBookId = listBookId
        self.format = format
        self.editionFormat = editionFormat
        self.pageCount = pageCount
        self.audioSeconds = audioSeconds
        self.publisher = publisher
        self.releaseYear = releaseYear
        self.coverURL = coverURL
        self.pendingRemoval = pendingRemoval
    }

    /// Builds an entry from an edition row of the Owned list or the wishlist.
    init?(listBook: HardcoverListBook) {
        guard let editionId = listBook.edition_id ?? listBook.edition?.id else { return nil }
        let edition = listBook.edition
        self.init(
            bookId: listBook.book_id,
            editionId: editionId,
            listBookId: listBook.id,
            format: edition.flatMap { BookFormat.detect($0) },
            editionFormat: edition?.edition_format,
            pageCount: edition?.pages,
            audioSeconds: edition?.audio_seconds,
            publisher: edition?.publisher?.name,
            releaseYear: edition?.release_year,
            coverURL: edition?.image?.url ?? listBook.book?.image?.url
        )
    }

    /// Builds an entry from an edition the user picked or scanned.
    init(edition: Edition) {
        self.init(
            bookId: edition.bookId,
            editionId: edition.id,
            format: edition.format,
            editionFormat: edition.format?.rawValue,
            pageCount: edition.pageCount,
            coverURL: edition.coverURL
        )
    }
}

/// A snapshot of one edition's identity, used by the migration planner and by the wishlist.
struct EditionKey: Hashable, Sendable {
    let bookId: Int
    let editionId: Int
}
