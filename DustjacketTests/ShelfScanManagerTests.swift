import UIKit
import XCTest
@testable import Dustjacket

/// A scan's life: saving after each step, carrying on after a lock, a pause or a closed app, stopping early, and
/// keeping the screen awake only while it works.
@MainActor
final class ShelfScanManagerTests: XCTestCase {
    private var root: URL!
    private var savedUser: Int?

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        savedUser = SessionCleanup.signedInUserId
        UserDefaults.standard.set(7, forKey: SessionCleanup.signedInUserIdKey)
        UserDefaults.standard.set(ShelfScanManager.Detail.maximum.rawValue, forKey: ShelfScanManager.Detail.storageKey)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        UserDefaults.standard.set(savedUser, forKey: SessionCleanup.signedInUserIdKey)
        UserDefaults.standard.removeObject(forKey: ShelfScanManager.Detail.storageKey)
    }

    // MARK: - Stand-ins

    /// Two shelves of three books. Section 0 is the top shelf. A section waits while its gate is closed.
    @MainActor
    private final class Shelf {
        static let shelves = [["Dune", "Emma", "Ulysses"], ["Beloved", "Middlemarch", "Persuasion"]]
        var sectionsRead: [Int] = []
        var closed: Set<Int> = []
        var failures: [Int: [Error]] = [:]
        var canRead = true

        nonisolated static let boxes: [RecognizedTextBox] = [0.1, 0.6].enumerated().flatMap { row, y in
            (0..<3).map { index in
                let x = 0.3 + CGFloat(index) * 0.1
                return RecognizedTextBox(text: "XKCD \(row)\(index)", box: CGRect(x: x, y: y, width: 0.02, height: 0.2),
                                         line: TextLine(start: CGPoint(x: x, y: y), end: CGPoint(x: x, y: y + 0.2), thickness: 0.02))
            }
        }

        var reader: ShelfScanReader {
            ShelfScanReader(
                findText: { _ in Self.boxes },
                canReadImages: { self.canRead },
                read: { _, _, _, _ in try await self.read() }
            )
        }

        /// Sections start in order, one per call that hasn't been read yet.
        private var started: [Int] = []
        private func read() async throws -> ShelfReader.Reading {
            let section = [0, 1].first { !started.contains($0) && !sectionsRead.contains($0) } ?? 0
            started.append(section)
            defer { started.removeAll { $0 == section } }
            while closed.contains(section) {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(5))
            }
            if let error = failures[section]?.first {
                failures[section]?.removeFirst()
                throw error
            }
            sectionsRead.append(section)
            return ShelfReader.Reading(
                guesses: Self.shelves[section].enumerated().map { SpineGuess(title: $1, shelfRow: 1, position: $0 + 1, confidence: .high) },
                sectionLabels: [],
                engine: .cloud
            )
        }
    }

    private final class Catalogue: TasteDataSource, @unchecked Sendable {
        var searches: [String] = []
        var failing = false
        func fetchTasteLibrary() async throws -> [TasteBook] { [] }
        func fetchTasteBooks(ids: [Int]) async throws -> [TasteBook] { [] }
        func searchBooks(query: String, page: Int, perPage: Int) async throws -> [HardcoverSearchResult] {
            if failing { throw URLError(.notConnectedToInternet) }
            searches.append(query)
            return [HardcoverSearchResult(id: abs(query.hashValue % 100_000) + 1, title: query, slug: nil, imageURL: nil, authorNames: [])]
        }
    }

    private var awake: [Bool] = []

    private func makeManager(_ shelf: Shelf, _ catalogue: Catalogue) -> ShelfScanManager {
        ShelfScanManager(
            purpose: .addToLibrary,
            dataSource: catalogue,
            loadEditions: { _ in [] },
            reader: shelf.reader,
            store: ShelfScanStore(root: root),
            lookups: ShelfLookupCache(file: root.appending(path: "lookups.json")),
            setKeepAwake: { [weak self] in self?.awake.append($0) }
        )
    }

    private static let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).image { UIColor.gray.setFill(); $0.fill(CGRect(x: 0, y: 0, width: 40, height: 30)) }

    private func wait(_ what: String, _ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<600 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for: \(what)")
        throw CancellationError()
    }

    private func titles(_ manager: ShelfScanManager) -> Set<String> { Set(manager.items.compactMap(\.match?.title)) }

    // MARK: - Tests

    func testBooksShowWhileTheRestIsStillBeingRead() async throws {
        let shelf = Shelf(), catalogue = Catalogue()
        shelf.closed = [1]
        let manager = makeManager(shelf, catalogue)
        manager.start(Self.image)
        try await wait("the top shelf") { self.titles(manager) == ["Dune", "Emma", "Ulysses"] }
        XCTAssertTrue(manager.phase.isWorking)
        XCTAssertEqual(manager.items.first?.positionText, "Top shelf, far left")
        shelf.closed = []
        try await wait("the end") { manager.phase == .finished }
        XCTAssertEqual(titles(manager).count, 6)
        XCTAssertEqual(awake, [true, false])
    }

    func testAClosedAppCarriesOnWhereItWas() async throws {
        let shelf = Shelf(), catalogue = Catalogue()
        shelf.closed = [1]
        let before = makeManager(shelf, catalogue)
        before.start(Self.image)
        try await wait("the top shelf") { self.titles(before).count == 3 }
        try await Task.sleep(for: .milliseconds(200))
        // The app is gone: nothing gets to tidy up. A new one starts from the disk.
        let store = ShelfScanStore(root: root)
        let purpose = await store.purposeToReopen(account: 7)
        XCTAssertEqual(purpose, .addToLibrary)
        let secondShelf = Shelf(), secondCatalogue = Catalogue()
        secondShelf.sectionsRead = [0]
        let after = makeManager(secondShelf, secondCatalogue)
        await after.loadSavedScan()
        XCTAssertEqual(titles(after), ["Dune", "Emma", "Ulysses"])
        XCTAssertNotNil(after.photo)
        try await wait("the end") { after.phase == .finished }
        XCTAssertEqual(secondShelf.sectionsRead, [0, 1], "The finished section isn't read again")
        XCTAssertEqual(Set(secondCatalogue.searches), ["Beloved", "Middlemarch", "Persuasion"], "Finished lookups aren't repeated")
        XCTAssertEqual(titles(after).count, 6)
        before.leave()
    }

    func testASectionIsSavedAsSoonAsItIsRead() async throws {
        let shelf = Shelf(), catalogue = Catalogue()
        shelf.closed = [1]
        catalogue.failing = true  // No lookup succeeds, so only the reading itself can save.
        let manager = makeManager(shelf, catalogue)
        manager.start(Self.image)
        try await wait("the top shelf") { manager.items.contains { $0.guess.title == "Dune" } }
        try await Task.sleep(for: .milliseconds(200))
        let saved = await ShelfScanStore(root: root).record(purpose: .addToLibrary, account: 7)
        XCTAssertEqual(saved?.readings.map(\.tile.index), [0])
        XCTAssertEqual(saved?.unreadTiles.map(\.index), [1])
        manager.leave()
    }

    func testLeavingKeepsTheScanForLater() async throws {
        let shelf = Shelf(), catalogue = Catalogue()
        shelf.closed = [1]
        let manager = makeManager(shelf, catalogue)
        manager.start(Self.image)
        try await wait("the top shelf") { self.titles(manager).count == 3 }
        manager.leave()
        XCTAssertNil(manager.photo)
        XCTAssertEqual(manager.savedScan?.bookCount, 3)
        XCTAssertEqual(manager.savedScan?.isUnfinished, true)
        XCTAssertEqual(awake.last, false)
        try await Task.sleep(for: .milliseconds(200))
        // Left on purpose, so it isn't pushed on screen at the next launch.
        let purpose = await ShelfScanStore(root: root).purposeToReopen(account: 7)
        XCTAssertNil(purpose)
        shelf.closed = []
        await manager.openSavedScan()
        try await wait("the end") { manager.phase == .finished }
        XCTAssertEqual(titles(manager).count, 6)
    }

    func testStoppingKeepsWhatWasFoundAndCanGoOn() async throws {
        let shelf = Shelf(), catalogue = Catalogue()
        shelf.closed = [1]
        let manager = makeManager(shelf, catalogue)
        manager.start(Self.image)
        try await wait("the top shelf") { self.titles(manager).count == 3 }
        manager.stop()
        try await wait("the stop") { manager.phase == .finished }
        XCTAssertEqual(titles(manager).count, 3)
        XCTAssertEqual(manager.unreadSectionCount, 1)
        XCTAssertEqual(awake.last, false)
        shelf.closed = []
        manager.keepScanning()
        try await wait("the end") { manager.phase == .finished && manager.unreadSectionCount == 0 }
        XCTAssertEqual(titles(manager).count, 6)
    }

    func testAFailureInTheBackgroundIsNotHeldAgainstTheSection() async throws {
        let shelf = Shelf(), catalogue = Catalogue()
        shelf.closed = [1]
        let manager = makeManager(shelf, catalogue)
        manager.start(Self.image)
        try await wait("the top shelf") { self.titles(manager).count == 3 }
        manager.appDidEnterBackground()
        XCTAssertEqual(awake.last, false, "A locked phone isn't kept awake")
        // Twice would mark the section unreadable, had it failed in front of the user.
        shelf.failures[1] = [URLError(.networkConnectionLost), URLError(.networkConnectionLost)]
        shelf.closed = []
        try await wait("the failure") { shelf.failures[1]?.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(manager.phase.isWorking)
        manager.appDidBecomeActive()
        XCTAssertEqual(awake.last, true)
        try await wait("the end") { manager.phase == .finished }
        XCTAssertEqual(titles(manager).count, 6)
        XCTAssertEqual(awake.last, false)
    }

    func testAFailedSectionIsTriedAgain() async throws {
        let shelf = Shelf(), catalogue = Catalogue()
        shelf.failures = [0: [AIError.failed("busy")]]
        let manager = makeManager(shelf, catalogue)
        manager.start(Self.image)
        try await wait("the end") { manager.phase == .finished }
        XCTAssertEqual(titles(manager).count, 6)
    }

    func testRunningOutOfRequestsLeavesTheRestForLater() async throws {
        let shelf = Shelf(), catalogue = Catalogue()
        shelf.failures = [1: [AIError.quotaReached]]
        let manager = makeManager(shelf, catalogue)
        manager.start(Self.image)
        try await wait("the end") { manager.phase == .finished }
        XCTAssertEqual(titles(manager).count, 3)
        XCTAssertEqual(manager.unreadSectionCount, 1)
    }

    func testLookupsWithoutAConnectionCanBeTriedAgain() async throws {
        let shelf = Shelf(), catalogue = Catalogue()
        catalogue.failing = true
        let manager = makeManager(shelf, catalogue)
        manager.start(Self.image)
        try await wait("the end") { manager.phase == .finished }
        XCTAssertEqual(titles(manager).count, 0)
        XCTAssertEqual(manager.remainingSearchCount, 6)
        catalogue.failing = false
        manager.searchMore()
        try await wait("the lookups") { manager.phase == .finished && self.titles(manager).count == 6 }
    }

    func testASecondScanOfTheShelfAsksHardcoverNothing() async throws {
        let shelf = Shelf(), catalogue = Catalogue()
        let manager = makeManager(shelf, catalogue)
        manager.start(Self.image)
        try await wait("the first scan") { manager.phase == .finished }
        XCTAssertEqual(catalogue.searches.count, 6)
        shelf.sectionsRead = []
        manager.start(Self.image)
        try await wait("the second scan") { manager.phase == .finished && self.titles(manager).count == 6 }
        XCTAssertEqual(catalogue.searches.count, 6)
    }

    func testSignOutLeavesNoScanBehind() async throws {
        let shelf = Shelf(), catalogue = Catalogue()
        shelf.closed = [1]
        let manager = makeManager(shelf, catalogue)
        manager.start(Self.image)
        try await wait("the top shelf") { self.titles(manager).count == 3 }
        try await Task.sleep(for: .milliseconds(200))
        ShelfScanStore.removeAll(root: root)
        UserDefaults.standard.removeObject(forKey: SessionCleanup.signedInUserIdKey)
        shelf.closed = []
        try await wait("the end") { manager.phase == .finished }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "7").path))
    }
}
