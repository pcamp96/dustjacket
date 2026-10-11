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
}
