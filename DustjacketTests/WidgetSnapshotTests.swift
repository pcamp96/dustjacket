import Foundation
import Testing
@testable import Dustjacket

@MainActor
struct WidgetSnapshotTests {
    private func makeBook(
        id: Int,
        title: String,
        status: Int? = 2,
        pages: Int? = 300,
        progress: Int? = nil,
        lastReadAt: String? = nil
    ) -> Book {
        Book(
            id: id, title: title, authorNames: ["Author \(id)"], coverURL: nil, slug: nil,
            pageCount: pages, isbn13: nil, seriesID: nil, seriesName: nil, seriesPosition: nil,
            statusId: status, rating: nil, userBookId: id, currentProgress: progress,
            progressPercent: nil, progressSeconds: nil, editionId: nil, editionPageCount: nil,
            editionFormat: nil, editionAudioSeconds: nil, openReadId: nil, lastReadAt: lastReadAt
        )
    }

    @Test func onlyCurrentlyReadingBooksAreIncluded() {
        let books = [
            makeBook(id: 1, title: "Reading", status: 2),
            makeBook(id: 2, title: "Want", status: 1),
            makeBook(id: 3, title: "Done", status: 3),
            makeBook(id: 4, title: "Paused", status: 4)
        ]
        let snapshot = WidgetSnapshot.make(from: books)
        #expect(snapshot.currentlyReading.map(\.id) == [1])
    }

    @Test func mostRecentlyReadComesFirstAndLimitApplies() {
        let books = (1...7).map { index in
            makeBook(id: index, title: "Book \(index)", lastReadAt: "2026-10-0\(index)")
        }
        let snapshot = WidgetSnapshot.make(from: books)
        #expect(snapshot.currentlyReading.count == WidgetSnapshot.maxReadingEntries)
        #expect(snapshot.currentlyReading.first?.id == 7)
        #expect(snapshot.featured?.id == 7)
    }

    @Test func progressFractionComesFromPagesAndIsClamped() {
        let halfway = makeBook(id: 1, title: "Halfway", pages: 200, progress: 100)
        let snapshot = WidgetSnapshot.make(from: [halfway])
        #expect(snapshot.currentlyReading.first?.progressFraction == 0.5)
        #expect(snapshot.currentlyReading.first?.progressLabel == "100 of 200 pages")
    }

    @Test func unknownTotalLeavesFractionEmpty() {
        let noTotal = makeBook(id: 1, title: "No total", pages: nil, progress: 40)
        let snapshot = WidgetSnapshot.make(from: [noTotal])
        #expect(snapshot.currentlyReading.first?.progressFraction == nil)
        #expect(snapshot.currentlyReading.first?.progressLabel == "Page 40")
    }

    @Test func snapshotRoundTripsThroughFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("widget-snapshot-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let snapshot = WidgetSnapshot.make(from: [makeBook(id: 9, title: "Saved", progress: 30)])
        try snapshot.write(to: url)

        #expect(WidgetSnapshot.load(from: url) == snapshot)
    }

    @Test func missingFileLoadsEmpty() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("does-not-exist-\(UUID().uuidString).json")
        #expect(WidgetSnapshot.load(from: url) == .empty)
    }
}
