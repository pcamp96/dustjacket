import Foundation

/// The last few Search tab queries that returned results. Kept on this device only, as a JSON array in UserDefaults.
struct RecentSearches: Equatable {
    static let defaultsKey = "recentSearches.v1"
    static let limit = 8

    private(set) var queries: [String]

    init(queries: [String] = []) {
        self.queries = Array(queries.prefix(Self.limit))
    }

    static func load(from defaults: UserDefaults = .standard) -> RecentSearches {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([String].self, from: data) else {
            return RecentSearches()
        }
        return RecentSearches(queries: decoded)
    }

    func save(to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(queries) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    /// Puts a query at the top, removing any earlier copy (case-insensitive). Blank queries are ignored.
    mutating func record(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        queries.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        queries.insert(trimmed, at: 0)
        queries = Array(queries.prefix(Self.limit))
    }

    mutating func clear() {
        queries = []
    }
}
