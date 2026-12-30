import XCTest
import SwiftData
@testable import Dustjacket

/// Deleting the old `[DJ]` lists can't be undone, so every guard in front of it is checked here.
@MainActor
final class DJListCleanupTests: XCTestCase {
    private var container: ModelContainer?
    private let migration = DJListMigrationManager.shared

    override func setUp() async throws {
        try await super.setUp()
        resetSharedState()
    }

    override func tearDown() async throws {
        await waitForQueueToSettle()
        resetSharedState()
        container = nil
        try await super.tearDown()
    }

    private func wantList(id: Int = 50, books: [Int] = [3]) -> HardcoverList {
        makeList(id: id, name: "[DJ] Want · Hardback", listBooks: books.map { makeListBook(id: $0, bookId: $0) })
    }

    private func service(_ reads: [[HardcoverList]]) throws -> TestHardcoverService {
        let service = TestHardcoverService()
        service.userListsResults = reads
        service.editionsByBookResult = [makeEdition(id: 500, bookId: 3)]
        service.insertUserBookResult = makeUserBook(id: 200, bookId: 3)
        let made = try makeInMemoryModelContainer()
        container = made
        MutationQueue.shared.configure(service: service, context: made.mainContext)
        LibraryManager.shared.configure(service: service, context: made.mainContext)
        return service
    }

    private func migrate() async {
        await migration.prepareMigration()
        await migration.runMigration()
    }

    func testDeletesOnlyTheOldListsAfterACleanMigration() async throws {
        let mine = makeList(id: 99, name: "Beach reads", listBooks: [makeListBook(id: 1, bookId: 3)])
        let service = try service([[wantList(), mine], [wantList(), mine], [mine]])
        await migrate()
        XCTAssertTrue(migration.canDeleteLegacyLists)

        await migration.deleteLegacyLists(confirmed: true)

        XCTAssertEqual(service.deleteListCalls, [50], "The user's own list is never touched")
        XCTAssertTrue(migration.legacyLists.isEmpty)
        XCTAssertTrue(migration.cleanupFailures.isEmpty)
    }

    func testDeletesNothingWithoutConfirmation() async throws {
        let service = try service([[wantList()], [wantList()]])
        await migrate()
        await migration.deleteLegacyLists(confirmed: false)
        XCTAssertTrue(service.deleteListCalls.isEmpty)
    }

    func testDeletesNothingBeforeTheMigrationHasRun() async throws {
        let service = try service([[wantList()], [wantList()], [wantList()]])
        await migration.detectLegacyLists()
        await migration.deleteLegacyLists(confirmed: true)
        await migration.prepareMigration()
        XCTAssertEqual(migration.phase, .ready)
        await migration.deleteLegacyLists(confirmed: true)
        XCTAssertTrue(service.deleteListCalls.isEmpty)
    }

    func testDeletesNothingWhenABookFailedToMigrate() async throws {
        let service = try service([[wantList()], [wantList()]])
        service.addBookToListError = GraphQLClientError.httpError(statusCode: 500)
        await migrate()
        XCTAssertFalse(migration.failures.isEmpty)

        await migration.deleteLegacyLists(confirmed: true)
        XCTAssertTrue(service.deleteListCalls.isEmpty, "The old list is still the only record of that book")
    }

    func testBooksThatCannotBeMigratedNeedTheUsersAgreement() async throws {
        let service = try service([[wantList()], [wantList()], []])
        service.editionsByBookResult = []
        await migrate()
        XCTAssertFalse(migration.plan.notMigrated.isEmpty)

        await migration.deleteLegacyLists(confirmed: true)
        XCTAssertTrue(service.deleteListCalls.isEmpty)

        migration.acknowledgeUnmigrated()
        await migration.deleteLegacyLists(confirmed: true)
        XCTAssertEqual(service.deleteListCalls, [50])
    }

    func testAListThatGainedABookAfterThePreviewIsKept() async throws {
        let service = try service([[wantList()], [wantList(books: [3, 4])], [wantList(books: [3, 4])]])
        await migrate()

        await migration.deleteLegacyLists(confirmed: true)

        XCTAssertTrue(service.deleteListCalls.isEmpty)
        XCTAssertNotNil(migration.cleanupNotice)
        XCTAssertFalse(migration.canDeleteLegacyLists, "A new preview is needed first")
    }

    func testAListThatWasNotInThePreviewIsKept() async throws {
        let added = makeList(id: 51, name: "[DJ] Owned · Hardback", listBooks: [])
        let service = try service([[wantList()], [wantList(), added], [added]])
        await migrate()
        await migration.deleteLegacyLists(confirmed: true)
        XCTAssertEqual(service.deleteListCalls, [50])
    }

    func testAFailedReadDeletesNothing() async throws {
        let service = try service([[wantList()]])
        await migrate()
        service.userListsError = URLError(.timedOut)
        await migration.deleteLegacyLists(confirmed: true)
        XCTAssertTrue(service.deleteListCalls.isEmpty)
        XCTAssertNotNil(migration.detectionError)
    }

    func testAPartlyReadListIsNotMigrated() async throws {
        let service = try service([[
            makeList(id: 50, name: "[DJ] Want · Hardback", listBooks: [makeListBook(id: 3, bookId: 3)], booksCount: 4)
        ]])
        await migration.prepareMigration()
        guard case .failed = migration.phase else { return XCTFail("Expected failed, got \(migration.phase)") }
        await migration.runMigration()
        XCTAssertTrue(service.addEditionToListCalls.isEmpty)
    }

    func testAPartlyReadListIsNotDeleted() async throws {
        let short = makeList(id: 50, name: "[DJ] Want · Hardback", listBooks: [makeListBook(id: 3, bookId: 3)], booksCount: 4)
        let service = try service([[wantList()], [short], [short]])
        await migrate()
        await migration.deleteLegacyLists(confirmed: true)
        XCTAssertTrue(service.deleteListCalls.isEmpty, "Three books in it were never read")
        XCTAssertNotNil(migration.cleanupNotice)
    }

    func testAListWithoutACountIsNotDeleted() async throws {
        let uncounted = makeList(id: 50, name: "[DJ] Want · Hardback", listBooks: [makeListBook(id: 3, bookId: 3)], booksCount: .some(nil))
        let service = try service([[uncounted], [uncounted], [uncounted]])
        await migrate()
        XCTAssertEqual(migration.phase, .finished, "It can still be migrated")
        await migration.deleteLegacyLists(confirmed: true)
        XCTAssertTrue(service.deleteListCalls.isEmpty)
        XCTAssertNotNil(migration.cleanupNotice)
    }

    func testAFailedDeleteIsReported() async throws {
        let service = try service([[wantList()], [wantList()], [wantList()]])
        await migrate()
        service.deleteListError = GraphQLClientError.httpError(statusCode: 500)
        await migration.deleteLegacyLists(confirmed: true)
        XCTAssertEqual(migration.cleanupFailures.count, 1)
        XCTAssertEqual(migration.legacyLists.map(\.listId), [50], "Still shown, so it can be tried again")
    }

    func testSigningOutStopsTheRestOfTheDeletes() async throws {
        let lists = [wantList(), wantList(id: 52)]
        let service = try service([lists, lists])
        await migrate()
        service.onDeleteList = { [migration] in migration.reset() }
        await migration.deleteLegacyLists(confirmed: true)
        XCTAssertEqual(service.deleteListCalls.count, 1)
    }
}
