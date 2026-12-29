import Foundation

/// Picks the edition of a book most likely to be the copy on a shelf, from what its spine shows: the
/// publisher's name or logo, and whether it looks like a hardcover or a paperback. Used when adding a whole
/// shelf to the user's copies. Pure, so it is unit-tested.
enum ShelfEditionChooser {
    enum Confidence: String, Codable, Sendable {
        /// The publisher on the spine matches this edition.
        case matchesSpine
        /// Nothing on the spine singles out an edition: the most popular one in a fitting format and language.
        case bestGuess
        /// Picked in the edition list.
        case chosenByYou

        var label: String {
            switch self {
            case .matchesSpine: return "Matches the spine"
            case .bestGuess: return "Best guess"
            case .chosenByYou: return "Chosen by you"
            }
        }
    }

    struct Choice: Codable, Equatable, Sendable {
        let edition: Edition
        let confidence: Confidence
    }

    /// The best edition, or nil when Hardcover lists none. A shelf holds print books, so ebook and audiobook
    /// editions are only considered when a book has nothing else.
    static func choose(from editions: [Edition], for guess: SpineGuess, language: PreferredLanguage? = .current) -> Choice? {
        let print = editions.filter { $0.format != .ebook && $0.format != .audiobook }
        let pool = print.isEmpty ? editions : print
        let scored = pool.map { (edition: $0, score: score($0, guess: guess, language: language)) }
        guard let best = scored.max(by: { lhs, rhs in
            if lhs.score.total != rhs.score.total { return lhs.score.total < rhs.score.total }
            return lhs.edition.id > rhs.edition.id
        }) else { return nil }
        return Choice(edition: best.edition, confidence: best.score.publisherMatch ? .matchesSpine : .bestGuess)
    }

    struct Score: Equatable {
        var total: Double
        var publisherMatch: Bool
    }

    static func score(_ edition: Edition, guess: SpineGuess, language: PreferredLanguage?) -> Score {
        var total = 0.0
        var publisherMatch = false
        if let spine = guess.publisher, let publisher = edition.publisher,
           EditionLikelihood.publishersMatch(spine, publisher) {
            total += 4
            publisherMatch = true
        }
        if guess.format != .unknown, let format = edition.format {
            total += formatFits(guess.format, format) ? 2 : -1
        }
        if let language, language.matches(edition) { total += 2 }
        // Popularity breaks ties: the edition most readers own is the likeliest printing.
        total += min(1.5, log10(Double(max(edition.usersCount ?? 0, 0)) + 1) / 2)
        if edition.coverURL != nil { total += 0.25 }
        return Score(total: total, publisherMatch: publisherMatch)
    }

    static func formatFits(_ hint: SpineGuess.FormatHint, _ format: BookFormat) -> Bool {
        switch (hint, format) {
        case (.hardcover, .hardback), (.paperback, .paperback), (.massMarket, .paperback): return true
        default: return false
        }
    }

    /// The edition format the picker opens on, from the spine.
    static func preferredFormat(for hint: SpineGuess.FormatHint) -> BookFormat? {
        switch hint {
        case .hardcover: return .hardback
        case .paperback, .massMarket: return .paperback
        case .unknown: return nil
        }
    }
}
