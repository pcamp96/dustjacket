import Foundation

// MARK: - Inputs

/// What the taste engine knows about one book: catalogue metadata plus, for library books, the user's
/// own signal (status, rating, review). Candidates use the same type with no user fields.
struct TasteBook: Codable, Hashable, Sendable, Identifiable {
    /// Hardcover book id.
    let id: Int
    var title: String
    var authors: [String]
    var coverURL: String?
    var tags: [BookTag]
    var description: String?
    var seriesId: Int?
    var seriesName: String?
    var seriesPosition: Double?
    var pageCount: Int?
    /// Hardcover's community average, out of 5.
    var communityRating: Double?

    // The user's signal. Nil for a candidate that is not in the library.
    var userBookId: Int?
    var statusId: Int?
    var rating: Double?
    var review: String?

    init(
        id: Int,
        title: String,
        authors: [String] = [],
        coverURL: String? = nil,
        tags: [BookTag] = [],
        description: String? = nil,
        seriesId: Int? = nil,
        seriesName: String? = nil,
        seriesPosition: Double? = nil,
        pageCount: Int? = nil,
        communityRating: Double? = nil,
        userBookId: Int? = nil,
        statusId: Int? = nil,
        rating: Double? = nil,
        review: String? = nil
    ) {
        self.id = id
        self.title = title
        self.authors = authors
        self.coverURL = coverURL
        self.tags = tags
        self.description = description
        self.seriesId = seriesId
        self.seriesName = seriesName
        self.seriesPosition = seriesPosition
        self.pageCount = pageCount
        self.communityRating = communityRating
        self.userBookId = userBookId
        self.statusId = statusId
        self.rating = rating
        self.review = review
    }

    var status: ReadingStatus? { statusId.flatMap(ReadingStatus.init(rawValue:)) }

    var trimmedReview: String? {
        guard let review = review?.trimmingCharacters(in: .whitespacesAndNewlines), !review.isEmpty else { return nil }
        return review
    }
}

/// Liked and disliked traits pulled from one review by the on-device model. Cached by review hash, so a
/// review is read once.
struct ReviewTraitsRecord: Codable, Hashable, Sendable {
    let reviewHash: Int
    let liked: [String]
    let disliked: [String]
}

// MARK: - Profile

/// The user's taste, built from their library. Pure data: built by `TasteProfileBuilder`, cached on disk
/// by `TasteManager`, read by `TasteScorer`.
struct TasteProfile: Codable, Sendable {
    /// 2: books carry their authors. Version 1 was built without them.
    static let currentVersion = 2

    var version = TasteProfile.currentVersion
    var builtAt: Date
    var userId: Int?
    /// The user's average rating, so a 3★ from a harsh rater counts as positive.
    var meanRating: Double
    /// Tag key → affinity, −1 (avoid) to 1 (love). Only tags seen on enough books are kept.
    var tagAffinity: [String: Double]
    /// Tag key → display name ("Found Family").
    var tagNames: [String: String]
    /// Folded author name → affinity, −1 to 1.
    var authorAffinity: [String: Double]
    /// Series id → affinity, −1 to 1.
    var seriesAffinity: [Int: Double]
    /// Library books that carry a signal (rated, finished, DNF, ignored, wanted), with their signal value.
    var signalBooks: [SignalBook]
    /// Review traits by book id.
    var reviewTraits: [Int: ReviewTraitsRecord]
    var length: LengthPreference
    /// Short prose summary written by the model. Nil until generated.
    var generatedSummary: String?
    /// The user's own edit of the summary. Wins over the generated one.
    var userSummary: String?

    var summary: String? {
        if let userSummary, !userSummary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return userSummary }
        return generatedSummary
    }

    /// Enough signal to make a call. Fewer books than this gives low-confidence verdicts.
    var hasUsefulSignal: Bool { signalBooks.filter { abs($0.signal) >= 0.2 }.count >= TasteProfileBuilder.minimumSignalBooks }

    func topTags(positive: Bool, limit: Int) -> [TagAffinity] {
        tagAffinity
            .filter { positive ? $0.value > 0.15 : $0.value < -0.15 }
            .sorted { lhs, rhs in
                lhs.value != rhs.value ? (positive ? lhs.value > rhs.value : lhs.value < rhs.value) : lhs.key < rhs.key
            }
            .prefix(limit)
            .map { TagAffinity(name: tagNames[$0.key] ?? $0.key, affinity: $0.value) }
    }
}

/// A tag's display name and the user's affinity for it, −1 to 1.
struct TagAffinity: Hashable, Sendable {
    let name: String
    let affinity: Double
}

/// A library book with its taste signal, −1 (disliked) to 1 (loved), and how much to trust it (0–1).
struct SignalBook: Codable, Hashable, Sendable, Identifiable {
    var book: TasteBook
    var signal: Double
    var confidence: Double

    var id: Int { book.id }
}

/// Page-count habits, for "this one is long and you DNF long books" warnings.
struct LengthPreference: Codable, Hashable, Sendable {
    /// Median length of books the user liked. Nil without enough data.
    var medianLikedPages: Int?
    /// 90th percentile of finished books' lengths.
    var longFinishedPages: Int?
    /// Share of long books (over 500 pages) the user did not finish, 0–1. Nil with fewer than 3 long books.
    var longBookDNFRate: Double?
}

// MARK: - Output

/// How well a book fits, in four plain-language tiers.
enum TasteTier: String, Codable, Sendable, CaseIterable {
    case wheelhouse
    case worthATry
    case coinFlip
    case notForYou

    init(score: Int) {
        switch score {
        case 72...: self = .wheelhouse
        case 58..<72: self = .worthATry
        case 42..<58: self = .coinFlip
        default: self = .notForYou
        }
    }

    var title: String {
        switch self {
        case .wheelhouse: return "Right in your wheelhouse"
        case .worthATry: return "Worth a try"
        case .coinFlip: return "Coin flip"
        case .notForYou: return "Probably not for you"
        }
    }

    var shortTitle: String {
        switch self {
        case .wheelhouse: return "Great fit"
        case .worthATry: return "Worth a try"
        case .coinFlip: return "Coin flip"
        case .notForYou: return "Not for you"
        }
    }

    var systemImage: String {
        switch self {
        case .wheelhouse: return "heart.fill"
        case .worthATry: return "hand.thumbsup.fill"
        case .coinFlip: return "questionmark.circle.fill"
        case .notForYou: return "hand.thumbsdown.fill"
        }
    }
}

/// The user already has a relationship with this book, so no prediction is needed.
enum LibraryRelation: String, Codable, Sendable {
    case read
    case didNotFinish
    case currentlyReading
    case ignored
    case wantToRead
    case owned

    var message: String {
        switch self {
        case .read: return "You've read this one."
        case .didNotFinish: return "You didn't finish this one."
        case .currentlyReading: return "You're reading this now."
        case .ignored: return "You marked this as ignored."
        case .wantToRead: return "It's already on your Want to Read."
        case .owned: return "You already own a copy."
        }
    }
}

/// A library book cited as evidence for a verdict.
struct VerdictEvidence: Codable, Hashable, Sendable, Identifiable {
    let bookId: Int
    let title: String
    let authors: [String]
    let coverURL: String?
    let rating: Double?
    let statusId: Int?
    /// 0–1 similarity to the candidate.
    let similarity: Double
    /// Review traits, when the user reviewed it.
    let liked: [String]
    let disliked: [String]

    var id: Int { bookId }

    /// "rated 4.5★", "didn't finish", "read".
    var relationText: String {
        if statusId == ReadingStatus.didNotFinish.rawValue { return "didn't finish" }
        if let rating { return "rated \(HalfStarText.format(rating))★" }
        if statusId == ReadingStatus.ignored.rawValue { return "ignored" }
        if statusId == ReadingStatus.read.rawValue { return "read" }
        if statusId == ReadingStatus.wantToRead.rawValue { return "want to read" }
        return "in your library"
    }
}

/// The engine's call on a book, before (and without) any AI prose.
struct TasteVerdict: Codable, Hashable, Sendable {
    let bookId: Int
    let title: String
    /// 0–100.
    let score: Int
    let tier: TasteTier
    /// 0–1. Low when the library has little signal or the book has no tags.
    let confidence: Double
    let likedTags: [String]
    let dislikedTags: [String]
    /// Similar books the user liked, strongest first.
    let lovedEvidence: [VerdictEvidence]
    /// Similar books the user disliked or did not finish.
    let warningEvidence: [VerdictEvidence]
    /// Plain reasons for caution, worked out in code ("700 pages; you often DNF books over 500").
    let watchOuts: [String]
    /// Set when the user already has a relationship with the book.
    let relation: LibraryRelation?

    var isLowConfidence: Bool { confidence < 0.35 }
}

enum HalfStarText {
    /// "4", "4.5".
    static func format(_ rating: Double) -> String {
        let rounded = HalfStarRating.snapped(rating)
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(format: "%.1f", rounded)
    }
}
