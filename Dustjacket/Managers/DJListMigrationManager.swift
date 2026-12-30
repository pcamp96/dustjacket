import Foundation

/// One-time migration from the old `[DJ] Owned · Format` and `[DJ] Want · Format` lists to native
/// Hardcover owned editions and the private wishlist.
///
/// Flow: `prepareMigration()` reads the lists and builds a preview with no changes. `runMigration()`
/// makes the changes, but only after the user has seen the preview. `deleteLegacyLists(confirmed:)`
/// removes the old lists, and only after a migration has finished in this session and the user has confirmed.
@MainActor
final class DJListMigrationManager: ObservableObject {
    static let shared = DJListMigrationManager()

    enum Phase: Equatable {
        case idle
        case loading
        case ready
        case running
        case finished
        case failed(String)
    }

    struct Failure: Identifiable, Equatable {
        let id = UUID()
        let description: String
        let message: String
    }

    @Published private(set) var phase: Phase = .idle
    /// `[DJ]` lists found on the account.
    @Published private(set) var legacyLists: [LegacyDJSource] = []
    @Published private(set) var plan = DJListMigrationPlan()
    @Published private(set) var completed = 0
    @Published private(set) var total = 0
    @Published private(set) var failures: [Failure] = []
    @Published private(set) var cleanupFailures: [Failure] = []
    /// Set when the `[DJ]` lists could not be read. Their absence is not proof that there are none.
    @Published private(set) var detectionError: String?
    /// True only after a run with no failures, or a preview that found nothing left to migrate.
    /// Deleting old lists requires it, so a partial migration never loses the only copy of its data.
    @Published private(set) var verified = false
    /// Set when the user accepted that the books in `plan.notMigrated` lose their only record.
    @Published private(set) var unmigratedAcknowledged = false
    /// Shown when the lists changed after the preview, so the deletion stopped.
    @Published private(set) var cleanupNotice: String?

    // MARK: Progress shown while work runs

    /// What the preview, run or cleanup is doing right now ("Checking your [DJ] lists…"). Nil when idle.
    @Published private(set) var statusText: String?
    /// The book the current step is about, shown under the status line.
    @Published private(set) var currentItem: String?
    /// Counted steps of the preview (edition lookups, one per book) and the cleanup (one per list).
    /// The run itself uses `completed` and `total`.
    @Published private(set) var stepCompleted = 0
    @Published private(set) var stepTotal = 0
    /// True while the `[DJ]` lists are being read, so an empty result is not shown as "none found" too early.
    @Published private(set) var isDetecting = false
    /// True while the old lists are being deleted.
    @Published private(set) var isDeleting = false

    /// The lists and books the preview was built from. Deletion is limited to these, so a book added
    /// to an old list after the preview (for example, from another device) is never deleted unmigrated.
    private var plannedSources: [Int: Set<Int>] = [:]
    /// Edition formats seen in the preview, used to show migrated rows before Hardcover's reads catch up.
    private var plannedFormats: [EditionKey: BookFormat] = [:]
    /// Bumped by `reset()` (sign-out). Work started in an older session stops at its next check and
    /// touches nothing, so the old account's plan is never sent with the next account's token.
    private var generation = 0
    /// When `[DJ]` lists were last read successfully in this session. The read pulls every list with its
    /// books, so screens reuse it instead of reading again (see `detectLegacyListsIfNeeded`).
    private var lastDetection: Date?

    private init() {}

    /// The delete action is offered only when the migration finished cleanly in this session, and every
    /// entry is on Hardcover natively (or the user accepted losing the ones that cannot be migrated).
    var canDeleteLegacyLists: Bool {
        phase == .finished && verified && failures.isEmpty && !legacyLists.isEmpty
            && (plan.notMigrated.isEmpty || unmigratedAcknowledged)
    }

    /// The user confirmed that books with no edition in the list's format may lose their `[DJ]` record.
    func acknowledgeUnmigrated() {
        unmigratedAcknowledged = true
    }

    private var service: HardcoverServiceProtocol? {
        LibraryManager.shared.hardcoverService
    }

    /// The language guesses prefer. The device language; replaceable in tests.
    var language: PreferredLanguage = .current
    /// Where copies the migration guessed are recorded. Replaceable in tests.
    var guesses: GuessedCopyStore = .shared

    // MARK: - Detection and preview

    /// The `[DJ]` lists found earlier in this session, or a fresh read when there was none (or it failed).
    /// For screens that only show whether old lists exist; the migration itself always reads again.
    @discardableResult
    func detectLegacyListsIfNeeded() async -> [LegacyDJSource] {
        if lastDetection != nil, detectionError == nil { return legacyLists }
        return await detectLegacyLists()
    }

    /// Looks for `[DJ]` lists on the account. Makes no changes.
    @discardableResult
    func detectLegacyLists() async -> [LegacyDJSource] {
        guard let service else { return [] }
        detectionError = nil
        isDetecting = true
        defer { isDetecting = false }
        do {
            let lists = try await service.getUserLists()
            let sources: [LegacyDJSource] = lists.compactMap { list in
                guard let parsed = LegacyDJList.parse(list.name) else { return nil }
                var seen = Set<Int>()
                let bookIds = (list.list_books ?? []).map(\.book_id).filter { seen.insert($0).inserted }
                return LegacyDJSource(
                    listId: list.id,
                    name: list.name,
                    ownership: parsed.ownership,
                    format: parsed.format,
                    bookIds: bookIds,
                    allRowsRead: list.books_count.map { (list.list_books ?? []).count >= $0 }
                )
            }
            legacyLists = sources
            lastDetection = .now
            return sources
        } catch {
            // Keep the failure visible. A failed read must never look like "no [DJ] lists".
            legacyLists = []
            detectionError = "Couldn't read your lists from Hardcover. \(error.localizedDescription)"
            return []
        }
    }

    /// Builds the preview: which editions will be owned, which will be wishlisted, and which books will be set to Want to Read.
    func prepareMigration() async {
        guard let service else { return }
        let prepareGeneration = generation
        phase = .loading
        failures = []
        verified = false
        unmigratedAcknowledged = false
        cleanupNotice = nil
        plan = DJListMigrationPlan()
        plannedSources = [:]
        stepCompleted = 0
        stepTotal = 0
        currentItem = nil
        statusText = "Checking your [DJ] lists…"
        defer {
            if prepareGeneration == generation {
                statusText = nil
                currentItem = nil
            }
        }

        let sources = await detectLegacyLists()
        if let detectionError {
            phase = .failed(detectionError)
            return
        }
        guard !sources.isEmpty else {
            phase = .finished
            return
        }
        // Migrating part of a list would leave the rest behind, and the list would then look finished with.
        let partial = sources.filter { $0.allRowsRead == false }
        guard partial.isEmpty else {
            phase = .failed("Hardcover returned only part of \(partial.map(\.name).joined(separator: ", ")), so nothing was changed. Try again later.")
            return
        }

        do {
            // Ownership and books must be current before the plan is made. `refreshAll` waits for a load
            // already in flight and then loads again. A plan built from a partial or cached library could
            // pick the wrong editions or add duplicates, so a failed load stops here.
            statusText = "Loading your library…"
            guard await LibraryManager.shared.refreshAll() else {
                phase = .failed("Couldn't load your library from Hardcover, so the preview was not built. \(LibraryManager.shared.errorMessage ?? "")")
                return
            }

            let bookIds = Set(sources.flatMap(\.bookIds))
            var editions: [Int: [MigrationEdition]] = [:]
            statusText = "Looking up editions…"
            stepTotal = bookIds.count
            for bookId in bookIds.sorted() {
                guard prepareGeneration == generation else { return }
                currentItem = title(for: bookId)
                let fetched = try await service.getEditionsByBookId(bookId)
                stepCompleted += 1
                editions[bookId] = fetched.map { edition in
                    MigrationEdition(
                        editionId: edition.id,
                        bookId: edition.book?.id ?? bookId,
                        format: BookFormat.detect(edition),
                        usersCount: edition.users_count ?? 0,
                        languageCode2: edition.language?.code2,
                        languageCode3: edition.language?.code3,
                        languageName: edition.language?.language,
                        publisher: edition.publisher?.name
                    )
                }
            }

            // Signed out meanwhile: the preview would describe the next account's library.
            guard prepareGeneration == generation else { return }
            statusText = "Building the preview…"
            currentItem = nil
            let library = LibraryManager.shared
            var books: [Int: MigrationBook] = [:]
            for bookId in bookIds {
                let book = library.book(withID: bookId)
                // The user's edition format is read from the fetched editions, which use the same detection
                // (edition, physical and reading format) as the candidates.
                let userEditionFormat = book?.editionId.flatMap { editionId in
                    editions[bookId]?.first { $0.editionId == editionId }?.format
                } ?? book?.editionFormat.flatMap { BookFormat.from(editionFormat: $0) }
                books[bookId] = MigrationBook(
                    bookId: bookId,
                    inLibrary: book?.userBookId != nil,
                    userBookEditionId: book?.editionId,
                    userBookEditionFormat: userEditionFormat
                )
            }

            plan = DJListMigrationPlanner.plan(
                sources: sources,
                books: books,
                editions: editions,
                owned: library.ownedEditionKeys(),
                wanted: library.wishedEditionKeys(),
                ownedFormats: library.ownedFormatKeys(),
                wantedFormats: library.wishedFormatKeys(),
                language: language
            )
            plannedSources = Dictionary(sources.map { ($0.listId, Set($0.bookIds)) }, uniquingKeysWith: { $0.union($1) })
            plannedFormats = [:]
            for (bookId, rows) in editions {
                for row in rows {
                    if let format = row.format { plannedFormats[EditionKey(bookId: bookId, editionId: row.editionId)] = format }
                }
            }
            // Nothing left to migrate, so the old lists hold nothing that is missing from Hardcover.
            verified = plan.isEmpty
            phase = plan.isEmpty ? .finished : .ready
        } catch {
            guard prepareGeneration == generation else { return }
            phase = .failed(error.localizedDescription)
        }
    }

    // MARK: - Run

    /// Applies the previewed plan. Each step runs on its own, so one failure does not stop the rest.
    /// Only call this after the user has confirmed the preview.
    func runMigration() async {
        guard phase == .ready, let service else { return }
        let library = LibraryManager.shared
        let runGeneration = generation
        /// False once the user signed out. The queue and the library then belong to the next session.
        func isCurrent() -> Bool { runGeneration == generation }
        phase = .running
        completed = 0
        total = plan.actions.count
        failures = []
        verified = false
        currentItem = nil
        statusText = "Reading your Owned list and wishlist…"
        defer {
            if isCurrent() {
                statusText = nil
                currentItem = nil
            }
        }

        // The migration writes directly (it has its own progress and failure list). The offline queue is
        // paused meanwhile, so a queued `edition_owned` cannot toggle an edition between the server check
        // below and the migration's own call.
        await MutationQueue.shared.suspend()
        guard isCurrent() else { return }

        // edition_owned is a toggle, and wishlist rows can duplicate. Read both from the server once,
        // then skip anything already there.
        var ownedOnServer: Set<Int>
        var wishedOnServer: Set<EditionKey>
        do {
            ownedOnServer = Set(try await service.fetchOwnedListEntries().compactMap(\.edition_id))
            wishedOnServer = Set(try await service.fetchWishlistEntries().compactMap { row in
                row.edition_id.map { EditionKey(bookId: row.book_id, editionId: $0) }
            })
        } catch {
            guard isCurrent() else { return }
            await MutationQueue.shared.resume()
            phase = .failed("Couldn't read your Owned list and wishlist from Hardcover. Nothing was changed. \(error.localizedDescription)")
            return
        }

        statusText = "Applying changes"
        for action in plan.actions {
            // Signed out meanwhile: stop. Sign-out already reset the queue, so it is not resumed here.
            guard isCurrent() else { return }
            currentItem = title(for: action.bookId)
            do {
                switch action {
                case .markOwned(let key, _):
                    if !ownedOnServer.contains(key.editionId) {
                        let rowId = try await service.markEditionOwned(editionId: key.editionId)
                        guard isCurrent() else { return }
                        ownedOnServer.insert(key.editionId)
                        library.recordDirectListRowAdded(kind: .owned, entry: EditionListEntry(
                            bookId: key.bookId, editionId: key.editionId, listBookId: rowId, format: plannedFormats[key]
                        ))
                        if plan.guessedOwned.contains(key) {
                            guesses.record([.init(kind: .owned, bookId: key.bookId, editionId: key.editionId, listBookId: rowId)])
                        }
                    }

                case .addToWishlist(let key, _):
                    if !wishedOnServer.contains(key) {
                        let listId = try await service.findOrCreateWishlistListId()
                        guard isCurrent() else { return }
                        let rowId = try await service.addEditionToList(bookId: key.bookId, editionId: key.editionId, listId: listId)
                        guard isCurrent() else { return }
                        wishedOnServer.insert(key)
                        library.recordDirectListRowAdded(kind: .wish, entry: EditionListEntry(
                            bookId: key.bookId, editionId: key.editionId, listBookId: rowId, format: plannedFormats[key]
                        ))
                        if plan.guessedWished.contains(key) {
                            guesses.record([.init(kind: .wish, bookId: key.bookId, editionId: key.editionId, listBookId: rowId)])
                        }
                    }

                case .setWantToRead(let bookId):
                    // The entry may exist on Hardcover even when the local library does not show it.
                    if library.userBookId(for: bookId) == nil,
                       try await service.fetchUserBookDetail(bookId: bookId) == nil {
                        guard isCurrent() else { return }
                        let userBook = try await service.insertUserBook(bookId: bookId, statusId: ReadLifecyclePlanner.wantToReadStatusId, editionId: nil)
                        guard isCurrent() else { return }
                        // Shown at once, and kept through the settle window while Hardcover's reads catch up.
                        library.applyUserBookInserted(bookId: bookId, userBook: userBook)
                        library.noteUserBookWriteSynced(bookId: bookId)
                    }
                }
                completed += 1
            } catch {
                guard isCurrent() else { return }
                failures.append(Failure(description: describe(action), message: error.localizedDescription))
            }
        }

        guard isCurrent() else { return }
        await MutationQueue.shared.resume()
        guard isCurrent() else { return }
        statusText = "Refreshing your library…"
        currentItem = nil
        await library.refreshAll()
        guard isCurrent() else { return }
        verified = failures.isEmpty
        phase = .finished
    }

    // MARK: - Guessed copies from an earlier run

    /// Runs once per account: copies an earlier migration made before guesses were recorded get the
    /// "Check edition" badge too (see `GuessedCopyBackfill`). Needs the `[DJ]` lists (still on the account) and a
    /// loaded library; without either it does nothing and tries again next time.
    func backfillGuessedCopiesIfNeeded() async {
        guard !guesses.hasBackfilled else { return }
        let library = LibraryManager.shared
        guard library.lastSuccessfulLoad != nil else { return }
        let sources = await detectLegacyListsIfNeeded()
        guard detectionError == nil else { return }
        guard !sources.isEmpty else {
            guesses.markBackfilled()
            return
        }
        // Only rows Hardcover confirmed (they have a row id); a queued add is the user's own choice.
        let owned = library.ownedEditionsByBook.mapValues { $0.filter { $0.listBookId != nil } }
        let wished = library.wishedEditionsByBook.mapValues { $0.filter { $0.listBookId != nil } }
        var reading: [Int: Int] = [:]
        for book in library.books { if let editionId = book.editionId { reading[book.id] = editionId } }
        let found = GuessedCopyBackfill.candidates(sources: sources, owned: owned, wished: wished, readingEditionIds: reading)
        guesses.record(found)
        guesses.markBackfilled()
    }

    // MARK: - Cleanup

    /// Deletes the `[DJ]` lists. Does nothing unless `confirmed` is true, and only after a migration has finished.
    /// Call this only from a destructive confirmation in the UI.
    func deleteLegacyLists(confirmed: Bool) async {
        guard confirmed, canDeleteLegacyLists, let service, !isDeleting else { return }
        let deleteGeneration = generation
        cleanupFailures = []
        cleanupNotice = nil
        isDeleting = true
        stepCompleted = 0
        stepTotal = 0
        statusText = "Checking the old lists…"
        defer {
            if deleteGeneration == generation {
                isDeleting = false
                statusText = nil
                currentItem = nil
            }
        }

        // Read the lists again. Only lists whose books were all in the preview are deleted.
        let current = await detectLegacyLists()
        if detectionError != nil { return }
        var changed: [String] = []
        var unsure: [String] = []
        statusText = "Deleting old lists"
        stepTotal = current.count
        for source in current {
            guard deleteGeneration == generation else { return }
            defer { stepCompleted += 1 }
            guard source.allRowsRead == true else {
                unsure.append(source.name)
                continue
            }
            guard let planned = plannedSources[source.listId], Set(source.bookIds).isSubset(of: planned) else {
                changed.append(source.name)
                continue
            }
            currentItem = source.name
            do {
                try await service.deleteList(id: source.listId)
            } catch {
                cleanupFailures.append(Failure(description: source.name, message: error.localizedDescription))
            }
        }
        if !changed.isEmpty {
            // Something was added after the preview. It has not been migrated, so preview again first.
            verified = false
            cleanupNotice = "Not deleted because they changed after the preview: \(changed.joined(separator: ", ")). Preview the migration again."
        }
        if !unsure.isEmpty {
            let kept = "Not deleted because Dustjacket couldn't check that it read every book in \(unsure.joined(separator: ", ")). Try again later."
            cleanupNotice = [cleanupNotice, kept].compactMap { $0 }.joined(separator: "\n")
        }
        await detectLegacyLists()
    }

    func reset() {
        generation += 1
        phase = .idle
        plan = DJListMigrationPlan()
        completed = 0
        total = 0
        failures = []
        cleanupFailures = []
        detectionError = nil
        verified = false
        unmigratedAcknowledged = false
        cleanupNotice = nil
        plannedSources = [:]
        plannedFormats = [:]
        lastDetection = nil
        statusText = nil
        currentItem = nil
        stepCompleted = 0
        stepTotal = 0
        isDetecting = false
        isDeleting = false
    }

    private func title(for bookId: Int) -> String {
        LibraryManager.shared.anyBook(withID: bookId)?.title ?? "Book \(bookId)"
    }

    private func describe(_ action: MigrationAction) -> String {
        switch action {
        case .markOwned(let key, let list):
            return "Mark \(title(for: key.bookId)) owned (edition \(key.editionId), \(list))"
        case .addToWishlist(let key, let list):
            return "Wishlist \(title(for: key.bookId)) (edition \(key.editionId), \(list))"
        case .setWantToRead(let bookId):
            return "Set \(title(for: bookId)) to Want to Read"
        }
    }
}

private extension MigrationAction {
    var bookId: Int {
        switch self {
        case .markOwned(let key, _), .addToWishlist(let key, _): return key.bookId
        case .setWantToRead(let bookId): return bookId
        }
    }
}

#if DEBUG
// MARK: - Previews

extension DJListMigrationManager {
    /// A detached manager in a fixed state, for SwiftUI previews only. It never talks to Hardcover.
    static func preview(
        phase: Phase,
        lists: [LegacyDJSource] = [],
        plan: DJListMigrationPlan = DJListMigrationPlan(),
        statusText: String? = nil,
        currentItem: String? = nil,
        step: (Int, Int) = (0, 0),
        progress: (Int, Int) = (0, 0),
        failures: [Failure] = [],
        isDetecting: Bool = false,
        verified: Bool = false
    ) -> DJListMigrationManager {
        let manager = DJListMigrationManager()
        manager.phase = phase
        manager.legacyLists = lists
        manager.plan = plan
        manager.statusText = statusText
        manager.currentItem = currentItem
        manager.stepCompleted = step.0
        manager.stepTotal = step.1
        manager.completed = progress.0
        manager.total = progress.1
        manager.failures = failures
        manager.isDetecting = isDetecting
        manager.verified = verified
        manager.lastDetection = .now
        return manager
    }
}
#endif
