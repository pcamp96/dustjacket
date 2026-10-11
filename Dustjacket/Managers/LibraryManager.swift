import Foundation
import os
import SwiftData

/// Which native Hardcover list an edition lives in.
enum EditionListKind: String, Sendable {
    /// The user's "Owned" list (editions the user has).
    case owned
    /// The private "Dustjacket Wishlist" (specific editions the user wants).
    case wish
}

/// Library state: the user's `user_books`, plus per-edition ownership and wishlist entries.
/// Ownership is per edition, so a book can have a hardback and an ebook owned at once.
@MainActor
final class LibraryManager: ObservableObject {
    static let shared = LibraryManager()

    /// Library entries (user_books). Includes queued adds that have not synced yet.
    @Published private(set) var books: [Book] = [] {
        didSet {
            // Widgets and Spotlight follow the library. Both skip the work when nothing they show changed.
            WidgetSnapshotPublisher.publish(books: books)
            SpotlightIndexer.sync(books: books)
        }
    }
    /// Books that appear only through an owned or wishlisted edition (no user_book).
    @Published private(set) var listOnlyBooks: [Int: Book] = [:]
    @Published private(set) var ownedEditionsByBook: [Int: [EditionListEntry]] = [:]
    @Published private(set) var wishedEditionsByBook: [Int: [EditionListEntry]] = [:]
    @Published var isLoading = false
    @Published var errorMessage: String?

    private(set) var hardcoverService: HardcoverServiceProtocol?
    private var modelContext: ModelContext?
    private var lastRefreshTime: Date = .distantPast

    /// Open reads that were started or finished locally and are not yet on the server.
    /// They let the lifecycle plan the next step before the queue has run.
    private var optimisticallyOpenedReads: Set<Int> = []
    private var optimisticallyClosedReads: Set<Int> = []

    private init() {}

    func configure(service: HardcoverServiceProtocol, context: ModelContext) {
        self.hardcoverService = service
        self.modelContext = context
    }

    func resetState(clearConfiguration: Bool = false) {
        books = []
        listOnlyBooks = [:]
        ownedEditionsByBook = [:]
        wishedEditionsByBook = [:]
        isLoading = false
        errorMessage = nil
        lastRefreshTime = .distantPast
        optimisticallyOpenedReads = []
        optimisticallyClosedReads = []

        if clearConfiguration {
            hardcoverService = nil
            modelContext = nil
        }
    }

    // MARK: - Full load

    /// Loads the whole library and both edition lists. Debounced when `refresh` is true.
    func fetchLibrary(refresh: Bool = false) async {
        if refresh && Date().timeIntervalSince(lastRefreshTime) < 2.0 {
            return
        }
        await performFullLoad()
    }

    /// Full reload with no debounce. Used after a migration or a queue drain.
    func refreshAll() async {
        await performFullLoad()
    }

    private func performFullLoad() async {
        guard let service = hardcoverService, !isLoading else { return }
        isLoading = true
        errorMessage = nil
        lastRefreshTime = .now
        defer { isLoading = false }

        do {
            let userBooks = try await service.fetchAllUserBooks(pageSize: HardcoverPagination.defaultPageSize)
            let ownedRows = try await service.fetchOwnedListEntries()
            let wishRows = try await service.fetchWishlistEntries()

            applyServerState(
                userBooks: userBooks,
                ownedRows: ownedRows,
                wishRows: wishRows
            )
            cacheAll()
        } catch {
            let isCancelled = (error as NSError).code == NSURLErrorCancelled
            guard !isCancelled else { return }
            Logger.library.error("Library load failed: \(String(describing: error), privacy: .private)")
            errorMessage = error.localizedDescription
            if books.isEmpty && ownedEditionsByBook.isEmpty {
                loadFromCache()
            }
        }
    }

    private func applyServerState(
        userBooks: [HardcoverUserBook],
        ownedRows: [HardcoverListBook],
        wishRows: [HardcoverListBook]
    ) {
        // Library: server rows first, then queued adds that the server does not have yet.
        // Queued status, rating and progress edits are not on the server yet. Keep the local values for them
        // so a refresh does not briefly revert what the user just changed.
        let queue = MutationQueue.shared
        let localById = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pendingStatus = queue.pendingBookIds(ofTypes: ["insert_user_book", "update_user_book"])
        let pendingReads = queue.pendingBookIds(ofTypes: ["insert_user_book_read", "update_user_book_read"])
        let serverBooks = userBooks.map { server -> Book in
            guard let local = localById[server.id] else { return Book(from: server) }
            var merged = Book(from: server)
            if pendingStatus.contains(server.id) {
                merged = merged.with(statusId: .some(local.statusId), rating: .some(local.rating))
            }
            if pendingReads.contains(server.id) {
                merged = merged.with(
                    currentProgress: .some(local.currentProgress),
                    progressPercent: .some(local.progressPercent),
                    progressSeconds: .some(local.progressSeconds),
                    openReadId: .some(local.openReadId)
                )
            }
            return merged
        }
        let serverIds = Set(serverBooks.map(\.id))
        let queuedAdds = queue.pendingUserBookIds()
        let localOnly = books.filter { !serverIds.contains($0.id) && queuedAdds.contains($0.id) }
        books = serverBooks + localOnly

        // Read state comes from the server where nothing is queued for the book.
        for book in books where !MutationQueue.shared.hasPendingReadMutations(bookId: book.id) {
            optimisticallyOpenedReads.remove(book.id)
            optimisticallyClosedReads.remove(book.id)
        }

        // Edition lists: server rows, with queued adds and removals layered on top.
        let ownedEntries = ownedRows.compactMap(EditionListEntry.init(listBook:))
        let wishEntries = wishRows.compactMap(EditionListEntry.init(listBook:))
        ownedEditionsByBook = merge(server: ownedEntries, local: ownedEditionsByBook, kind: .owned)
        wishedEditionsByBook = merge(server: wishEntries, local: wishedEditionsByBook, kind: .wish)

        // Books that appear only through a list row, for filtering and display.
        var listBooks: [Int: Book] = [:]
        for row in ownedRows + wishRows {
            guard let hcBook = row.book, listBooks[row.book_id] == nil else { continue }
            listBooks[row.book_id] = Book(from: hcBook)
        }
        let libraryIds = Set(books.map(\.id))
        var nextListOnly: [Int: Book] = [:]
        for bookId in Set(ownedEditionsByBook.keys).union(wishedEditionsByBook.keys) where !libraryIds.contains(bookId) {
            if let book = listBooks[bookId] ?? listOnlyBooks[bookId] {
                nextListOnly[bookId] = book
            }
        }
        listOnlyBooks = nextListOnly
    }

    /// Server entries, with queued changes applied. Queued adds stay visible until they sync or fail.
    private func merge(
        server: [EditionListEntry],
        local: [Int: [EditionListEntry]],
        kind: EditionListKind
    ) -> [Int: [EditionListEntry]] {
        var result: [Int: [EditionListEntry]] = [:]
        var serverKeys = Set<String>()

        for var entry in server {
            serverKeys.insert(entry.id)
            let bookId = entry.bookId
            let editionId = entry.editionId
            entry.pendingRemoval = MutationQueue.shared.hasPending(type: "delete_list_book") { payload in
                payload.listKind == kind.rawValue && payload.bookId == bookId && payload.editionId == editionId
            }
            result[entry.bookId, default: []].append(entry)
        }

        let addType = kind == .owned ? "mark_edition_owned" : "insert_wish_edition"
        for entries in local.values {
            for entry in entries where entry.listBookId == nil && !serverKeys.contains(entry.id) {
                let queued = MutationQueue.shared.hasPending(type: addType) { payload in
                    payload.bookId == entry.bookId && payload.editionId == entry.editionId
                }
                if queued {
                    result[entry.bookId, default: []].append(entry)
                }
            }
        }
        return result
    }

    // MARK: - Library queries

    func book(withID bookId: Int) -> Book? {
        books.first { $0.id == bookId }
    }

    /// The book from the library, or from an edition list when it is not in the library.
    func anyBook(withID bookId: Int) -> Book? {
        book(withID: bookId) ?? listOnlyBooks[bookId]
    }

    func userBookId(for bookId: Int) -> Int? {
        book(withID: bookId)?.userBookId
    }

    func openReadId(for bookId: Int) -> Int? {
        book(withID: bookId)?.openReadId
    }

    /// True when an unfinished read exists, or one was started locally and has not synced.
    func hasOpenRead(bookId: Int) -> Bool {
        if optimisticallyOpenedReads.contains(bookId) { return true }
        if optimisticallyClosedReads.contains(bookId) { return false }
        return openReadId(for: bookId) != nil
    }

    func currentlyReading() -> [Book] {
        books.filter { $0.statusId == ReadLifecyclePlanner.currentlyReadingStatusId }
            .sorted { ($0.lastReadAt ?? "") > ($1.lastReadAt ?? "") }
    }

    func recentlyAdded(limit: Int = 10) -> [Book] {
        Array(books.prefix(limit))
    }

    // MARK: - Ownership and wishlist queries

    /// Visible owned editions of a book. Editions with a queued removal are hidden.
    func ownedEditions(for bookId: Int) -> [EditionListEntry] {
        (ownedEditionsByBook[bookId] ?? []).filter { !$0.pendingRemoval }
    }

    /// Visible wishlisted editions of a book.
    func wishedEditions(for bookId: Int) -> [EditionListEntry] {
        (wishedEditionsByBook[bookId] ?? []).filter { !$0.pendingRemoval }
    }

    func isEditionOwned(bookId: Int, editionId: Int) -> Bool {
        ownedEditions(for: bookId).contains { $0.editionId == editionId }
    }

    func isEditionWanted(bookId: Int, editionId: Int) -> Bool {
        wishedEditions(for: bookId).contains { $0.editionId == editionId }
    }

    func isBookOwned(_ bookId: Int) -> Bool {
        !ownedEditions(for: bookId).isEmpty
    }

    func isBookWanted(_ bookId: Int) -> Bool {
        !wishedEditions(for: bookId).isEmpty
    }

    /// The Hardcover list-row id for an edition, if it is known. Hidden (pending removal) entries count too.
    func listBookId(kind: EditionListKind, bookId: Int, editionId: Int) -> Int? {
        let entries = kind == .owned ? ownedEditionsByBook[bookId] : wishedEditionsByBook[bookId]
        return entries?.first { $0.editionId == editionId }?.listBookId
    }

    /// Every visible owned edition, as keys. Used by the migration planner.
    func ownedEditionKeys() -> Set<EditionKey> {
        Set(ownedEditionsByBook.values.flatMap { $0 }
            .filter { !$0.pendingRemoval }
            .map { EditionKey(bookId: $0.bookId, editionId: $0.editionId) })
    }

    /// Every visible wishlisted edition, as keys. Used by the migration planner.
    func wishedEditionKeys() -> Set<EditionKey> {
        Set(wishedEditionsByBook.values.flatMap { $0 }
            .filter { !$0.pendingRemoval }
            .map { EditionKey(bookId: $0.bookId, editionId: $0.editionId) })
    }

    /// Every volume Hardcover lists for a series, with the user's own book where they have one.
    /// Reads from the server, so it throws when offline.
    func seriesCatalogue(seriesId: Int) async throws -> [SeriesVolume] {
        guard let service = hardcoverService else { return [] }
        let volumes = try await service.getSeriesVolumes(seriesId: seriesId, limit: 200)
        return volumes.compactMap { volume in
            guard let hcBook = volume.book else { return nil }
            return SeriesVolume(book: anyBook(withID: hcBook.id) ?? Book(from: hcBook), position: volume.position)
        }
    }

    /// Library books filtered by segment and format. Owned and wishlist books are included even without a user_book.
    func filteredBooks(ownership: OwnershipType, format: BookFormat?) -> [Book] {
        let entries: [Int: [EditionListEntry]]
        switch ownership {
        case .owned: entries = ownedEditionsByBook
        case .want: entries = wishedEditionsByBook
        }
        let matchingIds = Set(entries.compactMap { bookId, rows -> Int? in
            let visible = rows.filter { !$0.pendingRemoval }
            let matches = format.map { f in visible.contains { $0.format == f } } ?? !visible.isEmpty
            return matches ? bookId : nil
        })
        // Library order first, then list-only books by title.
        let listOnly = listOnlyBooks.values
            .filter { book(withID: $0.id) == nil }
            .sorted { $0.title < $1.title }
        return (books + listOnly).filter { matchingIds.contains($0.id) }
    }

    /// Every book, including books that exist only through an owned or wishlisted edition.
    /// With a format, a book matches when its selected edition or any owned or wished edition has that format.
    func allBooks(format: BookFormat?) -> [Book] {
        let listOnly = listOnlyBooks.values
            .filter { book(withID: $0.id) == nil }
            .sorted { $0.title < $1.title }
        let all = books + listOnly
        guard let format else { return all }
        return all.filter { book in
            book.format == format
                || ownedEditions(for: book.id).contains { $0.format == format }
                || wishedEditions(for: book.id).contains { $0.format == format }
        }
    }

    // MARK: - Ownership and wishlist changes

    /// Marks an edition owned or not. Queues the change, so it works offline.
    /// Pass `book` when the book may not be in the library, so it can be shown.
    func setEditionOwned(_ edition: EditionListEntry, owned: Bool, book: Book? = nil) {
        setEdition(edition, kind: .owned, present: owned, book: book)
    }

    /// Adds or removes a specific edition from the private wishlist.
    func setEditionWanted(_ edition: EditionListEntry, wanted: Bool, book: Book? = nil) {
        setEdition(edition, kind: .wish, present: wanted, book: book)
    }

    private func setEdition(_ edition: EditionListEntry, kind: EditionListKind, present: Bool, book: Book?) {
        let bookId = edition.bookId
        let editionId = edition.editionId
        let isVisible = kind == .owned
            ? isEditionOwned(bookId: bookId, editionId: editionId)
            : isEditionWanted(bookId: bookId, editionId: editionId)
        guard isVisible != present else { return }

        let addType = kind == .owned ? "mark_edition_owned" : "insert_wish_edition"
        let existing = (kind == .owned ? ownedEditionsByBook[bookId] : wishedEditionsByBook[bookId])?
            .first { $0.editionId == editionId }

        if present {
            if let book, anyBook(withID: bookId) == nil {
                listOnlyBooks[bookId] = book
            }
            if let existing, existing.pendingRemoval {
                // A removal is queued. If it has not started, cancel it. Otherwise queue the add behind it.
                let cancelled = MutationQueue.shared.cancelPending(type: "delete_list_book") { payload in
                    payload.listKind == kind.rawValue && payload.bookId == bookId && payload.editionId == editionId
                }
                if cancelled > 0 {
                    setEntries(kind: kind, bookId: bookId) { rows in
                        for index in rows.indices where rows[index].editionId == editionId {
                            rows[index].pendingRemoval = false
                        }
                    }
                    SyncManager.shared.refreshStateFromQueue()
                    return
                }
                setEntries(kind: kind, bookId: bookId) { rows in
                    rows.removeAll { $0.editionId == editionId }
                }
            }
            var entry = edition
            entry.listBookId = nil
            entry.pendingRemoval = false
            setEntries(kind: kind, bookId: bookId) { rows in
                rows.append(entry)
            }
            if kind == .owned {
                SyncManager.shared.enqueueMarkEditionOwned(bookId: bookId, editionId: editionId)
            } else {
                SyncManager.shared.enqueueWishEdition(bookId: bookId, editionId: editionId)
            }
        } else {
            guard let existing else { return }
            if existing.listBookId == nil {
                // The add has not synced. Cancel it, or queue the removal behind it if it is already running.
                let cancelled = MutationQueue.shared.cancelPending(type: addType) { payload in
                    payload.bookId == bookId && payload.editionId == editionId
                }
                if cancelled > 0 {
                    setEntries(kind: kind, bookId: bookId) { rows in
                        rows.removeAll { $0.editionId == editionId }
                    }
                    SyncManager.shared.refreshStateFromQueue()
                    return
                }
            }
            setEntries(kind: kind, bookId: bookId) { rows in
                for index in rows.indices where rows[index].editionId == editionId {
                    rows[index].pendingRemoval = true
                }
            }
            SyncManager.shared.enqueueDeleteListRow(
                kind: kind,
                bookId: bookId,
                editionId: editionId,
                listBookId: existing.listBookId
            )
        }
    }

    private func setEntries(kind: EditionListKind, bookId: Int, _ change: (inout [EditionListEntry]) -> Void) {
        var rows = (kind == .owned ? ownedEditionsByBook[bookId] : wishedEditionsByBook[bookId]) ?? []
        change(&rows)
        if kind == .owned {
            ownedEditionsByBook[bookId] = rows.isEmpty ? nil : rows
        } else {
            wishedEditionsByBook[bookId] = rows.isEmpty ? nil : rows
        }
    }

    // MARK: - Write-back from the queue

    /// Stores the server id of a new user_book, so queued dependents can resolve it.
    func applyUserBookInserted(bookId: Int, userBook: HardcoverUserBook) {
        let synced = Book(from: userBook)
        if let index = books.firstIndex(where: { $0.id == bookId }) {
            books[index] = books[index].merged(with: synced)
        } else {
            books.insert(synced, at: 0)
        }
        listOnlyBooks.removeValue(forKey: bookId)
        if let current = book(withID: bookId) {
            upsertCachedBooks([current])
        }
    }

    /// Stores the id of a read that was just inserted. Finished reads leave no open read.
    func applyReadInserted(bookId: Int, readId: Int, isOpen: Bool) {
        optimisticallyOpenedReads.remove(bookId)
        guard isOpen else { return }
        setBook(bookId) { $0 = $0.with(openReadId: .some(readId)) }
    }

    /// Called after a read is deleted on the server. Clears the open-read id when it was the deleted read.
    func applyReadDeleted(bookId: Int, readId: Int) {
        guard openReadId(for: bookId) == readId else { return }
        applyOpenReadClosed(bookId: bookId)
    }

    /// Clears the open read after it is finished on the server.
    func applyOpenReadClosed(bookId: Int) {
        optimisticallyClosedReads.remove(bookId)
        setBook(bookId) { $0 = $0.with(openReadId: .some(nil)) }
    }

    /// Stores the list-row id of an edition that was just added to the Owned list or the wishlist.
    func applyEditionListRowAdded(kind: EditionListKind, bookId: Int, editionId: Int, listBookId: Int) {
        setEntries(kind: kind, bookId: bookId) { rows in
            for index in rows.indices where rows[index].editionId == editionId {
                rows[index].listBookId = listBookId
            }
        }
    }

    /// Removes an edition row after its removal has synced.
    func applyListRowRemoved(kind: EditionListKind, bookId: Int, editionId: Int) {
        setEntries(kind: kind, bookId: bookId) { rows in
            rows.removeAll { $0.editionId == editionId }
        }
    }

    // MARK: - Optimistic book updates

    func upsertBook(_ book: Book) {
        if let index = books.firstIndex(where: { $0.id == book.id }) {
            books[index] = books[index].merged(with: book)
        } else if book.userBookId != nil || book.statusId != nil {
            books.insert(book, at: 0)
        } else {
            return
        }
        if let current = self.book(withID: book.id) {
            upsertCachedBooks([current])
        }
    }

    func addBookOptimistically(_ book: Book) {
        guard !books.contains(where: { $0.id == book.id }) else { return }
        books.insert(book, at: 0)
    }

    func removeBookOptimistically(id: Int) {
        books.removeAll { $0.id == id }
        optimisticallyOpenedReads.remove(id)
        optimisticallyClosedReads.remove(id)
    }

    func updateBookStatusOptimistically(bookId: Int, statusId: Int) {
        setBook(bookId) { $0 = $0.with(statusId: statusId) }
    }

    func updateBookProgressOptimistically(bookId: Int, currentProgress: Int? = nil, progressPercent: Double? = nil, progressSeconds: Int? = nil) {
        setBook(bookId) {
            $0 = $0.with(
                currentProgress: .some(currentProgress),
                progressPercent: .some(progressPercent),
                progressSeconds: .some(progressSeconds)
            )
        }
    }

    func updateBookEditionOptimistically(bookId: Int, coverURL: String? = nil, editionId: Int, editionPageCount: Int?, editionFormat: String? = nil) {
        setBook(bookId) {
            $0 = $0.with(
                coverURL: coverURL,
                editionId: editionId,
                editionPageCount: editionPageCount,
                editionFormat: .some(editionFormat)
            )
        }
    }

    func updateBookRatingOptimistically(bookId: Int, rating: Double) {
        setBook(bookId) { $0 = $0.with(rating: rating) }
    }

    /// Marks a read as started locally, before the queue runs.
    func markReadOpenedLocally(bookId: Int) {
        optimisticallyOpenedReads.insert(bookId)
        optimisticallyClosedReads.remove(bookId)
    }

    /// Marks a read as finished locally, before the queue runs.
    func markReadClosedLocally(bookId: Int) {
        optimisticallyClosedReads.insert(bookId)
        optimisticallyOpenedReads.remove(bookId)
    }

    private func setBook(_ bookId: Int, _ change: (inout Book) -> Void) {
        guard let index = books.firstIndex(where: { $0.id == bookId }) else { return }
        var updated = books[index]
        change(&updated)
        books[index] = updated
        upsertCachedBooks([updated])
    }

    // MARK: - Cache

    private func upsertCachedBooks(_ booksToCache: [Book]) {
        guard let context = modelContext else { return }
        let existing = (try? context.fetch(FetchDescriptor<CachedBook>())) ?? []
        var byId: [Int: CachedBook] = [:]
        for cached in existing where byId[cached.hardcoverID] == nil {
            byId[cached.hardcoverID] = cached
        }
        for book in booksToCache {
            if let cached = byId[book.id] {
                Self.copy(book, into: cached)
            } else {
                let cached = CachedBook(hardcoverID: book.id, title: book.title)
                Self.copy(book, into: cached)
                context.insert(cached)
                byId[book.id] = cached
            }
        }
        try? context.save()
    }

    private func cacheAll() {
        guard let context = modelContext else { return }

        // Library books: upsert, then remove rows that are gone from the library.
        upsertCachedBooks(books)
        let libraryIds = Set(books.map(\.id))
        for cached in (try? context.fetch(FetchDescriptor<CachedBook>())) ?? [] where !libraryIds.contains(cached.hardcoverID) {
            context.delete(cached)
        }

        // Edition lists: upsert by unique key, then remove stale rows.
        let owned = ownedEditionsByBook.values.flatMap { $0 }
        let wished = wishedEditionsByBook.values.flatMap { $0 }
        let keep = Set(
            owned.map { CachedListEdition.key(kind: "owned", bookId: $0.bookId, editionId: $0.editionId) }
            + wished.map { CachedListEdition.key(kind: "wish", bookId: $0.bookId, editionId: $0.editionId) }
        )
        var existing: [String: CachedListEdition] = [:]
        for row in (try? context.fetch(FetchDescriptor<CachedListEdition>())) ?? [] where existing[row.key] == nil {
            existing[row.key] = row
        }
        for (kind, entries) in [("owned", owned), ("wish", wished)] {
            for entry in entries {
                let key = CachedListEdition.key(kind: kind, bookId: entry.bookId, editionId: entry.editionId)
                if let row = existing[key] {
                    row.listBookId = entry.listBookId
                    row.format = entry.format?.rawValue
                    row.editionFormat = entry.editionFormat
                    row.pageCount = entry.pageCount
                    row.audioSeconds = entry.audioSeconds
                    row.publisher = entry.publisher
                    row.releaseYear = entry.releaseYear
                    row.coverURL = entry.coverURL
                    row.lastSynced = .now
                } else {
                    let row = CachedListEdition(kind: kind, entry: entry)
                    context.insert(row)
                    existing[key] = row
                }
            }
        }
        for (key, row) in existing where !keep.contains(key) {
            context.delete(row)
        }
        try? context.save()
    }

    /// Loads the cached library when nothing is in memory yet. App Intents use this, so they work offline.
    func loadCachedLibraryIfNeeded() {
        guard books.isEmpty else { return }
        loadFromCache()
    }

    private func loadFromCache() {
        guard let context = modelContext else { return }
        let bookDescriptor = FetchDescriptor<CachedBook>(
            sortBy: [SortDescriptor(\.lastSynced, order: .reverse)]
        )
        if let cached = try? context.fetch(bookDescriptor) {
            books = cached.map { Book(from: $0) }
        }
        if let rows = try? context.fetch(FetchDescriptor<CachedListEdition>()) {
            var owned: [Int: [EditionListEntry]] = [:]
            var wished: [Int: [EditionListEntry]] = [:]
            for row in rows {
                if row.kind == "owned" {
                    owned[row.bookId, default: []].append(row.entry)
                } else {
                    wished[row.bookId, default: []].append(row.entry)
                }
            }
            ownedEditionsByBook = owned
            wishedEditionsByBook = wished
        }
    }

    private static func copy(_ book: Book, into cached: CachedBook) {
        cached.title = book.title
        cached.authorNames = book.authorNames
        cached.coverURL = book.coverURL
        cached.isbn13 = book.isbn13
        cached.pageCount = book.pageCount
        cached.slug = book.slug
        cached.seriesID = book.seriesID
        cached.seriesName = book.seriesName
        cached.seriesPosition = book.seriesPosition
        cached.hardcoverStatusId = book.statusId
        cached.rating = book.rating
        cached.userBookId = book.userBookId
        cached.editionId = book.editionId
        cached.currentProgress = book.currentProgress
        cached.progressPercent = book.progressPercent
        cached.progressSeconds = book.progressSeconds
        cached.editionPageCount = book.editionPageCount
        cached.editionFormat = book.editionFormat
        cached.editionAudioSeconds = book.editionAudioSeconds
        cached.openReadId = book.openReadId
        cached.lastSynced = .now
    }
}
