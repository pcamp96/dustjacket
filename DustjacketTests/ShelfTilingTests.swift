#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation
import Testing
@testable import Dustjacket

/// Full-resolution shelf reading: tile layout, shelf bands and merging tile readings.
struct ShelfTilingTests {
    private static let fourShelves: [ClosedRange<CGFloat>] = [0...0.3, 0.3...0.55, 0.55...0.8, 0.8...1]

    // MARK: - Layout

    @Test func iPhone24MPPhotoOfFourShelvesIsSixteenNativeTiles() {
        let plan = ShelfTiling.plan(pixelSize: CGSize(width: 5712, height: 4284), bands: Self.fourShelves)
        #expect(plan.tiles.count == 16)
        #expect(plan.bandsAreShelves)
        for tile in plan.tiles {
            let pixels = tile.pixelRect(in: CGSize(width: 5712, height: 4284))
            // Every tile goes to the model at full resolution: no edge above the limit.
            #expect(pixels.width <= ShelfTiling.maxTilePixels + 1)
            #expect(pixels.height <= ShelfTiling.maxTilePixels + 1)
        }
    }

    @Test func iPhone12MPPhotoIsThreeColumnsPerShelf() {
        let plan = ShelfTiling.plan(pixelSize: CGSize(width: 4032, height: 3024), bands: Self.fourShelves)
        #expect(plan.tiles.count == 12)
        #expect(Set(plan.tiles.map(\.column)) == [0, 1, 2])
    }

    @Test func tilesCoverEveryPixelWithOverlap() {
        let size = CGSize(width: 4032, height: 3024)
        let plan = ShelfTiling.plan(pixelSize: size, bands: Self.fourShelves)
        let firstBand = plan.tiles.filter { $0.band == 0 }.map { $0.pixelRect(in: size) }
        #expect(firstBand.first?.minX == 0)
        #expect(firstBand.last?.maxX == size.width)
        for (left, right) in zip(firstBand, firstBand.dropFirst()) {
            #expect(left.maxX - right.minX >= ShelfTiling.overlapPixels - 1)
        }
    }

    @Test func smallPhotoIsOneTilePerShelf() {
        let plan = ShelfTiling.plan(pixelSize: CGSize(width: 2000, height: 1500), bands: [0...0.5, 0.5...1])
        #expect(plan.tiles.count == 2)
        #expect(plan.tiles.allSatisfy { $0.rect.width == 1 })
    }

    /// A 48 MP photo held upright: three shelves, each taller than a tile.
    @Test func aTallShelfStaysInOnePieceSoShelvesAreCountedRight() throws {
        let size = CGSize(width: 6048, height: 8064)
        let plan = ShelfTiling.plan(pixelSize: size, bands: [0...0.33, 0.33...0.66, 0.66...1])
        #expect(plan.bandsAreShelves)
        #expect(Set(plan.tiles.map(\.band)) == [0, 1, 2])
        for tile in plan.tiles {
            #expect(tile.rect.height > 0.32)
            // Wider too, so it isn't a narrow strip once shrunk.
            #expect(tile.rect.width * size.width >= tile.rect.height * size.height * 0.95)
        }
        let second = try #require(plan.tiles.first { $0.band == 1 })
        let merged = ShelfTiling.merge([.init(tile: second, guesses: [SpineGuess(title: "Emma", shelfRow: 1, position: 1)])], bandsAreShelves: true)
        #expect(merged.first?.shelfRow == 2)
        #expect(ShelfPositionText.shelf(row: 2, rowCount: 3) == "2nd shelf from the top")
    }

    @Test func withoutShelvesItIsAGrid() {
        let plan = ShelfTiling.plan(pixelSize: CGSize(width: 4032, height: 3024), bands: nil)
        #expect(!plan.bandsAreShelves)
        #expect(plan.tiles.count == 6)  // 3 columns × 2 rows
    }

    @Test func tileCountIsCapped() {
        let plan = ShelfTiling.plan(pixelSize: CGSize(width: 8000, height: 6000), bands: nil, maxTiles: 8)
        #expect(plan.tiles.count <= 8)
        #expect(!plan.tiles.isEmpty)
    }

    @Test func spansAreEvenAndOverlap() {
        let spans = ShelfTiling.spans(length: 5000, tile: 2048, overlap: 260)
        #expect(spans.first?.lowerBound == 0)
        #expect(spans.last?.upperBound == 5000)
        #expect(spans.allSatisfy { $0.upperBound - $0.lowerBound <= 2048 })
        #expect(ShelfTiling.spans(length: 1500, tile: 2048, overlap: 260) == [0...1500])
    }

    // MARK: - Shelf bands

    @Test func shelfBandsComeFromSpineText() throws {
        var boxes: [RecognizedTextBox] = []
        for (index, shelfTop) in [0.08, 0.40, 0.70].enumerated() {
            for spine in 0..<6 {
                let x = 0.1 + CGFloat(spine) * 0.12
                boxes.append(RecognizedTextBox(text: "Book \(index)-\(spine)",
                                               box: CGRect(x: x, y: shelfTop + CGFloat(spine % 2) * 0.02, width: 0.02, height: 0.18)))
            }
        }
        // A shelf label: horizontal, ignored.
        boxes.append(RecognizedTextBox(text: "Pre-Teen / Young Adult", box: CGRect(x: 0.4, y: 0.33, width: 0.2, height: 0.02)))
        let bands = try #require(ShelfTiling.shelfBands(from: boxes))
        #expect(bands.count == 3)
        #expect(bands.first?.lowerBound == 0)
        #expect(bands.last?.upperBound == 1)
        #expect(bands[0].upperBound > 0.28 && bands[0].upperBound < 0.40)
        #expect(bands[1].upperBound > 0.60 && bands[1].upperBound < 0.70)
    }

    @Test func noShelfBandsFromTooLittleText() {
        let boxes = [RecognizedTextBox(text: "A", box: CGRect(x: 0.1, y: 0.1, width: 0.02, height: 0.2))]
        #expect(ShelfTiling.shelfBands(from: boxes) == nil)
    }

    // MARK: - Merge

    private static func tile(band: Int, column: Int, x: CGFloat) -> ShelfTile {
        ShelfTile(index: band * 2 + column, band: band, column: column, rect: CGRect(x: x, y: CGFloat(band) * 0.5, width: 0.55, height: 0.5))
    }

    private static func spines(_ titles: [String]) -> [SpineGuess] {
        titles.enumerated().map { SpineGuess(title: $1, shelfRow: 1, position: $0 + 1) }
    }

    @Test func mergeJoinsColumnsAndDropsOverlapDuplicates() {
        // IMG_2015's top shelf, read in two overlapping tiles: "Ida B" and "Meet Molly" are in both.
        let left = Self.spines(["Here Lies a Ghost", "Falling Short", "Let the Burping Begin", "Ida B", "Meet Molly"])
        let right = Self.spines(["Ida B", "Meet Molly", "Brave Emily", "Meet Felicity", "Wishtree", "York"])
        let merged = ShelfTiling.merge([
            .init(tile: Self.tile(band: 0, column: 0, x: 0), guesses: left),
            .init(tile: Self.tile(band: 0, column: 1, x: 0.45), guesses: right),
        ], bandsAreShelves: true)
        #expect(merged.map(\.title) == ["Here Lies a Ghost", "Falling Short", "Let the Burping Begin", "Ida B", "Meet Molly",
                                       "Brave Emily", "Meet Felicity", "Wishtree", "York"])
        #expect(merged.map(\.position) == Array(1...9))
        #expect(merged.allSatisfy { $0.shelfRow == 1 })
        #expect(merged.last?.region == Self.tile(band: 0, column: 1, x: 0.45).rect)
    }

    @Test func twoCopiesSideBySideInsideATileAreBothKept() {
        let left = Self.spines(["Contagious", "Getting Things Done", "Getting Things Done"])
        let merged = ShelfTiling.merge([.init(tile: Self.tile(band: 0, column: 0, x: 0), guesses: left)], bandsAreShelves: true)
        #expect(merged.count == 3)
    }

    @Test func bandsBecomeShelfRows() {
        let readings: [ShelfTiling.TileReading] = [
            .init(tile: Self.tile(band: 1, column: 0, x: 0), guesses: Self.spines(["Swindle", "Wish"])),
            .init(tile: Self.tile(band: 0, column: 0, x: 0), guesses: Self.spines(["Ida B"])),
        ]
        let merged = ShelfTiling.merge(readings, bandsAreShelves: true)
        #expect(merged.map(\.title) == ["Ida B", "Swindle", "Wish"])
        #expect(merged.map(\.shelfRow) == [1, 2, 2])
        #expect(merged.map(\.position) == [1, 1, 2])
    }

    @Test func gridBandsKeepTheModelsRows() {
        var guesses = Self.spines(["A", "B"])
        guesses[1].shelfRow = 2
        guesses[1].position = 1
        let merged = ShelfTiling.merge([.init(tile: Self.tile(band: 0, column: 0, x: 0), guesses: guesses)], bandsAreShelves: false)
        #expect(merged.map(\.shelfRow) == [1, 2])
    }

    @Test func locatorStaysInsideTheTile() {
        var guess = SpineGuess(title: "Wish", shelfRow: 1, position: 1)
        guess.region = CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)
        let boxes = [
            RecognizedTextBox(text: "WISH", box: CGRect(x: 0.1, y: 0.1, width: 0.02, height: 0.1)),
            RecognizedTextBox(text: "WISH", box: CGRect(x: 0.7, y: 0.1, width: 0.02, height: 0.1)),
        ]
        let located = SpineLocator.locate([guess], in: boxes)
        #expect(located.first?.box?.minX == 0.7)
    }
}
