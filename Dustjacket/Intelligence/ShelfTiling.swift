#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// One piece of a shelf photo sent to the model on its own, at full resolution.
struct ShelfTile: Codable, Equatable, Sendable {
    /// 0-based, in reading order (top band first, left to right).
    let index: Int
    /// The horizontal band (a shelf, when bands come from the photo) this tile belongs to, 0-based.
    let band: Int
    /// Left to right within the band, 0-based.
    let column: Int
    /// Normalized to the photo, top-left origin.
    let rect: CGRect

    /// The tile in pixels of an image of `size`, rounded to whole pixels and kept inside it.
    func pixelRect(in size: CGSize) -> CGRect {
        let x = (rect.minX * size.width).rounded(.down)
        let y = (rect.minY * size.height).rounded(.down)
        let maxX = min(size.width, (rect.maxX * size.width).rounded(.up))
        let maxY = min(size.height, (rect.maxY * size.height).rounded(.up))
        return CGRect(x: max(0, x), y: max(0, y), width: maxX - max(0, x), height: maxY - max(0, y))
    }
}

/// A tile layout for a shelf photo.
struct ShelfTilePlan: Codable, Equatable, Sendable {
    var tiles: [ShelfTile]
    /// True when each band is one shelf (found from the photo), so a band's books share one shelf row.
    var bandsAreShelves: Bool
}

/// Reading a dense shelf at full resolution: the photo is cut into overlapping tiles no larger than the
/// model's comfortable image size, one shelf at a time, and the readings are merged. A 24 MP photo of four
/// shelves becomes about twelve tiles, each sent at native resolution instead of one image shrunk 3×.
/// Pure, so the layout and the merge are unit-tested.
enum ShelfTiling {
    /// Largest tile edge, in pixels, sent without shrinking. Spine text needs pixels; larger images cost more
    /// tokens and time (WWDC26 session 241).
    static let maxTilePixels: CGFloat = 2_048
    /// Horizontal overlap between neighbouring tiles, in pixels, so a spine on a cut is whole in one of them.
    static let overlapPixels: CGFloat = 260
    /// Extra height above and below a shelf band, as a fraction of the photo.
    static let bandMargin: CGFloat = 0.02
    /// Space kept around the text on a shelf when the empty parts of the photo are left out: book tops and
    /// bottoms run past their text, and the first and last spines may show none.
    static let contentMargin = CGSize(width: 0.03, height: 0.05)
    /// Upper bound on tiles per scan (each is one model request against the daily limit).
    static let defaultMaxTiles = 24

    // MARK: - Shelf bands

    /// Vertical bands, one per shelf, found from the OCR boxes of spine text (tall boxes), or nil when the
    /// photo doesn't show clear shelves. Bands cover the whole photo with no gaps.
    static func shelfBands(from boxes: [RecognizedTextBox], minimumBoxesPerShelf: Int = 3) -> [ClosedRange<CGFloat>]? {
        // Spine text runs vertically; horizontal boxes are shelf labels, stickers and cover-out books.
        let spines = boxes.map(\.box).filter { $0.height > $0.width * 1.5 }
        guard spines.count >= minimumBoxesPerShelf else { return nil }
        let rows = shelfRows(for: spines)
        var extents: [Int: (minY: CGFloat, maxY: CGFloat, count: Int)] = [:]
        for (rect, row) in zip(spines, rows) {
            let current = extents[row] ?? (rect.minY, rect.maxY, 0)
            extents[row] = (min(current.minY, rect.minY), max(current.maxY, rect.maxY), current.count + 1)
        }
        let shelves = extents.values
            .filter { $0.count >= minimumBoxesPerShelf }
            .sorted { $0.minY < $1.minY }
        guard !shelves.isEmpty else { return nil }

        // Split points halfway between one shelf's text and the next; the outer bands run to the photo's edges.
        var bands: [ClosedRange<CGFloat>] = []
        var top: CGFloat = 0
        for (index, shelf) in shelves.enumerated() {
            let bottom: CGFloat
            if index + 1 < shelves.count {
                bottom = max(shelf.maxY, (shelf.maxY + shelves[index + 1].minY) / 2)
            } else {
                bottom = 1
            }
            if bottom > top { bands.append(top...min(1, bottom)) }
            top = min(1, bottom)
        }
        return bands.isEmpty ? nil : bands
    }

    /// The shelf each spine's text is on, from the top, 1-based. Between two shelves almost no spine text runs across,
    /// even where books lean, so the photo is split at the emptiest heights.
    static func shelfRows(for spines: [CGRect]) -> [Int] {
        let steps = 200
        var covered = Array(repeating: 0, count: steps)
        for spine in spines {
            let first = min(max(Int(spine.minY * CGFloat(steps)), 0), steps - 1), last = min(max(Int(spine.maxY * CGFloat(steps)), first), steps - 1)
            for step in first...last { covered[step] += 1 }
        }

        var cuts: [Int] = []
        /// Splits a stretch at its emptiest height, when that has under a third of the text on either side of it.
        func split(_ range: Range<Int>) {
            guard range.count > 2 else { return }
            var above = covered[range.lowerBound]
            var below = Array(covered[range])
            for index in below.indices.dropLast().reversed() { below[index] = max(below[index], below[index + 1]) }
            var emptiest = 0.34, run: [Int] = [], best: [Int] = []
            for step in range.dropFirst().dropLast() {
                let least = min(above, below[step - range.lowerBound + 1])
                let share = least >= 3 ? Double(covered[step]) / Double(least) : 1
                if share < emptiest {
                    emptiest = share
                    run = [step]
                    best = run
                } else if share == emptiest, !run.isEmpty {
                    run = run.last == step - 1 ? run + [step] : [step]
                    if run.count > best.count { best = run }
                }
                above = max(above, covered[step])
            }
            guard !best.isEmpty else { return }
            let cut = best[best.count / 2]
            cuts.append(cut)
            split(range.lowerBound..<cut)
            split((cut + 1)..<range.upperBound)
        }
        split(0..<steps)
        cuts.sort()
        func row(_ spine: CGRect, _ cuts: [Int]) -> Int { 1 + cuts.filter { CGFloat($0) / CGFloat(steps) < spine.midY }.count }
        let groups = Dictionary(grouping: spines) { row($0, cuts) }
        let real = cuts.enumerated().filter { index, _ in !areSameBooks(groups[index + 1] ?? [], groups[index + 2] ?? []) }.map(\.element)
        return spines.map { row($0, real) }
    }

    /// Whether the text above and below a gap is on the same spines: in a matching series, every title is at one height
    /// and every author at another. Then nearly all of it lines up; books on two shelves line up only by chance.
    private static func areSameBooks(_ above: [CGRect], _ below: [CGRect]) -> Bool {
        let (few, many) = above.count < below.count ? (above, below) : (below, above)
        guard few.count >= 6 else { return false }
        let inLine = few.filter { text in many.contains { abs($0.midX - text.midX) < min($0.width, text.width) * 0.35 } }
        return inLine.count * 5 >= few.count * 4
    }

    /// The shelf to read first when the photo shows several: the one nearest the middle, leaving out shelves that
    /// show few books because the photo cuts them off. 1-based.
    static func centralShelf(of bands: [ClosedRange<CGFloat>], boxes: [RecognizedTextBox]) -> Int {
        let counts = bands.map { band in boxes.filter { $0.box.height > $0.box.width * 1.5 && band.contains($0.box.midY) }.count }
        let full = bands.indices.filter { counts[$0] * 2 >= counts.max() ?? 0 }
        func distance(_ index: Int) -> CGFloat { abs((bands[index].lowerBound + bands[index].upperBound) / 2 - 0.5) }
        return (full.min { distance($0) < distance($1) } ?? 0) + 1
    }

    /// The part of each band that holds books, from the spine text found there. A band with no text is whole.
    static func content(of bands: [ClosedRange<CGFloat>], boxes: [RecognizedTextBox]) -> [CGRect] {
        let spines = boxes.map(\.box).filter { $0.height > $0.width * 1.5 }
        return bands.map { band in
            let whole = CGRect(x: 0, y: band.lowerBound, width: 1, height: band.upperBound - band.lowerBound)
            let onShelf = spines.filter { band.contains($0.midY) }
            guard let first = onShelf.first else { return whole }
            let text = onShelf.dropFirst().reduce(first) { $0.union($1) }
            let padded = text.insetBy(dx: -contentMargin.width, dy: -contentMargin.height)
            return padded.intersection(CGRect(x: 0, y: whole.minY - bandMargin, width: 1, height: whole.height + 2 * bandMargin))
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
    }

    // MARK: - Layout

    /// Tiles for a photo of `pixelSize`. With shelf bands, each shelf is cut left to right; without, the photo
    /// is a plain grid. When the layout needs more than `maxTiles`, tiles grow (and are shrunk when sent).
    /// - Parameter content: the part of each band that holds books, so empty shelf, wall and floor aren't sent.
    static func plan(
        pixelSize: CGSize,
        bands: [ClosedRange<CGFloat>]?,
        content: [CGRect]? = nil,
        maxTilePixels: CGFloat = maxTilePixels,
        overlapPixels: CGFloat = overlapPixels,
        maxTiles: Int = defaultMaxTiles
    ) -> ShelfTilePlan {
        guard pixelSize.width > 0, pixelSize.height > 0 else { return ShelfTilePlan(tiles: [], bandsAreShelves: false) }
        var tileEdge = maxTilePixels
        while true {
            let plan = layout(pixelSize: pixelSize, bands: bands, content: content, tileEdge: tileEdge, overlapPixels: overlapPixels)
            if plan.tiles.count <= max(1, maxTiles) { return plan }
            tileEdge *= 1.25
        }
    }

    private static func layout(
        pixelSize: CGSize,
        bands: [ClosedRange<CGFloat>]?,
        content: [CGRect]?,
        tileEdge: CGFloat,
        overlapPixels: CGFloat
    ) -> ShelfTilePlan {
        let width = pixelSize.width, height = pixelSize.height

        // Bands in normalized y. Without shelves, a grid of equal bands with a little overlap.
        let rowBands: [ClosedRange<CGFloat>]
        let areas = content.flatMap { $0.count == bands?.count ? $0 : nil }
        if let areas {
            rowBands = areas.map { $0.minY...$0.maxY }
        } else if let bands {
            rowBands = bands.map { band in
                max(0, band.lowerBound - bandMargin)...min(1, band.upperBound + bandMargin)
            }
        } else {
            rowBands = spans(length: height, tile: tileEdge, overlap: overlapPixels).map { $0.lowerBound / height...$0.upperBound / height }
        }
        var tiles: [ShelfTile] = []
        for (bandIndex, band) in rowBands.enumerated() {
            // A shelf taller than a tile stays in one piece and is shrunk when sent. Cutting it would cut every
            // spine and lose count of the shelves, and its text is larger to begin with.
            let scale = max(1, (band.upperBound - band.lowerBound) * height / tileEdge)
            let left = (areas?[bandIndex].minX ?? 0) * width
            let columns = spans(length: (areas?[bandIndex].width ?? 1) * width, tile: tileEdge * scale, overlap: overlapPixels * scale)
                .map { ($0.lowerBound + left)...($0.upperBound + left) }
            for (columnIndex, column) in columns.enumerated() {
                tiles.append(ShelfTile(
                    index: tiles.count,
                    band: bandIndex,
                    column: columnIndex,
                    rect: CGRect(
                        x: column.lowerBound / width,
                        y: band.lowerBound,
                        width: (column.upperBound - column.lowerBound) / width,
                        height: band.upperBound - band.lowerBound
                    )
                ))
            }
        }
        return ShelfTilePlan(tiles: tiles, bandsAreShelves: bands != nil)
    }

    /// Evenly spaced spans of at most `tile` covering `length`, each overlapping the next by at least `overlap`.
    static func spans(length: CGFloat, tile: CGFloat, overlap: CGFloat) -> [ClosedRange<CGFloat>] {
        guard length > tile else { return [0...length] }
        let step = max(1, tile - overlap)
        let count = Int(((length - tile) / step).rounded(.up)) + 1
        let stride = (length - tile) / CGFloat(count - 1)
        return (0..<count).map { index in
            let start = CGFloat(index) * stride
            return start...min(length, start + tile)
        }
    }

    // MARK: - Merge

    /// One tile's reading.
    struct TileReading: Codable, Sendable {
        let tile: ShelfTile
        var guesses: [SpineGuess]
        /// Read by the smaller on-device model, which misses most spines on a full shelf.
        var isPartial = false
    }

    /// Joins tile readings into one shelf reading: shelf rows from the bands, positions counted left to right
    /// across columns, and books read twice where tiles overlap kept once. Works on any subset of the tiles, so
    /// books can be shown while the rest are still being read.
    static func merge(_ readings: [TileReading], bandsAreShelves: Bool) -> [SpineGuess] {
        let byBand = Dictionary(grouping: readings, by: \.tile.band)
        var result: [SpineGuess] = []
        var rowBase = 0
        for band in byBand.keys.sorted() {
            // A shelf keeps its number while the ones above it are unread.
            if bandsAreShelves { rowBase = band }
            let columns = byBand[band, default: []].sorted { $0.tile.column < $1.tile.column }
            // Within a band, local shelf rows (when a band isn't one shelf) are kept apart.
            var rowsInBand: [Int: [SpineGuess]] = [:]
            var previousColumn: [Int: [SpineGuess]] = [:]
            for reading in columns {
                let ordered = reading.guesses.sorted { ($0.shelfRow, $0.position) < ($1.shelfRow, $1.position) }
                var thisColumn: [Int: [SpineGuess]] = [:]
                for var guess in ordered {
                    let localRow = bandsAreShelves ? 1 : max(1, guess.shelfRow)
                    let earlier = previousColumn[localRow] ?? []
                    let thisRow = thisColumn[localRow] ?? []
                    // A duplicate sits at the end of the previous tile and the start of this one.
                    if isOverlapDuplicate(guess, earlier: earlier, headIndex: thisRow.count) { continue }
                    // The bands above and below share a margin, and a neighboring bookcase's shelves sit at other
                    // heights, so one spine can be read in two bands.
                    if result.contains(where: { isSamePlace($0, guess) && isSameTitle($0, guess) }) { continue }
                    guess.region = reading.tile.rect
                    thisColumn[localRow, default: []].append(guess)
                }
                for (row, guesses) in thisColumn {
                    rowsInBand[row, default: []].append(contentsOf: guesses)
                }
                previousColumn = thisColumn
            }
            let localRows = rowsInBand.keys.sorted()
            for (offset, localRow) in localRows.enumerated() {
                for (index, var guess) in (rowsInBand[localRow] ?? []).enumerated() {
                    guess.shelfRow = rowBase + offset + 1
                    guess.position = index + 1
                    result.append(guess)
                }
            }
            rowBase += max(1, localRows.count)
        }
        return result
    }

    /// True when `guess`, near the start of its tile, repeats a book near the end of the previous tile.
    private static func isOverlapDuplicate(_ guess: SpineGuess, earlier: [SpineGuess], headIndex: Int) -> Bool {
        guard !earlier.isEmpty, headIndex < overlapWindow else { return false }
        return earlier.suffix(overlapWindow).contains { other in
            // Two copies found in two places are two books, however close.
            if other.box != nil, guess.box != nil, !isSamePlace(other, guess) { return false }
            return isSameTitle(other, guess)
        }
    }

    private static func isSameTitle(_ lhs: SpineGuess, _ rhs: SpineGuess) -> Bool {
        TitleMatching.titleSimilarity(lhs.title, rhs.title) >= 0.9
            && (lhs.author == nil || rhs.author == nil || TitleMatching.authorMatches(lhs.author, [rhs.author!]) != false)
    }

    /// Both were found on the photo, in boxes that mostly cover each other.
    static func isSamePlace(_ lhs: SpineGuess, _ rhs: SpineGuess) -> Bool {
        guard let left = lhs.box, let right = rhs.box else { return false }
        let shared = left.intersection(right)
        guard !shared.isNull else { return false }
        let smaller = min(left.width * left.height, right.width * right.height)
        return smaller > 0 && (shared.width * shared.height) / smaller > 0.5
    }

    /// How many spines at a tile's edge can also appear in its neighbour. The overlap is a few spines wide.
    static let overlapWindow = 8
}
