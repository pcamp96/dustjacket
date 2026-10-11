import Foundation

/// Cleans up a bearer token read from storage: a personal access token saved by an older version (Keychain
/// migration) or the live test target's token file. The app no longer accepts pasted tokens.
enum TokenInput {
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
