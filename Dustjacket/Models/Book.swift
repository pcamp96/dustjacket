import Foundation

struct Book: Identifiable, Codable, Hashable, Sendable {
    let id: Int
    let title: String
    let authorNames: [String]
    let coverURL: String?
    let slug: String?
    let pageCount: Int?
    let isbn13: String?
    let seriesID: Int?
    let seriesName: String?
    let seriesPosition: Double?
    let statusId: Int?
    let rating: Double?
    let userBookId: Int?
    let currentProgress: Int?      // pages read
    let progressPercent: Double?   // 0-100 percentage
    let progressSeconds: Int?      // audio seconds listened
    let editionId: Int?
    let editionPageCount: Int?     // pages from user's specific edition
    let editionFormat: String?     // e.g. "Unabridged Audiobook", "Hardback", etc.
    let editionAudioSeconds: Int?  // total length of the selected edition, for audiobooks
    let openReadId: Int?           // id of the open (unfinished) user_book_read, if any
    let lastReadAt: String?        // ISO date of latest reading progress update
    /// When the book was added to the library (`user_books.created_at`, else `date_added`). Nil for list-only books.
    var addedAt: String? = nil

    /// Whether the selected edition is an audiobook
    var isAudiobook: Bool {
        guard let fmt = editionFormat?.lowercased() else { return false }
        return fmt.contains("audio") || fmt.contains("audible")
    }

    var displayAuthor: String {
        authorNames.joined(separator: ", ")
    }

    var statusLabel: String? {
        guard let statusId else { return nil }
        switch statusId {
        case 1: return "Want to Read"
        case 2: return "Currently Reading"
        case 3: return "Read"
        case 4: return "Paused"
        case 5: return "Did Not Finish"
        case 6: return "Ignored"
        default: return nil
        }
    }

    /// The effective page count — edition-specific if available, otherwise generic
    var effectivePageCount: Int? {
        editionPageCount ?? pageCount
    }

    /// Best available progress as a 0-1 fraction. Audiobooks use listened time over the edition's length,
    /// so the bar is right straight after a local update (which clears the server percent).
    var progressFraction: Double? {
        if isAudiobook, let seconds = progressSeconds, let total = editionAudioSeconds, total > 0 {
            return min(1, Double(seconds) / Double(total))
        }
        if let pct = progressPercent, pct > 0 {
            return pct / 100.0
        }
        if let pages = currentProgress, let total = effectivePageCount, total > 0 {
            return min(1, Double(pages) / Double(total))
        }
        return nil
    }

    /// Human-readable progress string
    var progressLabel: String? {
        if let secs = progressSeconds, secs > 0 {
            let hours = secs / 3600
            let mins = (secs % 3600) / 60
            return "\(hours)h \(mins)m listened"
        }
        if let pct = progressPercent, pct > 0 {
            return "\(Int(pct))% done"
        }
        if let pages = currentProgress, pages > 0 {
            if let total = effectivePageCount {
                return "\(pages) of \(total) pages"
            }
            return "Page \(pages)"
        }
        return nil
    }

    var hardcoverURL: URL? {
        guard let slug else { return nil }
        return URL(string: "https://hardcover.app/books/\(slug)")
    }

    var needsDetailHydration: Bool {
        slug == nil || pageCount == nil || authorNames.isEmpty
    }

    /// Create a copy with modified fields
    func with(
        coverURL: String?? = nil,
        statusId: Int?? = nil,
        rating: Double?? = nil,
        userBookId: Int?? = nil,
        currentProgress: Int?? = nil,
        progressPercent: Double?? = nil,
        progressSeconds: Int?? = nil,
        editionId: Int?? = nil,
        editionPageCount: Int?? = nil,
        editionFormat: String?? = nil,
        editionAudioSeconds: Int?? = nil,
        openReadId: Int?? = nil,
        lastReadAt: String?? = nil
    ) -> Book {
        Book(
            id: id, title: title, authorNames: authorNames,
            coverURL: coverURL ?? self.coverURL, slug: slug, pageCount: pageCount,
            isbn13: isbn13, seriesID: seriesID, seriesName: seriesName,
            seriesPosition: seriesPosition,
            statusId: statusId ?? self.statusId,
            rating: rating ?? self.rating,
            userBookId: userBookId ?? self.userBookId,
            currentProgress: currentProgress ?? self.currentProgress,
            progressPercent: progressPercent ?? self.progressPercent,
            progressSeconds: progressSeconds ?? self.progressSeconds,
            editionId: editionId ?? self.editionId,
            editionPageCount: editionPageCount ?? self.editionPageCount,
            editionFormat: editionFormat ?? self.editionFormat,
            editionAudioSeconds: editionAudioSeconds ?? self.editionAudioSeconds,
            openReadId: openReadId ?? self.openReadId,
            lastReadAt: lastReadAt ?? self.lastReadAt,
            addedAt: addedAt
        )
    }

    func merged(with other: Book) -> Book {
        Book(
            id: id,
            title: other.title.isEmpty ? title : other.title,
            authorNames: other.authorNames.isEmpty ? authorNames : other.authorNames,
            coverURL: other.coverURL ?? coverURL,
            slug: other.slug ?? slug,
            pageCount: other.pageCount ?? pageCount,
            isbn13: other.isbn13 ?? isbn13,
            seriesID: other.seriesID ?? seriesID,
            seriesName: other.seriesName ?? seriesName,
            seriesPosition: other.seriesPosition ?? seriesPosition,
            statusId: other.statusId ?? statusId,
            rating: other.rating ?? rating,
            userBookId: other.userBookId ?? userBookId,
            currentProgress: other.currentProgress ?? currentProgress,
            progressPercent: other.progressPercent ?? progressPercent,
            progressSeconds: other.progressSeconds ?? progressSeconds,
            editionId: other.editionId ?? editionId,
            editionPageCount: other.editionPageCount ?? editionPageCount,
            editionFormat: other.editionFormat ?? editionFormat,
            editionAudioSeconds: other.editionAudioSeconds ?? editionAudioSeconds,
            openReadId: other.openReadId ?? openReadId,
            lastReadAt: other.lastReadAt ?? lastReadAt,
            addedAt: other.addedAt ?? addedAt
        )
    }
}

// MARK: - Mapping from API

extension Book {
    init(from edition: Edition) {
        self.id = edition.bookId
        self.title = edition.displayTitle
        self.authorNames = edition.authorNames
        self.coverURL = edition.coverURL
        self.slug = edition.bookSlug
        self.pageCount = edition.pageCount
        self.isbn13 = edition.isbn13
        self.seriesID = edition.seriesID
        self.seriesName = edition.seriesName
        self.seriesPosition = edition.seriesPosition
        self.statusId = nil
        self.rating = nil
        self.userBookId = nil
        self.currentProgress = nil
        self.progressPercent = nil
        self.progressSeconds = nil
        self.editionId = edition.id != 0 ? edition.id : nil
        self.editionPageCount = edition.pageCount
        self.editionFormat = edition.format?.rawValue
        self.editionAudioSeconds = nil
        self.openReadId = nil
        self.lastReadAt = nil
    }

    init(from userBook: HardcoverUserBook) {
        let hcBook = userBook.book
        self.id = hcBook.id
        self.title = hcBook.title
        self.authorNames = Self.extractAuthors(from: hcBook)
        self.coverURL = userBook.edition?.image?.url ?? hcBook.image?.url
        self.slug = hcBook.slug
        self.pageCount = hcBook.pages
        self.isbn13 = nil
        self.seriesID = hcBook.book_series?.first?.series.id
        self.seriesName = hcBook.book_series?.first?.series.name
        self.seriesPosition = hcBook.book_series?.first?.position
        self.statusId = userBook.status_id
        self.rating = userBook.rating
        self.userBookId = userBook.id
        let latestRead = userBook.user_book_reads?.first
        // The open read is the newest read with no finish date. An older open read still counts when a
        // newer read is finished, so it is looked up directly rather than taken from the latest read.
        let openRead = userBook.open_reads?.first
            ?? userBook.user_book_reads?.first { $0.finished_at == nil }
        let progressRead = openRead ?? latestRead
        self.currentProgress = progressRead?.progress_pages
        self.progressPercent = progressRead?.progress
        self.progressSeconds = progressRead?.progress_seconds
        self.editionId = userBook.edition_id
        self.editionPageCount = userBook.edition?.pages
        // The same detection as ownership and the Library format filter (edition, physical and reading
        // format), so an audiobook with no edition_format is still treated as audio by the lifecycle.
        self.editionFormat = userBook.edition.flatMap { edition in
            BookFormat.detect(edition)?.rawValue ?? edition.edition_format
        }
        self.editionAudioSeconds = userBook.edition?.audio_seconds
        self.openReadId = openRead?.id
        self.lastReadAt = latestRead?.started_at
        self.addedAt = userBook.created_at ?? userBook.date_added
    }

    init(from hcBook: HardcoverBook, statusId: Int? = nil, rating: Double? = nil, userBookId: Int? = nil) {
        self.id = hcBook.id
        self.title = hcBook.title
        self.authorNames = Self.extractAuthors(from: hcBook)
        self.coverURL = hcBook.image?.url
        self.slug = hcBook.slug
        self.pageCount = hcBook.pages
        self.isbn13 = nil
        self.seriesID = hcBook.book_series?.first?.series.id
        self.seriesName = hcBook.book_series?.first?.series.name
        self.seriesPosition = hcBook.book_series?.first?.position
        self.statusId = statusId
        self.rating = rating
        self.userBookId = userBookId
        self.currentProgress = nil
        self.progressPercent = nil
        self.progressSeconds = nil
        self.editionId = nil
        self.editionPageCount = nil
        self.editionFormat = nil
        self.editionAudioSeconds = nil
        self.openReadId = nil
        self.lastReadAt = nil
    }

    private static func extractAuthors(from book: HardcoverBook) -> [String] {
        // Prefer cached_contributors (faster), fall back to contributions
        if let cached = book.cached_contributors?.author {
            return cached.compactMap(\.name)
        }
        if let contributions = book.contributions {
            return contributions.map(\.author.name)
        }
        return []
    }
}

// MARK: - Mapping from search

extension Book {
    /// A Hardcover search hit. It has no library state, so the detail screen loads the rest.
    init(searchResult result: HardcoverSearchResult) {
        self.id = result.id ?? 0
        self.title = result.title ?? "Unknown Title"
        self.authorNames = result.authorNames
        self.coverURL = result.imageURL
        self.slug = result.slug
        self.pageCount = nil
        self.isbn13 = nil
        self.seriesID = nil
        self.seriesName = nil
        self.seriesPosition = nil
        self.statusId = nil
        self.rating = nil
        self.userBookId = nil
        self.currentProgress = nil
        self.progressPercent = nil
        self.progressSeconds = nil
        self.editionId = nil
        self.editionPageCount = nil
        self.editionFormat = nil
        self.editionAudioSeconds = nil
        self.openReadId = nil
        self.lastReadAt = nil
    }
}

// MARK: - Mapping from Cache

extension Book {
    init(from cached: CachedBook) {
        self.id = cached.hardcoverID
        self.title = cached.title
        self.authorNames = cached.authorNames
        self.coverURL = cached.coverURL
        self.slug = cached.slug
        self.pageCount = cached.pageCount
        self.isbn13 = cached.isbn13
        self.seriesID = cached.seriesID
        self.seriesName = cached.seriesName
        self.seriesPosition = cached.seriesPosition
        self.statusId = cached.hardcoverStatusId
        self.rating = cached.rating
        self.userBookId = cached.userBookId
        self.currentProgress = cached.currentProgress
        self.progressPercent = cached.progressPercent
        self.progressSeconds = cached.progressSeconds
        self.editionId = cached.editionId
        self.editionPageCount = cached.editionPageCount
        self.editionFormat = cached.editionFormat
        self.editionAudioSeconds = cached.editionAudioSeconds
        self.openReadId = cached.openReadId
        self.lastReadAt = cached.lastReadAt
        self.addedAt = cached.addedAt
    }
}
