import Foundation
import SwiftData

/// An Owned-list or wishlist edition, cached for offline use.
/// `key` is unique per kind, book and edition, so repeated loads upsert instead of duplicating.
@Model
final class CachedListEdition {
    @Attribute(.unique) var key: String
    /// "owned" or "wish"
    var kind: String
    var bookId: Int
    var editionId: Int
    var listBookId: Int?
    var format: String?
    var editionFormat: String?
    var pageCount: Int?
    var audioSeconds: Int?
    var publisher: String?
    var releaseYear: Int?
    var coverURL: String?
    var dateAdded: String?
    var languageName: String?
    var isbn13: String?
    var lastSynced: Date

    init(kind: String, entry: EditionListEntry, lastSynced: Date = .now) {
        self.key = Self.key(kind: kind, bookId: entry.bookId, editionId: entry.editionId)
        self.kind = kind
        self.bookId = entry.bookId
        self.editionId = entry.editionId
        self.listBookId = entry.listBookId
        self.format = entry.format?.rawValue
        self.editionFormat = entry.editionFormat
        self.pageCount = entry.pageCount
        self.audioSeconds = entry.audioSeconds
        self.publisher = entry.publisher
        self.releaseYear = entry.releaseYear
        self.coverURL = entry.coverURL
        self.dateAdded = entry.dateAdded
        self.languageName = entry.languageName
        self.isbn13 = entry.isbn13
        self.lastSynced = lastSynced
    }

    static func key(kind: String, bookId: Int, editionId: Int) -> String {
        "\(kind)-\(bookId)-\(editionId)"
    }

    var entry: EditionListEntry {
        EditionListEntry(
            bookId: bookId,
            editionId: editionId,
            listBookId: listBookId,
            format: format.flatMap { BookFormat(rawValue: $0) },
            editionFormat: editionFormat,
            pageCount: pageCount,
            audioSeconds: audioSeconds,
            publisher: publisher,
            releaseYear: releaseYear,
            coverURL: coverURL,
            dateAdded: dateAdded,
            languageName: languageName,
            isbn13: isbn13
        )
    }
}
