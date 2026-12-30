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
        /// A photo with no text and no books.
        var isBlank = false
        var engine = AIEngine.cloud

        nonisolated static let boxes: [RecognizedTextBox] = [0.1, 0.6].enumerated().flatMap { row, y in
            (0..<3).map { index in
                let x = 0.3 + CGFloat(index) * 0.1
                return RecognizedTextBox(text: "XKCD \(row)\(index)", box: CGRect(x: x, y: y, width: 0.02, height: 0.2),
                                         line: TextLine(start: CGPoint(x: x, y: y), end: CGPoint(x: x, y: y + 0.2), thickness: 0.02))
            }
        }

        var reader: ShelfScanReader {
            ShelfScanReader(
                findText: { _ in await self.isBlank ? [] : Self.boxes },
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
            try Task.checkCancellation()
            if let error = failures[section]?.first {
                failures[section]?.removeFirst()
                throw error
            }
            sectionsRead.append(section)
            return ShelfReader.Reading(
                guesses: isBlank ? [] : Self.shelves[section].enumerated().map { SpineGuess(title: $1, shelfRow: 1, position: $0 + 1, confidence: .high) },
                sectionLabels: [],
                engine: engine
            )
        }
    }

    private final class Catalogue: TasteDataSource, @unchecked Sendable {
        var searches: [String] = []
        var failing = false
        var tasteRequests = 0
        func fetchTasteLibrary() async throws -> [TasteBook] { tasteRequests += 1; return [] }
        func fetchTasteBooks(ids: [Int]) async throws -> [TasteBook] { tasteRequests += 1; return [] }
        func searchBooks(query: String, page: Int, perPage: Int) async throws -> [HardcoverSearchResult] {
            if failing { throw URLError(.notConnectedToInternet) }
            searches.append(query)
            return [HardcoverSearchResult(id: abs(query.hashValue % 100_000) + 1, title: query, slug: nil, imageURL: nil, authorNames: [])]
        }
    }

    /// Holds each lookup until it is let go, and finds only exact titles.
    @MainActor
    private final class HeldCatalogue: TasteDataSource {
        var asked: [String] = []
        var held: [CheckedContinuation<Void, Never>] = []
        nonisolated func fetchTasteLibrary() async throws -> [TasteBook] { [] }
        nonisolated func fetchTasteBooks(ids: [Int]) async throws -> [TasteBook] { [] }
        nonisolated func searchBooks(query: String, page: Int, perPage: Int) async throws -> [HardcoverSearchResult] {
            await wait(query)
            return query == "Middlemarch" ? [HardcoverSearchResult(id: 5, title: query, slug: nil, imageURL: nil, authorNames: [])] : []
        }
        private func wait(_ query: String) async {
            asked.append(query)
            await withCheckedContinuation { held.append($0) }
        }
        func letGo() {
            held.forEach { $0.resume() }
            held = []
        }
    }

    private var awake: [Bool] = []

    private func makeManager(
        _ shelf: Shelf,
        _ catalogue: Catalogue,
        purpose: ShelfScanManager.Purpose = .addToLibrary,
        looksUpBooks: Bool? = nil,
        loadEditions: @escaping @MainActor (Int) async throws -> [Edition] = { _ in [] }
    ) -> ShelfScanManager {
        ShelfScanManager(
            purpose: purpose,
            dataSource: catalogue,
            loadEditions: loadEditions,
            reader: shelf.reader,
            store: ShelfScanStore(root: root),
            lookups: ShelfLookupCache(file: root.appending(path: "lookups.json")),
            looksUpBooks: looksUpBooks,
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
        XCTAssertEqual(saved?.readings.count, 1)
        XCTAssertEqual(saved?.unreadTiles.count, 1)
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

    // MARK: - Reopening

    /// What the app does at launch: finds a scan to reopen, and opens it. Nil when it stays on the start screen.
    private func launch(_ shelf: Shelf) async -> ShelfScanManager? {
        guard await ShelfScanStore(root: root).purposeToReopen(account: 7) != nil else { return nil }
        let manager = makeManager(shelf, Catalogue())
        await manager.loadSavedScan()
        return manager
    }

    func testAScanThatKeepsClosingTheAppIsOfferedInsteadOfReopened() async throws {
        let shelf = Shelf()
        shelf.closed = [0, 1]  // No section ever finishes, as when reading one closes the app.
        let first = makeManager(shelf, Catalogue())
        first.start(Self.image)
        try await wait("the text") { if case .readingSections = first.phase { true } else { false } }
        try await Task.sleep(for: .milliseconds(200))

        let second = await launch(shelf)
        XCTAssertEqual(second?.phase.isWorking, true, "The first launch carries on")
        try await Task.sleep(for: .milliseconds(200))
        let third = await launch(shelf)
        XCTAssertNil(third, "The second launch doesn't: nothing was read since")

        let screen = makeManager(shelf, Catalogue())
        await screen.loadSavedScan()
        XCTAssertEqual(screen.phase, .idle)
        XCTAssertEqual(screen.savedScan?.isUnfinished, true)
        // Opened by hand, and closing the app again, it still doesn't come back by itself.
        await screen.openSavedScan()
        XCTAssertTrue(screen.phase.isWorking)
        try await Task.sleep(for: .milliseconds(200))
        let fourth = await launch(shelf)
        XCTAssertNil(fourth)
        shelf.closed = []
        try await wait("the end") { screen.phase == .finished }
        for manager in [first, second, screen] { manager?.leave() }
    }

    func testAScanThatGetsFurtherIsReopenedAgain() async throws {
        let shelf = Shelf()
        shelf.closed = [0, 1]
        let first = makeManager(shelf, Catalogue())
        first.start(Self.image)
        try await wait("the text") { if case .readingSections = first.phase { true } else { false } }
        try await Task.sleep(for: .milliseconds(200))
        let nextShelf = Shelf()
        nextShelf.closed = [1]
        let second = await launch(nextShelf)
        try await wait("the top shelf") { nextShelf.sectionsRead == [0] }
        try await Task.sleep(for: .milliseconds(200))
        let third = await launch(nextShelf)
        XCTAssertNotNil(third)
        for manager in [first, second, third] { manager?.leave() }
    }

    func testLookupsDontCountWhileSectionsKeepClosingTheApp() async throws {
        // A lookup takes a moment and a section much longer, so every launch would get one done before closing.
        let shelf = Shelf()
        shelf.closed = [1]
        let first = makeManager(shelf, Catalogue())
        first.start(Self.image)
        try await wait("the top shelf") { self.titles(first).count == 3 }
        try await Task.sleep(for: .milliseconds(200))
        // Put it back to where the lookups are still to do.
        let store = ShelfScanStore(root: root)
        let found = await store.record(purpose: .addToLibrary, account: 7)
        var saved = try XCTUnwrap(found)
        saved.searchedIDs = []
        for index in saved.items.indices { saved.items[index].match = nil }
        await store.save(saved, purpose: .addToLibrary)
        let nextShelf = Shelf()
        nextShelf.sectionsRead = [0]
        nextShelf.closed = [1]
        let second = await launch(nextShelf)
        try await wait("the lookups") { second.map { self.titles($0).count } == 3 }
        try await Task.sleep(for: .milliseconds(200))
        let third = await launch(nextShelf)
        XCTAssertNil(third)
        for manager in [first, second] { manager?.leave() }
    }

    func testAPhotoWithNoTitlesIsNotScannedAgainAtLaunch() async throws {
        let shelf = Shelf()
        shelf.isBlank = true
        let manager = makeManager(shelf, Catalogue())
        manager.start(Self.image)
        try await wait("the failure") { if case .failed = manager.phase { true } else { false } }
        try await Task.sleep(for: .milliseconds(200))
        let next = await launch(shelf)
        XCTAssertNil(next)
        manager.leave()
        XCTAssertEqual(manager.phase, .idle)
        XCTAssertNil(manager.savedScan, "There's nothing in it to come back to")
    }

    // MARK: - Editions

    private static func edition(of bookId: Int) -> Edition {
        Edition(from: makeEdition(id: bookId * 10, bookId: bookId))
    }

    private func editionsPicked(_ manager: ShelfScanManager) -> Int {
        manager.addCandidates.filter { item in
            if case .chosen = item.match.flatMap({ manager.editionPicks[$0.bookId] }) { true } else { false }
        }.count
    }

    func testStoppingEarlyStillPicksEditions() async throws {
        let shelf = Shelf()
        shelf.closed = [1]
        let manager = makeManager(shelf, Catalogue(), loadEditions: { [Self.edition(of: $0)] })
        manager.start(Self.image)
        try await wait("the top shelf") { self.titles(manager).count == 3 }
        manager.stop()
        try await wait("the stop") { manager.phase == .finished }
        XCTAssertEqual(editionsPicked(manager), 3)
        XCTAssertEqual(manager.unreadSectionCount, 1)
        XCTAssertEqual(shelf.sectionsRead, [0], "Stopping doesn't read on")
    }

    func testStoppingWhileEditionsLoadEndsTheScanAndTheRestCanBeFound() async throws {
        let shelf = Shelf()
        var loads = 0, isHeld = true
        let manager = makeManager(shelf, Catalogue(), loadEditions: { id in
            loads += 1
            // Like a reply already on its way: it arrives even though the scan was stopped.
            while isHeld, loads == 2 { await Task.detached { try? await Task.sleep(for: .milliseconds(5)) }.value }
            return [Self.edition(of: id)]
        })
        manager.start(Self.image)
        try await wait("the second book's editions") { loads == 2 }
        manager.stop()
        try await wait("the stop") { manager.phase == .finished }
        isHeld = false
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(manager.phase, .finished, "The load that was cut off doesn't bring the progress back")
        XCTAssertEqual(editionsPicked(manager), 1)
        XCTAssertEqual(manager.booksMissingEditions, 5)
        XCTAssertFalse(manager.editionPicks.values.contains(.loading))
        XCTAssertEqual(awake.last, false)
        manager.findEditions()
        try await wait("the rest") { manager.phase == .finished && manager.booksMissingEditions == 0 }
        XCTAssertEqual(editionsPicked(manager), 6)
    }

    func testEditionsThatFailedCanBeFoundAfterReopening() async throws {
        let shelf = Shelf()
        let manager = makeManager(shelf, Catalogue(), loadEditions: { _ in throw URLError(.notConnectedToInternet) })
        manager.start(Self.image)
        try await wait("the end") { manager.phase == .finished }
        XCTAssertEqual(manager.booksMissingEditions, 6)
        try await Task.sleep(for: .milliseconds(200))
        let next = makeManager(shelf, Catalogue(), loadEditions: { [Self.edition(of: $0)] })
        await next.loadSavedScan()
        XCTAssertEqual(next.phase, .finished)
        XCTAssertEqual(next.booksMissingEditions, 6)
        next.findEditions()
        try await wait("the editions") { next.phase == .finished && next.booksMissingEditions == 0 }
    }

    func testAnEditionThePersonPicksIsNotReplacedByTheGuess() async throws {
        for loadFails in [false, true] {
            let mine = Edition(from: makeEdition(id: 77, bookId: 1, title: "Mine"))
            var held: [CheckedContinuation<Void, Never>] = []
            let manager = makeManager(Shelf(), Catalogue()) { bookId in
                await withCheckedContinuation { held.append($0) }
                if loadFails { throw URLError(.timedOut) }
                return [Edition(from: makeEdition(id: 1000 + bookId, bookId: bookId))]
            }
            manager.start(Self.image)
            try await wait("an edition request") { !held.isEmpty }
            let bookId = try XCTUnwrap(manager.addCandidates.first?.match?.bookId)
            manager.setEdition(mine, forBookId: bookId)
            while manager.phase != .finished {
                held.forEach { $0.resume() }
                held = []
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(manager.chosenEdition(for: bookId)?.id, 77, loadFails ? "after a failed load" : "after a load")
            manager.leave()
        }
    }

    func testTwoBooksCorrectedInARowBothGetAnEdition() async throws {
        var held: [CheckedContinuation<Void, Never>] = []
        let manager = makeManager(Shelf(), Catalogue()) { bookId in
            if bookId >= 900_000 { await withCheckedContinuation { held.append($0) } }
            return [Edition(from: makeEdition(id: 1000 + bookId, bookId: bookId))]
        }
        manager.start(Self.image)
        try await wait("the scan") { manager.phase == .finished }

        let first = manager.items[0].id, second = manager.items[1].id
        manager.rematch(itemID: first, to: HardcoverSearchResult(id: 900_001, title: "One", slug: nil, imageURL: nil, authorNames: []))
        try await wait("the first edition request") { !held.isEmpty }
        manager.rematch(itemID: second, to: HardcoverSearchResult(id: 900_002, title: "Two", slug: nil, imageURL: nil, authorNames: []))
        while manager.phase != .finished {
            held.forEach { $0.resume() }
            held = []
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(manager.chosenEdition(for: 900_001))
        XCTAssertNotNil(manager.chosenEdition(for: 900_002))
    }

    func testALookupThatFailsWhileLockedIsTriedAgain() async throws {
        let catalogue = Catalogue()
        catalogue.failing = true
        let shelf = Shelf()
        shelf.closed = [1]
        let manager = makeManager(shelf, catalogue)
        manager.start(Self.image)
        try await wait("the top shelf") { manager.items.count == 3 }
        for _ in 0..<3 {
            manager.appDidEnterBackground()
            try await Task.sleep(for: .milliseconds(700))
            manager.appDidBecomeActive()
        }
        catalogue.failing = false
        shelf.closed = []
        try await wait("the end") { manager.phase == .finished }
        XCTAssertEqual(titles(manager).count, 6, "Errors while locked don't use up a book's tries")
    }

    func testASpineReadBetterDuringItsLookupIsLookedUpAgain() async throws {
        let catalogue = HeldCatalogue(), shelf = Shelf()
        shelf.closed = [0]
        let place = CGRect(x: 0.3, y: 0.1, width: 0.02, height: 0.2)
        let line = TextLine(start: CGPoint(x: 0.3, y: 0.1), end: CGPoint(x: 0.3, y: 0.3), thickness: 0.02)
        let reader = ShelfScanReader(
            findText: { _ in [RecognizedTextBox(text: "MIDDLE MRCH", box: place, line: line)] },
            canReadImages: { true },
            read: { _, _, _, _ in
                while await shelf.closed.contains(0) { try await Task.sleep(for: .milliseconds(5)) }
                return ShelfReader.Reading(guesses: [SpineGuess(title: "Middlemarch", shelfRow: 1, position: 1, confidence: .high)], sectionLabels: [], engine: .cloud)
            }
        )
        let manager = ShelfScanManager(purpose: .addToLibrary, dataSource: catalogue, loadEditions: { _ in [] }, reader: reader,
                                       store: ShelfScanStore(root: root), lookups: ShelfLookupCache(file: root.appending(path: "lookups.json")), setKeepAwake: { _ in })
        manager.start(Self.image)
        try await wait("the rough lookup") { catalogue.asked == ["MIDDLE MRCH"] }
        shelf.closed = []
        try await wait("the better reading") { manager.items.first?.guess.title == "Middlemarch" }
        XCTAssertEqual(manager.items.count, 1)
        catalogue.letGo()
        try await wait("the better lookup") { catalogue.asked.count == 2 }
        catalogue.letGo()
        try await wait("the end") { manager.phase == .finished }
        XCTAssertEqual(catalogue.asked.last, "Middlemarch")
        XCTAssertEqual(titles(manager), ["Middlemarch"])
    }

    func testASectionTheSmallerModelReadCanBeReadAgain() async throws {
        let shelf = Shelf()
        shelf.engine = .onDevice
        let manager = makeManager(shelf, Catalogue())
        manager.start(Self.image)
        try await wait("the end") { manager.phase == .finished }
        XCTAssertEqual(manager.unreadSectionCount, 2, "Both are worth another try")

        shelf.engine = .cloud
        shelf.sectionsRead = []
        manager.keepScanning()
        try await wait("the second reading") { manager.phase == .finished }
        XCTAssertEqual(manager.unreadSectionCount, 0)
        XCTAssertEqual(shelf.sectionsRead.sorted(), [0, 1])
        XCTAssertEqual(manager.items.count, 6, "Read again, not listed twice")
    }

    func testASectionGivenUpCanBeReadAgain() async throws {
        let shelf = Shelf()
        shelf.failures = [1: [AIError.contextTooLarge]]
        let manager = makeManager(shelf, Catalogue())
        manager.start(Self.image)
        try await wait("the end") { manager.phase == .finished }
        XCTAssertEqual(manager.unreadSectionCount, 1)
        manager.keepScanning()
        try await wait("the rest") { manager.phase == .finished && manager.unreadSectionCount == 0 }
        XCTAssertEqual(titles(manager).count, 6)
    }

    func testASavedScanWithoutItsPhotoStillOpensWithItsBooks() async throws {
        let manager = makeManager(Shelf(), Catalogue())
        manager.start(Self.image)
        try await wait("the end") { manager.phase == .finished }
        manager.leave()
        let store = ShelfScanStore(root: root)
        try await Task.sleep(for: .milliseconds(200))
        try breakPhotos()

        let next = makeManager(Shelf(), Catalogue())
        await next.loadSavedScan()
        XCTAssertNotNil(next.savedScan)
        await next.openSavedScan()
        XCTAssertEqual(next.phase, .finished)
        XCTAssertTrue(next.isShowingScan)
        XCTAssertEqual(titles(next).count, 6)
        let kept = await store.record(purpose: .addToLibrary, account: 7)
        XCTAssertNotNil(kept)
    }

    func testASavedScanWithNeitherPhotoNorBooksSaysSoAndIsForgotten() async throws {
        let shelf = Shelf(), catalogue = Catalogue()
        shelf.closed = [0, 1]
        let manager = makeManager(shelf, catalogue)
        manager.start(Self.image)
        try await wait("the reading") { if case .readingSections = manager.phase { true } else { false } }
        manager.leave()
        try await Task.sleep(for: .milliseconds(200))
        try breakPhotos()

        let next = makeManager(shelf, catalogue)
        await next.loadSavedScan()
        await next.openSavedScan()
        guard case .failed = next.phase else { return XCTFail("Expected a message, got \(next.phase)") }
        XCTAssertTrue(next.isShowingScan, "The message is on screen")
        next.leave()
        XCTAssertNil(next.savedScan)
        XCTAssertFalse(next.isShowingScan)
        let kept = await ShelfScanStore(root: root).record(purpose: .addToLibrary, account: 7)
        XCTAssertNil(kept)
    }

    private func breakPhotos() throws {
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        let photos = files.filter { $0.pathExtension == "jpg" }
        XCTAssertFalse(photos.isEmpty)
        for photo in photos { try Data("not a photo".utf8).write(to: photo) }
    }

    // MARK: - A store shelf, read on the phone

    /// Three shelves of three spines, and a reader that knows which shelf it was given by its place in the photo.
    @MainActor
    private final class Store {
        var reads = 0, skims = 0, spinesPerShelf = 3
        private nonisolated static func spines(_ count: Int, y: CGFloat, height: CGFloat, name: (Int) -> String) -> [RecognizedTextBox] {
            (0..<count).map { index in
                let x = 0.2 + CGFloat(index) * 0.2
                return RecognizedTextBox(text: name(index), box: CGRect(x: x, y: y, width: 0.02, height: height),
                                         line: TextLine(start: CGPoint(x: x, y: y), end: CGPoint(x: x, y: y + height), thickness: 0.02))
            }
        }
        var reader: ShelfScanReader {
            ShelfScanReader(
                findText: { _ in await self.read() },
                findShelves: { _ in await self.skim() },
                canReadImages: { false },
                read: { _, _, _, _ in throw AIError.unavailable("No model may read a store shelf") }
            )
        }
        private func skim() -> [RecognizedTextBox] {
            skims += 1
            return [0.05, 0.4, 0.75].flatMap { Self.spines(spinesPerShelf, y: $0, height: 0.2) { "rough \($0)" } }
        }
        private func read() -> [RecognizedTextBox] {
            reads += 1
            let names = [["MIDDLEMARCH ELIOT", "PERSUASION AUSTEN", "BELOVED MORRISON"], ["ULYSSES JOYCE", "DUNE HERBERT", "EMMA AUSTEN"], ["WALDEN THOREAU", "SULA MORRISON", "KIM KIPLING"]][reads - 1]
            return Self.spines(3, y: 0.2, height: 0.5) { names[$0] }
        }
    }

    private func makeStoreManager(_ store: Store, _ catalogue: Catalogue, purpose: ShelfScanManager.Purpose = .discover) -> ShelfScanManager {
        ShelfScanManager(purpose: purpose, dataSource: catalogue, loadEditions: { _ in [] }, reader: store.reader,
                         store: ShelfScanStore(root: root), lookups: ShelfLookupCache(file: root.appending(path: "lookups.json")), setKeepAwake: { _ in })
    }

    func testAStoreScanReadsTheMiddleShelfAndAsksNobody() async throws {
        let store = Store(), catalogue = Catalogue()
        catalogue.failing = true  // No connection: it must not matter.
        let manager = makeStoreManager(store, catalogue)
        manager.start(Self.image)
        try await wait("the end") { manager.phase == .finished }
        XCTAssertEqual(manager.otherItems.map(\.guess.title), ["MIDDLEMARCH ELIOT", "PERSUASION AUSTEN", "BELOVED MORRISON"])
        XCTAssertEqual(catalogue.tasteRequests, 0)
        XCTAssertEqual([store.skims, store.reads], [1, 1])
        XCTAssertEqual(manager.items.first?.guess.shelfRow, 2, "The one nearest the middle")
        XCTAssertEqual(manager.otherShelves, [1, 3])
        XCTAssertNotNil(manager.firstResultSeconds)
        let place = try XCTUnwrap(manager.items.first?.guess.box)
        XCTAssertTrue((0.38...0.62).contains(place.midY), "Placed on the whole photo, not on the piece that was read")

        manager.readShelf(3)
        try await wait("the bottom shelf") { manager.phase == .finished && manager.items.count == 6 }
        XCTAssertEqual(manager.items.map(\.guess.shelfRow), [2, 2, 2, 3, 3, 3])
        XCTAssertEqual(manager.otherShelves, [1])
        XCTAssertEqual(manager.otherItemsByShelf.map(\.row), [3, 2], "The one just read comes first")
        XCTAssertEqual(manager.otherItemsByShelf.map(\.items.count), [3, 3])
        XCTAssertEqual(store.skims, 1)
        manager.leave()
    }

    /// No part of a photo may leave the phone: not in a new scan, nor in one an older version left unfinished.
    func testNoScanSendsThePhotoAnywhere() async throws {
        XCTAssertFalse(ShelfScanReader.readsWithModels)
        let live = ShelfScanReader.live
        XCTAssertFalse(live.canReadImages())
        do {
            _ = try await live.read(Self.image, nil, [], .wholePhoto)
            XCTFail("The app's own reader sent a photo to a model")
        } catch {}

        for purpose in [ShelfScanManager.Purpose.discover, .addToLibrary] {
            let shelf = Shelf()
            var reader = shelf.reader
            reader.canReadImages = live.canReadImages
            let titles = ["DUNE HERBERT", "EMMA AUSTEN", "ULYSSES JOYCE", "BELOVED MORRISON", "MIDDLEMARCH ELIOT", "PERSUASION AUSTEN"]
            let spines = zip(Shelf.boxes, titles).map { RecognizedTextBox(text: $1, box: $0.box, line: $0.line) }
            reader.findText = { _ in spines }
            func manager() -> ShelfScanManager {
                ShelfScanManager(purpose: purpose, dataSource: Catalogue(), loadEditions: { _ in [] }, reader: reader,
                                 store: ShelfScanStore(root: root), lookups: ShelfLookupCache(file: root.appending(path: "lookups.json")), setKeepAwake: { _ in })
            }
            let first = manager()
            first.start(Self.image)
            try await wait("a new scan") { first.phase == .finished }
            XCTAssertEqual(first.unreadSectionCount, 0, "Nothing offers to keep scanning")
            first.keepScanning()
            try await wait("keep scanning") { !first.phase.isWorking }
            try await Task.sleep(for: .milliseconds(200))

            // As a version that used the cloud leaves it: two sections planned, none read.
            let disk = ShelfScanStore(root: root)
            let found = await disk.record(purpose: purpose, account: 7)
            var saved = try XCTUnwrap(found)
            XCTAssertEqual(saved.unreadTiles.count, 2)
            saved.status = .working
            await disk.save(saved, purpose: purpose)
            let next = manager()
            await next.loadSavedScan()
            try await wait("the unfinished scan") { next.phase == .finished }
            XCTAssertEqual(shelf.sectionsRead, [])
            next.leave()
        }
    }

    func testTappingASpineLooksUpOnlyThatOne() async throws {
        let catalogue = Catalogue(), manager = makeStoreManager(Store(), catalogue)
        manager.start(Self.image)
        try await wait("the end") { manager.phase == .finished }
        let item = try XCTUnwrap(manager.otherItems.first)
        let book = try await manager.lookUp(item)
        XCTAssertEqual(book?.title, "MIDDLEMARCH ELIOT")
        XCTAssertEqual(catalogue.searches.count, 1)
        XCTAssertEqual(manager.items.first?.match?.bookId, book?.id, "The list shows it too")
        _ = try await manager.lookUp(item)
        XCTAssertEqual(catalogue.searches.count, 1, "Known now")
        XCTAssertEqual(manager.otherItems.count, 3, "It keeps its place")
        manager.leave()
    }

    func testAScanCutOffWhileReadingAnotherShelfCarriesOnThere() async throws {
        let store = Store(), manager = makeStoreManager(store, Catalogue())
        manager.start(Self.image)
        try await wait("the end") { manager.phase == .finished }
        try await Task.sleep(for: .milliseconds(200))
        let disk = ShelfScanStore(root: root)
        let found = await disk.record(purpose: .discover, account: 7)
        var saved = try XCTUnwrap(found)
        saved.shelfToRead = 1
        saved.status = .working
        await disk.save(saved, purpose: .discover)

        let next = makeStoreManager(store, Catalogue())
        await next.loadSavedScan()
        try await wait("the top shelf") { next.phase == .finished && next.items.count == 6 }
        XCTAssertEqual(next.otherShelves, [3])
        next.leave()
    }

    func testEachShelfAddedGetsItsOwnLookups() async throws {
        let store = Store(), first = makeStoreManager(store, Catalogue(), purpose: .addToLibrary)
        first.start(Self.image)
        try await wait("the first shelf") { first.phase == .finished }
        try await Task.sleep(for: .milliseconds(200))
        let disk = ShelfScanStore(root: root)
        let found = await disk.record(purpose: .addToLibrary, account: 7)
        var saved = try XCTUnwrap(found)
        saved.searchesUsed = 1_000
        await disk.save(saved, purpose: .addToLibrary)

        let catalogue = Catalogue(), next = makeStoreManager(store, catalogue, purpose: .addToLibrary)
        await next.loadSavedScan()
        try await wait("the saved scan") { next.phase == .finished }
        next.readShelf(3)
        try await wait("the next shelf") { next.phase == .finished && next.items.count == 6 }
        XCTAssertEqual(catalogue.searches.count, 3)
        XCTAssertEqual(next.items.filter { $0.match != nil }.count, 6)
        next.leave()
    }

    func testAPhotoTakenWithTheGuideIsCutToIt() async throws {
        let store = Store(), manager = makeStoreManager(store, Catalogue())
        manager.start(Self.image, isOneShelf: true)
        try await wait("the end") { manager.phase == .finished }
        XCTAssertEqual(store.skims, 0, "There's one shelf, so no need to look for more")
        XCTAssertTrue(manager.otherShelves.isEmpty)
        let photo = try XCTUnwrap(manager.photo)
        XCTAssertEqual(photo.size.height / photo.size.width, ShelfGuide.heightPerWidth, accuracy: 0.03)
        let taken = try XCTUnwrap(Self.image.cgImage)
        XCTAssertEqual(manager.photoMegapixels, Double(taken.width * taken.height) / 1_000_000, "The whole photo's size, not the cut one's")
        XCTAssertEqual(manager.shelfCount, 1)
        manager.leave()
    }

    /// Titles at one height and authors at another don't make two shelves inside the guide.
    func testTheGuideIsNeverSplitIntoShelves() async throws {
        let store = Store()
        var reader = store.reader
        // Too few books to tell from their places alone.
        let boxes = [("DUNE", "HERBERT"), ("EMMA", "AUSTEN"), ("ULYSSES", "JOYCE"), ("BELOVED", "MORRISON")].enumerated().flatMap { index, book in
            [(book.0 + " TALES", 0.1), (book.1, 0.7)].map { text, y in
                let x = 0.2 + CGFloat(index) * 0.2, y = CGFloat(y)
                return RecognizedTextBox(text: text, box: CGRect(x: x, y: y, width: 0.02, height: 0.2),
                                         line: TextLine(start: CGPoint(x: x, y: y * 0.4), end: CGPoint(x: x, y: (y + 0.2) * 0.4), thickness: 0.02))
            }
        }
        XCTAssertEqual(ShelfTiling.shelfBands(from: boxes)?.count, 2)
        reader.findText = { _ in boxes }
        let manager = ShelfScanManager(purpose: .discover, dataSource: Catalogue(), loadEditions: { _ in [] }, reader: reader,
                                       store: ShelfScanStore(root: root), lookups: ShelfLookupCache(file: root.appending(path: "lookups.json")), setKeepAwake: { _ in })
        manager.start(Self.image, isOneShelf: true)
        try await wait("the end") { manager.phase == .finished }
        XCTAssertEqual(manager.items.count, 4, "One row a book, with its author")
        XCTAssertEqual(Set(manager.items.map(\.guess.shelfRow)), [1])
        manager.leave()
    }

    func testAStoreScanNeedsNoEditions() async throws {
        let manager = makeManager(Shelf(), Catalogue(), purpose: .discover, looksUpBooks: true)
        manager.start(Self.image)
        try await wait("the end") { manager.phase == .finished }
        XCTAssertEqual(titles(manager).count, 6)
        XCTAssertEqual(manager.booksMissingEditions, 0)
        manager.leave()
    }

    func testAScanWithoutAModelIsNotCalledUnfinished() async throws {
        // Unread sections stay unread when no model can read them. The text's books are all there is.
        let shelf = Shelf()
        let manager = makeManager(shelf, Catalogue())
        manager.start(Self.image)
        try await wait("the end") { manager.phase == .finished }
        try await Task.sleep(for: .milliseconds(200))
        let store = ShelfScanStore(root: root)
        let found = await store.record(purpose: .addToLibrary, account: 7)
        var saved = try XCTUnwrap(found)
        saved.readings = []
        saved.isOnScreen = false
        await store.save(saved, purpose: .addToLibrary)
        let withModel = makeManager(shelf, Catalogue())
        await withModel.loadSavedScan()
        XCTAssertEqual(withModel.savedScan?.isUnfinished, true)
        shelf.canRead = false
        let without = makeManager(shelf, Catalogue())
        await without.loadSavedScan()
        XCTAssertEqual(without.savedScan?.isUnfinished, false)
    }

    func testAScanStoppedInTheBackgroundStaysStopped() async throws {
        let shelf = Shelf()
        shelf.closed = [1]
        var isHeld = true
        let manager = makeManager(shelf, Catalogue(), loadEditions: { id in
            while isHeld { try await Task.sleep(for: .milliseconds(5)) }
            return [Self.edition(of: id)]
        })
        manager.start(Self.image)
        try await wait("the top shelf") { self.titles(manager).count == 3 }
        manager.stop()
        manager.appDidEnterBackground()
        manager.pause()  // The system's time ran out.
        isHeld = false
        shelf.closed = []
        manager.appDidBecomeActive()
        try await wait("the end") { manager.phase == .finished }
        XCTAssertEqual(shelf.sectionsRead, [0])
        XCTAssertEqual(editionsPicked(manager), 3)
    }

    func testAFinishedScanComesBackEachTime() async throws {
        let shelf = Shelf()
        let first = makeManager(shelf, Catalogue())
        first.start(Self.image)
        try await wait("the end") { first.phase == .finished }
        try await Task.sleep(for: .milliseconds(200))
        for _ in 0..<3 {
            let next = await launch(shelf)
            XCTAssertEqual(next?.phase, .finished)
            next?.appDidEnterBackground()  // Closed by the user, not by a fault.
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    func testAScanSavedByAnOlderBuildStillOpens() throws {
        var saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ShelfScanRecord())) as? [String: Any])
        saved["reopens"] = nil
        XCTAssertNoThrow(try JSONDecoder().decode(ShelfScanRecord.self, from: JSONSerialization.data(withJSONObject: saved)))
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
