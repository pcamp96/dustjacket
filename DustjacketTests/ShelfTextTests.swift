#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation
import Testing
@testable import Dustjacket

/// Spines worked out from text recognition alone, and putting them together with a model's readings.
struct ShelfTextTests {
    /// A line of print running up the photo from `(x, y)`, leaning by `lean` over its length.
    private static func line(_ text: String, x: CGFloat, y: CGFloat, length: CGFloat, lean: CGFloat = 0, confidence: Double = 1) -> RecognizedTextBox {
        let start = CGPoint(x: x, y: y), end = CGPoint(x: x + lean, y: y + length)
        return RecognizedTextBox(
            text: text,
            box: CGRect(x: min(start.x, end.x) - 0.006, y: y, width: abs(lean) + 0.012, height: length),
            line: TextLine(start: start, end: end, thickness: 0.012),
            confidence: confidence
        )
    }

    // MARK: - Lines and spines

    @Test func aLineReadTwiceIsKeptOnceAtItsBestReading() {
        let lines = SpineText.deduplicated([
            Self.line("THE BOOK OF TI", x: 0.3, y: 0.10, length: 0.12),
            Self.line("THE BOOK OF TIME", x: 0.301, y: 0.10, length: 0.15),
            Self.line("ƎWI⊥ IO", x: 0.30, y: 0.11, length: 0.13, confidence: 0.3),
        ])
        #expect(lines.map(\.text) == ["THE BOOK OF TIME"])
    }

    @Test func leaningNeighborsStaySeparate() {
        // The boxes around leaning spines overlap; the lines don't.
        let lines = SpineText.deduplicated([
            Self.line("SWINDLE", x: 0.30, y: 0.10, length: 0.15, lean: 0.06),
            Self.line("SWINDLE", x: 0.32, y: 0.10, length: 0.15, lean: 0.06),
        ])
        #expect(lines.count == 2)
    }

    @Test func titleAndAuthorOnOneSpineAreOneBook() {
        let spines = SpineText.spines(from: [
            Self.line("THE HOLLOW BOY", x: 0.30, y: 0.20, length: 0.10, lean: 0.03),
            Self.line("Jonathan Stroud", x: 0.27, y: 0.10, length: 0.08, lean: 0.024),
            Self.line("DEADLY PINK", x: 0.34, y: 0.20, length: 0.10, lean: 0.03),
        ], bands: nil)
        #expect(spines.count == 2)
        #expect(spines[0].title == "Jonathan Stroud" || spines[0].title == "THE HOLLOW BOY")
        #expect(spines[0].spineText?.contains("THE HOLLOW BOY") == true)
        #expect(spines[1].position == 2)
    }

    @Test func spinesOnDifferentShelvesAreNotJoined() {
        let spines = SpineText.spines(from: [
            Self.line("THE HOLLOW BOY", x: 0.30, y: 0.10, length: 0.10),
            Self.line("DEADLY PINK", x: 0.30, y: 0.60, length: 0.10),
        ], bands: [0...0.5, 0.5...1])
        #expect(spines.map(\.shelfRow) == [1, 2])
    }

    @Test func scrapsAreNotReadable() {
        #expect(SpineText.isReadable("WHERE THE RED FERN GROWS"))
        #expect(!SpineText.isReadable("$4.99"))
        #expect(!SpineText.isReadable("PRSTL KRB"))
    }

    // MARK: - Matching rough text

    private static func score(_ text: String, _ title: String, _ authors: [String] = []) -> Double {
        TitleMatching.matchScore(guess: SpineGuess(title: "x", shelfRow: 1, position: 1, spineText: text), title: title, authors: authors)
    }

    @Test func misreadLettersStillMatch() {
        // As read from Patrick's photos.
        #expect(Self.score("HANDROOH 15 TRE GALAR REGION", "Handbook to the Galar Region") >= ShelfPipeline.spineTextAcceptScore)
        #expect(Self.score("THE BOOK OF TIME 43", "The Book of Time", ["Guillaume Prévost"]) >= ShelfPipeline.spineTextAcceptScore)
        #expect(Self.score("MÉNDEZ\nFURIA", "Furia", ["Yamile Saied Méndez"]) >= ShelfPipeline.spineTextAcceptScore)
    }

    @Test func aSeriesNameAloneIsNotABook() {
        #expect(Self.score("MIDDLE SCHOOL gI/\nPATTERSON", "Middle School: Save Rafe!", ["James Patterson"]) < 0.86)
        #expect(Self.score("MIDDLE SCHOOL gI/ ARIES", "Middle School: Save Rafe!", ["James Patterson"]) < LocalShelfMatcher.acceptScore)
    }

    @Test func scrapsDontMatchShortTitles() {
        #expect(Self.score("HOLLY SMALE", "The Hollow Boy", ["Jonathan Stroud"]) < LocalShelfMatcher.acceptScore)
        #expect(Self.score("OME N UAP", "On the Come Up", ["Angie Thomas"]) < LocalShelfMatcher.acceptScore)
        #expect(Self.score("MIDDLE SCHOOL gI/\nARIES", "Middle School: Get Me Out of Here!", ["James Patterson"]) < LocalShelfMatcher.acceptScore)
    }

    @Test func aOneWordTitleNeedsItsAuthor() {
        #expect(Self.score("WONDER", "Wonder", ["R.J. Palacio"]) < LocalShelfMatcher.acceptScore)
        #expect(Self.score("WONDER\nPALACIO", "Wonder", ["R.J. Palacio"]) >= LocalShelfMatcher.acceptScore)
    }

    // MARK: - Layout

    @Test func emptyEndsOfAShelfAreLeftOut() throws {
        // Two shelves whose books fill the middle 60% of a 48 MP photo.
        var boxes: [RecognizedTextBox] = []
        for top in [0.15, 0.60] {
            for spine in 0..<10 { boxes.append(Self.line("Book \(top) \(spine)", x: 0.2 + CGFloat(spine) * 0.06, y: top, length: 0.2)) }
        }
        let size = CGSize(width: 8064, height: 6048)
        let bands = try #require(ShelfTiling.shelfBands(from: boxes))
        let whole = ShelfTiling.plan(pixelSize: size, bands: bands)
        let trimmed = ShelfTiling.plan(pixelSize: size, bands: bands, content: ShelfTiling.content(of: bands, boxes: boxes))
        #expect(trimmed.bandsAreShelves)
        // Less of the photo is sent.
        func area(_ plan: ShelfTilePlan) -> CGFloat { plan.tiles.reduce(0) { $0 + $1.rect.width * $1.rect.height } }
        #expect(area(trimmed) < area(whole) * 0.8)
        #expect(trimmed.tiles.count <= whole.tiles.count)
        for box in boxes {
            #expect(trimmed.tiles.contains { $0.rect.contains(CGPoint(x: box.box.midX, y: box.box.minY)) })
        }
    }

    // MARK: - Each book once

    private static func tile(_ index: Int, band: Int, column: Int = 0, _ rect: CGRect) -> ShelfTile {
        ShelfTile(index: index, band: band, column: column, rect: rect)
    }

    private static func book(_ title: String, box: CGRect?) -> SpineGuess {
        SpineGuess(title: title, shelfRow: 1, position: 1, box: box)
    }

    @Test func aNeighborsBookReadInTwoBandsIsKeptOnce() {
        // The bookcase beside this one has its shelves at other heights, so its spine crosses the cut.
        let place = CGRect(x: 0.02, y: 0.40, width: 0.02, height: 0.2)
        let merged = ShelfTiling.merge([
            .init(tile: Self.tile(0, band: 0, CGRect(x: 0, y: 0, width: 1, height: 0.55)), guesses: [Self.book("Breaking Dawn", box: place)]),
            .init(tile: Self.tile(1, band: 1, CGRect(x: 0, y: 0.45, width: 1, height: 0.55)), guesses: [Self.book("Breaking Dawn", box: place)]),
        ], bandsAreShelves: true)
        #expect(merged.count == 1)
    }

    @Test func twoCopiesEitherSideOfACutAreTwoBooks() {
        let merged = ShelfTiling.merge([
            .init(tile: Self.tile(0, band: 0, column: 0, CGRect(x: 0, y: 0, width: 0.55, height: 1)),
                  guesses: [Self.book("Wonder", box: CGRect(x: 0.48, y: 0.3, width: 0.02, height: 0.3))]),
            .init(tile: Self.tile(1, band: 0, column: 1, CGRect(x: 0.45, y: 0, width: 0.55, height: 1)),
                  guesses: [Self.book("Wonder", box: CGRect(x: 0.51, y: 0.3, width: 0.02, height: 0.3))]),
        ], bandsAreShelves: true)
        #expect(merged.count == 2)
    }

    @Test func shelvesKeepTheirNumberWhileOthersAreUnread() {
        let merged = ShelfTiling.merge([.init(tile: Self.tile(2, band: 2, CGRect(x: 0, y: 0.6, width: 1, height: 0.3)), guesses: [Self.book("Swindle", box: nil)])], bandsAreShelves: true)
        #expect(merged.first?.shelfRow == 3)
    }

    @Test func aBookIsListedOnce() {
        func item(_ id: Int, _ confidence: SpineGuess.Confidence) -> ShelfItem {
            ShelfItem(guess: SpineGuess(title: "Wonder", shelfRow: 1, position: 1, confidence: confidence),
                      match: .init(bookId: id, title: "Wonder", authors: [], coverURL: nil, score: 0.9, fromLibrary: false), positionText: "")
        }
        let items = [item(1, .low), item(1, .high), item(2, .low)]
        let once = ShelfPipeline.oncePerBook(items)
        #expect(once.map(\.id) == [items[1].id, items[2].id])
    }

    // MARK: - Text first, then the model

    private static let band = CGRect(x: 0, y: 0, width: 1, height: 1)

    private static func record(text: [SpineGuess], readings: [ShelfTiling.TileReading] = [], items: [ShelfItem] = []) -> ShelfScanRecord {
        var record = ShelfScanRecord()
        record.bands = [0...1]
        record.plan = ShelfTilePlan(tiles: [tile(0, band: 0, band)], bandsAreShelves: true)
        record.textSpines = text
        record.readings = readings
        record.items = items
        return record
    }

    @Test func aModelReadingReplacesTheTextAndKeepsTheMatch() throws {
        let place = CGRect(x: 0.3, y: 0.3, width: 0.02, height: 0.3)
        let rough = SpineGuess(title: "The Hollow B", shelfRow: 1, position: 1, confidence: .low, box: place, spineText: "The Hollow B\nSTROUD")
        var shown = try #require(ShelfAssembler.items(from: Self.record(text: [rough])).first)
        shown.match = .init(bookId: 7, title: "The Hollow Boy", authors: ["Jonathan Stroud"], coverURL: nil, score: 0.9, fromLibrary: true)
        shown.lookingFor = .wantToRead

        var clear = SpineGuess(title: "The Hollow Boy", author: "Jonathan Stroud", shelfRow: 1, position: 1, confidence: .high, box: place)
        clear.region = Self.band
        let items = ShelfAssembler.items(from: Self.record(text: [rough], readings: [.init(tile: Self.tile(0, band: 0, Self.band), guesses: [clear])], items: [shown]))
        #expect(items.count == 1)
        #expect(items[0].guess.title == "The Hollow Boy")
        #expect(items[0].id == shown.id)  // Its row on screen stays put.
        #expect(items[0].match?.bookId == 7)
        #expect(items[0].lookingFor == .wantToRead)
    }

    @Test func aFindTheModelMissedIsKeptAndScrapsAreDropped() throws {
        let find = SpineGuess(title: "FURIA", shelfRow: 1, position: 1, box: CGRect(x: 0.3, y: 0.3, width: 0.02, height: 0.3), spineText: "FURIA\nMÉNDEZ")
        let scrap = SpineGuess(title: "LEATHEROS", shelfRow: 1, position: 2, box: CGRect(x: 0.6, y: 0.3, width: 0.02, height: 0.3), spineText: "LEATHEROS")
        var items = ShelfAssembler.items(from: Self.record(text: [find, scrap]))
        #expect(items.count == 2)
        items[0].match = .init(bookId: 9, title: "Furia", authors: [], coverURL: nil, score: 1, fromLibrary: true)
        let reading = ShelfTiling.TileReading(tile: Self.tile(0, band: 0, Self.band), guesses: [])
        #expect(ShelfAssembler.items(from: Self.record(text: [find, scrap], readings: [reading], items: items)).map(\.id) == [find.id])
        // The small on-device model misses most spines, so its reading settles nothing.
        var partial = reading
        partial.isPartial = true
        #expect(ShelfAssembler.items(from: Self.record(text: [find, scrap], readings: [partial], items: items)).count == 2)
    }

    @Test func aRecordSurvivesBeingSaved() throws {
        var record = Self.record(text: [SpineGuess(title: "FURIA", shelfRow: 1, position: 1, spineText: "FURIA")])
        record.items = ShelfAssembler.items(from: record)
        record.items[0].lookingFor = .watch("American Girl", .printedSeries)
        record.boxes = [Self.line("FURIA", x: 0.1, y: 0.1, length: 0.1)]
        let back = try JSONDecoder().decode(ShelfScanRecord.self, from: JSONEncoder().encode(record))
        #expect(back.items[0].id == record.items[0].id)
        #expect(back.items[0].lookingFor == record.items[0].lookingFor)
        #expect(back.boxes == record.boxes)
        #expect(back.unreadTiles == record.unreadTiles)
    }
}
