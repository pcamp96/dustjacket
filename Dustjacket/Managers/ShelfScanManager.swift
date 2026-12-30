import Foundation
import Observation
import os
import UIKit

/// Runs a shelf scan. A store shelf is read on the phone and matched against the user's own books, wishlist and
/// watch list, which takes seconds and no network. Every other spine is listed as it was read, and looked up on
/// Hardcover only when the user taps it. See docs/AI_RECOMMENDATIONS.md, "Feature 2" and "Feature 3".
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
    /// rate limit (one per second after a burst of ten). Books show as they're found and the user can stop, so
    /// this favors finding more: on four real shelves, 90 lookups found nearly twice the books of 45.
    static let maxSearches = 90
    /// Adding a shelf looks up every spine (up to this many), since each one is a book to add.
    static let maxCatalogSearches = 200

    /// Adding a shelf: a match this good is ticked by itself.
    static let sureMatchScore = 0.9

    /// What the scan is for: books to buy on a store shelf, or the user's own shelf to add to their copies.
    enum Purpose: String, Codable, Sendable {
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

    private(set) var phase: Phase = .idle {
        didSet { updateKeepAwake() }
    }
    /// A scan is on screen, or a message about one. Otherwise the start screen shows.
    var isShowingScan: Bool { photo != nil || record != nil || phase != .idle }
    /// The upright photo every box is relative to.
    private(set) var photo: UIImage?
    private(set) var items: [ShelfItem] = []
    /// The model that read the shelf. Nil when only OCR was used.
    private(set) var engine: AIEngine?
    private(set) var usedOCRFallback = false
    /// Section signs the model read ("Self Help").
    private(set) var sectionLabels: [String] = []
    /// How the photo was read, for the results footer: its size in megapixels, the number of tiles, and how long
    /// the scan worked.
    private(set) var photoMegapixels: Double?
    private(set) var tilesRead: Int?
    private(set) var secondsWorked: Double = 0
    /// Sections of the photo not read yet, after stopping early or running out of requests.
    private(set) var unreadSectionCount = 0
    /// From taking the photo to the first books on screen, for the results footer.
    var firstResultSeconds: Double? { record?.firstResultSeconds }
    /// Shelves in the photo that haven't been read, 1-based from the top, and how many shelves it shows.
    private(set) var otherShelves: [Int] = []
    private(set) var shelfCount = 1
    /// The last scan of this kind, when it isn't the one on screen.
    private(set) var savedScan: SavedScan?

    /// A line about a saved scan for the start screen.
    struct SavedScan: Equatable {
        let date: Date
        let bookCount: Int
        let isUnfinished: Bool
    }

    /// Spines not searched yet because of the per-scan limit. "Check More Books" searches the next batch.
    var remainingSearchCount: Int { items.filter(isWaitingForSearch).count }

    let purpose: Purpose
    /// Every spine is looked up on Hardcover, about one a second. On for adding a shelf, where each one is a book to
    /// add. In a store nobody waits for that.
    let looksUpBooks: Bool
    /// Adding a shelf: the edition for each book, keyed by book id.
    private(set) var editionPicks: [Int: EditionPick] = [:]
    /// Adding a shelf: books ticked to add.
    var selectedBookIds = Set<Int>()
    /// Adding a shelf: books added to the user's copies from this scan.
    private(set) var addedBookIds = Set<Int>()

    /// What has been worked out so far, as saved. `items` and the edition picks are copied in when it is saved.
    @ObservationIgnored private var record: ShelfScanRecord?
    @ObservationIgnored private var searchedIDs = Set<UUID>()
    /// Lookups that failed (no connection, say), and how often.
    @ObservationIgnored private var searchFailures: [UUID: Int] = [:]
    @ObservationIgnored private var tasteBooks: [Int: TasteBook] = [:]
    /// Nothing is left to read, so the lookups can finish.
    @ObservationIgnored private var isReadingDone = false
    @ObservationIgnored private var fullPhoto: UIImage?
    /// Sections to read once more, by tile index, because only the smaller model has read them.
    @ObservationIgnored private var rereading = Set<Int>()
    private var tilesToRead: [ShelfTile] {
        guard let record else { return [] }
        return record.unreadTiles + (record.plan?.tiles ?? []).filter { tile in
            rereading.contains(tile.index) && record.readings.contains { $0.tile.index == tile.index }
        }
    }
    @ObservationIgnored private let watchList = WatchListStore.shared
    @ObservationIgnored private var preparedWatches: [WatchMatcher.PreparedWatch] = []
    /// What each spine looked like when it was last checked against the watch list.
    @ObservationIgnored private var watchChecked: [UUID: WatchCheck] = [:]
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private let dataSource: TasteDataSource?
    @ObservationIgnored private let loadEditions: @MainActor (Int) async throws -> [Edition]
    @ObservationIgnored private let reader: ShelfScanReader
    @ObservationIgnored private let store: ShelfScanStore
    @ObservationIgnored private let lookups: ShelfLookupCache
    @ObservationIgnored private let setKeepAwake: @MainActor (Bool) -> Void
    @ObservationIgnored private var keepsAwake = false
    /// The app is in the background, where the system may stop it at any moment.
    @ObservationIgnored private var isInBackground = false
    /// Work was interrupted by the system and carries on when the app is back.
    @ObservationIgnored private var isPaused = false
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    init(
        purpose: Purpose = .discover,
        dataSource: TasteDataSource? = AppEnvironment.shared.hardcoverService,
        loadEditions: (@MainActor (Int) async throws -> [Edition])? = nil,
        reader: ShelfScanReader = .live,
        store: ShelfScanStore = .shared,
        lookups: ShelfLookupCache = .shared,
        looksUpBooks: Bool? = nil,
        setKeepAwake: @escaping @MainActor (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 }
    ) {
        self.purpose = purpose
        self.looksUpBooks = looksUpBooks ?? (purpose == .addToLibrary)
        self.dataSource = dataSource
        self.loadEditions = loadEditions ?? { bookId in
            try await AppEnvironment.shared.hardcoverService.getEditionsByBookId(bookId).map { Edition(from: $0) }
        }
        self.reader = reader
        self.store = store
        self.lookups = lookups
        self.setKeepAwake = setKeepAwake
    }

    private var searchLimit: Int { purpose == .addToLibrary ? Self.maxCatalogSearches : Self.maxSearches }

    // MARK: - Sections for the UI

    /// Wishlist, Want to Read and next-in-series books, best edition match first.
    var lookingForItems: [ShelfItem] {
        // Watch-list hits show even before (or without) a Hardcover match: the spine itself is the find.
        ShelfPipeline.oncePerBook(items.filter { item in
            guard let lookingFor = item.lookingFor else { return false }
            if case .watch = lookingFor { return true }
            return item.match != nil
        })
    }

    /// Books the user has no relationship with, best fit first.
    var rankedPicks: [ShelfItem] {
        ShelfPipeline.oncePerBook(items.filter { $0.lookingFor == nil && $0.match != nil && $0.verdict != nil && $0.verdict?.relation == nil })
            .sorted { ($0.verdict?.score ?? 0) > ($1.verdict?.score ?? 0) }
    }

    /// Everything else on the shelf, in shelf order: spines as they were read, and books the user looked up.
    var otherItems: [ShelfItem] {
        ShelfPipeline.oncePerBook(items.filter { $0.lookingFor == nil && $0.verdict == nil && $0.relation == nil })
    }

    /// `otherItems` for each shelf, the one read last first. One group when the photo was read whole.
    var otherItemsByShelf: [(row: Int?, items: [ShelfItem])] {
        guard let read = record?.shelvesRead, read.count > 1 else { return [(nil, otherItems)] }
        return read.reversed().map { row in (row, otherItems.filter { $0.guess.shelfRow == row }) }
    }

    /// Books the user has already read, owns or is reading.
    var alreadyYours: [ShelfItem] {
        ShelfPipeline.oncePerBook(items.filter { $0.lookingFor == nil && ($0.relation ?? $0.verdict?.relation) != nil })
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

    /// Adding a shelf: books whose edition hasn't been looked for, or couldn't be loaded.
    var booksMissingEditions: Int {
        guard purpose == .addToLibrary else { return 0 }
        return addCandidates.filter { item in
            guard let bookId = item.match?.bookId, !addedBookIds.contains(bookId) else { return false }
            return editionPicks[bookId] == nil || editionPicks[bookId] == .failed
        }.count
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

    /// - Parameter isOneShelf: taken with the camera's guide, so the photo is cut to the guide and read as one shelf.
    /// - Parameter takenAt: when the user took the photo. Times are counted from here.
    func start(_ image: UIImage, isOneShelf: Bool = false, takenAt: ContinuousClock.Instant = .now) {
        cancel()
        clear()
        savedScan = nil
        var record = ShelfScanRecord(accountId: SessionCleanup.signedInUserId, readsSections: Detail.current == .maximum)
        record.isOneShelf = isOneShelf ? true : nil
        self.record = record
        phase = .preparing
        scanTask = Task { await prepare(image, takenAt: takenAt) }
    }

    /// Reads another shelf in the same photo, and adds its books to the list.
    func readShelf(_ row: Int) {
        guard !phase.isWorking, otherShelves.contains(row) else { return }
        record?.shelfToRead = row
        record?.status = .working
        record?.firstResultSeconds = nil
        record?.searchesUsed = 0
        searchFailures = [:]
        secondsWorked = 0
        run()
    }

    /// Stops reading and looking up, keeps every book found so far, and scores them or picks their editions.
    /// Stopping again while editions load ends that too.
    func stop() {
        guard phase.isWorking else { return }
        record?.status = .stopped
        if case .pickingEditions = phase { wrapUp(pickingEditions: false) } else { wrapUp() }
        save()
    }

    /// The last steps for the books already found, without reading or looking up more.
    private func wrapUp(pickingEditions: Bool = true) {
        scanTask?.cancel()
        isPaused = false
        scanTask = Task {
            if pickingEditions, purpose == .addToLibrary { await pickEditions() }
            if Task.isCancelled { return }
            await finish()
        }
    }

    /// Reads the sections and looks up the spines an earlier stop left out.
    func keepScanning() {
        guard !phase.isWorking, record != nil else { return }
        record?.status = .working
        rereading = Set(record?.missedTiles(includingPartial: reader.canReadWell()).map(\.index) ?? [])
        record?.failedTiles = []
        record?.searchesUsed = 0
        searchFailures = [:]
        run()
    }

    /// Leaves the scan. What's done stays saved, and the start screen offers it again.
    func leave() {
        cancel()
        guard record != nil else {
            // The scan failed, and what was worth keeping is saved already.
            clear()
            return
        }
        record?.isOnScreen = false
        save()
        savedScan = record.map(summary)
        clear()
    }

    /// Searches the next batch of unmatched spines, then scores them.
    func searchMore() {
        guard !phase.isWorking, remainingSearchCount > 0 else { return }
        record?.searchesUsed = 0
        searchFailures = [:]
        run(readingSections: false)
    }

    private func cancel() {
        scanTask?.cancel()
        scanTask = nil
        isPaused = false
        endBackgroundTask()
        if phase.isWorking { phase = .idle }
    }

    private func clear() {
        phase = .idle
        record = nil
        fullPhoto = nil
        photo = nil
        items = []
        engine = nil
        usedOCRFallback = false
        sectionLabels = []
        searchedIDs = []
        searchFailures = [:]
        watchChecked = [:]
        rereading = []
        tasteBooks = [:]
        photoMegapixels = nil
        tilesRead = nil
        secondsWorked = 0
        unreadSectionCount = 0
        otherShelves = []
        shelfCount = 1
        editionPicks = [:]
        selectedBookIds = []
        addedBookIds = []
    }

    // MARK: - Saving and carrying on

    /// Finds the last scan of this kind. One that was on screen when the app closed opens again and carries on;
    /// any other is offered on the start screen.
    func loadSavedScan() async {
        guard record == nil, savedScan == nil else { return }
        guard var saved = await store.record(purpose: purpose, account: SessionCleanup.signedInUserId), record == nil else { return }
        if saved.reopensByItself() {
            // On disk before anything else happens, so it counts even if opening the photo closes the app.
            saved.reopens = 1
            await store.save(saved, purpose: purpose)
            guard record == nil else { return }
            await open(saved)
        } else {
            savedScan = summary(saved)
        }
    }

    func openSavedScan() async {
        guard record == nil, let saved = await store.record(purpose: purpose, account: SessionCleanup.signedInUserId) else {
            savedScan = nil
            return
        }
        await open(saved)
    }

    private func open(_ saved: ShelfScanRecord) async {
        let image = await store.photo(of: saved, purpose: purpose)
        guard record == nil else { return }
        var saved = saved
        guard let image else {
            // The books are worth keeping without the photo. With none, there's nothing to open.
            guard saved.bookCount > 0 else {
                savedScan = nil
                await store.remove(saved.id, purpose: purpose, account: saved.accountId)
                phase = .failed("The photo from this scan can't be opened. Try taking a new one.")
                return
            }
            saved.status = .finished
            saved.plan = nil
            show(saved, photo: nil)
            phase = .finished
            return
        }
        show(saved, photo: image)
        photo = await Self.resized(image, to: ShelfImagePreparation.displayMaxDimension)
        ShelfLog.note("Opened a saved scan: \(saved.readings.count) sections read, \(saved.bookCount) books, \(saved.status.rawValue)")
        if saved.status == .working {
            run()
        } else {
            phase = .finished
            if unreadSectionCount == 0 { fullPhoto = nil }
            save()
        }
    }

    /// Puts a saved scan on screen.
    private func show(_ saved: ShelfScanRecord, photo image: UIImage?) {
        savedScan = nil
        var saved = saved
        saved.isOnScreen = true
        record = saved
        fullPhoto = image
        items = saved.items
        engine = saved.engine.flatMap(AIEngine.init(rawValue:))
        sectionLabels = saved.sectionLabels
        searchedIDs = saved.searchedIDs
        photoMegapixels = saved.megapixels
        secondsWorked = saved.secondsWorked
        editionPicks = saved.editions.mapValues(EditionPick.chosen)
        for id in saved.booksWithoutEditions { editionPicks[id] = .noEditions }
        selectedBookIds = saved.selectedBookIds
        addedBookIds = saved.addedBookIds
        noteReadingProgress()
    }

    private func summary(_ record: ShelfScanRecord) -> SavedScan {
        // Without a model to read them, unread sections aren't unfinished work.
        let canReadMore = reader.canReadImages() && !record.unreadTiles.isEmpty
        return SavedScan(date: record.startedAt, bookCount: record.bookCount, isUnfinished: record.status == .working || canReadMore)
    }

    /// Writes the current state to disk. Cheap enough to call after every step.
    private func save() {
        guard var record, record.accountId == SessionCleanup.signedInUserId else { return }
        record.updatedAt = .now
        record.items = items
        record.searchedIDs = searchedIDs
        record.secondsWorked = secondsWorked
        record.editions = editionPicks.compactMapValues { if case .chosen(let choice) = $0 { choice } else { nil } }
        record.booksWithoutEditions = Set(editionPicks.filter { $0.value == .noEditions }.keys)
        record.selectedBookIds = selectedBookIds
        record.addedBookIds = addedBookIds
        self.record = record
        let snapshot = record
        Task { [store, purpose] in await store.save(snapshot, purpose: purpose) }
    }

    /// Keeps the screen on while a scan is working in front of the user, and only then.
    private func updateKeepAwake() {
        let wanted = phase.isWorking && !isPaused && !isInBackground
        guard wanted != keepsAwake else { return }
        keepsAwake = wanted
        setKeepAwake(wanted)
    }

    /// The phone was locked or another app opened. The system gives about half a minute to finish what's in
    /// flight; after that the scan waits, saved, until the user is back.
    func appDidEnterBackground() {
        isInBackground = true
        updateKeepAwake()
        guard record != nil else { return }
        // A finished scan that got this far opened fine, so it may open by itself again.
        if record?.status != .working { record?.reopens = nil }
        save()
        guard phase.isWorking, backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Shelf scan") { [weak self] in
            MainActor.assumeIsolated { self?.pause() }
        }
    }

    func appDidBecomeActive() {
        guard isInBackground else { return }
        isInBackground = false
        endBackgroundTask()
        if isPaused {
            isPaused = false
            ShelfLog.note("Carrying on after the background")
            if record?.status == .working { run() } else { wrapUp() }
        }
        updateKeepAwake()
    }

    func pause() {
        if phase.isWorking, !isPaused {
            ShelfLog.note("Paused in the background")
            isPaused = true
            scanTask?.cancel()
            save()
        }
        endBackgroundTask()
        updateKeepAwake()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - Steps

    private func prepare(_ image: UIImage, takenAt: ContinuousClock.Instant) async {
        let started = ContinuousClock.now
        /// The size that arrived, before any cut: the camera doesn't always deliver the size it was asked for.
        let megapixels = image.cgImage.map { Double($0.width * $0.height) / 1_000_000 }
        var source = image
        if record?.isOneShelf == true, let shelf = await Task.detached(priority: .userInitiated, operation: { ShelfGuide.cut(image) }).value {
            source = shelf
        }
        // The original pixels, upright. Tiles are cut from this, so nothing is shrunk before it's read.
        let full = await Self.resized(source, to: ShelfImagePreparation.fullResolutionLimit)
        let shown = await Self.resized(full, to: ShelfImagePreparation.displayMaxDimension)
        guard !Task.isCancelled else { return }
        guard let pixels = full.cgImage, var record else {
            fail("This photo couldn't be read. Try another one.")
            return
        }
        record.megapixels = megapixels
        self.record = record
        photoMegapixels = record.megapixels
        fullPhoto = full
        photo = shown
        secondsWorked = (ContinuousClock.now - takenAt) / .seconds(1)
        Task { [store, purpose, record] in await store.begin(record, purpose: purpose, photo: full) }
        ShelfLog.note("Prepared \(pixels.width)×\(pixels.height), \(record.readsSections ? "sections" : "one image"): \(ShelfLog.seconds(since: started))")
        run()
    }

    /// Does whatever the scan still needs, from wherever it is.
    private func run(readingSections: Bool = true) {
        scanTask?.cancel()
        isPaused = false
        phase = phase.isWorking ? phase : .preparing
        scanTask = Task { await work(readingSections: readingSections) }
    }

    private func work(readingSections: Bool) async {
        let started = ContinuousClock.now
        let workedBefore = secondsWorked
        func note(_ step: String) {
            secondsWorked = workedBefore + (ContinuousClock.now - started) / .seconds(1)
            ShelfLog.note("\(step), \(ShelfLog.seconds(since: started)) in: \(Set(items.compactMap(\.match?.bookId)).count) books, \(lookingForItems.count) looked for")
        }

        // Taste builds while the photo is read. Adding a shelf needs none.
        let taste = TasteManager.shared
        let tasteTask: Task<Void, Never>? = purpose == .discover && looksUpBooks ? Task { await taste.prepareProfileForScan() } : nil
        if purpose == .discover { watchList.loadIfNeeded() }

        if record?.boxes == nil || record?.shelfToRead != nil {
            phase = .findingText
            // Let go of when the last shelf was done.
            if fullPhoto == nil, let record { fullPhoto = await store.photo(of: record, purpose: purpose) }
            if Task.isCancelled { return }
            guard let pixels = fullPhoto?.cgImage else {
                fail("This photo couldn't be read. Try another one.")
                return
            }
            await readText(pixels)
            if Task.isCancelled { return }
            await showNewSpines()
            if Task.isCancelled { return }
            note("Found text, \(record?.boxes?.count ?? 0) lines on \(record?.bands?.count ?? 0) shelves")
            if record?.firstResultSeconds == nil, !items.isEmpty { record?.firstResultSeconds = secondsWorked }
            save()
        }

        let readsImages = readingSections && reader.canReadImages()
        if readsImages, fullPhoto == nil, !tilesToRead.isEmpty, let record {
            fullPhoto = await store.photo(of: record, purpose: purpose)
            if Task.isCancelled { return }
        }
        isReadingDone = !readsImages || tilesToRead.isEmpty
        let search = looksUpBooks ? Task { await searchHardcover() } : nil
        await withTaskCancellationHandler {
            if !isReadingDone {
                await readTiles(waitingFor: tasteTask, note: note)
                if Task.isCancelled { return }
                isReadingDone = true
            }
            note("Read the photo")
            usedOCRFallback = record?.readings.isEmpty != false
            await search?.value
        } onCancel: {
            search?.cancel()
        }
        if Task.isCancelled { return }
        guard !items.isEmpty else {
            fail("No book titles could be read. Move closer, avoid glare and try again.")
            return
        }
        note("Looked up the books")

        if purpose == .addToLibrary {
            await pickEditions()
        } else if let tasteTask {
            phase = .learningTaste
            await tasteTask.value
        }
        if Task.isCancelled { return }
        await finish()
        if Task.isCancelled { return }
        note("Scan finished")
        save()
        // For the next scan. Not waited for.
        if purpose == .discover, looksUpBooks { Task { await taste.prepareProfile() } }
    }

    /// Ends a scan that found nothing. It's forgotten, or it would run again at every launch, unless sections are
    /// still unread: then the start screen offers it.
    private func fail(_ message: String) {
        if var record {
            if reader.canReadImages(), record.plan != nil, !record.unreadTiles.isEmpty {
                record.isOnScreen = false
                self.record = record
                save()
                savedScan = summary(record)
            } else {
                Task { [store, purpose, record] in await store.remove(record.id, purpose: purpose, account: record.accountId) }
            }
        }
        record = nil
        phase = .failed(message)
        endBackgroundTask()
    }

    /// Scores what isn't scored yet and shows the results.
    private func finish() async {
        if purpose == .discover, looksUpBooks {
            phase = .scoring
            await score()
            if Task.isCancelled { return }
        }
        usedOCRFallback = record?.readings.isEmpty != false
        noteReadingProgress()
        if record?.status == .working { record?.status = .finished }
        editionPicks = editionPicks.filter { $0.value != .loading }
        phase = .finished
        endBackgroundTask()
        save()
        // A 48 MP photo takes about 200 MB. Nothing is left to read from it, and it's on disk.
        if unreadSectionCount == 0 { fullPhoto = nil }
    }

    /// Reads the text on the photo. When it shows several shelves, only the one asked for, or first the one nearest
    /// the middle: a shelf takes a fraction of the time, and its text is read at a larger size.
    private func readText(_ pixels: CGImage) async {
        let size = CGSize(width: pixels.width, height: pixels.height)
        if let findShelves = reader.findShelves, record?.bands == nil, record?.isOneShelf != true {
            let rough = await findShelves(pixels)
            if Task.isCancelled { return }
            if let bands = ShelfTiling.shelfBands(from: rough), bands.count > 1 {
                record?.bands = bands
                record?.shelfAreas = ShelfTiling.content(of: bands, boxes: rough)
                record?.shelfToRead = ShelfTiling.centralShelf(of: bands, boxes: rough)
                record?.shelvesRead = []
            }
        }
        guard let row = record?.shelfToRead, let areas = record?.shelfAreas, areas.indices.contains(row - 1),
              let shelf = pixels.cropping(to: areas[row - 1].applying(CGAffineTransform(scaleX: size.width, y: size.height)).integral) else {
            record?.shelfToRead = nil
            let boxes = await reader.findText(pixels)
            if !Task.isCancelled { notePlan(boxes, pixels: size) }
            return
        }
        let boxes = await reader.findText(shelf).map { $0.placed(in: areas[row - 1], heightPerWidth: size.height / size.width) }
        guard !Task.isCancelled, var record else { return }
        record.boxes = (record.boxes ?? []) + boxes
        record.textSpines += SpineText.spines(from: boxes, bands: record.bands).filter { $0.shelfRow == row }
        record.shelvesRead = (record.shelvesRead ?? []) + [row]
        record.shelfToRead = nil
        self.record = record
        noteReadingProgress()
    }

    /// Shelves, sections to read and the spines visible in the text alone.
    private func notePlan(_ boxes: [RecognizedTextBox], pixels: CGSize) {
        guard var record else { return }
        record.boxes = boxes
        // Inside the guide there's one shelf, whatever the text looks like.
        let bands = record.isOneShelf == true ? [0...1] : ShelfTiling.shelfBands(from: boxes)
        record.bands = bands
        record.textSpines = SpineText.spines(from: boxes, bands: bands)
        if record.readsSections {
            record.plan = ShelfTiling.plan(pixelSize: pixels, bands: bands, content: bands.map { ShelfTiling.content(of: $0, boxes: boxes) })
        } else {
            let whole = ShelfTile(index: 0, band: 0, column: 0, rect: CGRect(x: 0, y: 0, width: 1, height: 1))
            record.plan = ShelfTilePlan(tiles: [whole], bandsAreShelves: false)
        }
        self.record = record
    }

    private func noteReadingProgress() {
        otherShelves = record?.otherShelves ?? []
        shelfCount = record?.bands?.count ?? 1
        tilesRead = record?.readings.count
        unreadSectionCount = reader.canReadImages()
            ? (record?.unreadTiles.count ?? 0) + (record?.missedTiles(includingPartial: reader.canReadWell()).count ?? 0) : 0
        usedOCRFallback = record?.readings.isEmpty != false
    }

    /// Rebuilds the list from everything read so far, and matches new spines against the user's own books.
    private func showNewSpines() async {
        guard var record else { return }
        record.items = items
        let before = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        items = ShelfAssembler.items(from: record)
        // A spine only text recognition had read gets a new lookup now that it reads better.
        for item in items where item.match == nil && item.guess.spineText == nil && before[item.id]?.guess.spineText != nil {
            searchedIDs.remove(item.id)
        }
        await markWatchHits()
        if Task.isCancelled { return }

        // Library and wishlist books cost no requests, so they show at once.
        let new = items.filter { $0.match == nil && (before[$0.id] == nil || before[$0.id]?.guess != $0.guess) }.map(\.guess)
        let targets = Self.libraryTargets()
        let started = ContinuousClock.now
        let matches = await LocalShelfMatcher.matches(for: new, in: targets)
        if !new.isEmpty { ShelfLog.note("Compared \(new.count) spines with \(targets.count) of the user's books: \(ShelfLog.seconds(since: started))") }
        for index in items.indices where items[index].match == nil {
            guard let found = matches[items[index].id] else { continue }
            items[index].match = ShelfItem.ShelfMatch(
                bookId: found.target.bookId,
                title: found.target.title,
                authors: found.target.authors,
                coverURL: found.target.coverURL,
                score: found.score,
                fromLibrary: true
            )
        }
        await markLookingFor(targets: targets)
    }

    // MARK: - Reading

    /// Reads the sections not read yet, a few at a time, showing each one's books as it comes back.
    private func readTiles(waitingFor tasteTask: Task<Void, Never>?, note: (String) -> Void) async {
        guard let pixels = fullPhoto?.cgImage, let plan = record?.plan else { return }
        phase = .readingSections(done: record?.readings.count ?? 0, total: plan.tiles.count)
        // The hint only orders the lookups. The first profile can take minutes, so don't hold the reading for it.
        if let tasteTask { await Self.wait(for: tasteTask, atMost: .seconds(8)) }
        let hint = tasteTask == nil ? nil : ShelfReader.tasteHint(from: TasteManager.shared.profile)
        let lookFor = purpose == .discover ? watchList.promptNames : []
        let scope: ShelfReader.Scope = record?.readsSections == false ? .wholePhoto : plan.bandsAreShelves ? .oneShelf : .section
        var waiting = tilesToRead
        var attempts: [Int: Int] = [:]
        let boxes = record?.boxes ?? []
        ShelfLog.note("Reading \(waiting.count) of \(plan.tiles.count) sections, \(ShelfReader.maxConcurrentTiles) at a time")

        await withTaskGroup(of: TileOutcome.self) { group in
            for tile in waiting.prefix(ShelfReader.maxConcurrentTiles) {
                group.addTask { await self.read(tile, of: pixels, hint: hint, lookFor: lookFor, scope: scope, boxes: boxes) }
            }
            waiting.removeFirst(min(waiting.count, ShelfReader.maxConcurrentTiles))
            for await outcome in group {
                if Task.isCancelled { return }
                switch outcome.result {
                case .success(let reading):
                    record?.reopens = nil
                    let isPartial = reading.engine != .cloud
                    let earlier = record?.readings.firstIndex { $0.tile.index == outcome.tile.index }
                    if let earlier, !isPartial {
                        record?.readings.remove(at: earlier)
                    }
                    // A second reading by the smaller model adds nothing to the first.
                    if earlier == nil || !isPartial {
                        record?.readings.append(.init(tile: outcome.tile, guesses: reading.guesses, isPartial: isPartial))
                    }
                    rereading.remove(outcome.tile.index)
                    for label in reading.sectionLabels where !sectionLabels.contains(where: { $0.caseInsensitiveCompare(label) == .orderedSame }) {
                        sectionLabels.append(label)
                    }
                    record?.sectionLabels = sectionLabels
                    engine = engine ?? reading.engine
                    record?.engine = engine?.rawValue
                    await showNewSpines()
                    if Task.isCancelled { return }
                    save()
                    noteReadingProgress()
                    phase = .readingSections(done: record?.readings.count ?? 0, total: plan.tiles.count)
                    note("Section \(outcome.tile.index + 1) read")
                    await scoreWhileReading()
                case .failure(let error):
                    // Locked or in another app, a request often ends in an error. That's no verdict on the section.
                    if isInBackground {
                        pause()
                        return
                    }
                    attempts[outcome.tile.index, default: 0] += 1
                    switch error as? AIError {
                    case .quotaReached?, .unavailable?:
                        // The rest would fail the same way. They stay unread, for "Keep Scanning".
                        waiting = []
                    case .declined?, .contextTooLarge?:
                        record?.failedTiles.insert(outcome.tile.index)
                    default:
                        if attempts[outcome.tile.index] == 1 {
                            waiting.append(outcome.tile)
                        } else {
                            record?.failedTiles.insert(outcome.tile.index)
                        }
                    }
                }
                guard !waiting.isEmpty, !Task.isCancelled else { continue }
                let tile = waiting.removeFirst()
                group.addTask { await self.read(tile, of: pixels, hint: hint, lookFor: lookFor, scope: scope, boxes: boxes) }
            }
        }
    }

    private struct TileOutcome: Sendable {
        let tile: ShelfTile
        let result: Result<ShelfReader.Reading, Error>
    }

    /// Reads one section and finds its books' places on the photo.
    private func read(
        _ tile: ShelfTile,
        of pixels: CGImage,
        hint: String?,
        lookFor: [String],
        scope: ShelfReader.Scope,
        boxes: [RecognizedTextBox]
    ) async -> TileOutcome {
        let started = ContinuousClock.now
        guard let image = ShelfReader.image(of: tile, in: pixels) else {
            return TileOutcome(tile: tile, result: .failure(AIError.failed("A section of the photo couldn't be cut out.")))
        }
        do {
            var reading = try await reader.read(image, hint, lookFor, scope)
            let guesses = reading.guesses.map { guess in
                var guess = guess
                guess.region = tile.rect
                return guess
            }
            reading.guesses = await SpineLocator.placed(guesses, in: boxes)
            ShelfLog.note("Section \(tile.index + 1): \(guesses.count) books, \(reading.engine), \(ShelfLog.seconds(since: started))")
            return TileOutcome(tile: tile, result: .success(reading))
        } catch {
            ShelfLog.note("Section \(tile.index + 1) failed after \(ShelfLog.seconds(since: started)): \(error)")
            return TileOutcome(tile: tile, result: .failure(error))
        }
    }

    private static func resized(_ image: UIImage, to maxDimension: CGFloat) async -> UIImage {
        await Task.detached(priority: .userInitiated) { ShelfImagePreparation.upright(image, maxDimension: maxDimension) }.value
    }

    /// Returns when `task` is done or the time is up, whichever is first. The task carries on either way.
    private static func wait(for task: Task<Void, Never>, atMost limit: Duration) async {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let first = Task { await task.value; continuation.finish() }
        let second = Task { try? await Task.sleep(for: limit); continuation.finish() }
        for await _ in stream {}
        first.cancel()
        second.cancel()
    }

    // MARK: - Matching

    private func isWaitingForSearch(_ item: ShelfItem) -> Bool {
        item.match == nil && !searchedIDs.contains(item.id) && ShelfPipeline.isWorthSearching(item.guess, sectionLabels: sectionLabels)
    }

    /// Looks spines up on Hardcover while the photo is still being read, likeliest picks first, until everything
    /// is read and looked up or the scan's limit is reached. Answers kept from earlier scans don't count.
    private func searchHardcover() async {
        guard let dataSource else { return }
        // The progress shown after the reading counts only the lookups left by then.
        var searchesBeforeMatching: Int?
        while !Task.isCancelled {
            let waiting = items.filter { isWaitingForSearch($0) && searchFailures[$0.id, default: 0] < 2 }
            let used = record?.searchesUsed ?? 0
            guard let guess = ShelfPipeline.searchOrder(waiting).first, used < searchAllowance else {
                if isReadingDone { return }
                try? await Task.sleep(for: .milliseconds(200))
                continue
            }
            if isReadingDone {
                if searchesBeforeMatching == nil { searchesBeforeMatching = used }
                let done = used - (searchesBeforeMatching ?? used)
                phase = .matching(done: done, total: done + min(waiting.count, searchLimit - used))
            }
            if let known = lookups.results(for: guess.searchQuery) {
                markSearched(guess)
                await note(known, for: guess)
                await Task.yield()
                continue
            }
            do {
                let results = try await dataSource.searchBooks(query: guess.searchQuery, page: 1, perPage: 5)
                record?.searchesUsed += 1
                // While sections are unread, one of them may be what closes the app, and a lookup finishes long
                // before a section does. So lookups count as getting further only once the reading is over.
                if isReadingDone { record?.reopens = nil }
                lookups.store(results, for: guess.searchQuery)
                markSearched(guess)
                await note(results, for: guess)
                save()
            } catch {
                if Task.isCancelled { return }
                // Locked or in another app, requests end in errors that say nothing about the book.
                if isInBackground {
                    pause()
                    return
                }
                // Not counted as looked up, so "Check More Books" can try it again.
                searchFailures[guess.id, default: 0] += 1
                Logger.sync.notice("Shelf search failed for one spine: \(String(describing: error), privacy: .public)")
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// Looks one spine up, because the user tapped it. Nil when nothing on Hardcover is clearly this book.
    func lookUp(_ item: ShelfItem) async throws -> Book? {
        if let known = items.first(where: { $0.id == item.id }), let book = book(for: known) { return book }
        guard let dataSource else { return nil }
        let query = item.guess.searchQuery
        let results: [HardcoverSearchResult]
        if let known = lookups.results(for: query) {
            results = known
        } else {
            results = try await dataSource.searchBooks(query: query, page: 1, perPage: 5)
            lookups.store(results, for: query)
        }
        guard let match = ShelfPipeline.bestSearchMatch(for: item.guess, in: results) else { return nil }
        var found = item
        found.match = match
        if let index = items.firstIndex(where: { $0.id == item.id }), items[index].match == nil {
            items[index].match = match
            await markLookingFor(targets: Self.libraryTargets())
            save()
        }
        return book(for: found)
    }

    /// A spine read again, better, while it was being looked up keeps its place in line: only the old text was searched.
    private func markSearched(_ guess: SpineGuess) {
        guard let item = items.first(where: { $0.id == guess.id }), item.guess.searchQuery != guess.searchQuery else {
            searchedIDs.insert(guess.id)
            return
        }
    }

    /// Lookups allowed so far. While sections are unread, some are held back for the books still to come.
    private var searchAllowance: Int {
        guard !isReadingDone, let total = record?.plan?.tiles.count, total > 0 else { return searchLimit }
        let share = Double((record?.readings.count ?? 0) + 1) / Double(total + 1)
        return Int(Double(searchLimit) * share)
    }

    private func note(_ results: [HardcoverSearchResult], for guess: SpineGuess) async {
        // The spine may have been read again, better, while the answer was on its way.
        guard let index = items.firstIndex(where: { $0.id == guess.id }), items[index].match == nil,
              let best = ShelfPipeline.bestSearchMatch(for: items[index].guess, in: results) else { return }
        items[index].match = best
        await markLookingFor(targets: Self.libraryTargets())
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

    private func markLookingFor(targets: [ShelfTarget]) async {
        let byId = Dictionary(targets.map { ($0.bookId, $0) }, uniquingKeysWith: { first, _ in first })
        for index in items.indices {
            guard let match = items[index].match, let target = byId[match.bookId] else { continue }
            items[index].relation = TasteManager.relation(for: match.bookId)
            if let lookingFor = ShelfPipeline.lookingFor(guess: items[index].guess, target: target) {
                items[index].lookingFor = lookingFor
            }
        }
        // A matched title can turn out to be in a watched series; specific wishlist hits keep priority.
        await markWatchHits()
    }

    /// Flags spines from watched series, brands and authors. Fills only items with nothing better, and looks at each
    /// spine again only when its reading or its match has changed.
    private func markWatchHits() async {
        guard purpose == .discover, !watchList.watches.isEmpty else { return }
        if watchList.watches != preparedWatches.map(\.watch) {
            preparedWatches = watchList.watches.map(WatchMatcher.PreparedWatch.init)
            watchChecked = [:]
        }
        var waiting: [UUID: [SpineGuess]] = [:]
        for item in items where item.lookingFor == nil {
            let state = WatchCheck(guess: item.guess, bookId: item.match?.bookId)
            guard watchChecked.updateValue(state, forKey: item.id) != state else { continue }
            var readings = [item.guess]
            // After a match, check the catalogue title and authors first.
            if let match = item.match {
                var guess = item.guess
                guess.title = match.title
                if guess.author == nil { guess.author = match.authors.first }
                readings.insert(guess, at: 0)
            }
            waiting[item.id] = readings
        }
        guard !waiting.isEmpty else { return }
        let hits = await WatchMatcher.hits(for: waiting, in: preparedWatches)
        for index in items.indices where items[index].lookingFor == nil {
            guard let hit = hits[items[index].id] else { continue }
            items[index].lookingFor = .watch(hit.name, hit.evidence)
        }
    }

    private struct WatchCheck: Equatable {
        let guess: SpineGuess
        let bookId: Int?
    }

    // MARK: - Adding a shelf

    /// Picks an edition for every book to add that doesn't have one yet. One request per book, in shelf order,
    /// so the rows fill in from the top. Books whose spine read clearly are ticked as their edition arrives.
    private func pickEditions() async {
        var tried = Set<Int>()
        /// Asked again after every book, because the user can correct one while this runs.
        func pending() -> [ShelfItem] {
            addCandidates.filter { item in
                guard let bookId = item.match?.bookId, !tried.contains(bookId) else { return false }
                return editionPicks[bookId] == nil || editionPicks[bookId] == .failed || editionPicks[bookId] == .loading
            }
        }
        var waiting = pending()
        guard !waiting.isEmpty else { return }
        phase = .pickingEditions(done: 0, total: waiting.count)
        while let item = waiting.first {
            if Task.isCancelled { return }
            for item in waiting {
                if let bookId = item.match?.bookId { editionPicks[bookId] = .loading }
            }
            guard let bookId = item.match?.bookId else { return }
            tried.insert(bookId)
            do {
                let editions = isPickedByUser(bookId) ? [] : try await loadEditions(bookId)
                // Stopped or left meanwhile: the results are on screen, so don't touch them.
                if Task.isCancelled { return }
                if isPickedByUser(bookId) {
                    // The user chose one while this was loading. Theirs stays.
                } else if let choice = ShelfEditionChooser.choose(from: editions, for: item.guess) {
                    editionPicks[bookId] = .chosen(choice)
                    // Ticked only when the spine read well and clearly is this book. The rest wait for the user.
                    if item.guess.confidence != .low, item.match.map({ $0.score >= Self.sureMatchScore }) == true { selectedBookIds.insert(bookId) }
                } else {
                    editionPicks[bookId] = .noEditions
                }
            } catch {
                if Task.isCancelled { return }
                // As for lookups: not this book's fault. It stays waiting for when the user is back.
                if isInBackground {
                    pause()
                    return
                }
                if !isPickedByUser(bookId) { editionPicks[bookId] = .failed }
                Logger.sync.notice("Shelf add could not load editions: \(String(describing: error), privacy: .public)")
            }
            waiting = pending()
            phase = .pickingEditions(done: tried.count, total: tried.count + waiting.count)
            save()
        }
    }

    private func isPickedByUser(_ bookId: Int) -> Bool {
        if case .chosen(let choice) = editionPicks[bookId] { return choice.confidence == .chosenByYou }
        return false
    }

    /// Uses the edition the user picked from the list, and ticks the book.
    func setEdition(_ edition: Edition, forBookId bookId: Int) {
        editionPicks[bookId] = .chosen(.init(edition: edition, confidence: .chosenByYou))
        selectedBookIds.insert(bookId)
        save()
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
        findEditions()
    }

    /// Picks editions for books that have none yet, or whose editions failed to load.
    func findEditions() {
        guard purpose == .addToLibrary, !phase.isWorking else { return }
        wrapUp()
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
        save()
        ShelfLog.note("Added \(added) books from the shelf to the user's copies")
        return added
    }

    // MARK: - Scoring

    /// Scores matched books, a few at a time, so top picks fill in before the whole photo is read.
    private func scoreWhileReading() async {
        guard purpose == .discover, TasteManager.shared.profile != nil else { return }
        let unscored = Set(items.filter { $0.verdict == nil }.compactMap(\.match?.bookId))
        guard unscored.count >= 6 else { return }
        await score()
    }

    private func score() async {
        let ids = Set(items.compactMap(\.match?.bookId))
        guard !ids.isEmpty else { return }
        let taste = TasteManager.shared
        for signal in taste.profile?.signalBooks ?? [] where ids.contains(signal.book.id) { tasteBooks[signal.book.id] = signal.book }
        let missing = ids.filter { tasteBooks[$0] == nil }.sorted()
        if let dataSource, !missing.isEmpty {
            do {
                for book in try await dataSource.fetchTasteBooks(ids: missing) { tasteBooks[book.id] = book }
            } catch {
                Logger.sync.notice("Shelf scoring could not load book details: \(String(describing: error), privacy: .public)")
            }
        }
        if Task.isCancelled { return }
        let unscored = Set(items.filter { $0.verdict == nil }.compactMap(\.match?.bookId))
        let started = ContinuousClock.now
        let verdicts = await taste.verdicts(for: unscored.compactMap { tasteBooks[$0] })
        if Task.isCancelled { return }
        ShelfLog.note("Scored \(verdicts.count) books against \(taste.profile?.signalBooks.count ?? 0): \(ShelfLog.seconds(since: started))")
        for index in items.indices where items[index].verdict == nil {
            guard let bookId = items[index].match?.bookId, let verdict = verdicts[bookId] else { continue }
            items[index].verdict = verdict
            // Next in a series the user likes and has not finished.
            if items[index].lookingFor == nil, let book = tasteBooks[bookId], let seriesId = book.seriesId,
               let affinity = taste.profile?.seriesAffinity[seriesId], affinity > 0.3, verdict.relation == nil {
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

/// The parts of a scan that need the photo's pixels, apart so tests can stand in for them.
struct ShelfScanReader: Sendable {
    /// Reading with Apple's models is off, because a scan has to finish in seconds and no part of the photo should have
    /// to leave the phone for it. The code stays, so the two can be compared.
    static let readsWithModels = false

    /// Lines of text on the photo, or on the shelf cut out of it.
    var findText: @Sendable (CGImage) async -> [RecognizedTextBox]
    /// A quick, rough look that tells the shelves in a photo apart. Without one, the photo is read whole.
    var findShelves: (@Sendable (CGImage) async -> [RecognizedTextBox])?
    /// Whether a model on this phone can read images right now.
    var canReadImages: @MainActor @Sendable () -> Bool
    /// Whether the better, cloud model can take requests, so a section the smaller one read is worth reading again.
    var canReadWell: @MainActor @Sendable () -> Bool = { true }
    /// The books in one section: the image, the taste hint, names to look for and what the image shows.
    var read: @MainActor @Sendable (UIImage, String?, [String], ShelfReader.Scope) async throws -> ShelfReader.Reading

    static let live = ShelfScanReader(
        findText: { await SpineTextRecognizer.recognize($0) },
        findShelves: { await SpineTextRecognizer.skim($0) },
        canReadImages: {
            if readsWithModels, #available(iOS 27, *) {
                IntelligenceStatus.shared.refresh()
                return IntelligenceStatus.shared.imageInputAvailable
            }
            return false
        },
        canReadWell: {
            IntelligenceStatus.shared.refresh()
            return IntelligenceStatus.shared.cloudUsable
        },
        read: { image, hint, lookFor, scope in
            // Said twice, so that no way into a scan can send the photo while this is off.
            guard readsWithModels, #available(iOS 27, *) else { throw AIError.unavailable("Apple Intelligence isn't available.") }
            // Locked or in another app, cloud requests get cut off. That's no reason to settle for the smaller model.
            let isInFront = UIApplication.shared.applicationState != .background
            return try await ShelfReader.read(image, tasteHint: hint, lookFor: lookFor, scope: scope, allowFallback: isInFront)
        }
    )
}
