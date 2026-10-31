import SwiftData
import XCTest
@testable import Dustjacket

@MainActor
final class ScannerManagerTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        resetSharedState()
    }

    override func tearDown() async throws {
        resetSharedState()
        try await super.tearDown()
    }

    func testBarcodeLookupNormalizesAddonAndFindsBook() async throws {
        let service = TestHardcoverService()
        try configureEditionImport(service: service)
        service.editionByISBNResult = [makeEdition(bookId: 42, bookTitle: "The Scanner Fix")]
        let manager = ScannerManager(hardcoverService: service)

        manager.handleBarcodeDetected("9780306406157 52499")
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(service.editionByISBNCalls, ["9780306406157"])
        XCTAssertEqual(manager.scanState, .found)
        XCTAssertEqual(manager.foundBook?.id, 42)
        XCTAssertEqual(manager.lastScannedISBN, "9780306406157")
    }

    func testFailedLookupTransitionsToMissingImport() async throws {
        let service = TestHardcoverService()
        try configureEditionImport(service: service)
        let manager = ScannerManager(hardcoverService: service)

        manager.readPrintedISBN()
        manager.handleTextDetected("ISBN 978-0-306-40615-7")
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(service.editionByISBNCalls, ["9780306406157"])
        XCTAssertEqual(manager.scanState, .missingImport)
        XCTAssertNotNil(manager.missingImportDraft)
        XCTAssertNil(manager.foundBook)
        XCTAssertEqual(manager.lastScannedISBN, "9780306406157")
    }

    func testPrintedISBNIsIgnoredUntilTheBarcodeFallback() async throws {
        let service = TestHardcoverService()
        try configureEditionImport(service: service)
        let manager = ScannerManager(hardcoverService: service)
        XCTAssertEqual(manager.recognitionMode, .barcode)

        manager.handleTextDetected("ISBN 978-0-306-40615-7")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(service.editionByISBNCalls.isEmpty)

        manager.readPrintedISBN()
        XCTAssertEqual(manager.recognitionMode, .isbnText)
        manager.useBarcodeOnly()
        XCTAssertEqual(manager.recognitionMode, .barcode)
    }

    func testResumingScanningGoesBackToBarcodes() {
        let manager = ScannerManager(hardcoverService: TestHardcoverService())
        manager.readPrintedISBN()
        manager.resumeScanning()
        XCTAssertEqual(manager.recognitionMode, .barcode)
    }
}

/// Keeps the in-memory container alive; a ModelContext does not retain its container.
@MainActor
private var editionImportContainer: ModelContainer?

@MainActor
private func configureEditionImport(service: HardcoverServiceProtocol) throws {
    // ScannerManager looks up editions through the shared EditionImportManager,
    // so the test double must be wired into that singleton.
    let container = try makeInMemoryModelContainer()
    editionImportContainer = container
    EditionImportManager.shared.configure(service: service, context: container.mainContext)
}
