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
    /// Nil when Hardcover gave no count for the list, so nothing shows that every row was read.
    var allRowsRead: Bool? = true
}

/// What the library knows about a book before migration.
struct MigrationBook: Equatable, Sendable {
    let bookId: Int
    /// True when the user has a user_book (library entry) for this book.
    let inLibrary: Bool
    let userBookEditionId: Int?
    let userBookEditionFormat: BookFormat?
}

/// A candidate edition for a book, with what the planner ranks it by (see `DJListMigrationPlanner.bestEdition`).
struct MigrationEdition: Equatable, Sendable {
    let editionId: Int
    let bookId: Int
    let format: BookFormat?
    let usersCount: Int
    var languageCode2: String? = nil
    var languageCode3: String? = nil
    var languageName: String? = nil
    var publisher: String? = nil
}

enum MigrationAction: Hashable, Sendable {
    case markOwned(EditionKey, list: String)
    case addToWishlist(EditionKey, list: String)
    case setWantToRead(bookId: Int)
}

enum MigrationSkipReason: String, Hashable, Sendable {
    case alreadyOwned
    case alreadyWanted
    /// No edition of the list's format could be found. Nothing records this book natively, so the old
    /// list is still its only record.
    case noEditionForFormat

    /// True when Hardcover already has the information, so the old list entry can go.
    var isAlreadyDone: Bool { self != .noEditionForFormat }
}

/// A book and a format, used to tell whether the user already owns or wants a copy in that format.
struct BookFormatKey: Hashable, Sendable {
    let bookId: Int
    let format: BookFormat
}

struct MigrationSkip: Hashable, Sendable {
    let bookId: Int
    let list: String
    let reason: MigrationSkipReason
}

struct DJListMigrationPlan: Equatable, Sendable {
    var actions: [MigrationAction] = []
    var skipped: [MigrationSkip] = []
    /// Editions the planner chose itself (the old list recorded only a format). After the run, these copies show
    /// a "Check edition" badge until the user confirms or changes them. The user's own reading edition is not a guess.
    var guessedOwned: Set<EditionKey> = []
    var guessedWished: Set<EditionKey> = []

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

    /// Entries Hardcover already has.
    var alreadyDone: [MigrationSkip] { skipped.filter { $0.reason.isAlreadyDone } }

    /// Entries that cannot be migrated. Deleting the old lists would lose them.
    var notMigrated: [MigrationSkip] { skipped.filter { !$0.reason.isAlreadyDone } }
}

/// Pure planning for the one-time `[DJ]` migration. No network calls and no state changes.
///
/// Owned · X: skip when any owned edition of the book already has format X. Otherwise mark an edition owned:
/// the user_book's edition when its format is X, else the best guess of format X (`bestEdition`).
/// Want · X: skip when an owned or wished edition already has format X. Otherwise add the best guess of
/// format X to the wishlist. Books without a user_book also get Want to Read, even when no
/// edition of the format is found.
///
/// A best guess prefers editions in the user's language, then the publisher of the book's reading edition (the
/// same printing line, which is usually right for a series), then the most popular edition.
enum DJListMigrationPlanner {
    static func plan(
        sources: [LegacyDJSource],
        books: [Int: MigrationBook],
        editions: [Int: [MigrationEdition]],
        owned: Set<EditionKey>,
        wanted: Set<EditionKey>,
        ownedFormats: Set<BookFormatKey> = [],
        wantedFormats: Set<BookFormatKey> = [],
        language: PreferredLanguage? = nil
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
                let readingPublisher = book.userBookEditionId.flatMap { id in
                    candidates.first { $0.editionId == id }?.publisher
                }
                func guess() -> MigrationEdition? {
                    bestEdition(for: source.format, among: candidates, language: language, preferredPublisher: readingPublisher)
                }

                let formatKey = BookFormatKey(bookId: bookId, format: source.format)
                switch source.ownership {
                case .owned:
                    // A copy in this format is already owned (perhaps marked natively). Choosing another
                    // edition would add a second, wrong copy.
                    if ownedFormats.contains(formatKey) {
                        skip(bookId, source.name, .alreadyOwned)
                        continue
                    }
                    let editionId: Int?
                    var guessed = false
                    if let userEdition = book.userBookEditionId, book.userBookEditionFormat == source.format {
                        editionId = userEdition
                    } else {
                        editionId = guess()?.editionId
                        guessed = true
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
                        if guessed { plan.guessedOwned.insert(key) }
                    }

                case .want:
                    // The book itself is wanted whether or not an edition of the format exists.
                    if !book.inLibrary, wantToReadBooks.insert(bookId).inserted {
                        append(.setWantToRead(bookId: bookId))
                    }
                    if wantedFormats.contains(formatKey) || ownedFormats.contains(formatKey) {
                        skip(bookId, source.name, .alreadyWanted)
                        continue
                    }
                    guard let edition = guess() else {
                        skip(bookId, source.name, .noEditionForFormat)
                        continue
                    }
                    let key = EditionKey(bookId: bookId, editionId: edition.editionId)
                    if wanted.contains(key) {
                        skip(bookId, source.name, .alreadyWanted)
                    } else {
                        append(.addToWishlist(key, list: source.name))
                        plan.guessedWished.insert(key)
                    }
                }
            }
        }

        return plan
    }

    /// The edition of `format` with the most users. Ties go to the lower edition id, so results are stable.
    static func mostPopularEdition(for format: BookFormat, among candidates: [MigrationEdition]) -> MigrationEdition? {
        bestEdition(for: format, among: candidates, language: nil, preferredPublisher: nil)
    }

    /// The best guess of `format`: in the user's language first, then from the reading edition's publisher,
    /// then the most users, then the lower edition id (stable).
    static func bestEdition(
        for format: BookFormat,
        among candidates: [MigrationEdition],
        language: PreferredLanguage?,
        preferredPublisher: String?
    ) -> MigrationEdition? {
        let publisher = preferredPublisher?.trimmingCharacters(in: .whitespaces).lowercased()
        func inLanguage(_ edition: MigrationEdition) -> Bool {
            language?.matches(code2: edition.languageCode2, code3: edition.languageCode3, name: edition.languageName) ?? false
        }
        func samePublisher(_ edition: MigrationEdition) -> Bool {
            guard let publisher, !publisher.isEmpty, let name = edition.publisher else { return false }
            return name.trimmingCharacters(in: .whitespaces).lowercased() == publisher
        }
        return candidates
            .filter { $0.format == format }
            .sorted { lhs, rhs in
                let lLanguage = inLanguage(lhs), rLanguage = inLanguage(rhs)
                if lLanguage != rLanguage { return lLanguage }
                let lPublisher = samePublisher(lhs), rPublisher = samePublisher(rhs)
                if lPublisher != rPublisher { return lPublisher }
                if lhs.usersCount != rhs.usersCount { return lhs.usersCount > rhs.usersCount }
                return lhs.editionId < rhs.editionId
            }
            .first
    }
}
