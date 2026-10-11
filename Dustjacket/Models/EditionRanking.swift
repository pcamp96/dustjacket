import Foundation

/// The language the user most likely reads, from the device locale, in the forms Hardcover uses for
/// `editions.language`: `code2` (ISO 639-1, "en"), `code3` (ISO 639-2, "eng") and the English name ("English").
/// Checked against the schema and a live read on 2026-10-11.
struct PreferredLanguage: Equatable, Sendable {
    let code2: String?
    let code3: String?
    let name: String?

    static var current: PreferredLanguage { from(locale: .current) }

    static func from(locale: Locale) -> PreferredLanguage {
        let code = locale.language.languageCode
        let code2 = code?.identifier(.alpha2)?.lowercased()
        let code3 = code?.identifier(.alpha3)?.lowercased()
        let name = code2.flatMap { Locale(identifier: "en_US").localizedString(forLanguageCode: $0) }
        return PreferredLanguage(code2: code2, code3: code3, name: name)
    }

    /// True when the edition is labelled with this language. False for another language or no label.
    func matches(code2 editionCode2: String?, code3 editionCode3: String?, name editionName: String?) -> Bool {
        if let code2, let editionCode2, !editionCode2.isEmpty {
            return code2 == editionCode2.lowercased()
        }
        if let code3, let editionCode3, !editionCode3.isEmpty {
            return code3 == editionCode3.lowercased()
        }
        if let name, let editionName, !editionName.isEmpty {
            return name.caseInsensitiveCompare(editionName) == .orderedSame
        }
        return false
    }

    func matches(_ edition: Edition) -> Bool {
        matches(code2: edition.languageCode2, code3: edition.languageCode3, name: edition.languageName)
    }
}

/// Ordering and search for the edition picker. Pure, so it is unit-tested.
///
/// Order: the copy's format first (when one is preferred), then editions in the user's language, then the most
/// popular (`users_count`), then the lower id so the order is stable. Hardcover's language labels can be wrong
/// (an edition labelled English with a Swedish publisher and cover), so the picker also shows the publisher
/// and cover for every edition.
enum EditionRanking {
    static func sorted(_ editions: [Edition], preferredFormat: BookFormat?, language: PreferredLanguage?) -> [Edition] {
        editions.sorted { lhs, rhs in
            if let preferredFormat {
                let l = lhs.format == preferredFormat
                let r = rhs.format == preferredFormat
                if l != r { return l }
            }
            if let language {
                let l = language.matches(lhs)
                let r = language.matches(rhs)
                if l != r { return l }
            }
            let lCount = lhs.usersCount ?? 0
            let rCount = rhs.usersCount ?? 0
            if lCount != rCount { return lCount > rCount }
            return lhs.id < rhs.id
        }
    }

    /// Matches the edition's title, publisher, ISBN-13 or ISBN-10. ISBNs match with or without hyphens.
    static func matches(_ edition: Edition, search: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        let fields = [edition.title, edition.bookTitle, edition.publisher, edition.languageName].compactMap { $0 }
        if fields.contains(where: { $0.localizedCaseInsensitiveContains(query) }) { return true }
        let digits = query.filter { $0.isNumber || $0 == "X" || $0 == "x" }
        guard digits.count >= 3, digits.count == query.filter({ !$0.isWhitespace && $0 != "-" }).count else { return false }
        return [edition.isbn13, edition.isbn10].compactMap { $0 }.contains { isbn in
            isbn.filter { $0 != "-" }.localizedCaseInsensitiveContains(digits)
        }
    }
}
