import Foundation
import os
import SwiftData

/// Which native Hardcover list an edition lives in.
enum EditionListKind: String, Sendable, Hashable, Codable {
    /// The user's "Owned" list (editions the user has).
    case owned
    /// The private "Dustjacket Wishlist" (specific editions the user wants).
    case wish

    var other: EditionListKind { self == .owned ? .wish : .owned }
}

/// An edition in one of the two lists, named by kind and edition (the book is implied by the caller).
struct ListRowRef: Hashable, Sendable {
    let kind: EditionListKind
    let editionId: Int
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
    /// When a full load last succeeded in this session.
    private(set) var lastSuccessfulLoad: Date?

    /// Open reads that were started or finished locally and are not yet on the server.
    /// They let the lifecycle plan the next step before the queue has run.
    private var optimisticallyOpenedReads: Set<Int> = []
    private var optimisticallyClosedReads: Set<Int> = []
    /// user_book ids returned by inserts in this session, by book id. A delete queued while the insert
    /// was in flight resolves its id here even after the book left `books`.
    private var insertedUserBookIds: [Int: Int] = [:]

    /// The load in flight. Callers that ask for a load while one runs wait for it, then get a fresh one.
    private var loadTask: Task<Bool, Never>?
    private var reloadRequested = false
    /// Bumped at sign-out, so a load from the old session cannot publish its results.
    private var generation = 0
    /// Bumped whenever the queue writes server ids back. A snapshot fetched before a write-back is stale.
    private var writeBackStamp = 0

    /// Hardcover's reads can lag its writes by a few seconds (observed live on 2026-10-10, docs/LIVE_RESULTS.md).
    /// For this long after a write syncs, a reload keeps the local result instead of the possibly stale server copy.
    static let settleWindow: TimeInterval = 60
    /// Books with a user_book write that synced recently, by when.
    private var recentlySynced: [Int: Date] = [:]
    /// user_book ids, read ids and list-row ids this session deleted recently. Hardcover's reads can still
    /// return them for a few seconds, so reloads and the queue's server checks must not adopt them.
    private var recentlyDeletedUserBookIds: [Int: Date] = [:]
    private var recentlyDeletedReadIds: [Int: Date] = [:]
    /// Open reads Hardcover finished moments ago (the book became Read). A lagging read can still list them as
    /// open, so a re-read must not adopt one as its new read.
    private var recentlyClosedReadIds: [Int: Date] = [:]
    private var recentlyRemovedListRowIds: [Int: Date] = [:]
    /// How long synced detail writes are kept for the detail screen (see `SyncedDetailWrite`).
    static let detailWriteRetention: TimeInterval = 600
    /// Notes, visibility, review and read-history writes that synced, by book id, oldest first.
    private var syncedDetailWrites: [Int: [SyncedDetailWrite]] = [:]
    /// Edition-list rows added or removed recently, by `listChangeKey`.
    private var recentListAdds: [String: Date] = [:]
    private var recentListRemovals: [String: Date] = [:]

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
        lastSuccessfulLoad = nil
        optimisticallyOpenedReads = []
        optimisticallyClosedReads = []
        insertedUserBookIds = [:]
        recentlySynced = [:]
        recentlyDeletedUserBookIds = [:]
        recentlyDeletedReadIds = [:]
        recentlyClosedReadIds = [:]
        recentlyRemovedListRowIds = [:]
        syncedDetailWrites = [:]
        recentListAdds = [:]
        recentListRemovals = [:]
        generation += 1
        loadTask = nil
        reloadRequested = false

        if clearConfiguration {
            hardcoverService = nil
            modelContext = nil
        }
    }

    // MARK: - Full load

    /// Loads the whole library and both edition lists.
    ///
    /// Every full load costs Hardcover rate-limit tokens (a 10-token burst, 5,000 a day), so screens that only
    /// need *a* library do not start a second load:
    /// - `refresh: false` (a screen appearing): joins a load in flight, and does nothing once the library has
    ///   loaded in this session.
    /// - `refresh: true` (pull to refresh): joins a load in flight instead of queueing another one behind it,
    ///   and is debounced to one load every 2 seconds.
    func fetchLibrary(refresh: Bool = false, now: Date = .now) async {
        if let running = loadTask {
            _ = await running.value
            return
        }
        if !refresh {
            guard lastSuccessfulLoad == nil else { return }
        } else if now.timeIntervalSince(lastRefreshTime) < 2.0 {
            return
        }
        await performFullLoad()
    }

    /// Minimum time between automatic reloads when the app returns to the foreground.
    static let foregroundRefreshInterval: TimeInterval = 300

    /// Reloads when the app comes back to the foreground, at most once per `foregroundRefreshInterval`
    /// since the last successful load. Pull to refresh is the way to force a load sooner.
    func refreshOnForeground(now: Date = .now) async {
        if let lastSuccessfulLoad, now.timeIntervalSince(lastSuccessfulLoad) < Self.foregroundRefreshInterval {
            return
        }
        await fetchLibrary(refresh: true, now: now)
    }

    /// Full reload with no debounce. Used after a migration or a queue drain. If a load is already
    /// running, this waits for it and then loads again, so the result is never older than the call.
    /// Returns true when the library was loaded from Hardcover.
    @discardableResult
    func refreshAll() async -> Bool {
        await performFullLoad()
    }

    @discardableResult
    private func performFullLoad() async -> Bool {
        if let running = loadTask {
            reloadRequested = true
            return await running.value
        }
        guard hardcoverService != nil else { return false }
        let currentGeneration = generation
        let task = Task { await self.loadLoop(generation: currentGeneration) }
        loadTask = task
        let result = await task.value
        if currentGeneration == generation {
            loadTask = nil
        }
        return result
    }

    private func loadLoop(generation currentGeneration: Int) async -> Bool {
        isLoading = true
        defer {
            if currentGeneration == generation { isLoading = false }
        }
        var succeeded = false
        var passes = 0
        repeat {
            reloadRequested = false
            passes += 1
            succeeded = await loadOnce(generation: currentGeneration)
            // Bounded, so a queue that keeps writing cannot keep the loader busy forever.
        } while reloadRequested && passes < 4 && currentGeneration == generation
        return succeeded
    }

    private func loadOnce(generation currentGeneration: Int) async -> Bool {
        guard let service = hardcoverService else { return false }
        errorMessage = nil
        lastRefreshTime = .now
        let stampAtStart = writeBackStamp

        do {
            // One combined request for the first page of all three (one rate-limit token), then paging only
            // where a list filled its first page.
            let snapshot = try await service.fetchLibrarySnapshot(pageSize: HardcoverPagination.defaultPageSize)
            let userBooks = snapshot.userBooks
            let ownedRows = snapshot.ownedRows
            let wishRows = snapshot.wishRows
            // Signed out meanwhile: these rows belong to the previous account.
            guard currentGeneration == generation else { return false }
            // The queue wrote ids back while this snapshot was being fetched, so it may predate them.
            // Fetch again rather than overwrite the newer local state.
            guard stampAtStart == writeBackStamp else {
                reloadRequested = true
                return false
            }

            applyServerState(
                userBooks: userBooks,
                ownedRows: ownedRows,
                wishRows: wishRows
            )
            cacheAll()
            lastSuccessfulLoad = .now
            return true
        } catch {
            guard currentGeneration == generation else { return false }
            let isCancelled = (error as NSError).code == NSURLErrorCancelled || error is CancellationError
            guard !isCancelled else { return false }
            Logger.library.error("Library load failed: \(String(describing: error), privacy: .private)")
            errorMessage = error.localizedDescription
            loadCachedLibraryIfNeeded()
            return false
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
        // Everything here is keyed by book id (`Book.id`), never by the user_book id.
        let queue = MutationQueue.shared
        pruneSettledChanges()
        // Writes that synced moments ago may not show in this snapshot yet, so they count as pending.
        let settling = Set(recentlySynced.keys)
        let localById = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pendingStatus = queue.pendingBookIds(ofTypes: ["insert_user_book", "update_user_book"]).union(settling)
        let pendingEdition = Set(
            (queue.pendingBookIds(ofTypes: ["update_user_book"])).filter { bookId in
                queue.pendingPayloads(type: "update_user_book", bookId: bookId).contains { $0.editionId != nil }
            }
        ).union(settling)
        // Read writes, and status changes that make Hardcover open or finish a read.
        let pendingReads = queue.bookIdsWithPendingReadWrites().union(settling)
        // A book being removed stays hidden while its delete is queued, unless it was added again after.
        let pendingDeletes = queue.bookIdsPendingRemoval()
        var seenBookIds = Set<Int>()
        let serverBooks = userBooks.compactMap { server -> Book? in
            let bookId = server.book.id
            // Offset paging can return a row twice when rows are added between pages. A user_book deleted
            // moments ago can still be in the snapshot; a re-added copy of the book has a new id and is kept.
            guard seenBookIds.insert(bookId).inserted, !pendingDeletes.contains(bookId),
                  !wasRecentlyDeleted(userBookId: server.id) else { return nil }
            guard let local = localById[bookId] else { return Book(from: server) }
            var merged = Book(from: server)
            if pendingStatus.contains(bookId) {
                merged = merged.with(statusId: .some(local.statusId), rating: .some(local.rating))
            }
            if pendingEdition.contains(bookId) {
                merged = merged.with(
                    coverURL: .some(local.coverURL),
                    editionId: .some(local.editionId),
                    editionPageCount: .some(local.editionPageCount),
                    editionFormat: .some(local.editionFormat),
                    editionAudioSeconds: .some(local.editionAudioSeconds)
                )
            }
            if pendingReads.contains(bookId) {
                merged = merged.with(
                    currentProgress: .some(local.currentProgress),
                    progressPercent: .some(local.progressPercent),
                    progressSeconds: .some(local.progressSeconds),
                    openReadId: .some(local.openReadId),
                    lastReadAt: .some(local.lastReadAt)
                )
            }
            return merged
        }
        let serverIds = Set(serverBooks.map(\.id))
        // Queued adds, and adds that synced moments ago but are not in this snapshot yet.
        let queuedAdds = queue.pendingUserBookIds().union(settling)
        let localOnly = books.filter { !serverIds.contains($0.id) && queuedAdds.contains($0.id) && !pendingDeletes.contains($0.id) }
        books = serverBooks + localOnly

        // Read state comes from the server where nothing is queued for the book and no write settles.
        for book in books where !pendingReads.contains(book.id) {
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
            // Removed moments ago: this snapshot may predate the removal.
            if recentListRemovals[Self.listChangeKey(kind, entry.bookId, entry.editionId)] != nil { continue }
            // A row removed moments ago, while the edition was added again as a new row.
            if let rowId = entry.listBookId, wasRecentlyRemoved(listBookId: rowId) { continue }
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
            for entry in entries where !serverKeys.contains(entry.id) {
                if entry.listBookId == nil {
                    let queued = MutationQueue.shared.hasPending(type: addType) { payload in
                        payload.bookId == entry.bookId && payload.editionId == entry.editionId
                    }
                    if queued {
                        result[entry.bookId, default: []].append(entry)
                    }
                } else if recentListAdds[Self.listChangeKey(kind, entry.bookId, entry.editionId)] != nil {
                    // Added moments ago and not in this snapshot yet.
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

    /// The user_book id from the library, or from an insert that synced in this session. Used by the queue,
    /// so a write still finds its id after the book was removed locally.
    /// Ids deleted moments ago are never returned, so a re-add does not write to the removed entry.
    func knownUserBookId(for bookId: Int) -> Int? {
        if let id = userBookId(for: bookId), !wasRecentlyDeleted(userBookId: id) { return id }
        if let id = insertedUserBookIds[bookId], !wasRecentlyDeleted(userBookId: id) { return id }
        return nil
    }

    func openReadId(for bookId: Int) -> Int? {
        book(withID: bookId)?.openReadId
    }

    /// True when an unfinished read exists, or one was started locally and has not synced.
    /// Queued read writes are consulted first, so the answer survives a relaunch before the queue runs.
    func hasOpenRead(bookId: Int) -> Bool {
        if let queued = MutationQueue.shared.queuedOpenReadState(bookId: bookId, serverOpenReadId: openReadId(for: bookId)) {
            return queued
        }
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

    /// Book and format pairs for every visible owned edition with a known format. Used by the migration planner.
    func ownedFormatKeys() -> Set<BookFormatKey> {
        Set(ownedEditionsByBook.values.flatMap { $0 }
            .filter { !$0.pendingRemoval }
            .compactMap { entry in entry.format.map { BookFormatKey(bookId: entry.bookId, format: $0) } })
    }

    /// Book and format pairs for every visible wishlisted edition with a known format.
    func wishedFormatKeys() -> Set<BookFormatKey> {
        Set(wishedEditionsByBook.values.flatMap { $0 }
            .filter { !$0.pendingRemoval }
            .compactMap { entry in entry.format.map { BookFormatKey(bookId: entry.bookId, format: $0) } })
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

    /// Adds or removes an edition in either list. A removal with `after` completes a move: it is queued behind
    /// that add and waits while the add has failed (see `MutationPayload.afterListKind`).
    func setEdition(
        _ edition: EditionListEntry,
        kind: EditionListKind,
        present: Bool,
        book: Book? = nil,
        after: ListRowRef? = nil
    ) {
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
                upsertCachedBooks([book])
            }
            if let existing, existing.pendingRemoval {
                // A removal is queued. If it has not started, cancel it. Otherwise queue the add behind it.
                let cancelled = MutationQueue.shared.cancelPending(type: "delete_list_book", onlyUnsent: true) { payload in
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
            if entry.dateAdded == nil { entry.dateAdded = HomeShelves.timestamp(.now) }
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
                // The add has not synced. Cancel it, or queue the removal behind it if it may have been sent.
                let cancelled = MutationQueue.shared.cancelPending(type: addType, onlyUnsent: true) { payload in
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
                listBookId: existing.listBookId,
                after: after
            )
        }
    }

    private func setEntries(kind: EditionListKind, bookId: Int, _ change: (inout [EditionListEntry]) -> Void) {
        let before = (kind == .owned ? ownedEditionsByBook[bookId] : wishedEditionsByBook[bookId]) ?? []
        var rows = before
        change(&rows)
        if kind == .owned {
            ownedEditionsByBook[bookId] = rows.isEmpty ? nil : rows
        } else {
            wishedEditionsByBook[bookId] = rows.isEmpty ? nil : rows
        }
        // Persisted at once, so an edition added or removed offline still shows after a relaunch offline.
        cacheEditions(kind: kind, from: before, to: rows)
    }

    // MARK: - Write-back from the queue

    private static func listChangeKey(_ kind: EditionListKind, _ bookId: Int, _ editionId: Int) -> String {
        "\(kind.rawValue)-\(bookId)-\(editionId)"
    }

    /// Called by the queue after a write for this book's library entry synced.
    func noteUserBookWriteSynced(bookId: Int) {
        recentlySynced[bookId] = .now
    }

    /// True when this session deleted the user_book moments ago. Hardcover's reads may still return it.
    func wasRecentlyDeleted(userBookId: Int, now: Date = .now) -> Bool {
        recentlyDeletedUserBookIds[userBookId].map { now.timeIntervalSince($0) < Self.settleWindow } ?? false
    }

    /// True when this session deleted the read moments ago.
    func wasRecentlyDeleted(readId: Int, now: Date = .now) -> Bool {
        recentlyDeletedReadIds[readId].map { now.timeIntervalSince($0) < Self.settleWindow } ?? false
    }

    /// False for a read this session deleted or saw finished moments ago. Hardcover's reads may still list it
    /// as open, so the queue never adopts it as the open read.
    func isUsableOpenRead(_ readId: Int, now: Date = .now) -> Bool {
        if wasRecentlyDeleted(readId: readId, now: now) { return false }
        return !(recentlyClosedReadIds[readId].map { now.timeIntervalSince($0) < Self.settleWindow } ?? false)
    }

    /// True when this session removed the Owned-list or wishlist row moments ago.
    func wasRecentlyRemoved(listBookId: Int, now: Date = .now) -> Bool {
        recentlyRemovedListRowIds[listBookId].map { now.timeIntervalSince($0) < Self.settleWindow } ?? false
    }

    /// A notes, visibility, review or read-history write that reached Hardcover. The detail screen applies
    /// these to its copy, so a write that synced is not lost when the queue row goes away, and a reload
    /// inside the settle window does not bring back Hardcover's older copy.
    struct SyncedDetailWrite {
        let type: String
        /// For a past read, `readId` holds the id Hardcover gave the new read.
        let payload: MutationPayload
        let syncedAt: Date
    }

    func noteDetailWriteSynced(type: String, payload: MutationPayload, now: Date = .now) {
        guard let bookId = payload.bookId else { return }
        syncedDetailWrites[bookId, default: []].append(SyncedDetailWrite(type: type, payload: payload, syncedAt: now))
        let retention = Self.detailWriteRetention
        syncedDetailWrites = syncedDetailWrites
            .mapValues { $0.filter { now.timeIntervalSince($0.syncedAt) < retention } }
            .filter { !$0.value.isEmpty }
    }

    /// Detail writes for a book that synced at or after `since`, oldest first.
    func syncedDetailWrites(bookId: Int, since: Date) -> [SyncedDetailWrite] {
        (syncedDetailWrites[bookId] ?? []).filter { $0.syncedAt >= since }
    }

    private func pruneSettledChanges(now: Date = .now) {
        let window = Self.settleWindow
        recentlySynced = recentlySynced.filter { now.timeIntervalSince($0.value) < window }
        recentlyDeletedUserBookIds = recentlyDeletedUserBookIds.filter { now.timeIntervalSince($0.value) < window }
        recentlyDeletedReadIds = recentlyDeletedReadIds.filter { now.timeIntervalSince($0.value) < window }
        recentlyClosedReadIds = recentlyClosedReadIds.filter { now.timeIntervalSince($0.value) < window }
        recentlyRemovedListRowIds = recentlyRemovedListRowIds.filter { now.timeIntervalSince($0.value) < window }
        recentListAdds = recentListAdds.filter { now.timeIntervalSince($0.value) < window }
        recentListRemovals = recentListRemovals.filter { now.timeIntervalSince($0.value) < window }
    }

    /// Stores the server id of a new user_book, so queued dependents can resolve it.
    func applyUserBookInserted(bookId: Int, userBook: HardcoverUserBook) {
        writeBackStamp += 1
        insertedUserBookIds[bookId] = userBook.id
        // The user removed the book while its insert was in flight (a delete is queued after it). Keep the
        // id for the queued delete, but do not bring the book back.
        if MutationQueue.shared.bookIdsPendingRemoval().contains(bookId) {
            return
        }
        let synced = Book(from: userBook)
        if let index = books.firstIndex(where: { $0.id == bookId }) {
            books[index] = keepingNewerEdits(books[index], over: synced)
        } else {
            books.insert(synced, at: 0)
        }
        listOnlyBooks.removeValue(forKey: bookId)
        if let current = book(withID: bookId) {
            upsertCachedBooks([current])
        }
    }

    /// Called after a library entry was deleted on the server.
    func applyUserBookDeleted(bookId: Int, userBookId: Int) {
        writeBackStamp += 1
        insertedUserBookIds.removeValue(forKey: bookId)
        recentlySynced.removeValue(forKey: bookId)
        recentlyDeletedUserBookIds[userBookId] = .now
        syncedDetailWrites.removeValue(forKey: bookId)
        // Re-added since the delete was queued: keep the new local entry.
        guard !MutationQueue.shared.hasPending(type: "insert_user_book", matching: { $0.bookId == bookId }) else { return }
        books.removeAll { $0.id == bookId }
    }

    /// Stores the id of the open read: the one Hardcover opened when the book became Currently Reading, or
    /// one the queue opened. Queued progress updates target it.
    func applyOpenReadAdopted(bookId: Int, readId: Int) {
        writeBackStamp += 1
        optimisticallyOpenedReads.remove(bookId)
        setBook(bookId) { $0 = $0.with(openReadId: .some(readId)) }
    }

    /// Called after a read is deleted on the server. Clears the open-read id when it was the deleted read.
    func applyReadDeleted(bookId: Int, readId: Int) {
        recentlyDeletedReadIds[readId] = .now
        guard openReadId(for: bookId) == readId else { return }
        applyOpenReadClosed(bookId: bookId)
    }

    /// Called after a read was edited from read history. Finishing the open read closes it, and clearing
    /// a read's finish date makes it the open read.
    func applyReadEdited(bookId: Int, readId: Int, finished: Bool, reopened: Bool) {
        if reopened {
            writeBackStamp += 1
            setBook(bookId) { $0 = $0.with(openReadId: .some(readId)) }
        } else if finished, openReadId(for: bookId) == readId {
            applyOpenReadClosed(bookId: bookId)
        }
    }

    /// Clears the open read after it is finished on the server.
    func applyOpenReadClosed(bookId: Int) {
        writeBackStamp += 1
        if let readId = openReadId(for: bookId) {
            recentlyClosedReadIds[readId] = .now
        }
        optimisticallyClosedReads.remove(bookId)
        setBook(bookId) { $0 = $0.with(openReadId: .some(nil)) }
    }

    /// Stores the list-row id of an edition that was just added to the Owned list or the wishlist.
    func applyEditionListRowAdded(kind: EditionListKind, bookId: Int, editionId: Int, listBookId: Int) {
        writeBackStamp += 1
        let key = Self.listChangeKey(kind, bookId, editionId)
        recentListAdds[key] = .now
        recentListRemovals.removeValue(forKey: key)
        setEntries(kind: kind, bookId: bookId) { rows in
            for index in rows.indices where rows[index].editionId == editionId {
                rows[index].listBookId = listBookId
            }
        }
    }

    /// Records a list row that was written outside the queue (the `[DJ]` migration). Hardcover's reads can
    /// lag, so the row is kept through the settle window like a queued add.
    func recordDirectListRowAdded(kind: EditionListKind, entry: EditionListEntry) {
        guard let listBookId = entry.listBookId else { return }
        writeBackStamp += 1
        let key = Self.listChangeKey(kind, entry.bookId, entry.editionId)
        recentListAdds[key] = .now
        recentListRemovals.removeValue(forKey: key)
        setEntries(kind: kind, bookId: entry.bookId) { rows in
            if let index = rows.firstIndex(where: { $0.editionId == entry.editionId }) {
                rows[index].listBookId = listBookId
            } else {
                rows.append(entry)
            }
        }
    }

    /// Removes an edition row after its removal has synced. `listBookId` is the removed row, when known.
    func applyListRowRemoved(kind: EditionListKind, bookId: Int, editionId: Int, listBookId: Int? = nil) {
        writeBackStamp += 1
        if let listBookId { recentlyRemovedListRowIds[listBookId] = .now }
        let key = Self.listChangeKey(kind, bookId, editionId)
        recentListRemovals[key] = .now
        recentListAdds.removeValue(forKey: key)
        // The user may have added the edition again while this removal was running. That add is queued
        // behind the removal and its row (no list-row id yet) must stay.
        let addType = kind == .owned ? "mark_edition_owned" : "insert_wish_edition"
        let reAddQueued = MutationQueue.shared.hasPending(type: addType) { payload in
            payload.bookId == bookId && payload.editionId == editionId
        }
        setEntries(kind: kind, bookId: bookId) { rows in
            rows.removeAll { $0.editionId == editionId && !(reAddQueued && $0.listBookId == nil && !$0.pendingRemoval) }
        }
    }

    // MARK: - Optimistic book updates

    func upsertBook(_ book: Book) {
        if let index = books.firstIndex(where: { $0.id == book.id }) {
            books[index] = books[index].merged(with: book)
        } else if book.userBookId != nil || book.statusId != nil {
            // A new library entry: stamped now, so Home's Recently Added shows it before the add syncs.
            var added = book
            if added.addedAt == nil, added.userBookId == nil { added.addedAt = HomeShelves.timestamp(.now) }
            books.insert(added, at: 0)
        } else {
            return
        }
        if let current = self.book(withID: book.id) {
            upsertCachedBooks([current])
        }
    }

    /// Like `upsertBook`, for a copy read from Hardcover, which may be older than a change made here.
    func upsertServerBook(_ server: Book) {
        guard let index = books.firstIndex(where: { $0.id == server.id }) else { return upsertBook(server) }
        books[index] = keepingNewerEdits(books[index], over: server)
        upsertCachedBooks([books[index]])
    }

    /// The server's copy over the local one, except where the user's own change is queued or synced moments ago.
    private func keepingNewerEdits(_ local: Book, over server: Book) -> Book {
        var merged = local.merged(with: server)
        let queue = MutationQueue.shared
        let settling = recentlySynced[local.id].map { Date.now.timeIntervalSince($0) < Self.settleWindow } ?? false
        let edits = queue.pendingPayloads(type: "update_user_book", bookId: local.id)
        if settling || !edits.isEmpty || queue.pendingUserBookIds().contains(local.id) {
            merged = merged.with(statusId: .some(local.statusId ?? merged.statusId))
        }
        if edits.contains(where: { $0.rating != nil }) {
            merged = merged.with(rating: .some(local.rating))
        } else if settling {
            merged = merged.with(rating: .some(local.rating ?? merged.rating))
        }
        if edits.contains(where: { $0.editionId != nil }) {
            merged = merged.with(
                coverURL: .some(local.coverURL),
                editionId: .some(local.editionId),
                editionPageCount: .some(local.editionPageCount),
                editionFormat: .some(local.editionFormat),
                editionAudioSeconds: .some(local.editionAudioSeconds)
            )
        }
        if settling || !queue.pendingBookIds(ofTypes: MutationQueue.readTypes).isDisjoint(with: [local.id]) {
            merged = merged.with(
                currentProgress: .some(local.currentProgress ?? merged.currentProgress),
                progressPercent: .some(local.progressPercent ?? merged.progressPercent),
                progressSeconds: .some(local.progressSeconds ?? merged.progressSeconds)
            )
        }
        return merged
    }

    func addBookOptimistically(_ book: Book) {
        guard !books.contains(where: { $0.id == book.id }) else { return }
        var added = book
        if added.addedAt == nil { added.addedAt = HomeShelves.timestamp(.now) }
        books.insert(added, at: 0)
    }

    func removeBookOptimistically(id: Int) {
        books.removeAll { $0.id == id }
        optimisticallyOpenedReads.remove(id)
        optimisticallyClosedReads.remove(id)
        // The cached row goes too, so the book does not come back from the cache before the delete syncs.
        if let context = modelContext, let row = cachedBookRow(id) {
            context.delete(row)
            try? context.save()
        }
    }

    func updateBookStatusOptimistically(bookId: Int, statusId: Int) {
        setBook(bookId) { $0 = $0.with(statusId: statusId) }
    }

    func updateBookProgressOptimistically(bookId: Int, currentProgress: Int? = nil, progressPercent: Double? = nil, progressSeconds: Int? = nil) {
        setBook(bookId) {
            $0 = $0.with(
                currentProgress: .some(currentProgress),
                progressPercent: .some(progressPercent),
                progressSeconds: .some(progressSeconds),
                lastReadAt: .some(HardcoverDateFormat.string(from: .now))
            )
        }
    }

    /// Switches the reading edition. `editionAudioSeconds` is the new edition's audio length (nil for print),
    /// so percent conversions use the new edition's total.
    func updateBookEditionOptimistically(
        bookId: Int,
        coverURL: String? = nil,
        editionId: Int,
        editionPageCount: Int?,
        editionFormat: String? = nil,
        editionAudioSeconds: Int? = nil
    ) {
        setBook(bookId) {
            $0 = $0.with(
                coverURL: coverURL,
                editionId: editionId,
                editionPageCount: .some(editionPageCount),
                editionFormat: .some(editionFormat),
                editionAudioSeconds: .some(editionAudioSeconds)
            )
        }
    }

    /// Sets the rating. 0 clears it.
    func updateBookRatingOptimistically(bookId: Int, rating: Double) {
        setBook(bookId) { $0 = $0.with(rating: .some(rating > 0 ? rating : nil)) }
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

    /// The user's notes, visibility, review and reads as last loaded or saved on this device, for offline editing.
    struct CachedDetail {
        var privateNotes: String
        var privacySettingId: Int
        var reviewText: String
        var reviewHasSpoilers: Bool
        var reads: [HardcoverUserBookRead] = []
        var cachedAt: Date
    }

    func cachedDetail(bookId: Int) -> CachedDetail? {
        guard let row = cachedBookRow(bookId), let cachedAt = row.detailCachedAt else { return nil }
        let reads = row.readsData.flatMap { try? JSONDecoder().decode([HardcoverUserBookRead].self, from: $0) } ?? []
        return CachedDetail(
            privateNotes: row.privateNotes ?? "",
            privacySettingId: row.privacySettingId ?? 1,
            reviewText: row.reviewText ?? "",
            reviewHasSpoilers: row.reviewHasSpoilers ?? false,
            reads: reads,
            cachedAt: cachedAt
        )
    }

    /// Stores the detail fields after a load, and again whenever the user saves one, so the offline copy is
    /// the user's latest text. Only books in the library have a cache row.
    func storeCachedDetail(
        bookId: Int,
        privateNotes: String,
        privacySettingId: Int,
        reviewText: String,
        reviewHasSpoilers: Bool,
        reads: [HardcoverUserBookRead]
    ) {
        guard let context = modelContext, let row = cachedBookRow(bookId) else { return }
        row.privateNotes = privateNotes
        row.privacySettingId = privacySettingId
        row.reviewText = reviewText
        row.reviewHasSpoilers = reviewHasSpoilers
        row.readsData = try? JSONEncoder().encode(reads)
        row.detailCachedAt = .now
        try? context.save()
    }

    private func cachedBookRow(_ bookId: Int) -> CachedBook? {
        guard let context = modelContext else { return nil }
        let descriptor = FetchDescriptor<CachedBook>(predicate: #Predicate { $0.hardcoverID == bookId })
        return try? context.fetch(descriptor).first
    }

    private func upsertCachedBooks(_ booksToCache: [Book]) {
        guard let context = modelContext else { return }
        // One book is added at a time when adding a shelf, so don't read the whole library for it.
        var saved = FetchDescriptor<CachedBook>()
        if booksToCache.count <= 20 {
            let ids = booksToCache.map(\.id)
            saved.predicate = #Predicate { ids.contains($0.hardcoverID) }
        }
        let existing = (try? context.fetch(saved)) ?? []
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

        // Library books, and books that are only in an edition list: upsert, then remove rows that are gone.
        upsertCachedBooks(books + listOnlyBooks.values)
        let libraryIds = Set(books.map(\.id)).union(listOnlyBooks.keys)
        for cached in (try? context.fetch(FetchDescriptor<CachedBook>())) ?? [] where !libraryIds.contains(cached.hardcoverID) {
            context.delete(cached)
        }
        try? context.save()
        cacheEditionLists()
    }

    /// Saves one change to an edition list. Only the rows that changed are touched, so a change made before the
    /// library has loaded can't remove the other saved copies.
    private func cacheEditions(kind: EditionListKind, from before: [EditionListEntry], to after: [EditionListEntry]) {
        guard let context = modelContext else { return }
        let kindName = kind == .owned ? "owned" : "wish"
        func savedRow(_ entry: EditionListEntry) -> CachedListEdition? {
            let key = CachedListEdition.key(kind: kindName, bookId: entry.bookId, editionId: entry.editionId)
            return try? context.fetch(FetchDescriptor<CachedListEdition>(predicate: #Predicate { $0.key == key })).first
        }
        for entry in after where !before.contains(entry) {
            if let row = savedRow(entry) {
                Self.copy(entry, into: row)
            } else {
                context.insert(CachedListEdition(kind: kindName, entry: entry))
            }
        }
        for entry in before where !after.contains(where: { $0.editionId == entry.editionId }) {
            if let row = savedRow(entry) { context.delete(row) }
        }
        try? context.save()
    }

    private static func copy(_ entry: EditionListEntry, into row: CachedListEdition) {
        row.listBookId = entry.listBookId
        row.format = entry.format?.rawValue
        row.editionFormat = entry.editionFormat
        row.pageCount = entry.pageCount
        row.audioSeconds = entry.audioSeconds
        row.publisher = entry.publisher
        row.releaseYear = entry.releaseYear
        row.coverURL = entry.coverURL
        row.dateAdded = entry.dateAdded
        row.languageName = entry.languageName
        row.isbn13 = entry.isbn13
        row.lastSynced = .now
    }

    /// Writes both edition lists, as held in memory (server rows plus queued changes), to the cache.
    /// Upserts by unique key and removes rows that are gone.
    private func cacheEditionLists() {
        guard let context = modelContext else { return }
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
                    Self.copy(entry, into: row)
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

    /// No books at all: neither in the library, nor only as a copy or on the wishlist.
    var isEmpty: Bool { books.isEmpty && listOnlyBooks.isEmpty }

    /// Shows the library saved on this device when nothing is in memory yet: at launch, before Hardcover answers,
    /// and in App Intents. It isn't a load, so `lastSuccessfulLoad` stays as it was and the real one still runs.
    func loadCachedLibraryIfNeeded() {
        guard books.isEmpty, listOnlyBooks.isEmpty, ownedEditionsByBook.isEmpty, wishedEditionsByBook.isEmpty else { return }
        loadFromCache()
    }

    private func loadFromCache() {
        guard let context = modelContext else { return }
        let bookDescriptor = FetchDescriptor<CachedBook>()
        var listed: [Int: Book] = [:]
        // The cache can be older than the queue (the app quit before a reload). Queued writes win:
        // a book whose removal is queued stays hidden, and list rows follow queued adds and removals.
        let queue = MutationQueue.shared
        let pendingDeletes = queue.bookIdsPendingRemoval()
        if let cached = try? context.fetch(bookDescriptor) {
            let saved = cached.map { Book(from: $0) }
            // Newest first, the order Hardcover returns, so nothing moves when the load finishes.
            books = saved
                .filter { ($0.userBookId != nil || $0.statusId != nil) && !pendingDeletes.contains($0.id) }
                .sorted { ($0.addedAt ?? "", $0.id) > ($1.addedAt ?? "", $1.id) }
            for book in saved where book.userBookId == nil && book.statusId == nil { listed[book.id] = book }
        }
        if let rows = try? context.fetch(FetchDescriptor<CachedListEdition>()) {
            var owned: [Int: [EditionListEntry]] = [:]
            var wished: [Int: [EditionListEntry]] = [:]
            for row in rows {
                let kind: EditionListKind = row.kind == "owned" ? .owned : .wish
                var entry = row.entry
                let bookId = entry.bookId
                let editionId = entry.editionId
                if entry.listBookId == nil {
                    // An add that never synced: keep it only while it is still queued.
                    let addType = kind == .owned ? "mark_edition_owned" : "insert_wish_edition"
                    guard queue.hasPending(type: addType, matching: { $0.bookId == bookId && $0.editionId == editionId }) else { continue }
                }
                entry.pendingRemoval = queue.hasPending(type: "delete_list_book") { payload in
                    payload.listKind == kind.rawValue && payload.bookId == bookId && payload.editionId == editionId
                }
                if kind == .owned {
                    owned[bookId, default: []].append(entry)
                } else {
                    wished[bookId, default: []].append(entry)
                }
            }
            ownedEditionsByBook = owned
            wishedEditionsByBook = wished
            listOnlyBooks = listed.filter { owned[$0.key] != nil || wished[$0.key] != nil }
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
        cached.lastReadAt = book.lastReadAt
        cached.addedAt = book.addedAt
        cached.lastSynced = .now
    }
}
