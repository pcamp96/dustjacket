#if canImport(CoreGraphics)
import CoreGraphics
#endif
import CoreMedia
import Foundation
import Testing
import UIKit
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

    /// Books lean, so the middles of their titles drift up and down the shelf. The gap between shelves stays empty.
    @Test func leaningBooksDontJoinTwoShelves() {
        // Books are as thick as they are, so those on one shelf don't line up with those on the next.
        func shelf(top: CGFloat) -> [RecognizedTextBox] {
            (0..<12).map { index in
                let shift = CGFloat(index % 4) * 0.03
                return RecognizedTextBox(text: "SPINE", box: CGRect(x: 0.05 + CGFloat(index) * (0.06 + top * 0.03), y: top + shift, width: 0.02, height: 0.11))
            }
        }
        let boxes = shelf(top: 0.08) + shelf(top: 0.33) + shelf(top: 0.62)
        let bands = ShelfTiling.shelfBands(from: boxes)
        #expect(bands?.count == 3)
        #expect(ShelfTiling.centralShelf(of: bands ?? [], boxes: boxes) == 2)
        #expect(ShelfTiling.shelfBands(from: shelf(top: 0.3))?.count == 1)
    }

    /// Every title at one height and every author at another, with an empty strip between them.
    @Test func aMatchingSeriesIsOneShelf() {
        func series(top: CGFloat, spacing: CGFloat) -> [RecognizedTextBox] {
            (0..<12).flatMap { index in
                let x = 0.05 + CGFloat(index) * spacing
                return [RecognizedTextBox(text: "TITLE", box: CGRect(x: x, y: top, width: 0.02, height: 0.1)),
                        RecognizedTextBox(text: "AUTHOR", box: CGRect(x: x + 0.002, y: top + 0.14, width: 0.016, height: 0.05))]
            }
        }
        let one = series(top: 0.3, spacing: 0.05)
        #expect(ShelfTiling.shelfBands(from: one)?.count == 1)
        // A few authors weren't read.
        #expect(ShelfTiling.shelfBands(from: one.enumerated().filter { $0.offset % 6 != 1 }.map(\.element))?.count == 1)
        // Two shelves of them are still two.
        #expect(ShelfTiling.shelfBands(from: series(top: 0.1, spacing: 0.05) + series(top: 0.6, spacing: 0.043))?.count == 2)
    }

    /// 5712×4284 is on offer, but only arrives at that size with deferred delivery.
    @Test func theCameraIsAskedForASizeItDelivers() {
        func size(_ width: Int32, _ height: Int32) -> CMVideoDimensions { CMVideoDimensions(width: width, height: height) }
        #expect(ShelfCamera.photoSize(from: [size(4032, 3024), size(5712, 4284), size(8064, 6048)])?.width == 8064)
        #expect(ShelfCamera.photoSize(from: [size(4032, 3024), size(5712, 4284)])?.width == 4032)
        #expect(ShelfCamera.photoSize(from: []) == nil)
    }

    /// Camera photos are stored on their side when the phone is upright.
    @MainActor @Test func theGuideCutsTheSameStripHoweverThePhotoIsStored() throws {
        // Upright 30×40, with the strip inside the guide red and the rest white.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let upright = UIGraphicsImageRenderer(size: CGSize(width: 30, height: 40), format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 30, height: 40))
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 14, width: 30, height: 12))
        }
        let pixels = try #require(upright.cgImage)
        let stored = try #require(ShelfImagePreparation.rotated(pixels, clockwise: false))
        for photo in [upright, UIImage(cgImage: stored, scale: 1, orientation: .right)] {
            let cut = try #require(ShelfGuide.cut(photo))
            #expect(cut.size == CGSize(width: 30, height: 12))
            let shown = ShelfImagePreparation.upright(cut, maxDimension: 100)
            let pixels = try #require(shown.cgImage)
            #expect(CGSize(width: pixels.width, height: pixels.height) == CGSize(width: 30, height: 12))
            // Drawn at twice the size, which also settles the byte order: RGBA. White would show as green over 200.
            let drawn = try #require(ShelfImagePreparation.scaled(pixels, longEdge: 60))
            let bytes = try #require(drawn.dataProvider?.data as Data?)
            let green = (0..<drawn.height).flatMap { y in (0..<drawn.width).map { x in bytes[y * drawn.bytesPerRow + x * 4 + 1] } }
            #expect(green.allSatisfy { $0 < 90 })
        }
    }

    @Test func aShelfCutOffByThePhotoIsNotReadFirst() {
        func row(_ y: CGFloat, _ count: Int) -> [RecognizedTextBox] {
            (0..<count).map { RecognizedTextBox(text: "SPINE", box: CGRect(x: CGFloat($0) * 0.03, y: y, width: 0.01, height: 0.1)) }
        }
        let boxes = row(0.45, 4) + row(0.7, 20)
        #expect(ShelfTiling.centralShelf(of: [0...0.6, 0.6...1], boxes: boxes) == 2)
    }

    @Test func textFoundOnAPieceIsPutBackOnThePhoto() throws {
        // The bottom right quarter of a photo twice as wide as it's tall.
        let piece = CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)
        let found = RecognizedTextBox(text: "EMMA", box: CGRect(x: 0.5, y: 0, width: 0.1, height: 1),
                                      line: TextLine(start: CGPoint(x: 0.5, y: 0), end: CGPoint(x: 0.5, y: 0.5), thickness: 0.1))
        let placed = found.placed(in: piece, heightPerWidth: 0.5)
        #expect(placed.box == CGRect(x: 0.75, y: 0.5, width: 0.05, height: 0.5))
        let line = try #require(placed.line)
        #expect(line.start == CGPoint(x: 0.75, y: 0.25))
        #expect(line.end == CGPoint(x: 0.75, y: 0.5))
        #expect(line.thickness == 0.05)
    }

    @Test func theGuideIsAStripAcrossTheShelfHoweverThePhoneIsHeld() {
        #expect(ShelfGuide.strip(in: CGSize(width: 300, height: 400)) == CGRect(x: 0, y: 140, width: 300, height: 120))
        #expect(ShelfGuide.strip(onScreen: CGSize(width: 300, height: 400), isSideways: false) == CGRect(x: 0, y: 140, width: 300, height: 120))
        // Sideways, the photo is 400 wide and 300 tall, and its strip runs up the screen.
        #expect(ShelfGuide.strip(onScreen: CGSize(width: 300, height: 400), isSideways: true) == CGRect(x: 70, y: 0, width: 160, height: 400))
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
                // Books on one shelf don't line up with those on the next.
                let x = 0.1 + CGFloat(spine) * (0.12 + CGFloat(index) * 0.01) + CGFloat(index) * 0.03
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
