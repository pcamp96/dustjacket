#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// Everything a shelf scan has worked out so far, saved after each step so a scan can carry on from there when the
/// phone locks, the user leaves or the app is closed. The photo is saved next to it.
struct ShelfScanRecord: Codable, Sendable {
    /// Raised when saved scans from older builds can't be read any more.
    static let currentVersion = 1

    enum Status: String, Codable, Sendable {
        case working
        /// The user stopped early and kept what was there.
        case stopped
        case finished
    }

    var version = Self.currentVersion
    var id = UUID()
    /// The Hardcover account that made the scan.
    var accountId: Int?
    var startedAt = Date.now
    var updatedAt = Date.now
    var status: Status = .working
    /// The scan was on screen when it was last saved, so it's shown again after the app was closed on it.
    var isOnScreen = true
    /// Times the scan opened by itself since it last got further. Optional so that scans saved by build 91 open.
    var reopens: Int?

    /// Read in sections; false for one image of the whole photo.
    var readsSections = true
    /// Lines found by text recognition. Nil until it has run.
    var boxes: [RecognizedTextBox]?
    var bands: [ClosedRange<CGFloat>]?
    /// Where the books are on each shelf in `bands`, when the photo is read one shelf at a time.
    var shelfAreas: [CGRect]?
    /// The shelf to read next, and those read already, 1-based from the top. Both nil when the photo is read whole,
    /// as in scans from builds up to 94.
    var shelfToRead: Int?
    var shelvesRead: [Int]?
    /// The camera's guide cut the photo to one shelf, so there are no others to look for.
    var isOneShelf: Bool?
    /// From taking the photo to the first books on screen.
    var firstResultSeconds: Double?
    var plan: ShelfTilePlan?
    /// Spines worked out from the text alone. Shown until a model has read that part of the photo.
    var textSpines: [SpineGuess] = []
    var readings: [ShelfTiling.TileReading] = []
    /// Sections that failed twice or were declined, by tile index.
    var failedTiles: Set<Int> = []
    var sectionLabels: [String] = []
    var engine: String?
    var megapixels: Double?
    /// Time spent working, without the time the scan was paused.
    var secondsWorked: Double = 0

    var items: [ShelfItem] = []
    var searchedIDs: Set<UUID> = []
    /// Lookups sent to Hardcover since the limit was last raised.
    var searchesUsed = 0

    var editions: [Int: ShelfEditionChooser.Choice] = [:]
    var booksWithoutEditions: Set<Int> = []
    var selectedBookIds: Set<Int> = []
    var addedBookIds: Set<Int> = []

    /// Shelves in the photo that haven't been read, 1-based from the top.
    var otherShelves: [Int] {
        guard let bands, let shelvesRead else { return [] }
        return bands.indices.map { $0 + 1 }.filter { !shelvesRead.contains($0) }
    }

    /// Sections still to read.
    var unreadTiles: [ShelfTile] {
        let done = Set(readings.map(\.tile.index)).union(failedTiles)
        return (plan?.tiles ?? []).filter { !done.contains($0.index) }
    }

    /// Sections that were given up, and with `includingPartial` also those only the smaller model read. Worth another
    /// try when the user asks to keep scanning.
    func missedTiles(includingPartial: Bool) -> [ShelfTile] {
        let missed = failedTiles.union(includingPartial ? readings.filter(\.isPartial).map(\.tile.index) : [])
        return (plan?.tiles ?? []).filter { missed.contains($0.index) }
    }

    /// Whether to open the scan again by itself. Only once without getting further: if the scan is what closes the
    /// app, it would otherwise do so at every launch.
    func reopensByItself(now: Date = .now) -> Bool {
        isOnScreen && (reopens ?? 0) == 0 && now.timeIntervalSince(updatedAt) < ShelfScanStore.reopenLimit
    }

    /// Books matched so far, each counted once.
    var bookCount: Int { Set(items.compactMap(\.match?.bookId)).count }
}

/// Puts the spines read by a model and those found by text recognition into one list, keeping what's already known
/// about each spine as more of the photo is read. Pure, so it is unit-tested.
enum ShelfAssembler {
    static func items(from record: ShelfScanRecord) -> [ShelfItem] {
        let bandsAreShelves = record.plan?.bandsAreShelves ?? false
        let read = ShelfTiling.merge(record.readings, bandsAreShelves: bandsAreShelves)
        let known = Dictionary(record.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let readIDs = Set(read.map(\.id))

        // Spines the last list had that a new reading now covers. Their match, and their place in the list on
        // screen, pass to the spine that replaces them.
        var replaced = record.items.filter { !readIDs.contains($0.id) }
        var guesses: [SpineGuess] = []
        var inherited: [UUID: ShelfItem] = [:]
        for var guess in read {
            if known[guess.id] == nil, let index = replaced.firstIndex(where: { isSameSpine($0.guess, guess) }) {
                let old = replaced.remove(at: index)
                guess.id = old.id
                inherited[old.id] = old
            }
            guesses.append(guess)
        }

        let readAreas = record.readings.filter { !$0.isPartial }.map(\.tile.rect)
        let taken = Set(guesses.map(\.id))
        for spine in record.textSpines where !taken.contains(spine.id) {
            guard !guesses.contains(where: { $0.spineText == nil && isSameSpine(spine, $0) }) else { continue }
            let old = known[spine.id]
            let isRead = readAreas.contains { area in spine.box.map { area.contains(CGPoint(x: $0.midX, y: $0.midY)) } ?? false }
            // The model has been over this part of the photo. Keep only text that turned out to be a book.
            if isRead, old?.match == nil, old?.lookingFor == nil { continue }
            if isRead, let id = old?.match?.bookId, guesses.contains(where: { (inherited[$0.id] ?? known[$0.id])?.match?.bookId == id }) { continue }
            guesses.append(spine)
        }

        let unfinished = bandsAreShelves ? Set(record.unreadTiles.map { $0.band + 1 }) : (record.unreadTiles.isEmpty ? [] : Set(guesses.map(\.shelfRow)))
        return ShelfPipeline.items(for: guesses, shelfCount: record.bands?.count, unfinishedRows: unfinished).map { item in
            guard let old = inherited[item.id] ?? known[item.id] else { return item }
            var item = item
            // A match made from rough text has to fit the better reading too.
            if let match = old.match, inherited[item.id] == nil || old.guess.spineText == nil
                || TitleMatching.matchScore(guess: item.guess, title: match.title, authors: match.authors) >= ShelfPipeline.searchAcceptScore {
                item.match = match
                item.verdict = old.verdict
                item.lookingFor = old.lookingFor
                item.relation = old.relation
            } else if old.match == nil {
                item.lookingFor = old.lookingFor
            }
            return item
        }
    }

    /// Two readings of one spine: the same shelf, much the same words, and the same place when both have one.
    static func isSameSpine(_ lhs: SpineGuess, _ rhs: SpineGuess) -> Bool {
        if let left = lhs.box, let right = rhs.box {
            guard left.insetBy(dx: -0.005, dy: -0.01).intersects(right) else { return false }
        } else if lhs.shelfRow != rhs.shelfRow {
            return false
        } else if let area = lhs.region ?? rhs.region, let box = lhs.box ?? rhs.box, !area.contains(CGPoint(x: box.midX, y: box.midY)) {
            return false
        }
        let left = lhs.spineText ?? lhs.title, right = rhs.spineText ?? rhs.title
        return max(TitleMatching.titleSimilarity(left, right), TitleMatching.titleSimilarity(right, left)) >= 0.6
            || TitleMatching.titleSimilarity(lhs.title, rhs.title) >= 0.6
    }
}
