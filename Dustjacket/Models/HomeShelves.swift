import Foundation

/// A book on a Home shelf, with the format badge it shows (the copy that put it there).
struct HomeShelfItem: Identifiable, Hashable, Sendable {
    let book: Book
    /// The owned or wanted copy's format, shown as a badge on the cover. Nil for a plain library entry.
    let format: BookFormat?
    var id: Int { book.id }
}

/// Home's shelves, built from the library and both edition lists. Pure, so it is unit-tested.
///
/// - **Reading Now:** Currently Reading, most recently read first.
/// - **Paused**.
/// - **Recently Added:** the newest additions to the collection: owned copies by `list_books.date_added`, and new
///   library entries by `user_books.created_at`. A book that is only wanted (wishlist, nothing owned) is left to
///   the Wishlist shelf. The badge is the newest owned copy's format.
/// - **Wishlist:** wanted editions, newest first, with their format.
/// - **Want to Read:** status 1, newest first.
///
/// A book appears on one shelf only: each shelf leaves out books already shown on a shelf above it, so
/// neighbouring shelves never repeat each other.
struct HomeShelves: Equatable, Sendable {
    var readingNow: [Book] = []
    var paused: [Book] = []
    var recentlyAdded: [HomeShelfItem] = []
    var wishlist: [HomeShelfItem] = []
    var wantToRead: [Book] = []

    static let defaultLimit = 12

    static func build(
        books: [Book],
        listOnlyBooks: [Int: Book],
        owned: [Int: [EditionListEntry]],
        wished: [Int: [EditionListEntry]],
        limit: Int = defaultLimit
    ) -> HomeShelves {
        var shelves = HomeShelves()
        var shown = Set<Int>()
        let libraryById = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func book(_ id: Int) -> Book? { libraryById[id] ?? listOnlyBooks[id] }
        func visible(_ rows: [EditionListEntry]?) -> [EditionListEntry] { (rows ?? []).filter { !$0.pendingRemoval } }

        // Reading Now and Paused.
        shelves.readingNow = books
            .filter { $0.statusId == ReadLifecyclePlanner.currentlyReadingStatusId }
            .sorted { ($0.lastReadAt ?? "") > ($1.lastReadAt ?? "") }
        shown.formUnion(shelves.readingNow.map(\.id))
        shelves.paused = Array(books.filter { $0.statusId == ReadingStatus.paused.rawValue && !shown.contains($0.id) }.prefix(limit))
        shown.formUnion(shelves.paused.map(\.id))

        // Recently Added: owned copies and library entries, newest first, one card per book.
        struct Candidate { var date: Date?; var format: BookFormat? }
        var candidates: [Int: Candidate] = [:]
        func offer(_ bookId: Int, date: Date?, format: BookFormat?) {
            guard !shown.contains(bookId) else { return }
            guard var current = candidates[bookId] else {
                candidates[bookId] = Candidate(date: date, format: format)
                return
            }
            // The newest date wins; the badge is the newest owned copy's format (a library entry has none).
            if isNewer(date, than: current.date) {
                current.date = date
                if format != nil { current.format = format }
            } else if current.format == nil {
                current.format = format
            }
            candidates[bookId] = current
        }
        for (bookId, rows) in owned {
            for row in visible(rows) {
                offer(bookId, date: parseDate(row.dateAdded), format: row.format)
            }
        }
        for libraryBook in books {
            let ownsCopy = !visible(owned[libraryBook.id]).isEmpty
            let wantsCopy = !visible(wished[libraryBook.id]).isEmpty
            // Wanted and not owned: that is the Wishlist shelf's book.
            if wantsCopy && !ownsCopy { continue }
            offer(libraryBook.id, date: parseDate(libraryBook.addedAt), format: nil)
        }
        shelves.recentlyAdded = candidates
            .compactMap { id, candidate -> (HomeShelfItem, Date?)? in
                guard let found = book(id) else { return nil }
                return (HomeShelfItem(book: found, format: candidate.format), candidate.date)
            }
            .sorted { byNewest($0.1, $1.1, $0.0.book, $1.0.book) }
            .prefix(limit)
            .map(\.0)
        shown.formUnion(shelves.recentlyAdded.map(\.id))

        // Wishlist: wanted editions, newest first.
        var wishCandidates: [Int: (date: Date?, format: BookFormat?)] = [:]
        for (bookId, rows) in wished where !shown.contains(bookId) {
            for row in visible(rows) {
                let date = parseDate(row.dateAdded)
                if let existing = wishCandidates[bookId], !isNewer(date, than: existing.date) { continue }
                wishCandidates[bookId] = (date, row.format)
            }
        }
        shelves.wishlist = wishCandidates
            .compactMap { id, candidate -> (HomeShelfItem, Date?)? in
                guard let found = book(id) else { return nil }
                return (HomeShelfItem(book: found, format: candidate.format), candidate.date)
            }
            .sorted { byNewest($0.1, $1.1, $0.0.book, $1.0.book) }
            .prefix(limit)
            .map(\.0)
        shown.formUnion(shelves.wishlist.map(\.id))

        // Want to Read: everything with status 1 that is not on a shelf above.
        shelves.wantToRead = books
            .filter { $0.statusId == ReadingStatus.wantToRead.rawValue && !shown.contains($0.id) }
            .sorted { byNewest(parseDate($0.addedAt), parseDate($1.addedAt), $0, $1) }
            .prefix(limit)
            .map { $0 }
        return shelves
    }

    // MARK: - Dates

    /// An ISO 8601 timestamp in UTC, the form Hardcover uses for `date_added`. Used for local, unsynced adds.
    static func timestamp(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    /// Parses Hardcover's timestamps (`2026-10-11T12:49:54.604338+00:00`, six fractional digits), plain ISO 8601,
    /// and `date` values (`2026-10-11`).
    static func parseDate(_ string: String?) -> Date? {
        guard let string, !string.isEmpty else { return nil }
        if let date = HardcoverDateFormat.isoDate(from: string) { return date }
        // Six fractional digits do not always parse; drop them.
        if let dot = string.firstIndex(of: ".") {
            var end = string.index(after: dot)
            while end < string.endIndex, string[end].isNumber { end = string.index(after: end) }
            let trimmed = String(string[..<dot]) + String(string[end...])
            if let date = HardcoverDateFormat.isoDate(from: trimmed) { return date }
        }
        return HardcoverDateFormat.date(from: string)
    }

    private static func isNewer(_ date: Date?, than other: Date?) -> Bool {
        switch (date, other) {
        case let (lhs?, rhs?): return lhs > rhs
        case (.some, nil): return true
        default: return false
        }
    }

    /// Newest first; undated last; then by title so the order is stable.
    private static func byNewest(_ lhs: Date?, _ rhs: Date?, _ lBook: Book, _ rBook: Book) -> Bool {
        switch (lhs, rhs) {
        case let (l?, r?) where l != r: return l > r
        case (.some, nil): return true
        case (nil, .some): return false
        default:
            if lBook.title != rBook.title { return lBook.title < rBook.title }
            return lBook.id < rBook.id
        }
    }
}
