import Foundation

/// The `[DJ] Owned · Format` and `[DJ] Want · Format` lists that the old setup wizard created.
enum LegacyDJList {
    static let prefix = "[DJ] "

    /// Parses a legacy list name. Returns nil for any list that is not a `[DJ]` list.
    static func parse(_ name: String) -> (ownership: OwnershipType, format: BookFormat)? {
        guard name.hasPrefix(prefix) else { return nil }
        let parts = name.dropFirst(prefix.count).components(separatedBy: " · ")
        guard parts.count == 2, let format = BookFormat(rawValue: parts[1]) else { return nil }
        switch parts[0] {
        case "Owned": return (.owned, format)
        case "Want": return (.want, format)
        default: return nil
        }
    }
}

/// One legacy list, with the books in it.
struct LegacyDJSource: Equatable, Sendable {
    let listId: Int
    let name: String
    let ownership: OwnershipType
    let format: BookFormat
    let bookIds: [Int]
}

/// What the library knows about a book before migration.
struct MigrationBook: Equatable, Sendable {
    let bookId: Int
    /// True when the user has a user_book (library entry) for this book.
    let inLibrary: Bool
    let userBookEditionId: Int?
    let userBookEditionFormat: BookFormat?
}

/// A candidate edition for a book, with the popularity used to pick one per format.
struct MigrationEdition: Equatable, Sendable {
    let editionId: Int
    let bookId: Int
    let format: BookFormat?
    let usersCount: Int
}

enum MigrationAction: Hashable, Sendable {
    case markOwned(EditionKey, list: String)
    case addToWishlist(EditionKey, list: String)
    case setWantToRead(bookId: Int)
}

enum MigrationSkipReason: String, Hashable, Sendable {
    case alreadyOwned
    case alreadyWanted
    case noEditionForFormat
}

struct MigrationSkip: Hashable, Sendable {
    let bookId: Int
    let list: String
    let reason: MigrationSkipReason
}

struct DJListMigrationPlan: Equatable, Sendable {
    var actions: [MigrationAction] = []
    var skipped: [MigrationSkip] = []

    var ownedCount: Int {
        actions.count(where: { if case .markOwned = $0 { true } else { false } })
    }

    var wishlistCount: Int {
        actions.count(where: { if case .addToWishlist = $0 { true } else { false } })
    }

    var wantToReadCount: Int {
        actions.count(where: { if case .setWantToRead = $0 { true } else { false } })
    }

    var isEmpty: Bool { actions.isEmpty }
}

/// Pure planning for the one-time `[DJ]` migration. No network calls and no state changes.
///
/// Owned · X: mark an edition owned. Use the user_book's edition when its format is X. Otherwise use the
/// most popular edition of format X.
/// Want · X: add the most popular edition of format X to the wishlist. Books without a user_book also get Want to Read.
enum DJListMigrationPlanner {
    static func plan(
        sources: [LegacyDJSource],
        books: [Int: MigrationBook],
        editions: [Int: [MigrationEdition]],
        owned: Set<EditionKey>,
        wanted: Set<EditionKey>
    ) -> DJListMigrationPlan {
        var plan = DJListMigrationPlan()
        var seenActions = Set<MigrationAction>()
        var seenSkips = Set<MigrationSkip>()
        var wantToReadBooks = Set<Int>()

        func append(_ action: MigrationAction) {
            if seenActions.insert(action).inserted {
                plan.actions.append(action)
            }
        }

        func skip(_ bookId: Int, _ list: String, _ reason: MigrationSkipReason) {
            let entry = MigrationSkip(bookId: bookId, list: list, reason: reason)
            if seenSkips.insert(entry).inserted {
                plan.skipped.append(entry)
            }
        }

        for source in sources {
            for bookId in source.bookIds {
                let book = books[bookId] ?? MigrationBook(
                    bookId: bookId,
                    inLibrary: false,
                    userBookEditionId: nil,
                    userBookEditionFormat: nil
                )
                let candidates = editions[bookId] ?? []

                switch source.ownership {
                case .owned:
                    let editionId: Int?
                    if let userEdition = book.userBookEditionId, book.userBookEditionFormat == source.format {
                        editionId = userEdition
                    } else {
                        editionId = mostPopularEdition(for: source.format, among: candidates)?.editionId
                    }
                    guard let editionId else {
                        skip(bookId, source.name, .noEditionForFormat)
                        continue
                    }
                    let key = EditionKey(bookId: bookId, editionId: editionId)
                    if owned.contains(key) {
                        skip(bookId, source.name, .alreadyOwned)
                    } else {
                        append(.markOwned(key, list: source.name))
                    }

                case .want:
                    guard let edition = mostPopularEdition(for: source.format, among: candidates) else {
                        skip(bookId, source.name, .noEditionForFormat)
                        continue
                    }
                    let key = EditionKey(bookId: bookId, editionId: edition.editionId)
                    if wanted.contains(key) {
                        skip(bookId, source.name, .alreadyWanted)
                    } else {
                        append(.addToWishlist(key, list: source.name))
                    }
                    if !book.inLibrary, wantToReadBooks.insert(bookId).inserted {
                        append(.setWantToRead(bookId: bookId))
                    }
                }
            }
        }

        return plan
    }

    /// The edition of `format` with the most users. Ties go to the lower edition id, so results are stable.
    static func mostPopularEdition(for format: BookFormat, among candidates: [MigrationEdition]) -> MigrationEdition? {
        candidates
            .filter { $0.format == format }
            .sorted { lhs, rhs in
                if lhs.usersCount != rhs.usersCount { return lhs.usersCount > rhs.usersCount }
                return lhs.editionId < rhs.editionId
            }
            .first
    }
}
