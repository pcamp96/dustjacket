import Foundation

/// What the home-screen and Lock Screen widgets show. The app writes this file into the App Group
/// container, and the widget extension only reads it. This file is compiled into both targets, so it
/// must not depend on app-only types.
struct WidgetSnapshot: Codable, Equatable, Sendable {
    struct Reading: Codable, Equatable, Sendable, Identifiable {
        let id: Int
        let title: String
        let author: String
        /// 0...1, or nil when the total is unknown.
        let progressFraction: Double?
        let progressLabel: String?
    }

    static let appGroupID = "group.com.campanale.dustjacket"
    static let fileName = "widget-snapshot.json"
    static let maxReadingEntries = 5

    /// Currently Reading books, most recently read first.
    var currentlyReading: [Reading]

    static let empty = WidgetSnapshot(currentlyReading: [])

    static let sample = WidgetSnapshot(currentlyReading: [
        Reading(id: 0, title: "The Hobbit", author: "J. R. R. Tolkien", progressFraction: 0.4, progressLabel: "120 of 300 pages")
    ])

    /// The book the Lock Screen widget shows.
    var featured: Reading? { currentlyReading.first }

    static var storeURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appendingPathComponent(fileName)
    }

    /// Reads the snapshot. Returns `.empty` when the file is missing, unreadable or the App Group is unavailable.
    static func load(from url: URL? = storeURL) -> WidgetSnapshot {
        guard let url,
              let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(WidgetSnapshot.self, from: data) else {
            return .empty
        }
        return snapshot
    }

    /// Writes the snapshot atomically. Does nothing when no App Group container is available.
    func write(to url: URL? = storeURL) throws {
        guard let url else { return }
        let data = try JSONEncoder().encode(self)
        try data.write(to: url, options: .atomic)
    }
}
