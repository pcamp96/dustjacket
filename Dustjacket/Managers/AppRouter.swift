import Foundation
import Observation

/// Navigation requests from outside the UI: App Intents, Spotlight and widgets. ContentView presents them.
@MainActor
@Observable
final class AppRouter {
    static let shared = AppRouter()

    /// The library book whose detail sheet should open.
    private(set) var bookToOpen: Int?
    /// True when the scanner should open.
    private(set) var scannerRequested = false
    /// True when the shelf scan should open.
    private(set) var shelfScanRequested = false
    /// What the requested shelf scan is for: a store shelf, or the user's own shelf to add.
    private(set) var shelfScanPurpose: ShelfScanManager.Purpose = .discover
    /// A Library view to show (Home's "See All"). ContentView switches to the Library tab; LibraryView applies it.
    private(set) var libraryRoute: LibraryRoute?

    private init() {}

    func openBook(id: Int) {
        bookToOpen = id
    }

    func requestScanner() {
        scannerRequested = true
    }

    func requestShelfScan(purpose: ShelfScanManager.Purpose = .discover) {
        shelfScanPurpose = purpose
        shelfScanRequested = true
    }

    func finishShelfScanRequest() {
        shelfScanRequested = false
    }

    func openLibrary(_ route: LibraryRoute) {
        libraryRoute = route
    }

    func finishLibraryRoute() {
        libraryRoute = nil
    }

    /// Called by ContentView once it has presented the request.
    func finishBookRequest() {
        bookToOpen = nil
    }

    func finishScannerRequest() {
        scannerRequested = false
    }
}

/// A Library segment, status filter and sort, for links into the Library tab.
struct LibraryRoute: Equatable, Sendable {
    var scope: LibraryScope
    var status: ReadingStatus? = nil
    var sort: LibrarySort = .dateAdded
    /// Distinguishes two taps on the same link, so the second still applies after the user changed filters.
    var id = UUID()
}
