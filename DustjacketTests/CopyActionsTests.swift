import XCTest
import SwiftData
@testable import Dustjacket

/// Copy actions under "Your Copies": own/want flips and changing a copy's edition. Each is one logical action made
/// of an add then a removal, queued in that order, offline-safe, and safe to replay.
@MainActor
final class CopyActionsTests: XCTestCase {
    private var container: ModelContainer?
    private var defaults: UserDefaults!
    private let suiteName = "CopyActionsTests"

    override func setUp() async throws {
        try await super.setUp()
        resetSharedState()
        UserDefaults().removePersistentDomain(forName: suiteName)
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        await waitForQueueToSettle()
        resetSharedState()
        container = nil
        UserDefaults().removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    private func configured(_ service: TestHardcoverService) throws -> ModelContext {
        let made = try makeInMemoryModelContainer()
        container = made
        let context = made.mainContext
        MutationQueue.shared.configure(service: service, context: context)
        LibraryManager.shared.configure(service: service, context: context)
        return context
    }

    private func rows(_ context: ModelContext) throws -> [(type: String, status: String, payload: MutationPayload)] {
        try context.fetch(FetchDescriptor<PendingMutation>(sortBy: [SortDescriptor(\.createdAt)])).map { row in
            (row.mutationType, row.status, try JSONDecoder().decode(MutationPayload.self, from: row.payload))
        }
    }

    private func edition(_ id: Int, bookId: Int = 3, format: BookFormat = .hardback) -> Edition {
        Edition(from: HardcoverEdition(
            id: id, title: nil, isbn_13: nil, isbn_10: nil, edition_format: format.rawValue, pages: 300,
            release_date: nil, image: nil, book: makeBookModel(id: bookId)
        ))
    }

    private func store() -> GuessedCopyStore {
        GuessedCopyStore(defaults: defaults, accountProvider: { 42 })
    }

    // MARK: - I Own This Now

    func testIOwnThisNowQueuesTheOwnedAddBeforeTheWishlistRemovalAndSyncsOnceOnline() async throws {
        let service = TestHardcoverService()
        service.wishlistEntriesResult = [makeListRow(id: 300, bookId: 3, editionId: 500)]
        service.markEditionOwnedResult = 88
        let context = try configured(service)
        let library = LibraryManager.shared
        await library.refreshAll()
        let wished = try XCTUnwrap(library.wishedEditions(for: 3).first)

        // Offline: both writes wait, and the screen already shows the copy as owned.
        MutationQueue.shared.connectivityCheck = { false }
        CopyActions.ownNow(wished, book: nil)

        XCTAssertTrue(library.isEditionOwned(bookId: 3, editionId: 500))
        XCTAssertFalse(library.isEditionWanted(bookId: 3, editionId: 500))
        let queued = try rows(context)
        XCTAssertEqual(queued.map(\.type), ["mark_edition_owned", "delete_list_book"], "The add runs before the removal")
        XCTAssertEqual(queued[1].payload.listKind, "wish")
        XCTAssertEqual(queued[1].payload.listBookId, 300)
        XCTAssertEqual(queued[1].payload.afterListKind, "owned")
        XCTAssertEqual(queued[1].payload.afterEditionId, 500)

        // A second tap does nothing: the copy is no longer wanted.
        CopyActions.ownNow(wished, book: nil)
        XCTAssertEqual(try rows(context).count, 2)

        await MutationQueue.shared.processQueue()
        XCTAssertTrue(service.markEditionOwnedCalls.isEmpty, "Nothing is sent offline")

        MutationQueue.shared.connectivityCheck = { true }
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.markEditionOwnedCalls, [500])
        XCTAssertEqual(service.removeBookFromListCalls, [300])
        XCTAssertTrue(try rows(context).isEmpty)
        XCTAssertEqual(library.listBookId(kind: .owned, bookId: 3, editionId: 500), 88)
        XCTAssertFalse(library.isEditionWanted(bookId: 3, editionId: 500), "A lagging wishlist read does not bring it back")
    }

    func testMoveToWishlistIsTheReverse() async throws {
        let service = TestHardcoverService()
        service.ownedListEntriesResult = [makeListRow(id: 77, bookId: 3, editionId: 500)]
        service.addEditionToListResult = 701
        let context = try configured(service)
        let library = LibraryManager.shared
        await library.refreshAll()
        // Later reads show the row gone (it is removed below).
        service.ownedListEntriesResult = []
        let owned = try XCTUnwrap(library.ownedEditions(for: 3).first)

        CopyActions.moveToWishlist(owned, book: nil)
        let queued = try rows(context)
        XCTAssertEqual(queued.map(\.type), ["insert_wish_edition", "delete_list_book"])
        XCTAssertEqual(queued[1].payload.listKind, "owned")
        XCTAssertEqual(queued[1].payload.afterListKind, "wish")

        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.addEditionToListCalls.map(\.editionId), [500])
        XCTAssertEqual(service.removeBookFromListCalls, [77])
        XCTAssertTrue(library.isEditionWanted(bookId: 3, editionId: 500))
        XCTAssertFalse(library.isEditionOwned(bookId: 3, editionId: 500))
    }

    func testTheWishlistRemovalWaitsWhileTheOwnedAddHasFailedAndRunsAfterItsRetry() async throws {
        let service = TestHardcoverService()
        service.wishlistEntriesResult = [makeListRow(id: 300, bookId: 3, editionId: 500)]
        service.markEditionOwnedError = GraphQLClientError.graphQLErrors(["edition not found"])
        let context = try configured(service)
        let library = LibraryManager.shared
        await library.refreshAll()
        let wished = try XCTUnwrap(library.wishedEditions(for: 3).first)

        CopyActions.ownNow(wished, book: nil)
        await MutationQueue.shared.processQueue()

        XCTAssertEqual(service.markEditionOwnedCalls, [500])
        XCTAssertTrue(service.removeBookFromListCalls.isEmpty, "The wanted row stays while the owned row could not be added")
        let afterFailure = try rows(context)
        XCTAssertEqual(afterFailure.map(\.status), ["failed", "pending"])

        service.markEditionOwnedError = nil
        let failedId = try XCTUnwrap(MutationQueue.shared.failedMutations().first?.id)
        await SyncManager.shared.retryFailed(id: failedId)

        XCTAssertEqual(service.markEditionOwnedCalls, [500, 500])
        XCTAssertEqual(service.removeBookFromListCalls, [300])
        XCTAssertTrue(try rows(context).isEmpty)
    }

    func testReplayingAMoveThatAlreadyReachedHardcoverAddsNothingTwice() async throws {
        let service = TestHardcoverService()
        service.wishlistEntriesResult = [makeListRow(id: 300, bookId: 3, editionId: 500)]
        _ = try configured(service)
        let library = LibraryManager.shared
        await library.refreshAll()
        let wished = try XCTUnwrap(library.wishedEditions(for: 3).first)
        CopyActions.ownNow(wished, book: nil)

        // An earlier attempt reached Hardcover before its answer was lost: the Owned list already has the row.
        service.ownedListEntriesResult = [makeListRow(id: 88, bookId: 3, editionId: 500)]
        await MutationQueue.shared.processQueue()

        XCTAssertTrue(service.markEditionOwnedCalls.isEmpty, "The existing Owned row is adopted, not added again")
        XCTAssertEqual(library.listBookId(kind: .owned, bookId: 3, editionId: 500), 88)
        XCTAssertEqual(service.removeBookFromListCalls, [300])
    }

    func testOwningAWantedEditionThatIsAlreadyOwnedOnlyRemovesTheWishlistRow() async throws {
        let service = TestHardcoverService()
        service.ownedListEntriesResult = [makeListRow(id: 77, bookId: 3, editionId: 500)]
        service.wishlistEntriesResult = [makeListRow(id: 300, bookId: 3, editionId: 500)]
        let context = try configured(service)
        let library = LibraryManager.shared
        await library.refreshAll()
        let wished = try XCTUnwrap(library.wishedEditions(for: 3).first)

        CopyActions.ownNow(wished, book: nil)
        let queued = try rows(context)
        XCTAssertEqual(queued.map(\.type), ["delete_list_book"])
        XCTAssertNil(queued[0].payload.afterEditionId, "No add to wait for")
    }

    // MARK: - Change edition

    func testChangeEditionAddsTheNewEditionThenRemovesTheOldRowAndClearsTheGuess() async throws {
        let service = TestHardcoverService()
        service.ownedListEntriesResult = [makeListRow(id: 400, bookId: 3, editionId: 500)]
        service.markEditionOwnedResult = 401
        let context = try configured(service)
        let library = LibraryManager.shared
        await library.refreshAll()
        service.ownedListEntriesResult = []
        let guesses = store()
        guesses.record([.init(kind: .owned, bookId: 3, editionId: 500, listBookId: 400)])
        let old = try XCTUnwrap(library.ownedEditions(for: 3).first)
        let readingBook = Book(from: makeBookModel(id: 3)).with(editionId: 500)

        let change = CopyActions.changeEdition(old, kind: .owned, to: edition(600), book: readingBook, guesses: guesses)

        XCTAssertEqual(change, CopyActions.EditionChange(replacedReadingEdition: true), "The UI offers to switch the reading edition")
        XCTAssertFalse(guesses.isGuessed(bookId: 3, editionId: 500))
        XCTAssertEqual(library.ownedEditions(for: 3).map(\.editionId), [600])
        let queued = try rows(context)
        XCTAssertEqual(queued.map(\.type), ["mark_edition_owned", "delete_list_book"])
        XCTAssertEqual(queued[0].payload.editionId, 600)
        XCTAssertEqual(queued[1].payload.editionId, 500)
        XCTAssertEqual(queued[1].payload.afterListKind, "owned")
        XCTAssertEqual(queued[1].payload.afterEditionId, 600)

        await MutationQueue.shared.processQueue()
        XCTAssertEqual(service.markEditionOwnedCalls, [600])
        XCTAssertEqual(service.removeBookFromListCalls, [400])
        XCTAssertEqual(library.ownedEditions(for: 3).map(\.editionId), [600])
        XCTAssertEqual(library.listBookId(kind: .owned, bookId: 3, editionId: 600), 401)
    }

    func testChangingACopyThatIsNotTheReadingEditionDoesNotAskAboutIt() async throws {
        let service = TestHardcoverService()
        service.wishlistEntriesResult = [makeListRow(id: 300, bookId: 3, editionId: 500)]
        _ = try configured(service)
        let library = LibraryManager.shared
        await library.refreshAll()
        let old = try XCTUnwrap(library.wishedEditions(for: 3).first)

        let change = CopyActions.changeEdition(
            old, kind: .wish, to: edition(600), book: Book(from: makeBookModel(id: 3)).with(editionId: 999), guesses: store()
        )
        XCTAssertEqual(change?.replacedReadingEdition, false)
        XCTAssertNil(CopyActions.changeEdition(old, kind: .wish, to: edition(500), book: nil, guesses: store()), "Same edition: nothing to do")
    }

    func testChangingAnUnsyncedCopyCancelsItsAddInsteadOfQueueingARemoval() throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        let library = LibraryManager.shared
        MutationQueue.shared.connectivityCheck = { false }
        library.setEditionWanted(EditionListEntry(bookId: 3, editionId: 500, format: .hardback), wanted: true)
        let old = try XCTUnwrap(library.wishedEditions(for: 3).first)

        CopyActions.changeEdition(old, kind: .wish, to: edition(600), book: nil, guesses: store())

        let queued = try rows(context)
        XCTAssertEqual(queued.map(\.type), ["insert_wish_edition"])
        XCTAssertEqual(queued.first?.payload.editionId, 600)
        XCTAssertEqual(library.wishedEditions(for: 3).map(\.editionId), [600])
    }

    func testAnOfflineChangeSurvivesARelaunchFromTheCache() throws {
        let service = TestHardcoverService()
        _ = try configured(service)
        let library = LibraryManager.shared
        MutationQueue.shared.connectivityCheck = { false }
        library.recordDirectListRowAdded(kind: .owned, entry: EditionListEntry(bookId: 3, editionId: 500, listBookId: 400, format: .hardback))
        let old = try XCTUnwrap(library.ownedEditions(for: 3).first)
        CopyActions.changeEdition(old, kind: .owned, to: edition(600), book: nil, guesses: store())

        // Relaunch: memory is cleared, the cache and the queue remain.
        library.resetState()
        library.loadCachedLibraryIfNeeded()

        XCTAssertEqual(library.ownedEditions(for: 3).map(\.editionId), [600], "The new edition shows and the old row stays hidden")
    }
}

// MARK: - Pure logic: shelves, ranking, guesses

@MainActor
final class CollectionLogicTests: XCTestCase {
    private func book(_ id: Int, _ title: String, status: Int?, addedAt: String?, lastReadAt: String? = nil) -> Book {
        var made = Book(from: makeBookModel(id: id, title: title)).with(statusId: .some(status), userBookId: .some(status == nil ? nil : id * 10), lastReadAt: .some(lastReadAt))
        made.addedAt = addedAt
        return made
    }

    private func row(_ bookId: Int, _ editionId: Int, _ format: BookFormat, added: String?) -> EditionListEntry {
        EditionListEntry(bookId: bookId, editionId: editionId, listBookId: editionId + 1000, format: format, dateAdded: added)
    }

    // MARK: Home shelves

    func testHomeShelvesNeverRepeatABookAcrossShelves() {
        let reading = book(1, "Reading", status: 2, addedAt: "2026-10-11T12:00:00+00:00")
        let newWant = book(2, "New Want", status: 1, addedAt: "2026-10-10T09:00:00.123456+00:00")
        let oldWant = book(3, "Old Want", status: 1, addedAt: "2026-01-01")
        let ownedRead = book(4, "Owned Read", status: 3, addedAt: "2025-05-01")
        let wantedOnly = book(5, "Wanted Only", status: 1, addedAt: "2026-10-11T08:00:00+00:00")
        let ownedAndWanted = book(6, "Owned And Wanted", status: 3, addedAt: "2024-01-01")
        let listOnly = Book(from: makeBookModel(id: 7, title: "List Only"))

        let shelves = HomeShelves.build(
            books: [reading, newWant, oldWant, ownedRead, wantedOnly, ownedAndWanted],
            listOnlyBooks: [7: listOnly],
            owned: [
                1: [row(1, 10, .ebook, added: "2026-10-11T13:00:00+00:00")],
                4: [row(4, 40, .paperback, added: "2026-10-11T12:49:54.604338+00:00")],
                6: [row(6, 60, .ebook, added: "2026-10-09T00:00:00+00:00")],
            ],
            wished: [
                5: [row(5, 50, .hardback, added: "2026-10-11T08:00:00+00:00")],
                6: [row(6, 61, .hardback, added: "2026-10-11T00:00:00+00:00")],
                7: [row(7, 70, .audiobook, added: "2026-10-01T00:00:00+00:00")],
            ],
            limit: 3
        )

        XCTAssertEqual(shelves.readingNow.map(\.id), [1])
        // Newest additions: owned copy of 4 (today 12:49), book 2 (yesterday), owned copy of 6 (Oct 9). Book 1 is on
        // Reading Now, and 5 is only wanted, so both are left out.
        XCTAssertEqual(shelves.recentlyAdded.map(\.id), [4, 2, 6])
        XCTAssertEqual(shelves.recentlyAdded.first?.format, .paperback, "Badge: the owned copy's format")
        XCTAssertNil(shelves.recentlyAdded[1].format, "A plain library entry has no badge")
        // Wanted editions, newest first, without books shown above.
        XCTAssertEqual(shelves.wishlist.map(\.id), [5, 7])
        XCTAssertEqual(shelves.wishlist.map(\.format), [.hardback, .audiobook])
        // Want to Read leaves out everything above: 2 (Recently Added) and 5 (Wishlist).
        XCTAssertEqual(shelves.wantToRead.map(\.id), [3])

        let all = shelves.readingNow.map(\.id) + shelves.recentlyAdded.map(\.id) + shelves.wishlist.map(\.id) + shelves.wantToRead.map(\.id)
        XCTAssertEqual(all.count, Set(all).count, "No book appears twice")
    }

    func testEmptyShelvesStayEmptyAndPendingRemovalsAreIgnored() {
        var removed = row(4, 40, .paperback, added: "2026-10-11T00:00:00+00:00")
        removed.pendingRemoval = true
        let shelves = HomeShelves.build(books: [], listOnlyBooks: [4: Book(from: makeBookModel(id: 4))], owned: [4: [removed]], wished: [:])
        XCTAssertEqual(shelves, HomeShelves())
    }

    func testHardcoverTimestampsParse() {
        XCTAssertNotNil(HomeShelves.parseDate("2026-10-11T12:49:54.604338+00:00"))
        XCTAssertNotNil(HomeShelves.parseDate("2026-10-11T12:49:54+00:00"))
        XCTAssertNotNil(HomeShelves.parseDate("2026-10-11"))
        XCTAssertNotNil(HomeShelves.parseDate(HomeShelves.timestamp(.now)))
        XCTAssertNil(HomeShelves.parseDate("soon"))
        let precise = HomeShelves.parseDate("2026-10-11T12:49:54.604338+00:00")
        let later = HomeShelves.parseDate("2026-10-11T12:49:55+00:00")
        XCTAssertLessThan(try XCTUnwrap(precise), try XCTUnwrap(later))
    }

    // MARK: Edition picker ranking

    private func edition(_ id: Int, _ format: BookFormat?, language: String?, publisher: String? = nil, users: Int, isbn: String? = nil) -> Edition {
        var hc = HardcoverEdition(
            id: id, title: "Mortal Engines", isbn_13: isbn, isbn_10: nil, edition_format: format?.rawValue, pages: 300,
            release_date: nil, image: nil, book: makeBookModel(id: 1)
        )
        hc.users_count = users
        hc.publisher = publisher.map { HardcoverPublisher(name: $0) }
        hc.language = language.map { HardcoverLanguage(code2: $0, code3: nil, language: nil) }
        return Edition(from: hc)
    }

    func testPickerRanksFormatThenLanguageThenPopularity() {
        let english = PreferredLanguage(code2: "en", code3: "eng", name: "English")
        let editions = [
            edition(1, .paperback, language: "en", users: 1_000),
            edition(2, .hardback, language: "fr", users: 500),
            edition(3, .hardback, language: "en", users: 5),
            edition(4, .hardback, language: "en", users: 50),
            edition(5, .hardback, language: nil, users: 900),
        ]
        let ranked = EditionRanking.sorted(editions, preferredFormat: .hardback, language: english)
        XCTAssertEqual(ranked.map(\.id), [4, 3, 5, 2, 1])
        XCTAssertEqual(EditionRanking.sorted(editions, preferredFormat: nil, language: nil).map(\.id), [1, 5, 2, 4, 3])
    }

    func testPickerSearchMatchesPublisherTitleAndISBN() {
        let swedish = edition(1, .hardback, language: "sv", publisher: "Natur & Kultur", users: 1, isbn: "9789127118058")
        XCTAssertTrue(EditionRanking.matches(swedish, search: "natur"))
        XCTAssertTrue(EditionRanking.matches(swedish, search: "mortal"))
        XCTAssertTrue(EditionRanking.matches(swedish, search: "978-91-27"))
        XCTAssertTrue(EditionRanking.matches(swedish, search: ""))
        XCTAssertFalse(EditionRanking.matches(swedish, search: "Scholastic"))
        XCTAssertFalse(EditionRanking.matches(swedish, search: "12345"))
    }

    func testPreferredLanguageComesFromTheLocaleInHardcoversForms() {
        let swedish = PreferredLanguage.from(locale: Locale(identifier: "sv_SE"))
        XCTAssertEqual(swedish.code2, "sv")
        XCTAssertEqual(swedish.code3, "swe")
        XCTAssertEqual(swedish.name, "Swedish")
        XCTAssertTrue(swedish.matches(code2: "SV", code3: nil, name: nil))
        XCTAssertTrue(swedish.matches(code2: nil, code3: nil, name: "Swedish"))
        XCTAssertFalse(swedish.matches(code2: "en", code3: "eng", name: "English"))
        XCTAssertFalse(swedish.matches(code2: nil, code3: nil, name: nil), "An unlabelled edition is not a match")
    }

    // MARK: Migration guesses

    private func source(_ name: String, bookIds: [Int]) -> LegacyDJSource {
        let parsed = LegacyDJList.parse(name)!
        return LegacyDJSource(listId: 1, name: name, ownership: parsed.ownership, format: parsed.format, bookIds: bookIds)
    }

    private func candidate(_ id: Int, _ format: BookFormat, language: String?, publisher: String?, users: Int) -> MigrationEdition {
        MigrationEdition(editionId: id, bookId: 3, format: format, usersCount: users, languageCode2: language, publisher: publisher)
    }

    func testMigrationGuessPrefersLanguageThenReadingPublisherThenPopularity() {
        let english = PreferredLanguage(code2: "en", code3: "eng", name: "English")
        let candidates = [
            candidate(10, .paperback, language: "en", publisher: "Scholastic", users: 900), // the reading edition
            candidate(11, .hardback, language: "sv", publisher: "Natur & Kultur", users: 5_000),
            candidate(12, .hardback, language: "en", publisher: "HarperCollins", users: 400),
            candidate(13, .hardback, language: "en", publisher: "Scholastic", users: 20),
        ]
        let plan = DJListMigrationPlanner.plan(
            sources: [source("[DJ] Owned · Hardback", bookIds: [3]), source("[DJ] Want · Audiobook", bookIds: [3])],
            books: [3: MigrationBook(bookId: 3, inLibrary: true, userBookEditionId: 10, userBookEditionFormat: .paperback)],
            editions: [3: candidates + [candidate(14, .audiobook, language: "en", publisher: nil, users: 1)]],
            owned: [],
            wanted: [],
            language: english
        )
        XCTAssertEqual(plan.actions.first, .markOwned(EditionKey(bookId: 3, editionId: 13), list: "[DJ] Owned · Hardback"))
        XCTAssertEqual(plan.guessedOwned, [EditionKey(bookId: 3, editionId: 13)])
        XCTAssertEqual(plan.guessedWished, [EditionKey(bookId: 3, editionId: 14)])

        // Without a language preference the most popular edition still wins ties broken by publisher.
        XCTAssertEqual(
            DJListMigrationPlanner.bestEdition(for: .hardback, among: candidates, language: nil, preferredPublisher: nil)?.editionId, 11
        )
        XCTAssertEqual(
            DJListMigrationPlanner.bestEdition(for: .hardback, among: candidates, language: nil, preferredPublisher: "scholastic ")?.editionId, 13
        )
    }

    func testTheUsersOwnReadingEditionIsNotAGuess() {
        let plan = DJListMigrationPlanner.plan(
            sources: [source("[DJ] Owned · Hardback", bookIds: [3])],
            books: [3: MigrationBook(bookId: 3, inLibrary: true, userBookEditionId: 11, userBookEditionFormat: .hardback)],
            editions: [3: [candidate(11, .hardback, language: "sv", publisher: nil, users: 1)]],
            owned: [],
            wanted: []
        )
        XCTAssertEqual(plan.ownedCount, 1)
        XCTAssertTrue(plan.guessedOwned.isEmpty)
    }

    // MARK: Guessed-copy store

    func testGuessedCopiesPersistPerAccountUntilConfirmed() {
        let suite = "CollectionLogicTests.guesses"
        UserDefaults().removePersistentDomain(forName: suite)
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let defaults = UserDefaults(suiteName: suite)!
        var account: Int? = 1

        let first = GuessedCopyStore(defaults: defaults, accountProvider: { account })
        first.record([.init(kind: .owned, bookId: 3, editionId: 500, listBookId: 9_000)])
        let versionAfterRecord = first.version

        // A new launch reads the same entries back.
        let relaunched = GuessedCopyStore(defaults: defaults, accountProvider: { account })
        XCTAssertTrue(relaunched.isGuessed(bookId: 3, editionId: 500))
        XCTAssertEqual(relaunched.all.first?.listBookId, 9_000)

        // Another account on the device sees nothing.
        account = 2
        XCTAssertFalse(relaunched.isGuessed(bookId: 3, editionId: 500))
        XCTAssertEqual(relaunched.count, 0)
        account = 1

        // "Looks Right" clears it for good.
        relaunched.clear(bookId: 3, editionId: 500)
        XCTAssertFalse(GuessedCopyStore(defaults: defaults, accountProvider: { account }).isGuessed(bookId: 3, editionId: 500))
        XCTAssertGreaterThan(versionAfterRecord, 0)

        // The one-time backfill flag is per account too.
        XCTAssertFalse(first.hasBackfilled)
        first.markBackfilled()
        XCTAssertTrue(GuessedCopyStore(defaults: defaults, accountProvider: { 1 }).hasBackfilled)
        XCTAssertFalse(GuessedCopyStore(defaults: defaults, accountProvider: { 2 }).hasBackfilled)
    }

    func testBackfillFindsCopiesAnEarlierMigrationMatchedByFormat() {
        let found = GuessedCopyBackfill.candidates(
            sources: [
                source("[DJ] Owned · Hardback", bookIds: [3, 5]),
                source("[DJ] Want · Hardback", bookIds: [4]),
            ],
            owned: [
                3: [row(3, 500, .hardback, added: nil), row(3, 501, .ebook, added: nil)],
                5: [row(5, 700, .hardback, added: nil)],
            ],
            wished: [4: [row(4, 600, .hardback, added: nil)]],
            readingEditionIds: [5: 700]
        )
        XCTAssertEqual(found.map { "\($0.kind.rawValue)-\($0.bookId)-\($0.editionId)" }, ["owned-3-500", "wish-4-600"])
    }
}
