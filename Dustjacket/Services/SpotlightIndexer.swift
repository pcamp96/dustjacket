import CoreSpotlight
import Foundation

/// Keeps library books in Spotlight. Only changes are sent, so frequent library updates cost nothing.
@MainActor
enum SpotlightIndexer {
    private static var indexedEntities: [Int: BookEntity] = [:]

    static func sync(books: [Book]) {
        // A library page can repeat a book (offset paging while rows are added), so duplicates must not trap.
        let next = Dictionary(books.map { ($0.id, BookEntity(book: $0)) }, uniquingKeysWith: { first, _ in first })
        guard next != indexedEntities else { return }

        let removed = Set(indexedEntities.keys).subtracting(next.keys)
        let changed = next.values.filter { indexedEntities[$0.id] != $0 }
        indexedEntities = next

        Task {
            let index = CSSearchableIndex.default()
            if !removed.isEmpty {
                try? await index.deleteAppEntities(
                    identifiedBy: Array(removed),
                    ofType: BookEntity.self
                )
            }
            if !changed.isEmpty {
                try? await index.indexAppEntities(Array(changed))
            }
        }
    }

    /// Removes every library book from Spotlight. Used at sign-out.
    static func removeAll() {
        indexedEntities = [:]
        Task {
            try? await CSSearchableIndex.default().deleteAppEntities(ofType: BookEntity.self)
        }
    }
}
