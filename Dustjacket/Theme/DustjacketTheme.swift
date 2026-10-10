import SwiftUI

/// Shared typography. Colours come from the asset catalog's AccentColor and semantic system colours,
/// so the app follows the system appearance in light and dark.
enum DustjacketTheme {
    /// Serif face for book titles only. Everything else uses the system font.
    static let bookTitleFont = Font.system(.headline, design: .serif)

    /// Larger serif face for a book title in a hero card.
    static let heroTitleFont = Font.system(.title3, design: .serif, weight: .semibold)
}
