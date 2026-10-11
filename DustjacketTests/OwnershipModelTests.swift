import XCTest
@testable import Dustjacket

final class OwnershipModelTests: XCTestCase {
    // MARK: - Review slate

    func testReviewSlateRoundTripKeepsLineBreaks() throws {
        let text = "First line\n\nThird \"line\" with \\ backslash"
        let document = ReviewSlate.document(from: text)
        let data = try JSONSerialization.data(withJSONObject: document)
        let decoded = try JSONDecoder().decode(HardcoverJSONValue.self, from: data)

        XCTAssertEqual(ReviewSlate.plainText(from: decoded), text)
    }

    func testReviewSlateNormalizesWindowsLineEndings() {
        let document = ReviewSlate.document(from: "a\r\n\r\nb")
        XCTAssertEqual(document.count, 2)
        XCTAssertEqual(ReviewSlate.normalized("a\r\nb"), "a\nb")
    }

    func testReviewTextPrefersSlateThenFallsBackToRaw() {
        // The app saves reviews as review_slate, so a present slate wins over a stale raw value.
        let slate = HardcoverJSONValue.array([
            .object(["type": .string("paragraph"), "children": .array([.object(["text": .string("From slate")])])])
        ])

        XCTAssertEqual(ReviewSlate.reviewText(raw: "Stale raw", slate: slate), "From slate")
        XCTAssertEqual(ReviewSlate.reviewText(raw: "Raw text", slate: nil), "Raw text")
        XCTAssertEqual(ReviewSlate.reviewText(raw: "Stale raw", slate: .array([])), "", "A cleared review must stay cleared")
        XCTAssertNil(ReviewSlate.reviewText(raw: nil, slate: nil))
    }

    func testOptimisticReviewRoundTripsThroughTheSlate() {
        let value = ReviewSlate.jsonValue(from: "Line one\nLine two")
        XCTAssertEqual(ReviewSlate.reviewText(raw: "Old", slate: value), "Line one\nLine two")
    }

    // MARK: - Read input

    func testReadInputOmitsUnsetFieldsAndSendsClearedFieldsAsNull() {
        let input = HardcoverReadInput(progressPages: 40, clearing: [.finishedAt, .startedAt])
        let variables = input.variables

        XCTAssertEqual(variables["progress_pages"] as? Int, 40)
        XCTAssertTrue(variables["finished_at"] is NSNull)
        XCTAssertTrue(variables["started_at"] is NSNull)
        XCTAssertNil(variables["edition_id"])
        XCTAssertNil(variables["progress"])
    }

    // MARK: - Progress conversion

    func testPercentConvertsToPagesAndSeconds() {
        XCTAssertEqual(ReadProgress.pages(forPercent: 50, totalPages: 300), 150)
        XCTAssertEqual(ReadProgress.pages(forPercent: 150, totalPages: 300), 300)
        XCTAssertEqual(ReadProgress.seconds(forPercent: 25, totalSeconds: 3600), 900)
        XCTAssertEqual(ReadProgress.percent(pages: 150, totalPages: 300), 50)
        XCTAssertNil(ReadProgress.percent(pages: 10, totalPages: 0))
    }

    // MARK: - Statuses

    func testReadingStatusCoversAllSixHardcoverStatuses() {
        XCTAssertEqual(ReadingStatus.allCases.map(\.rawValue), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(ReadingStatus(rawValue: 4)?.label, "Paused")
        XCTAssertEqual(ReadingStatus(rawValue: 6)?.label, "Ignored")
    }

    // MARK: - Pagination

    func testPaginationStopsAtFirstShortPage() async throws {
        let items = try await HardcoverPagination.collectAll(pageSize: 100) { limit, offset in
            let upper = min(offset + limit, 250)
            return offset < upper ? Array(offset..<upper) : []
        }
        XCTAssertEqual(items, Array(0..<250))
    }

    func testPaginationReadsEmptyPageAfterExactMultiple() async throws {
        let items = try await HardcoverPagination.collectAll(pageSize: 100) { limit, offset in
            let upper = min(offset + limit, 200)
            return offset < upper ? Array(offset..<upper) : []
        }
        XCTAssertEqual(items.count, 200)
    }

    // MARK: - Dates

    func testDateStringUsesZeroPaddedIsoDay() throws {
        let date = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 3, day: 7)))
        XCTAssertEqual(HardcoverDateFormat.string(from: date), "2026-03-07")
    }
}
