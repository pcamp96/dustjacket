import XCTest
import SwiftData
@testable import Dustjacket

@MainActor
final class SessionCleanupTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        resetSharedState()
    }

    override func tearDown() async throws {
        resetSharedState()
        try await super.tearDown()
    }

    func testSignOutClearsPersistedStateAndManagerCaches() async throws {
        let container = try makeInMemoryModelContainer()
        let context = container.mainContext

        context.insert(CachedBook(hardcoverID: 1, title: "Cached"))
        context.insert(CachedEdition(hardcoverID: 2, bookHardcoverID: 1))
        context.insert(CachedListEdition(kind: "owned", entry: EditionListEntry(bookId: 1, editionId: 2, listBookId: 3, format: .hardback)))
        context.insert(
            PendingMutation(
                mutationType: "insert_list_book",
                payload: try JSONEncoder().encode(MutationPayload(bookId: 1, listId: 3))
            )
        )
        try context.save()

        LibraryManager.shared.addBookOptimistically(Book(from: makeBookModel(id: 1, title: "Live")))

        SessionCleanup.signOut(context: context)

        XCTAssertTrue(LibraryManager.shared.books.isEmpty)
        XCTAssertEqual(try context.fetch(FetchDescriptor<CachedBook>()).count, 0)
        XCTAssertEqual(try context.fetch(FetchDescriptor<CachedEdition>()).count, 0)
        XCTAssertEqual(try context.fetch(FetchDescriptor<CachedListEdition>()).count, 0)
        XCTAssertEqual(try context.fetch(FetchDescriptor<PendingMutation>()).count, 0)
    }

    func testSignOutClearsPendingImportsAndRecentSearches() async throws {
        let container = try makeInMemoryModelContainer()
        let context = container.mainContext
        context.insert(PendingEditionImportRecord(isbn: "9780000000002", sourceRawValue: "scan"))
        try context.save()
        RecentSearches(queries: ["dune"]).save()

        SessionCleanup.signOut(context: context)

        XCTAssertEqual(try context.fetch(FetchDescriptor<PendingEditionImportRecord>()).count, 0)
        XCTAssertEqual(RecentSearches.load().queries, [])
    }
}
