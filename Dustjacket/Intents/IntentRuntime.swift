import Foundation

/// Errors an intent can report to Shortcuts, Siri and Spotlight.
enum DustjacketIntentError: LocalizedError, Equatable {
    case notSignedIn
    case bookNotInLibrary
    case pagesOutOfRange(total: Int)
    case audiobookNeedsTime
    case bookNotFound

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "Sign in to Dustjacket first."
        case .bookNotInLibrary:
            return "That book is no longer in your library."
        case .pagesOutOfRange(let total):
            return "This edition has \(total) pages."
        case .audiobookNeedsTime:
            return "This is an audiobook. Update your listening time in Dustjacket."
        case .bookNotFound:
            return "I couldn't find that book on Hardcover."
        }
    }
}

/// Prepares the managers when an intent runs, including when the app is not open. Reads come from the
/// local cache, and writes go through `SyncManager`, so they are queued and sent when the network is up.
@MainActor
enum IntentRuntime {
    static func prepare() throws {
        // Signed-in state, not the token: intents never touch credentials. API calls go through the app's
        // shared client and `AuthSession`, so a refresh from an intent uses the same single-flight path.
        guard UserDefaults.standard.bool(forKey: SessionCleanup.isLoggedInKey) else { throw DustjacketIntentError.notSignedIn }
        AppEnvironment.shared.configureManagers()
        LibraryManager.shared.loadCachedLibraryIfNeeded()
    }

    /// A library book for an intent. Throws when the book is not in the library.
    static func libraryBook(id: Int) throws -> Book {
        try prepare()
        guard let book = LibraryManager.shared.book(withID: id) else {
            throw DustjacketIntentError.bookNotInLibrary
        }
        return book
    }

    /// Sends any queued writes now if the network is up. Queued writes stay queued otherwise.
    static func drainQueue() async {
        await SyncManager.shared.drainQueue()
    }

    /// Appended to a write intent's reply while the Hardcover session needs signing in again. The change is
    /// saved on the device and queued; it syncs after the user signs in again in the app.
    static var syncNote: String {
        IntentSyncNote.text(pausedForSignIn: SyncManager.shared.isPausedForAuthorization)
    }
}

/// Pure text for intent replies, so it can be tested without the managers.
enum IntentSyncNote {
    static func text(pausedForSignIn: Bool) -> String {
        pausedForSignIn ? " It will sync to Hardcover after you sign in again in Dustjacket." : ""
    }
}

/// Pure checks for intent input, kept separate so they can be tested without the managers.
enum ReadingIntentValidation {
    /// Pages must be zero or more, and no more than the edition's page count when that is known.
    static func validatePages(_ pages: Int, totalPages: Int?) throws {
        guard pages >= 0 else { throw DustjacketIntentError.pagesOutOfRange(total: totalPages ?? 0) }
        if let totalPages, totalPages > 0, pages > totalPages {
            throw DustjacketIntentError.pagesOutOfRange(total: totalPages)
        }
    }
}
