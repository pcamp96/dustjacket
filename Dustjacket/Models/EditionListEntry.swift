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
    /// When the row was added to the list (`list_books.date_added`, ISO timestamp). Set locally for a queued add.
    var dateAdded: String?
    var languageName: String?
    var isbn13: String?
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
        dateAdded: String? = nil,
        languageName: String? = nil,
        isbn13: String? = nil,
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
        self.dateAdded = dateAdded
        self.languageName = languageName
        self.isbn13 = isbn13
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
            releaseYear: edition?.release_year ?? edition?.release_date.flatMap { Int($0.prefix(4)) },
            coverURL: edition?.image?.url ?? listBook.book?.image?.url,
            dateAdded: listBook.date_added,
            languageName: edition?.language?.language,
            isbn13: edition?.isbn_13
        )
    }

    /// Builds an entry from an edition the user picked or scanned.
    /// `bookId` overrides the edition's book id, for editions loaded without their book.
    init(edition: Edition, bookId: Int? = nil) {
        self.init(
            bookId: bookId ?? edition.bookId,
            editionId: edition.id,
            format: edition.format,
            editionFormat: edition.format?.rawValue,
            pageCount: edition.pageCount,
            audioSeconds: edition.audioSeconds,
            publisher: edition.publisher,
            releaseYear: edition.releaseYear,
            coverURL: edition.coverURL,
            languageName: edition.languageName,
            isbn13: edition.isbn13
        )
    }

    /// The same edition, as a fresh row for a list (no row id yet). Used to move a copy between lists.
    func asNewRow() -> EditionListEntry {
        var copy = self
        copy.listBookId = nil
        copy.pendingRemoval = false
        copy.dateAdded = nil
        return copy
    }

    /// "Hardback · Natur & Kultur · 2009 · 357 pages", for rows and VoiceOver.
    var detailText: String {
        var parts: [String] = []
        if let publisher, !publisher.isEmpty { parts.append(publisher) }
        if let releaseYear { parts.append(String(releaseYear)) }
        if format == .audiobook, let audioSeconds, audioSeconds > 0 {
            parts.append(EditionText.duration(audioSeconds))
        } else if let pageCount {
            parts.append("\(pageCount) pages")
        }
        return parts.joined(separator: " · ")
    }

    var formatTitle: String {
        if let format { return format.rawValue }
        if let editionFormat, !editionFormat.isEmpty { return editionFormat }
        return "Edition"
    }
}

/// Small text helpers shared by edition rows.
enum EditionText {
    /// "11 h 4 m".
    static func duration(_ seconds: Int) -> String {
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        return hours > 0 ? "\(hours) h \(minutes) m" : "\(minutes) m"
    }
}

/// A snapshot of one edition's identity, used by the migration planner and by the wishlist.
struct EditionKey: Hashable, Sendable {
    let bookId: Int
    let editionId: Int
}
