import os

extension Logger {
    private static let subsystem = "com.campanale.dustjacket"

    /// Network responses and decoding failures.
    static let graphQL = Logger(subsystem: subsystem, category: "GraphQL")
    /// Offline mutation queue and sync.
    static let sync = Logger(subsystem: subsystem, category: "Sync")
    /// Library loading and caching.
    static let library = Logger(subsystem: subsystem, category: "Library")
    /// Sign-in, token refresh and sign-out. Never logs tokens.
    static let auth = Logger(subsystem: subsystem, category: "Auth")
    /// Shelf scan steps and how long each took.
    static let shelf = Logger(subsystem: subsystem, category: "Shelf")
}

/// Shelf scan timing. Logged, and printed in Debug builds so `devicectl --console` shows it.
enum ShelfLog {
    static func note(_ message: String) {
        Logger.shelf.notice("\(message, privacy: .public)")
        #if DEBUG
        print("[Shelf] \(message)")
        #endif
    }

    static func seconds(since start: ContinuousClock.Instant) -> String {
        let elapsed = ContinuousClock.now - start
        let value = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return String(format: "%.1fs", value)
    }
}
