import Foundation

/// The collection segments in the library. `all` lists every library book, grouped by status.
enum LibraryScope: String, CaseIterable, Identifiable, Sendable {
    case owned
    case wishlist
    case all

    var id: String { rawValue }

    var title: String {
        switch self {
        case .owned: return "Owned"
        case .wishlist: return "Wishlist"
        case .all: return "All"
        }
    }
}

enum LibraryLayout: String, Sendable {
    case grid
    case list
}

enum LibrarySort: String, CaseIterable, Identifiable, Sendable {
    case title
    case author
    case dateAdded
    case rating
    case series

    var id: String { rawValue }

    var title: String {
        switch self {
        case .title: return "Title"
        case .author: return "Author"
        case .dateAdded: return "Date Added"
        case .rating: return "Rating"
        case .series: return "Series"
        }
    }
}

/// Search, filter and sort settings for the library list.
struct LibraryQuery: Equatable, Sendable {
    var searchText = ""
    /// Matched against the selected edition's format. Leave nil when the format is already applied upstream.
    var format: BookFormat?
    var status: ReadingStatus?
    var series: String?
    var sort: LibrarySort = .dateAdded
}

/// A titled run of books in the library list or grid.
struct LibraryGroup: Identifiable, Equatable {
    let id: String
    let title: String?
    let books: [Book]
}

/// One volume of a series from Hardcover's catalogue, whether or not the user has it.
struct SeriesVolume: Identifiable, Equatable {
    var id: Int { book.id }
    let book: Book
    let position: Double?
}

/// One series in the library, with its volumes in order.
struct SeriesGroup: Identifiable, Equatable {
    var id: String { name }
    let name: String
    /// Hardcover's series id, used to load the full list of volumes.
    let seriesId: Int?
    let books: [Book]

    var readCount: Int { books.filter { $0.statusId == ReadingStatus.read.rawValue }.count }
}

/// Pure filtering, sorting and grouping for the library. Keeps the views free of logic that can be tested.
enum LibraryQueryEngine {
    /// - Parameter copyDates: when each book's newest copy was added, by book id, for sorting by date.
    static func apply(_ books: [Book], query: LibraryQuery, copyDates: [Int: Date] = [:]) -> [Book] {
        sorted(books.filter { matches($0, query: query) }, by: query.sort, copyDates: copyDates)
    }

    static func matches(_ book: Book, query: LibraryQuery) -> Bool {
        if let status = query.status, book.statusId != status.rawValue {
            return false
        }
        if let series = query.series, book.seriesName != series {
            return false
        }
        if let format = query.format, BookFormat.from(editionFormat: book.editionFormat) != format {
            return false
        }
        let term = query.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !term.isEmpty {
            let hit = book.title.localizedStandardContains(term)
                || book.authorNames.contains { $0.localizedStandardContains(term) }
                || (book.seriesName?.localizedStandardContains(term) ?? false)
            if !hit { return false }
        }
        return true
    }

    static func sorted(_ books: [Book], by sort: LibrarySort, copyDates: [Int: Date] = [:]) -> [Book] {
        switch sort {
        case .title:
            return books.sorted(by: titleOrder)

        case .author:
            return books.sorted { a, b in
                let x = a.authorNames.first ?? ""
                let y = b.authorNames.first ?? ""
                if x != y { return x.localizedStandardCompare(y) == .orderedAscending }
                return titleOrder(a, b)
            }

        case .dateAdded:
            // The newest of the book and its copies, as on Home. Worked out once, not in every comparison.
            var dates = copyDates
            for book in books {
                if let added = HomeShelves.parseDate(book.addedAt) {
                    dates[book.id] = max(added, dates[book.id] ?? .distantPast)
                } else if book.statusId != nil, book.userBookId == nil {
                    // Added a moment ago and not on Hardcover yet.
                    dates[book.id] = .distantFuture
                }
            }
            return books.sorted { a, b in
                let first = dates[a.id] ?? .distantPast, second = dates[b.id] ?? .distantPast
                if first != second { return first > second }
                // Hardcover creates user_books ids in order, so a higher id means a later addition.
                let x = a.userBookId ?? 0
                let y = b.userBookId ?? 0
                if x != y { return x > y }
                return titleOrder(a, b)
            }

        case .rating:
            return books.sorted { a, b in
                let x = a.rating ?? -1
                let y = b.rating ?? -1
                if x != y { return x > y }
                return titleOrder(a, b)
            }

        case .series:
            return books.sorted { a, b in
                switch (a.seriesName, b.seriesName) {
                case (nil, nil):
                    return titleOrder(a, b)
                case (nil, _):
                    return false
                case (_, nil):
                    return true
                case let (x?, y?) where x != y:
                    return x.localizedStandardCompare(y) == .orderedAscending
                default:
                    let p = a.seriesPosition ?? .greatestFiniteMagnitude
                    let q = b.seriesPosition ?? .greatestFiniteMagnitude
                    if p != q { return p < q }
                    return titleOrder(a, b)
                }
            }
        }
    }

    /// Groups books under their reading status, in status order. Books without a status come last.
    static func statusGroups(_ books: [Book]) -> [LibraryGroup] {
        var buckets: [Int: [Book]] = [:]
        var unset: [Book] = []
        for book in books {
            if let statusId = book.statusId {
                buckets[statusId, default: []].append(book)
            } else {
                unset.append(book)
            }
        }
        var groups: [LibraryGroup] = ReadingStatus.allCases.compactMap { status in
            guard let items = buckets[status.rawValue], !items.isEmpty else { return nil }
            return LibraryGroup(id: "status-\(status.rawValue)", title: status.label, books: items)
        }
        if !unset.isEmpty {
            groups.append(LibraryGroup(id: "status-none", title: "No Status", books: unset))
        }
        return groups
    }

    static func seriesNames(_ books: [Book]) -> [String] {
        Set(books.compactMap(\.seriesName))
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Series with their volumes, ordered by series name and then by position.
    static func seriesGroups(_ books: [Book]) -> [SeriesGroup] {
        let grouped = Dictionary(grouping: books.filter { $0.seriesName != nil }) { $0.seriesName ?? "" }
        return grouped.keys
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { name in
                let volumes = (grouped[name] ?? []).sorted { a, b in
                    let p = a.seriesPosition ?? .greatestFiniteMagnitude
                    let q = b.seriesPosition ?? .greatestFiniteMagnitude
                    if p != q { return p < q }
                    return titleOrder(a, b)
                }
                return SeriesGroup(name: name, seriesId: volumes.compactMap(\.seriesID).first, books: volumes)
            }
    }

    private static func titleOrder(_ a: Book, _ b: Book) -> Bool {
        let c = a.title.localizedStandardCompare(b.title)
        if c != .orderedSame { return c == .orderedAscending }
        return a.id < b.id
    }
}

extension Book {
    /// The selected edition's format, when Hardcover reports one.
    var format: BookFormat? { BookFormat.from(editionFormat: editionFormat) }
}
