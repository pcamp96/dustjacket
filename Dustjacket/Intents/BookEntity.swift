import AppIntents
import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

/// A book in the user's library, as seen by Shortcuts, Siri, Spotlight and the App Intents.
struct BookEntity: AppEntity, IndexedEntity, Equatable {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Book")
    static let defaultQuery = BookEntityQuery()

    let id: Int
    let title: String
    let author: String

    init(id: Int, title: String, author: String) {
        self.id = id
        self.title = title
        self.author = author
    }

    init(book: Book) {
        self.init(id: book.id, title: book.title, author: book.displayAuthor)
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(title)", subtitle: "\(author)")
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = CSSearchableItemAttributeSet(contentType: UTType.content)
        attributes.title = title
        attributes.authorNames = author.isEmpty ? nil : [author]
        attributes.displayName = title
        return attributes
    }
}

/// Finds library books for the entity picker and for Spotlight suggestions.
struct BookEntityQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [Int]) async throws -> [BookEntity] {
        try IntentRuntime.prepare()
        return identifiers.compactMap { id in
            LibraryManager.shared.book(withID: id).map(BookEntity.init(book:))
        }
    }

    @MainActor
    func entities(matching string: String) async throws -> [BookEntity] {
        try IntentRuntime.prepare()
        return BookSearch.matches(string, in: LibraryManager.shared.books).map(BookEntity.init(book:))
    }

    @MainActor
    func suggestedEntities() async throws -> [BookEntity] {
        // Suggestions are optional, so a signed-out user gets an empty list rather than an error.
        guard (try? IntentRuntime.prepare()) != nil else { return [] }
        let library = LibraryManager.shared
        let reading = library.currentlyReading()
        let recent = library.recentlyAdded(limit: 20)
        var seen = Set<Int>()
        return (reading + recent)
            .filter { seen.insert($0.id).inserted }
            .prefix(20)
            .map(BookEntity.init(book:))
    }
}

/// Pure title and author matching for the entity query.
enum BookSearch {
    static func matches(_ text: String, in books: [Book]) -> [Book] {
        let needle = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return books }
        return books.filter { book in
            book.title.localizedStandardContains(needle)
                || book.authorNames.contains { $0.localizedStandardContains(needle) }
        }
    }
}
