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

    private init() {}

    /// The delete action is offered only when the migration finished cleanly in this session.
    var canDeleteLegacyLists: Bool {
        phase == .finished && verified && failures.isEmpty && !legacyLists.isEmpty
    }

    private var service: HardcoverServiceProtocol? {
        LibraryManager.shared.hardcoverService
    }

    // MARK: - Detection and preview

    /// Looks for `[DJ]` lists on the account. Makes no changes.
    @discardableResult
    func detectLegacyLists() async -> [LegacyDJSource] {
        guard let service else { return [] }
        detectionError = nil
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
                    bookIds: bookIds
                )
            }
            legacyLists = sources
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
        phase = .loading
        failures = []
        verified = false
        plan = DJListMigrationPlan()

        let sources = await detectLegacyLists()
        if let detectionError {
            phase = .failed(detectionError)
            return
        }
        guard !sources.isEmpty else {
            phase = .finished
            return
        }

        do {
            // Ownership and books must be current before the plan is made.
            await LibraryManager.shared.refreshAll()

            let bookIds = Set(sources.flatMap(\.bookIds))
            var editions: [Int: [MigrationEdition]] = [:]
            for bookId in bookIds.sorted() {
                let fetched = try await service.getEditionsByBookId(bookId)
                editions[bookId] = fetched.map { edition in
                    MigrationEdition(
                        editionId: edition.id,
                        bookId: edition.book?.id ?? bookId,
                        format: BookFormat.detect(edition),
                        usersCount: edition.users_count ?? 0
                    )
                }
            }

            let library = LibraryManager.shared
            var books: [Int: MigrationBook] = [:]
            for bookId in bookIds {
                let book = library.book(withID: bookId)
                books[bookId] = MigrationBook(
                    bookId: bookId,
                    inLibrary: book?.userBookId != nil,
                    userBookEditionId: book?.editionId,
                    userBookEditionFormat: book?.editionFormat.flatMap { BookFormat.from(editionFormat: $0) }
                )
            }

            plan = DJListMigrationPlanner.plan(
                sources: sources,
                books: books,
                editions: editions,
                owned: library.ownedEditionKeys(),
                wanted: library.wishedEditionKeys()
            )
            // Nothing left to migrate, so the old lists hold nothing that is missing from Hardcover.
            verified = plan.isEmpty
            phase = plan.isEmpty ? .finished : .ready
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    // MARK: - Run

    /// Applies the previewed plan. Each step runs on its own, so one failure does not stop the rest.
    /// Only call this after the user has confirmed the preview.
    func runMigration() async {
        guard phase == .ready, let service else { return }
        let library = LibraryManager.shared
        phase = .running
        completed = 0
        total = plan.actions.count
        failures = []
        verified = false

        // edition_owned is a toggle. Read the server's Owned list once, then skip anything already there.
        var ownedOnServer: Set<Int>
        do {
            ownedOnServer = Set(try await service.fetchOwnedListEntries().compactMap(\.edition_id))
        } catch {
            phase = .failed("Couldn't read your Owned list from Hardcover. Nothing was changed. \(error.localizedDescription)")
            return
        }

        for action in plan.actions {
            do {
                switch action {
                case .markOwned(let key, _):
                    if !ownedOnServer.contains(key.editionId) {
                        _ = try await service.markEditionOwned(editionId: key.editionId)
                        ownedOnServer.insert(key.editionId)
                    }

                case .addToWishlist(let key, _):
                    if !library.isEditionWanted(bookId: key.bookId, editionId: key.editionId) {
                        let listId = try await service.findOrCreateWishlistListId()
                        _ = try await service.addEditionToList(bookId: key.bookId, editionId: key.editionId, listId: listId)
                    }

                case .setWantToRead(let bookId):
                    if library.userBookId(for: bookId) == nil {
                        _ = try await service.insertUserBook(bookId: bookId, statusId: ReadLifecyclePlanner.wantToReadStatusId, editionId: nil)
                    }
                }
                completed += 1
            } catch {
                failures.append(Failure(description: Self.describe(action), message: error.localizedDescription))
            }
        }

        await library.refreshAll()
        verified = failures.isEmpty
        phase = .finished
    }

    // MARK: - Cleanup

    /// Deletes the `[DJ]` lists. Does nothing unless `confirmed` is true, and only after a migration has finished.
    /// Call this only from a destructive confirmation in the UI.
    func deleteLegacyLists(confirmed: Bool) async {
        guard confirmed, canDeleteLegacyLists, let service else { return }
        cleanupFailures = []
        for source in legacyLists {
            do {
                try await service.deleteList(id: source.listId)
            } catch {
                cleanupFailures.append(Failure(description: source.name, message: error.localizedDescription))
            }
        }
        await detectLegacyLists()
    }

    func reset() {
        phase = .idle
        plan = DJListMigrationPlan()
        completed = 0
        total = 0
        failures = []
        cleanupFailures = []
        detectionError = nil
        verified = false
    }

    private static func describe(_ action: MigrationAction) -> String {
        switch action {
        case .markOwned(let key, let list):
            return "Own edition \(key.editionId) of book \(key.bookId) (\(list))"
        case .addToWishlist(let key, let list):
            return "Wishlist edition \(key.editionId) of book \(key.bookId) (\(list))"
        case .setWantToRead(let bookId):
            return "Want to Read for book \(bookId)"
        }
    }
}
