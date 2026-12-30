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

    func testSignOutRemovesATasteProfileThatWasNotOpened() throws {
        let folder = URL.applicationSupportDirectory.appending(path: "Taste", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let profile = folder.appending(path: "profile-7.json")
        let embeddings = folder.appending(path: "embeddings-7.json")
        let watchList = folder.appending(path: "watchlist-7.json")
        for file in [profile, embeddings, watchList] { try Data("[]".utf8).write(to: file) }
        defer { try? FileManager.default.removeItem(at: watchList) }

        let container = try makeInMemoryModelContainer()
        SessionCleanup.signOut(context: container.mainContext)

        XCTAssertFalse(FileManager.default.fileExists(atPath: profile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: embeddings.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: watchList.path), "The watch list is kept for its account")
    }

    func testSigningOutDuringATasteBuildSavesNothing() async throws {
        let taste = TasteManager.shared
        taste.resetState()
        let source = SlowTasteSource()
        taste.configure(dataSource: source)
        let build = Task { await taste.prepareProfile(forceRebuild: true) }
        await waitUntil { source.started }

        taste.resetState()
        source.finish()
        let result = await build.value

        XCTAssertNil(result)
        XCTAssertNil(taste.profile)
        let folder = URL.applicationSupportDirectory.appending(path: "Taste", directoryHint: .isDirectory)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        XCTAssertFalse(files.contains { $0.hasPrefix("profile-") })
    }

    func testWordingChangedDuringATasteBuildIsKept() async throws {
        let taste = TasteManager.shared
        taste.resetState()
        defer { taste.resetState() }
        let source = SlowTasteSource()
        taste.configure(dataSource: source)
        for wording in ["First", "Second"] {
            let build = Task { await taste.prepareProfile(forceRebuild: true) }
            await waitUntil { source.started }
            taste.setUserSummary(wording)
            source.finish()
            _ = await build.value
        }
        // There was no profile yet to hold "First". "Second" was written during a rebuild.
        XCTAssertEqual(taste.profile?.userSummary, "Second")
    }

    func testAnOlderTasteProfileIsRebuiltButKeepsThePersonsWording() async throws {
        let userKey = SessionCleanup.signedInUserIdKey
        let liveUser = UserDefaults.standard.object(forKey: userKey)
        UserDefaults.standard.set(987_655, forKey: userKey)
        let file = URL.applicationSupportDirectory.appending(path: "Taste/profile-987655.json")
        let taste = TasteManager.shared
        taste.resetState()
        defer {
            taste.resetState()
            try? FileManager.default.removeItem(at: file)
            UserDefaults.standard.set(liveUser, forKey: userKey)
        }

        // A recent profile from version 1, changed by hand so that only the version makes it old.
        var old = TasteProfileBuilder.build(library: [], previousTraits: [:], userId: 987_655)
        old.version = 1
        old.generatedSummary = "Written without authors"
        old.userSummary = "I like short books"
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(old).write(to: file)

        let source = SlowTasteSource()
        taste.configure(dataSource: source)
        let build = Task { await taste.prepareProfile() }
        await waitUntil { source.started }
        source.finish()
        let rebuilt = await build.value

        XCTAssertEqual(rebuilt?.version, TasteProfile.currentVersion)
        XCTAssertEqual(rebuilt?.userSummary, "I like short books")
        XCTAssertNotEqual(rebuilt?.generatedSummary, "Written without authors")
    }

    /// Holds the library read open until `finish()`, and ignores cancellation as a reply already on its way would.
    private final class SlowTasteSource: TasteDataSource, @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Never>?
        var started: Bool { lock.withLock { continuation != nil } }

        func finish() {
            lock.withLock {
                defer { continuation = nil }
                return continuation
            }?.resume()
        }

        func fetchTasteLibrary() async throws -> [TasteBook] {
            await withCheckedContinuation { waiting in lock.withLock { continuation = waiting } }
            return []
        }
        func fetchTasteBooks(ids: [Int]) async throws -> [TasteBook] { [] }
        func searchBooks(query: String, page: Int, perPage: Int) async throws -> [HardcoverSearchResult] { [] }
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
