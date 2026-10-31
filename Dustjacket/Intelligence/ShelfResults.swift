import Foundation

/// One book found on a shelf photo.
struct ShelfItem: Identifiable, Sendable {
    var guess: SpineGuess
    var match: ShelfMatch?
    var verdict: TasteVerdict?
    var lookingFor: LookingFor?
    /// "Top shelf, 3rd from the left".
    var positionText: String

    var id: UUID { guess.id }

    struct ShelfMatch: Hashable, Sendable {
        let bookId: Int
        let title: String
        let authors: [String]
        let coverURL: String?
        /// 0–1 confidence that the spine is this book.
        let score: Double
        let fromLibrary: Bool
    }

    /// Why this book matters to the user right now.
    enum LookingFor: Hashable, Sendable {
        case wishlist(EditionLikelihood)
        case wantToRead
        case nextInSeries(String)
        /// A watch-list series, brand or author.
        case watch(String, WatchEvidence)

        var title: String {
            switch self {
            case .wishlist: return "On your wishlist"
            case .wantToRead: return "On your Want to Read"
            case .nextInSeries(let series): return "Next in \(series)"
            case .watch(let name, let evidence): return evidence == .modelJudgment ? "Possibly \(name)" : name
            }
        }

        var detail: String? {
            switch self {
            case .wishlist(let likelihood): return likelihood.label
            case .wantToRead, .nextInSeries: return nil
            case .watch(_, let evidence):
                switch evidence {
                case .printedSeries: return "Printed on the spine"
                case .knownTitle: return "Title is in the series"
                case .author: return nil
                case .modelJudgment: return "Check the spine"
                }
            }
        }
    }
}

/// The pure steps of a shelf scan, kept apart from `ShelfScanManager` so they are unit-tested.
enum ShelfPipeline {
    static let searchAcceptScore = 0.78
    static let lowConfidenceAcceptScore = 0.88

    static func items(for guesses: [SpineGuess]) -> [ShelfItem] {
        let rowCount = guesses.map(\.shelfRow).max() ?? 1
        var countPerRow: [Int: Int] = [:]
        for guess in guesses {
            countPerRow[guess.shelfRow] = max(countPerRow[guess.shelfRow] ?? 0, guess.position)
        }
        return guesses.map { guess in
            ShelfItem(
                guess: guess,
                positionText: ShelfPositionText.describe(
                    row: guess.shelfRow,
                    rowCount: rowCount,
                    position: guess.position,
                    countInRow: countPerRow[guess.shelfRow] ?? guess.position
                )
            )
        }
    }

    /// The order spines are searched in: model interest (high, medium, unknown, low), then legibility, then
    /// shelf order.
    static func searchOrder(_ items: [ShelfItem]) -> [SpineGuess] {
        // Watch-list hits first, so they get a cover and a book page.
        let hits = Set(items.filter { $0.lookingFor != nil }.map(\.id))
        return items.map(\.guess).sorted { lhs, rhs in
            let lhsHit = hits.contains(lhs.id), rhsHit = hits.contains(rhs.id)
            if lhsHit != rhsHit { return lhsHit }
            if lhs.interest.rank != rhs.interest.rank { return lhs.interest.rank < rhs.interest.rank }
            if lhs.confidence != rhs.confidence { return lhs.confidence > rhs.confidence }
            if lhs.shelfRow != rhs.shelfRow { return lhs.shelfRow < rhs.shelfRow }
            return lhs.position < rhs.position
        }
    }

    /// Why the user would want to know this book is here: a wishlisted edition (with how likely the copy on the
    /// shelf is that edition) or a Want to Read book they don't own yet.
    static func lookingFor(guess: SpineGuess, target: ShelfTarget) -> ShelfItem.LookingFor? {
        if target.isWishlisted {
            return .wishlist(EditionLikelihood.assess(guess: guess, wished: target.wishedEditions))
        }
        if target.isLookingFor { return .wantToRead }
        return nil
    }

    /// The search hit that is confidently this spine, or nil.
    static func bestSearchMatch(for guess: SpineGuess, in results: [HardcoverSearchResult]) -> ShelfItem.ShelfMatch? {
        let threshold = guess.confidence == .low ? lowConfidenceAcceptScore : searchAcceptScore
        var best: (result: HardcoverSearchResult, score: Double)?
        for result in results {
            guard let title = result.title, result.id != nil else { continue }
            let score = TitleMatching.matchScore(guess: guess, title: title, authors: result.authorNames)
            if score >= threshold, score > (best?.score ?? 0) { best = (result, score) }
        }
        guard let best, let bookId = best.result.id else { return nil }
        return ShelfItem.ShelfMatch(
            bookId: bookId,
            title: best.result.title ?? guess.title,
            authors: best.result.authorNames,
            coverURL: best.result.imageURL,
            score: best.score,
            fromLibrary: false
        )
    }
}
