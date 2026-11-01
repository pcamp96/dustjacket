import Foundation
import Observation
import os
import UIKit

/// Runs a shelf scan: read the photo, place each book, match it to Hardcover, flag wishlist books and score
/// the rest against the user's taste. See docs/AI_RECOMMENDATIONS.md, "Feature 2" and "Feature 3".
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

    @ObservationIgnored private var searchedIDs = Set<UUID>()
    @ObservationIgnored private let watchList = WatchListStore.shared
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private let dataSource: TasteDataSource?

    init(dataSource: TasteDataSource? = AppEnvironment.shared.hardcoverService) {
        self.dataSource = dataSource
    }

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
    }

    /// Searches the next batch of unmatched spines, then scores them.
    func searchMore() {
        guard !phase.isWorking, remainingSearchCount > 0 else { return }
        scanTask = Task {
            await searchHardcover()
            markLookingFor(targets: Self.libraryTargets())
            if Task.isCancelled { return }
            phase = .scoring
            await score()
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

        // Taste first, so it can build while the user waits on the first scan; later scans reuse it.
        watchList.loadIfNeeded()
        phase = .learningTaste
        let taste = TasteManager.shared
        await taste.prepareProfile()
        lap("Taste profile")
        if Task.isCancelled { return }

        phase = .findingText
        let boxes = await SpineTextRecognizer.recognize(ocrImage)
        lap("OCR, \(boxes.count) text boxes")
        if Task.isCancelled { return }

        var guesses: [SpineGuess] = []
        if #available(iOS 27, *), IntelligenceStatus.shared.imageInputAvailable {
            let hint = ShelfReader.tasteHint(from: taste.profile)
            let lookFor = watchList.promptNames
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
        markWatchHits()
        await match()
        lap("Matching and Hardcover search")
        if Task.isCancelled { return }
        phase = .scoring
        await score()
        lap("Scoring")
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
            .prefix(Self.maxSearches)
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
        markWatchHits()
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
