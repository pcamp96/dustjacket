import Foundation
import FoundationModels

// Structured outputs for the Foundation Models calls. Kept small: every field costs context, and the
// on-device fallback has a 4K window on iOS 26 (8K on newer devices with iOS 27).

// MARK: - Review traits (on-device)

@Generable
struct ReviewTraitsOutput {
    @Guide(description: "Up to 4 short phrases (2 to 6 words) naming what the reviewer liked, such as 'witty narrator' or 'tight heist plot'. Empty when the review names nothing they liked.", .maximumCount(4))
    var liked: [String]

    @Guide(description: "Up to 4 short phrases (2 to 6 words) naming what the reviewer disliked, such as 'slow middle' or 'flat side characters'. Empty when the review names nothing they disliked.", .maximumCount(4))
    var disliked: [String]
}

// MARK: - Taste summary

@Generable
struct TasteSummaryOutput {
    @Guide(description: "Two or three sentences in second person ('You love…') describing this reader's taste: genres, moods and qualities they seek out, and what they bounce off. No book titles, no lists, no hedging.")
    var summary: String
}

// MARK: - Verdict explanation

@Generable
struct VerdictExplanationOutput {
    @Guide(description: "Two or three plain sentences, in second person, explaining why this book does or does not fit the reader. Mention only books from the LOVED and DISLIKED lists. Agree with the verdict given; do not change it.")
    var reasoning: String

    @Guide(description: "Titles copied exactly from the LOVED list that this book most resembles. Empty if none fit.", .maximumCount(3))
    var lovedComparisons: [String]

    @Guide(description: "Short cautions for this reader, such as pacing or length concerns, drawn from the DISLIKED list and the WATCH-OUTS. Empty if none.", .maximumCount(3))
    var watchOuts: [String]
}

// MARK: - Shelf reading (image input, iOS 27)

@Generable
enum SpineFacingOutput {
    case spine
    case cover
}

@Generable
enum SpineFormatOutput {
    case hardcover
    case paperback
    case massMarket
    case unknown
}

@Generable
enum SpineConfidenceOutput {
    case high
    case medium
    case low
}

@Generable
enum SpineInterestOutput {
    case high
    case medium
    case low
}

@Generable
struct SpineOutput {
    @Guide(description: "The book's title exactly as printed, without the author, series name or publisher.")
    var title: String

    @Guide(description: "The author's name as printed, or an empty string when it is not visible.")
    var author: String

    @Guide(description: "The publisher or imprint name or logo text as printed, or an empty string when it is not visible.")
    var publisher: String

    @Guide(description: "spine when only the spine shows; cover when the front cover faces out.")
    var facing: SpineFacingOutput

    @Guide(description: "Physical format judged from the spine's height and thickness compared with the books around it.")
    var format: SpineFormatOutput

    @Guide(description: "Which shelf the book is on, counting from the top shelf as 1.", .range(1...12))
    var shelfRow: Int

    @Guide(description: "The book's place on its shelf, counting from the left as 1.", .range(1...120))
    var position: Int

    @Guide(description: "high when the title is fully legible; low when it is partly guessed.")
    var confidence: SpineConfidenceOutput

    @Guide(description: "How likely the reader described in READER TASTE would want this book, judged from its title and kind. medium when unsure.")
    var interest: SpineInterestOutput

    @Guide(description: "A series name, brand or line printed on the spine or cover, such as 'Star Trek: The Next Generation' or 'American Girl'. Empty when none is printed.")
    var seriesOrBrand: String

    @Guide(description: "The exact name from LOOK FOR that this book belongs to, judged from its logo, design, title or characters. Empty when it belongs to none or no LOOK FOR list is given.")
    var lookFor: String
}

@Generable
struct ShelfReadingOutput {
    @Guide(description: "Section signs or shelf labels visible in the photo, such as 'Self Help' or 'Money / Business'. Empty when none.", .maximumCount(6))
    var sectionLabels: [String]

    @Guide(description: "Every book whose title can be read, top shelf first and left to right within each shelf. Skip books whose title cannot be read at all.", .maximumCount(260))
    var books: [SpineOutput]
}

/// One book in a section of a photo that shows a single shelf. The reply's length sets how long a section takes,
/// so this leaves out what the app knows already: the shelf, and the place, which is the order of the list.
@Generable
struct SectionSpineOutput {
    @Guide(description: "The book's title exactly as printed, without the author, series name or publisher.")
    var title: String

    @Guide(description: "The author's name as printed, or an empty string when it is not visible.")
    var author: String

    @Guide(description: "The publisher or imprint name or logo text as printed, or an empty string when it is not visible.")
    var publisher: String

    @Guide(description: "Physical format judged from the spine's height and thickness compared with the books around it.")
    var format: SpineFormatOutput

    @Guide(description: "high when the title is fully legible; low when it is partly guessed.")
    var confidence: SpineConfidenceOutput

    @Guide(description: "How likely the reader described in READER TASTE would want this book, judged from its title and kind. medium when unsure.")
    var interest: SpineInterestOutput

    @Guide(description: "A series name, brand or line printed on the spine or cover, such as 'Star Trek: The Next Generation' or 'American Girl'. Empty when none is printed.")
    var seriesOrBrand: String

    @Guide(description: "The exact name from LOOK FOR that this book belongs to, judged from its logo, design, title or characters. Empty when it belongs to none or no LOOK FOR list is given.")
    var lookFor: String
}

@Generable
struct SectionReadingOutput {
    @Guide(description: "Section signs or shelf labels visible in the photo, such as 'Self Help' or 'Money / Business'. Empty when none.", .maximumCount(6))
    var sectionLabels: [String]

    @Guide(description: "Every book whose title can be read, in order from left to right. Skip books whose title cannot be read at all.", .maximumCount(120))
    var books: [SectionSpineOutput]
}

extension ShelfReadingOutput {
    /// A single-shelf reading in the full shape: every book on shelf 1, in list order.
    init(section: SectionReadingOutput) {
        self.init(sectionLabels: section.sectionLabels, books: section.books.enumerated().map { index, book in
            SpineOutput(
                title: book.title, author: book.author, publisher: book.publisher, facing: .spine, format: book.format,
                shelfRow: 1, position: index + 1, confidence: book.confidence, interest: book.interest,
                seriesOrBrand: book.seriesOrBrand, lookFor: book.lookFor
            )
        })
    }
}

extension SpineGuess {
    init(output: SpineOutput) {
        func clean(_ text: String) -> String? {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        self.init(
            title: output.title.trimmingCharacters(in: .whitespacesAndNewlines),
            author: clean(output.author),
            publisher: clean(output.publisher),
            facing: output.facing == .cover ? .cover : .spine,
            format: {
                switch output.format {
                case .hardcover: return .hardcover
                case .paperback: return .paperback
                case .massMarket: return .massMarket
                case .unknown: return .unknown
                }
            }(),
            shelfRow: max(1, output.shelfRow),
            position: max(1, output.position),
            confidence: {
                switch output.confidence {
                case .high: return .high
                case .medium: return .medium
                case .low: return .low
                }
            }(),
            interest: {
                switch output.interest {
                case .high: return .high
                case .medium: return .medium
                case .low: return .low
                }
            }(),
            seriesText: clean(output.seriesOrBrand),
            watchHint: clean(output.lookFor)
        )
    }
}
