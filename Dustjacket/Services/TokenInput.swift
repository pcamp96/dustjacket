import Foundation

/// Cleans up an API token the user pasted or typed.
enum TokenInput {
    /// Hardcover's API token settings page, opened from the sign-in screen.
    static let tokenPageURL = URL(string: "https://hardcover.app/account/api")!

    /// Returns the bare token, or nil when nothing usable remains.
    /// Drops surrounding whitespace and a leading "Bearer " that is often copied along with the token.
    static func normalized(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = value.lowercased()
        if lowered == "bearer" {
            value = ""
        } else if lowered.hasPrefix("bearer ") {
            value = String(value.dropFirst("bearer ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !value.isEmpty, !value.contains(where: \.isWhitespace) else { return nil }
        return value
    }
}
