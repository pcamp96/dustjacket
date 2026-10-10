import Foundation

/// The two collection segments in the library. Ownership and wishes are stored per edition
/// (see `EditionListEntry`), not as one list per format.
enum OwnershipType: String, Codable, CaseIterable, Identifiable, Sendable {
    case owned = "Owned"
    case want = "Wishlist"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .owned: return "checkmark.circle.fill"
        case .want: return "heart.fill"
        }
    }
}
