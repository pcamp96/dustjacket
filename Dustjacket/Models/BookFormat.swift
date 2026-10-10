import Foundation

enum BookFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case hardback = "Hardback"
    case paperback = "Paperback"
    case ebook = "eBook"
    case audiobook = "Audiobook"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .hardback: return "book.closed.fill"
        case .paperback: return "book.fill"
        case .ebook: return "ipad"
        case .audiobook: return "headphones"
        }
    }

    /// Maps a Hardcover format string (edition_format, physical_format or reading_format.format) to a BookFormat.
    static func from(editionFormat: String?) -> BookFormat? {
        guard let raw = editionFormat?.lowercased().trimmingCharacters(in: .whitespaces),
              !raw.isEmpty else { return nil }
        if raw.contains("audio") { return .audiobook }
        if raw.contains("ebook") || raw.contains("e-book") || raw.contains("kindle") || raw == "digital" {
            return .ebook
        }
        if raw.contains("hardcover") || raw.contains("hardback") { return .hardback }
        if raw.contains("paperback") { return .paperback }
        return nil
    }

    /// The first format that can be recognised across the three Hardcover format fields of an edition.
    static func detect(editionFormat: String?, physicalFormat: String?, readingFormat: String?) -> BookFormat? {
        from(editionFormat: editionFormat)
            ?? from(editionFormat: physicalFormat)
            ?? from(editionFormat: readingFormat)
    }

    static func detect(_ edition: HardcoverEdition) -> BookFormat? {
        detect(
            editionFormat: edition.edition_format,
            physicalFormat: edition.physical_format,
            readingFormat: edition.reading_format?.format
        )
    }
}
