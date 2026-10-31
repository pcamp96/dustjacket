import Foundation

// MARK: - Tags

/// The kind of a Hardcover community tag. `cached_tags` groups tags by category name.
enum TagCategory: String, Codable, Sendable, CaseIterable {
    case genre
    case mood
    case contentWarning
    case tag
    case other

    init(categoryName: String) {
        switch categoryName.lowercased().replacingOccurrences(of: "_", with: " ") {
        case "genre", "genres": self = .genre
        case "mood", "moods": self = .mood
        case "content warning", "content warnings": self = .contentWarning
        case "tag", "tags": self = .tag
        default: self = .other
        }
    }

    /// How much a tag of this kind says about taste. Genres say the most, content warnings the least.
    var tasteWeight: Double {
        switch self {
        case .genre: return 1.0
        case .mood: return 0.8
        case .tag: return 0.6
        case .contentWarning: return 0.5
        case .other: return 0.4
        }
    }
}

/// One tag on a book, with its strength relative to the book's other tags in the same category (0–1).
struct BookTag: Codable, Hashable, Sendable {
    let name: String
    let category: TagCategory
    /// 0–1. The most-voted tag in its category is 1.
    let strength: Double

    /// Stable identity across books: category plus the folded name.
    var key: String { Self.key(name: name, category: category) }

    /// Strength times how much the category says about taste.
    var weight: Double { strength * category.tasteWeight }

    static func key(name: String, category: TagCategory) -> String {
        let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(category.rawValue):\(folded)"
    }
}

// MARK: - Parsing `books.cached_tags`

/// Reads Hardcover's `cached_tags` JSON into weighted tags.
///
/// The documented shape is an object keyed by category, each holding tag objects with a vote count:
/// `{"Genre": [{"tag": "Fantasy", "tagSlug": "fantasy", "count": 120}, …], "Mood": […], …}`.
/// Not yet checked against a live response (docs/AI_RECOMMENDATIONS.md, open questions), so the parser also
/// accepts plain string arrays and a missing count, and ignores anything else rather than failing.
enum BookTagsParser {
    /// Tags kept per category, strongest first. Long tails of single-vote tags are mostly noise.
    static let maxTagsPerCategory = 8
    /// Weakest strength kept, so a tag with one vote next to a tag with 300 still counts a little.
    static let minimumStrength = 0.15

    static func parse(_ value: HardcoverJSONValue?) -> [BookTag] {
        guard case .object(let categories)? = value else { return [] }
        var tags: [BookTag] = []
        for (categoryName, entries) in categories {
            guard case .array(let items) = entries else { continue }
            let category = TagCategory(categoryName: categoryName)
            let raw: [(name: String, count: Double)] = items.compactMap { item in
                switch item {
                case .string(let name):
                    return (name, 1)
                case .object(let fields):
                    guard case .string(let name)? = fields["tag"] ?? fields["name"] else { return nil }
                    if case .number(let count)? = fields["count"] { return (name, max(count, 0)) }
                    return (name, 1)
                default:
                    return nil
                }
            }
            let named = raw.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
            guard let maxCount = named.map(\.count).max(), maxCount > 0 else { continue }
            let strongest = named.sorted { $0.count > $1.count }.prefix(maxTagsPerCategory)
            for entry in strongest {
                let strength = max(minimumStrength, entry.count / maxCount)
                tags.append(BookTag(name: entry.name, category: category, strength: min(1, strength)))
            }
        }
        // Deduplicate by key, keeping the strongest, and give a stable order for tests and caching.
        var byKey: [String: BookTag] = [:]
        for tag in tags where (byKey[tag.key]?.strength ?? -1) < tag.strength {
            byKey[tag.key] = tag
        }
        return byKey.values.sorted { lhs, rhs in
            lhs.weight != rhs.weight ? lhs.weight > rhs.weight : lhs.key < rhs.key
        }
    }
}
