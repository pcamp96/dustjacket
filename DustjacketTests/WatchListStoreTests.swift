import XCTest
@testable import Dustjacket

@MainActor
final class WatchListStoreTests: XCTestCase {
    private let store = WatchListStore.shared
    private var liveLoader: ((Int) async throws -> [String])!
    private var liveUser: Any?
    private var file: URL { URL.applicationSupportDirectory.appending(path: "Taste/watchlist-987654.json") }

    override func setUp() async throws {
        try await super.setUp()
        liveUser = UserDefaults.standard.object(forKey: SessionCleanup.signedInUserIdKey)
        UserDefaults.standard.set(987_654, forKey: SessionCleanup.signedInUserIdKey)
        liveLoader = store.loadTitles
        store.resetState()
        try? FileManager.default.removeItem(at: file)
    }

    override func tearDown() async throws {
        store.resetState()
        store.loadTitles = liveLoader
        try? FileManager.default.removeItem(at: file)
        UserDefaults.standard.set(liveUser, forKey: SessionCleanup.signedInUserIdKey)
        try await super.tearDown()
    }

    private func series(_ id: Int, _ name: String) -> HardcoverSeriesSearchResult {
        HardcoverSeriesSearchResult(id: id, name: name, booksCount: nil, authorName: nil)
    }

    func testRemovingASeriesOfflineKeepsTheOthers() async throws {
        store.loadTitles = { id in ["Shared", "Title \(id)"] }
        store.add(name: "American Girl", kind: .series)
        let id = try XCTUnwrap(store.watches.first?.id)
        for number in 1...3 { await store.attach(series(number, "Series \(number)"), to: id) }

        store.loadTitles = { _ in throw URLError(.notConnectedToInternet) }
        await store.detach(seriesId: 2, from: id)

        // Read back from disk, as after a relaunch.
        store.resetState()
        store.loadIfNeeded()
        let watch = try XCTUnwrap(store.watches.first)
        XCTAssertEqual(watch.hardcoverSeries.map(\.id), [1, 3])
        XCTAssertEqual(watch.knownTitles, ["Shared", "Title 1", "Title 3"])
    }

    func testAListSavedByAnOlderVersionStillOpensAndLosesNothingOffline() async throws {
        let id = UUID()
        let old = """
        [{"id":"\(id.uuidString)","name":"Star Trek","kind":"series","aliases":[],\
        "hardcoverSeries":[{"id":1,"name":"One"},{"id":2,"name":"Two"}],"knownTitles":["A","B"]}]
        """
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(old.utf8).write(to: file)
        store.loadTitles = { _ in throw URLError(.notConnectedToInternet) }
        store.loadIfNeeded()

        await store.detach(seriesId: 2, from: id)
        XCTAssertEqual(store.watches.first?.hardcoverSeries.map(\.id), [1])
        XCTAssertEqual(store.watches.first?.knownTitles, ["A", "B"], "Not known which came from which, so none are dropped")

        store.loadTitles = { _ in ["A"] }
        await store.detach(seriesId: 2, from: id)
        XCTAssertEqual(store.watches.first?.knownTitles, ["A"], "Sorted out once Hardcover answers")
    }

    func testRemovingTheLastSeriesRemovesItsTitles() async throws {
        store.loadTitles = { _ in ["A"] }
        store.add(name: "Star Trek", kind: .series)
        let id = try XCTUnwrap(store.watches.first?.id)
        await store.attach(series(1, "One"), to: id)
        await store.detach(seriesId: 1, from: id)
        XCTAssertEqual(store.watches.first?.knownTitles, [])
    }
}
