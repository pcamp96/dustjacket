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
///
/// Mapping (chosen to match `review_raw`, which Hardcover builds by joining the slate's paragraphs with a blank
/// line, docs/LIVE_RESULTS.md): each **blank-line-separated block** of the editor's text is one paragraph, and
/// single line breaks inside a block stay in that paragraph's text. Reading back joins paragraphs with a blank
/// line, so the editor text, the slate and `review_raw` all agree, and saving an unchanged review never adds
/// blank lines. Runs of blank lines collapse to one, and leading or trailing blank lines are dropped.
enum ReviewSlate {
    /// Builds a slate as a JSON-compatible value, ready to pass as a GraphQL variable.
    static func document(from text: String) -> [[String: Any]] {
        slateParagraphs(of: text).map { paragraph in
            [
                "type": "paragraph",
                "children": [["text": paragraph]]
            ] as [String: Any]
        }
    }

    /// The same slate as a decoded value, so a saved review can be shown before the server confirms it.
    static func jsonValue(from text: String) -> HardcoverJSONValue {
        .array(slateParagraphs(of: text).map { paragraph in
            .object([
                "type": .string("paragraph"),
                "children": .array([.object(["text": .string(paragraph)])])
            ])
        })
    }

    /// The editor text in its saved form: what reading the review back will show.
    static func normalized(_ text: String) -> String {
        paragraphs(of: text).joined(separator: "\n\n")
    }

    /// Blank-line-separated blocks, without blank lines at either end. Empty for a blank review.
    static func paragraphs(of text: String) -> [String] {
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var blocks: [String] = []
        var current: [String] = []
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                if !current.isEmpty {
                    blocks.append(current.joined(separator: "\n"))
                    current = []
                }
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty {
            blocks.append(current.joined(separator: "\n"))
        }
        return blocks
    }

    /// A cleared review is saved as one empty paragraph, as before, rather than an empty array.
    private static func slateParagraphs(of text: String) -> [String] {
        let blocks = paragraphs(of: text)
        return blocks.isEmpty ? [""] : blocks
    }

    /// Extracts plain text from a slate, paragraphs separated by a blank line. Returns nil when the slate is empty.
    static func plainText(from value: HardcoverJSONValue?) -> String? {
        guard let value, case .array(let nodes) = value else { return nil }
        // A paragraph may itself hold line breaks (or, from older builds, be empty). Normalizing the joined text
        // treats every paragraph as one or more blocks and drops empty ones.
        let text = normalized(nodes.map { collectText(from: $0) }.joined(separator: "\n\n"))
        return text.isEmpty ? nil : text
    }

    /// Returns the review text to show in an editor.
    ///
    /// The app saves reviews as `review_slate` (`review_raw` is not writable), so a slate that is present is
    /// authoritative, even when it is empty (a cleared review). `review_raw` is only a fallback for accounts
    /// with no slate, so a stale raw value can never hide a newer edit. Both are read with the same mapping, so
    /// either gives the same text for the same review.
    static func reviewText(raw: String?, slate: HardcoverJSONValue?) -> String? {
        if let slate, case .array = slate {
            return plainText(from: slate) ?? ""
        }
        if let raw {
            let text = normalized(raw)
            if !text.isEmpty { return text }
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
