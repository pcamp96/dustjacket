import Foundation
import Observation
import os
import UIKit

/// Runs a shelf scan: read the photo, place each book, match it to Hardcover, flag wishlist books and score
/// the rest against the user's taste. See docs/AI_RECOMMENDATIONS.md, "Feature 2" and "Feature 3".
///
/// With `.addToLibrary` it catalogues the user's own shelf instead: every spine is looked up, the likeliest
/// edition of each book is picked from the spine, and the user adds the ones they choose to their copies.
@MainActor
@Observable
final class ShelfScanManager {
    enum Phase: Equatable {
        case idle
        case preparing
        case learningTaste
        case findingText
        case reading
        case readingSections(done: Int, total: Int)
        case matching(done: Int, total: Int)
        case pickingEditions(done: Int, total: Int)
        case scoring
        case finished
        case failed(String)

        var title: String {
            switch self {
            case .idle: return ""
            case .preparing: return "Preparing the photo…"
            case .learningTaste: return "Learning your taste…"
            case .findingText: return "Finding text on the spines…"
            case .reading: return "Reading the spines…"
            case .readingSections: return "Reading the shelf section by section…"
            case .matching: return "Finding the books…"
            case .pickingEditions: return "Matching editions…"
            case .scoring: return "Checking them against your taste…"
            case .finished: return "Done"
            case .failed: return "Couldn't scan this shelf"
            }
        }

        var isWorking: Bool {
            switch self {
            case .idle, .finished, .failed: return false
            default: return true
            }
        }
    }

    /// At most this many unmatched spines are searched on Hardcover. Each search is one request against the
    /// rate limit (one per second after a burst of ten), so a full scan takes under a minute.
    static let maxSearches = 45
    /// Adding a shelf looks up every spine (up to this many), since each one is a book to add.
    static let maxCatalogSearches = 200

    /// What the scan is for: books to buy on a store shelf, or the user's own shelf to add to their copies.
    enum Purpose: Sendable {
        case discover
        case addToLibrary
    }

    /// The edition picked for a book when adding a shelf.
    enum EditionPick: Equatable, Sendable {
        case loading
        case chosen(ShelfEditionChooser.Choice)
        /// Hardcover lists no editions for the book.
        case noEditions
        case failed
    }

    /// "Maximum" reads the photo in full-resolution tiles (several model requests); "Standard" sends one image.
    enum Detail: String, CaseIterable, Identifiable, Sendable {
        case maximum
        case standard

        var id: String { rawValue }
        var title: String { self == .maximum ? "Maximum" : "Standard" }
        static let storageKey = "shelfScanDetail"

        static var current: Detail {
            UserDefaults.standard.string(forKey: storageKey).flatMap(Detail.init(rawValue:)) ?? .maximum
        }
    }

    private(set) var phase: Phase = .idle
    /// The upright photo every box is relative to.
    private(set) var photo: UIImage?
    private(set) var items: [ShelfItem] = []
    /// The model that read the shelf. Nil when only OCR was used.
    private(set) var engine: AIEngine?
    private(set) var usedOCRFallback = false
    /// Section signs the model read ("Self Help").
    private(set) var sectionLabels: [String] = []
    /// How the photo was read, for the results footer: its size in megapixels and the number of tiles.
    private(set) var photoMegapixels: Double?
    private(set) var tilesRead: Int?
    /// Spines not searched yet because of the per-scan limit. "Check More Books" searches the next batch.
    var remainingSearchCount: Int {
        items.filter { $0.match == nil && !searchedIDs.contains($0.id) }.count
    }

    let purpose: Purpose
    /// Adding a shelf: the edition for each book, keyed by book id.
    private(set) var editionPicks: [Int: EditionPick] = [:]
    /// Adding a shelf: books ticked to add.
    var selectedBookIds = Set<Int>()
    /// Adding a shelf: books added to the user's copies from this scan.
    private(set) var addedBookIds = Set<Int>()

    @ObservationIgnored private var searchedIDs = Set<UUID>()
    @ObservationIgnored private let watchList = WatchListStore.shared
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private let dataSource: TasteDataSource?
    @ObservationIgnored private let loadEditions: @MainActor (Int) async throws -> [Edition]

    init(
        purpose: Purpose = .discover,
        dataSource: TasteDataSource? = AppEnvironment.shared.hardcoverService,
        loadEditions: (@MainActor (Int) async throws -> [Edition])? = nil
    ) {
        self.purpose = purpose
        self.dataSource = dataSource
        self.loadEditions = loadEditions ?? { bookId in
            try await AppEnvironment.shared.hardcoverService.getEditionsByBookId(bookId).map { Edition(from: $0) }
        }
    }

    private var searchLimit: Int { purpose == .addToLibrary ? Self.maxCatalogSearches : Self.maxSearches }

    // MARK: - Sections for the UI

    /// Wishlist, Want to Read and next-in-series books, best edition match first.
    var lookingForItems: [ShelfItem] {
        // Watch-list hits show even before (or without) a Hardcover match: the spine itself is the find.
        items.filter { item in
            guard let lookingFor = item.lookingFor else { return false }
            if case .watch = lookingFor { return true }
            return item.match != nil
        }
    }

    /// Books the user has no relationship with, best fit first.
    var rankedPicks: [ShelfItem] {
        items.filter { $0.lookingFor == nil && $0.match != nil && $0.verdict != nil && $0.verdict?.relation == nil }
            .sorted { ($0.verdict?.score ?? 0) > ($1.verdict?.score ?? 0) }
    }

    /// Matched books with no verdict yet (still scoring, or no taste profile).
    var unscoredItems: [ShelfItem] {
        items.filter { $0.lookingFor == nil && $0.match != nil && $0.verdict == nil }
    }

    /// Books the user has already read, owns or is reading.
    var alreadyYours: [ShelfItem] {
        items.filter { $0.lookingFor == nil && $0.verdict?.relation != nil }
    }

    /// Spines that were looked up and not found.
    var unidentified: [ShelfItem] {
        items.filter { $0.match == nil && $0.lookingFor == nil && searchedIDs.contains($0.id) }
    }

    /// Adding a shelf: matched books, once each, that aren't already among the user's copies (or were added
    /// from this scan). Shelf order.
    var addCandidates: [ShelfItem] {
        let library = LibraryManager.shared
        var seen = Set<Int>()
        return items.filter { item in
            guard let bookId = item.match?.bookId, seen.insert(bookId).inserted else { return false }
            return addedBookIds.contains(bookId) || !library.isBookOwned(bookId)
        }
    }

    /// Adding a shelf: matched books already among the user's copies.
    var alreadyOwnedItems: [ShelfItem] {
        let library = LibraryManager.shared
        var seen = Set<Int>()
        return items.filter { item in
            guard let bookId = item.match?.bookId, seen.insert(bookId).inserted else { return false }
            return !addedBookIds.contains(bookId) && library.isBookOwned(bookId)
        }
    }

    /// Adding a shelf: ticked books that have an edition and haven't been added yet.
    var readyToAddCount: Int {
        selectedBookIds.subtracting(addedBookIds).filter { chosenEdition(for: $0) != nil }.count
    }

    func chosenEdition(for bookId: Int) -> Edition? {
        if case .chosen(let choice) = editionPicks[bookId] { return choice.edition }
        return nil
    }

    // MARK: - Scan

    func start(_ image: UIImage) {
        cancel()
        scanTask = Task { await scan(image) }
    }

    func cancel() {
        scanTask?.cancel()
        scanTask = nil
        if phase.isWorking { phase = .idle }
    }

    func reset() {
        cancel()
        phase = .idle
        photo = nil
        items = []
        engine = nil
        usedOCRFallback = false
        sectionLabels = []
        searchedIDs = []
        photoMegapixels = nil
        tilesRead = nil
        editionPicks = [:]
        selectedBookIds = []
        addedBookIds = []
    }

    /// Searches the next batch of unmatched spines, then scores them.
    func searchMore() {
        guard !phase.isWorking, remainingSearchCount > 0 else { return }
        scanTask = Task {
            await searchHardcover()
            markLookingFor(targets: Self.libraryTargets())
            if Task.isCancelled { return }
            if purpose == .addToLibrary {
                await pickEditions()
            } else {
                phase = .scoring
                await score()
            }
            if Task.isCancelled { return }
            phase = .finished
        }
    }

    private func scan(_ image: UIImage) async {
        phase = .preparing
        items = []
        engine = nil
        usedOCRFallback = false
        sectionLabels = []
        searchedIDs = []
        tilesRead = nil
        let detail = Detail.current
        let scanStart = ContinuousClock.now
        var step = ContinuousClock.now
        func lap(_ name: String) {
            ShelfLog.note("\(name): \(ShelfLog.seconds(since: step))")
            step = ContinuousClock.now
        }
        // The original pixels, upright. Tiles are cut from this, so nothing is shrunk before the model sees it.
        let full = ShelfImagePreparation.upright(image, maxDimension: ShelfImagePreparation.fullResolutionLimit)
        photoMegapixels = full.cgImage.map { Double($0.width * $0.height) / 1_000_000 }
        photo = ShelfImagePreparation.upright(full, maxDimension: ShelfImagePreparation.displayMaxDimension)
        guard let ocrImage = ShelfImagePreparation.upright(image, maxDimension: ShelfImagePreparation.ocrMaxDimension).cgImage else {
            phase = .failed("This photo couldn't be read. Try another one.")
            return
        }
        lap("Prepared \(ocrImage.width)×\(ocrImage.height) OCR image, \(detail) detail")

        // Taste first, so it can build while the user waits on the first scan; later scans reuse it. Adding a
        // shelf needs no taste.
        let taste = TasteManager.shared
        if purpose == .discover {
            watchList.loadIfNeeded()
            phase = .learningTaste
            await taste.prepareProfile()
            lap("Taste profile")
            if Task.isCancelled { return }
        }

        phase = .findingText
        let boxes = await SpineTextRecognizer.recognize(ocrImage)
        lap("OCR, \(boxes.count) text boxes")
        if Task.isCancelled { return }

        var guesses: [SpineGuess] = []
        if #available(iOS 27, *), IntelligenceStatus.shared.imageInputAvailable {
            let hint = purpose == .discover ? ShelfReader.tasteHint(from: taste.profile) : nil
            let lookFor = purpose == .discover ? watchList.promptNames : []
            do {
                let reading: ShelfReader.Reading
                switch detail {
                case .maximum:
                    reading = try await ShelfReader.readTiled(full, boxes: boxes, tasteHint: hint, lookFor: lookFor) { [weak self] done, total in
                        self?.phase = .readingSections(done: done, total: total)
                    }
                case .standard:
                    phase = .reading
                    let modelImage = ShelfImagePreparation.upright(full, maxDimension: ShelfImagePreparation.modelMaxDimension)
                    reading = try await ShelfReader.read(modelImage, tasteHint: hint, lookFor: lookFor)
                    tilesRead = 1
                }
                guesses = SpineLocator.locate(reading.guesses, in: boxes)
                sectionLabels = reading.sectionLabels
                engine = reading.engine
                if detail == .maximum { tilesRead = reading.tilesRead }
                lap("Model reading, \(reading.guesses.count) books")
            } catch {
                Logger.sync.notice("Shelf reading fell back to OCR: \(String(describing: error), privacy: .public)")
            }
        }
        if guesses.isEmpty {
            guesses = OCRShelfGrouper.guesses(from: boxes)
            usedOCRFallback = true
        }
        if Task.isCancelled { return }
        guard !guesses.isEmpty else {
            phase = .failed("No book titles could be read. Move closer, avoid glare and try again.")
            return
        }

        items = ShelfPipeline.items(for: guesses)
        if purpose == .discover { markWatchHits() }
        await match()
        lap("Matching and Hardcover search")
        if Task.isCancelled { return }
        if purpose == .addToLibrary {
            await pickEditions()
            lap("Editions")
        } else {
            phase = .scoring
            await score()
            lap("Scoring")
        }
        if Task.isCancelled { return }
        phase = .finished
        ShelfLog.note("Scan finished in \(ShelfLog.seconds(since: scanStart))")
    }

    // MARK: - Matching

    private func match() async {
        let targets = Self.libraryTargets()
        // Local first: library and wishlist books cost no requests.
        for index in items.indices {
            if let local = LocalShelfMatcher.match(items[index].guess, in: targets) {
                items[index].match = ShelfItem.ShelfMatch(
                    bookId: local.target.bookId,
                    title: local.target.title,
                    authors: local.target.authors,
                    coverURL: local.target.coverURL,
                    score: local.score,
                    fromLibrary: true
                )
            }
        }
        // Wishlist and Want to Read hits show at once, before any search.
        markLookingFor(targets: targets)

        await searchHardcover()
        markLookingFor(targets: targets)
    }

    /// Searches Hardcover for the next batch of unmatched spines: likely picks first, then the most legible.
    private func searchHardcover() async {
        let pending = ShelfPipeline.searchOrder(items.filter { $0.match == nil && !searchedIDs.contains($0.id) })
            .prefix(searchLimit)
        guard let dataSource, !pending.isEmpty else { return }

        var done = 0
        phase = .matching(done: 0, total: pending.count)
        for guess in pending {
            if Task.isCancelled { return }
            searchedIDs.insert(guess.id)
            do {
                let results = try await dataSource.searchBooks(query: guess.searchQuery, page: 1, perPage: 5)
                if let best = ShelfPipeline.bestSearchMatch(for: guess, in: results),
                   let index = items.firstIndex(where: { $0.id == guess.id }) {
                    items[index].match = best
                }
            } catch {
                Logger.sync.notice("Shelf search failed for one spine: \(String(describing: error), privacy: .public)")
            }
            done += 1
            phase = .matching(done: done, total: pending.count)
        }
    }

    /// Library, list-only and wishlist books, for on-device matching.
    static func libraryTargets() -> [ShelfTarget] {
        let library = LibraryManager.shared
        var books: [Int: Book] = [:]
        for book in library.books { books[book.id] = book }
        for (id, book) in library.listOnlyBooks where books[id] == nil { books[id] = book }
        return books.values.map { book in
            ShelfTarget(
                bookId: book.id,
                title: book.title,
                authors: book.authorNames,
                coverURL: book.coverURL,
                statusId: book.statusId,
                isOwned: library.isBookOwned(book.id),
                wishedEditions: library.wishedEditions(for: book.id).map {
                    ShelfTarget.WishedEdition(editionId: $0.editionId, publisher: $0.publisher, format: $0.format, coverURL: $0.coverURL)
                }
            )
        }
    }

    private func markLookingFor(targets: [ShelfTarget]) {
        let byId = Dictionary(targets.map { ($0.bookId, $0) }, uniquingKeysWith: { first, _ in first })
        for index in items.indices {
            guard let match = items[index].match, let target = byId[match.bookId] else { continue }
            if let lookingFor = ShelfPipeline.lookingFor(guess: items[index].guess, target: target) {
                items[index].lookingFor = lookingFor
            }
        }
        // A matched title can turn out to be in a watched series; specific wishlist hits keep priority.
        if purpose == .discover { markWatchHits() }
    }

    /// Flags spines from watched series, brands and authors. Fills only items with nothing better.
    private func markWatchHits() {
        let watches = watchList.watches
        guard !watches.isEmpty else { return }
        for index in items.indices where items[index].lookingFor == nil {
            var guess = items[index].guess
            // After a match, check the catalogue title and authors too.
            if let match = items[index].match {
                guess.title = match.title
                if guess.author == nil { guess.author = match.authors.first }
            }
            let hit = WatchMatcher.match(guess, in: watches) ?? WatchMatcher.match(items[index].guess, in: watches)
            if let hit {
                items[index].lookingFor = .watch(hit.name, hit.evidence)
            }
        }
    }

    // MARK: - Adding a shelf

    /// Picks an edition for every book to add that doesn't have one yet. One request per book, in shelf order,
    /// so the rows fill in from the top. Books whose spine read clearly are ticked as their edition arrives.
    private func pickEditions() async {
        let pending = addCandidates.filter { item in
            guard let bookId = item.match?.bookId else { return false }
            return editionPicks[bookId] == nil || editionPicks[bookId] == .failed
        }
        guard !pending.isEmpty else { return }
        for item in pending {
            if let bookId = item.match?.bookId { editionPicks[bookId] = .loading }
        }
        var done = 0
        phase = .pickingEditions(done: 0, total: pending.count)
        for item in pending {
            if Task.isCancelled { return }
            guard let bookId = item.match?.bookId else { continue }
            do {
                let editions = try await loadEditions(bookId)
                if let choice = ShelfEditionChooser.choose(from: editions, for: item.guess) {
                    editionPicks[bookId] = .chosen(choice)
                    if item.guess.confidence != .low { selectedBookIds.insert(bookId) }
                } else {
                    editionPicks[bookId] = .noEditions
                }
            } catch {
                editionPicks[bookId] = .failed
                Logger.sync.notice("Shelf add could not load editions: \(String(describing: error), privacy: .public)")
            }
            done += 1
            phase = .pickingEditions(done: done, total: pending.count)
        }
    }

    /// Uses the edition the user picked from the list, and ticks the book.
    func setEdition(_ edition: Edition, forBookId bookId: Int) {
        editionPicks[bookId] = .chosen(.init(edition: edition, confidence: .chosenByYou))
        selectedBookIds.insert(bookId)
    }

    /// Points a spine at a different book (the match was wrong, or the spine wasn't found), then picks its edition.
    func rematch(itemID: UUID, to result: HardcoverSearchResult) {
        guard let bookId = result.id, let index = items.firstIndex(where: { $0.id == itemID }) else { return }
        if let old = items[index].match?.bookId, old != bookId {
            selectedBookIds.remove(old)
        }
        items[index].match = ShelfItem.ShelfMatch(
            bookId: bookId,
            title: result.title ?? items[index].guess.title,
            authors: result.authorNames,
            coverURL: result.imageURL,
            score: 1,
            fromLibrary: false
        )
        // Chosen by hand, so it is wanted: ticked once its edition is in.
        items[index].guess.confidence = .high
        retryEditions()
    }

    /// Picks editions for books that have none yet, or whose editions failed to load.
    func retryEditions() {
        guard purpose == .addToLibrary, !phase.isWorking else { return }
        scanTask = Task {
            await pickEditions()
            if Task.isCancelled { return }
            phase = .finished
        }
    }

    /// Adds every ticked book to the user's copies in its picked edition, through the sync queue (so it works
    /// offline). Returns how many were added.
    @discardableResult
    func addSelected() -> Int {
        let library = LibraryManager.shared
        var added = 0
        for item in addCandidates {
            guard let bookId = item.match?.bookId, selectedBookIds.contains(bookId), !addedBookIds.contains(bookId),
                  let edition = chosenEdition(for: bookId) else { continue }
            let book = self.book(for: item) ?? Book(from: edition)
            library.setEditionOwned(EditionListEntry(edition: edition, bookId: bookId), owned: true, book: book)
            addedBookIds.insert(bookId)
            added += 1
        }
        ShelfLog.note("Added \(added) books from the shelf to the user's copies")
        return added
    }

    // MARK: - Scoring

    private func score() async {
        let ids = items.compactMap(\.match?.bookId)
        guard !ids.isEmpty else { return }
        let taste = TasteManager.shared
        var books: [TasteBook] = []
        let known = Dictionary((taste.profile?.signalBooks ?? []).map { ($0.book.id, $0.book) }, uniquingKeysWith: { first, _ in first })
        let missing = ids.filter { known[$0] == nil }
        books.append(contentsOf: ids.compactMap { known[$0] })
        if let dataSource, !missing.isEmpty {
            do {
                books.append(contentsOf: try await dataSource.fetchTasteBooks(ids: missing))
            } catch {
                Logger.sync.notice("Shelf scoring could not load book details: \(String(describing: error), privacy: .public)")
            }
        }
        let verdicts = taste.verdicts(for: books)
        let booksById = Dictionary(books.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for index in items.indices {
            guard let bookId = items[index].match?.bookId else { continue }
            items[index].verdict = verdicts[bookId]
            // Next in a series the user likes and has not finished.
            if items[index].lookingFor == nil, let book = booksById[bookId], let seriesId = book.seriesId,
               let affinity = taste.profile?.seriesAffinity[seriesId], affinity > 0.3,
               verdicts[bookId]?.relation == nil {
                items[index].lookingFor = .nextInSeries(book.seriesName ?? "a series you're reading")
            }
        }
    }

    /// The book to open from a result row.
    func book(for item: ShelfItem) -> Book? {
        guard let match = item.match else { return nil }
        if let known = LibraryManager.shared.anyBook(withID: match.bookId) { return known }
        return Book(searchResult: HardcoverSearchResult(
            id: match.bookId,
            title: match.title,
            slug: nil,
            imageURL: match.coverURL,
            authorNames: match.authors
        ))
    }
}
