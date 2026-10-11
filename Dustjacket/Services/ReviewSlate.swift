import Foundation

// MARK: - Generic JSON value

/// A decoded `jsonb` value from the Hardcover API (for example `review_slate`).
enum HardcoverJSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([HardcoverJSONValue])
    case object([String: HardcoverJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([HardcoverJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: HardcoverJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

// MARK: - Review slate

/// Builds and reads Hardcover's rich-text review format (`review_slate`).
///
/// A slate is an array of paragraph nodes, each with `children` text leaves:
/// `[{"type":"paragraph","children":[{"text":"..."}]}]`.
/// Lines of plain text map one-to-one to paragraphs, so a round trip keeps line breaks.
enum ReviewSlate {
    /// Builds a slate as a JSON-compatible value, ready to pass as a GraphQL variable.
    static func document(from text: String) -> [[String: Any]] {
        lines(of: text).map { line in
            [
                "type": "paragraph",
                "children": [["text": line]]
            ] as [String: Any]
        }
    }

    /// The same slate as a decoded value, so a saved review can be shown before the server confirms it.
    static func jsonValue(from text: String) -> HardcoverJSONValue {
        .array(lines(of: text).map { line in
            .object([
                "type": .string("paragraph"),
                "children": .array([.object(["text": .string(line)])])
            ])
        })
    }

    private static func lines(of text: String) -> [String] {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
    }

    /// Extracts plain text from a slate, one line per paragraph. Returns nil when the slate is empty.
    static func plainText(from value: HardcoverJSONValue?) -> String? {
        guard let value, case .array(let nodes) = value else { return nil }
        let paragraphs = nodes.map { collectText(from: $0) }
        let text = paragraphs.joined(separator: "\n")
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    /// Returns the review text to show in an editor.
    ///
    /// The app saves reviews as `review_slate` (`review_raw` is not writable), so a slate that is present is
    /// authoritative, even when it is empty (a cleared review). `review_raw` is only a fallback for accounts
    /// with no slate, so a stale raw value can never hide a newer edit.
    static func reviewText(raw: String?, slate: HardcoverJSONValue?) -> String? {
        if let slate, case .array = slate {
            return plainText(from: slate) ?? ""
        }
        if let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return raw
        }
        return nil
    }

    private static func collectText(from value: HardcoverJSONValue) -> String {
        switch value {
        case .string(let text):
            return text
        case .array(let items):
            return items.map { collectText(from: $0) }.joined()
        case .object(let fields):
            if case .string(let text)? = fields["text"] {
                return text
            }
            if case .array(let children)? = fields["children"] {
                return children.map { collectText(from: $0) }.joined()
            }
            return ""
        default:
            return ""
        }
    }
}
