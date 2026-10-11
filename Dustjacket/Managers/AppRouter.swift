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

    private init() {}

    func openBook(id: Int) {
        bookToOpen = id
    }

    func requestScanner() {
        scannerRequested = true
    }

    /// Called by ContentView once it has presented the request.
    func finishBookRequest() {
        bookToOpen = nil
    }

    func finishScannerRequest() {
        scannerRequested = false
    }
}
