#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

// MARK: - Spine guesses

/// One book read off a shelf photo, by the model or by the OCR fallback. Plain data, independent of
/// FoundationModels, so matching and locating can be tested.
struct SpineGuess: Codable, Equatable, Sendable, Identifiable {
    var id = UUID()
    var title: String
    var author: String?
    var publisher: String?
    var facing: Facing = .spine
    var format: FormatHint = .unknown
    /// 1 = top shelf.
    var shelfRow: Int
    /// 1 = leftmost book in its row.
    var position: Int
    var confidence: Confidence = .medium
    /// The model's guess at how much this reader would want the book, from the taste hint it was given. Only
    /// orders which spines are searched first; the score always comes from `TasteScorer`.
    var interest: Interest = .unknown
    /// A series, brand or line printed on the spine ("Star Trek: The Next Generation", "American Girl").
    var seriesText: String?
    /// The watch-list name the model says this book belongs to, if any. Checked against the list in code.
    var watchHint: String?
    /// The part of the photo (normalized, top-left origin) this spine was read from, when the photo was read
    /// in tiles. The locator only looks for its text there.
    var region: CGRect?
    /// Where the text was found, normalized to the photo with a top-left origin. Nil until located.
    var box: CGRect?
    /// Everything text recognition read on this spine, one line of print per line, when no model has read it.
    /// Title and author aren't told apart, so matching looks at every line.
    var spineText: String?
    /// How clearly `spineText` reads: its letters, weighted by how sure text recognition was of each line.
    var legibility: Double?

    enum Facing: String, Codable, Sendable { case spine, cover }
    enum FormatHint: String, Codable, Sendable { case hardcover, paperback, massMarket, unknown }
    enum Interest: String, Codable, Sendable {
        case high, medium, low, unknown

        /// Search order: likely picks first.
        var rank: Int {
            switch self {
            case .high: return 0
            case .medium: return 1
            case .unknown: return 2
            case .low: return 3
            }
        }
    }

    enum Confidence: String, Codable, Sendable, Comparable {
        case low, medium, high

        static func < (lhs: Confidence, rhs: Confidence) -> Bool {
            let order: [Confidence] = [.low, .medium, .high]
            return order.firstIndex(of: lhs)! < order.firstIndex(of: rhs)!
        }
    }

    /// The text to send to Hardcover search.
    var searchQuery: String {
        if let spineText { return spineText.replacingOccurrences(of: "\n", with: " ") }
        return [title, author].compactMap { $0?.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
}

// MARK: - Text matching

enum TitleMatching {
    private static let leadingArticles: Set<String> = ["the", "a", "an"]

    /// Lowercased, accent-folded words, without punctuation or a leading article.
    static func words(_ text: String) -> [String] {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "&", with: " and ")
        var words = folded.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        if words.count > 1, let first = words.first, leadingArticles.contains(first) {
            words.removeFirst()
        }
        return words
    }

    static func normalized(_ text: String) -> String {
        words(text).joined(separator: " ")
    }

    /// The main title, without a subtitle after ":" or " - ".
    static func mainTitle(_ title: String) -> String {
        let separators = [":", " - ", " — ", "("]
        var result = title
        for separator in separators {
            if let range = result.range(of: separator) {
                result = String(result[..<range.lowerBound])
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// 0–1 similarity between a spine reading and a catalogue title. Tolerates subtitles, articles,
    /// OCR typos and spines that show only part of the title.
    static func titleSimilarity(_ guess: String, _ title: String) -> Double {
        CatalogTitle(title, authors: []).similarity(to: TitleWords(guess))
    }

    enum AuthorAgreement: Equatable {
        case same
        /// Close enough to a misread surname that it says nothing either way.
        case doubtful
        case different
    }

    /// True when the guessed author plausibly names one of the book's authors (surname match, typo-tolerant).
    static func authorMatches(_ guess: String?, _ authors: [String]) -> Bool? {
        guard let guess else { return nil }
        return authorAgreement(Set(words(guess)), surnames: authors.compactMap { words($0).last }).map { $0 == .same }
    }

    /// Nil when either side has no author.
    static func authorAgreement(_ guessWords: Set<String>, surnames: [String]) -> AuthorAgreement? {
        guard !guessWords.isEmpty, !surnames.isEmpty else { return nil }
        if surnames.contains(where: guessWords.contains) { return .same }
        var isClose = false
        for surname in surnames {
            for word in guessWords where word.count > 3 && abs(word.count - surname.count) <= 2 {
                let distance = levenshtein(word, surname)
                if distance <= 1 { return .same }
                if surname.count >= 6, distance <= 2 { isClose = true }
            }
        }
        return isClose ? .doubtful : .different
    }

    /// Combined confidence that a guess is this book, 0–1.
    static func matchScore(guess: SpineGuess, title: String, authors: [String]) -> Double {
        SpineWords(guess).score(for: CatalogTitle(title, authors: authors))
    }

    /// The share of the title's letters found on the spine, word by word, allowing for misread letters
    /// ("HANDROOH 15 TRE GALAR REGION" has all of "Handbook to the Galar Region").
    static func coverage(of title: String, in spineText: String) -> Double {
        coverage(of: tellingWords(words(title)), in: words(spineText))
    }

    /// Small words are misread most and say least, unless the title is mostly small words.
    static func tellingWords(_ words: [String]) -> [String] {
        let long = words.filter { $0.count > 3 }
        return long.reduce(0) { $0 + $1.count } >= 8 ? long : words
    }

    /// - Parameter floor: stops, returning 0, once the result can't reach this.
    static func coverage(of titleWords: [String], in spineWords: [String], floor: Double = 0) -> Double {
        let total = titleWords.reduce(0) { $0 + $1.count }
        guard total > 0 else { return 0 }
        var found = 0, missed = 0
        for word in titleWords {
            if spineWords.contains(where: { isSameWord($0, word) }) {
                found += word.count
            } else {
                missed += word.count
                if Double(total - missed) / Double(total) < floor { return 0 }
            }
        }
        return Double(found) / Double(total)
    }

    /// One word, allowing for a few misread letters in longer ones.
    static func isSameWord(_ lhs: String, _ rhs: String) -> Bool {
        if lhs == rhs { return true }
        let length = rhs.utf16.count
        let allowed = length <= 3 ? 0 : length <= 6 ? 1 : length <= 9 ? 2 : 3
        guard allowed > 0, abs(lhs.utf16.count - length) <= allowed else { return false }
        return levenshtein(Array(lhs.utf16), Array(rhs.utf16), limit: allowed) <= allowed
    }

    static func levenshtein(_ lhs: String, _ rhs: String) -> Int {
        levenshtein(Array(lhs.utf16), Array(rhs.utf16), limit: .max)
    }

    /// Any number above `limit` when the texts are further apart than that.
    static func levenshtein(_ left: [UInt16], _ right: [UInt16], limit: Int) -> Int {
        guard !left.isEmpty else { return right.count }
        guard !right.isEmpty else { return left.count }
        var previous = Array(0...right.count)
        var current = Array(repeating: 0, count: right.count + 1)
        for i in 1...left.count {
            current[0] = i
            var least = i
            let letter = left[i - 1]
            for j in 1...right.count {
                let value = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (letter == right[j - 1] ? 0 : 1))
                current[j] = value
                least = min(least, value)
            }
            if least > limit { return least }
            swap(&previous, &current)
        }
        return previous[right.count]
    }
}

/// A text split into words once, so it isn't split again for each of the thousands of titles it is compared with.
struct TitleWords: Sendable {
    let words: [String]
    let unique: Set<String>
    /// The words with single spaces between them.
    private let letters: [UInt16]
    /// How often each letter occurs: a quick lower bound for the number of misread letters.
    private let letterCounts: SIMD32<UInt16>

    init(_ text: String) {
        self.init(words: TitleMatching.words(text))
    }

    init(words: [String]) {
        self.words = words
        unique = Set(words)
        letters = Array(words.joined(separator: " ").utf16)
        var counts = SIMD32<UInt16>()
        for letter in letters { counts[Int(letter & 31)] += 1 }
        letterCounts = counts
    }

    /// The share of letters two texts agree on, 0–1, or 0 when that is below `floor`.
    func likeness(to other: TitleWords, floor: Double) -> Double {
        let longest = max(letters.count, other.letters.count)
        guard longest > 0 else { return 0 }
        let limit = Int((1 - floor) * Double(longest) + 0.000_001)
        let shared = Int(pointwiseMin(letterCounts, other.letterCounts).wrappedSum())
        guard longest - shared <= limit else { return 0 }
        let distance = TitleMatching.levenshtein(letters, other.letters, limit: limit)
        return distance <= limit ? 1 - Double(distance) / Double(longest) : 0
    }
}

/// A catalogue title and its authors, ready for comparing with many spines.
struct CatalogTitle: Sendable {
    let full: TitleWords
    /// Without the subtitle. Nil when there is none.
    let main: TitleWords?
    let surnames: [String]
    fileprivate let authorWords: Set<String>
    fileprivate let tellingWords: [String]
    fileprivate let tellingSubtitleWords: [String]
    fileprivate let hasSubtitle: Bool
    fileprivate let isLong: Bool

    init(_ title: String, authors: [String]) {
        full = TitleWords(title)
        let shorter = TitleWords(TitleMatching.mainTitle(title))
        main = shorter.words == full.words ? nil : shorter
        let names = authors.map(TitleMatching.words)
        surnames = names.compactMap(\.last)
        authorWords = Set(names.joined())
        tellingWords = TitleMatching.tellingWords(full.words)
        tellingSubtitleWords = TitleMatching.tellingWords(Array(full.words.dropFirst(shorter.words.count)))
        hasSubtitle = full.words.count >= shorter.words.count + 2
        isLong = shorter.words.count >= 2 && shorter.words.reduce(0) { $0 + $1.count } >= 8
    }

    fileprivate var forms: [TitleWords] { main.map { [full, $0] } ?? [full] }

    /// See `TitleMatching.titleSimilarity`. Anything below `floor` may come back as a lower number.
    func similarity(to guess: TitleWords, floor: Double = 0) -> Double {
        guard !guess.words.isEmpty else { return 0 }
        var best = 0.0
        for title in forms where !title.words.isEmpty {
            let shared = title.unique.reduce(0) { guess.unique.contains($1) ? $0 + 1 : $0 }
            best = max(best, Double(shared) / Double(guess.unique.count + title.unique.count - shared))
            // Every title word appears on the spine (the spine also shows the author or a series name). A one-word
            // title ("Leadership") is inside too many other titles to count as strongly.
            if shared == title.unique.count { best = max(best, title.words.count >= 2 ? 0.9 : 0.7) }
            if best < 1 { best = max(best, title.likeness(to: guess, floor: max(best, floor))) }
        }
        return best
    }
}

/// What a spine says, ready for comparing with many titles.
struct SpineWords: Sendable {
    private let title: TitleWords
    private let titleAndAuthor: TitleWords?
    private let authorWords: Set<String>
    /// Words on the spine that belong to something other than the title.
    private let otherWords: Set<String>
    /// Each line, then all of it. Nil when a model read the spine.
    private let lines: [TitleWords]?

    /// Words that may be on the spine or in the catalogue only, and still be one title.
    private static let fillers: Set<String> = ["the", "a", "an", "and", "of", "in", "novel", "book", "edition", "volume", "vol", "series"]

    init(_ guess: SpineGuess) {
        title = TitleWords(guess.title)
        if let text = guess.spineText {
            lines = (text.components(separatedBy: "\n") + [text]).map(TitleWords.init)
            authorWords = Set(TitleMatching.words(text))
            titleAndAuthor = nil
            otherWords = []
        } else {
            lines = nil
            authorWords = Set(guess.author.map(TitleMatching.words) ?? [])
            titleAndAuthor = guess.author.map { TitleWords("\(guess.title) \($0)") }
            otherWords = authorWords.union([guess.seriesText, guess.publisher].compactMap { $0 }.flatMap(TitleMatching.words))
        }
    }

    /// 0–1. Anything below `floor` may come back as a lower number, which makes most comparisons very quick.
    func score(for book: CatalogTitle, floor: Double = 0) -> Double {
        lines.map { textScore($0, for: book, floor: floor) } ?? readScore(for: book, floor: floor)
    }

    /// For a spine a model has read, with the title and the author apart.
    private func readScore(for book: CatalogTitle, floor: Double) -> Double {
        var titleScore = book.similarity(to: title, floor: floor - 0.15)
        // Some catalogue titles lead with the name the spine prints as the author ("Sam Walton: Made in America").
        if let titleAndAuthor { titleScore = max(titleScore, book.similarity(to: titleAndAuthor, floor: floor - 0.15)) }
        guard titleScore + 0.15 >= floor else { return 0 }
        let author = TitleMatching.authorAgreement(authorWords, surnames: book.surnames)
        switch titleFit(with: book, author: author) {
        case .same: break
        case .catalogueLacksSubtitle: titleScore = min(titleScore, 0.8)
        case .another: titleScore = min(titleScore, 0.6)
        }
        switch author {
        case .same?: return min(1, titleScore + 0.15)
        case .doubtful?, nil: return titleScore
        case .different?:
            // Many books share a short title. A long one is rarely shared, so there the author may be the mistake.
            return titleScore - (titleScore >= 0.95 && title.words.count >= 4 ? 0.2 : 0.4)
        }
    }

    private enum TitleFit { case same, catalogueLacksSubtitle, another }

    /// Whether the words that differ make it another book: "The One and Only Bob" isn't "The One and Only Ivan",
    /// and "If It Bleeds" isn't "It".
    private func titleFit(with book: CatalogTitle, author: TitleMatching.AuthorAgreement?) -> TitleFit {
        let fits = book.forms.contains { form in
            let spineOnly = title.words.filter { word in
                !Self.fillers.contains(word) && !otherWords.contains(word) && !book.authorWords.contains(word)
                    // Swapped letters ("Brian" for "Brain") are a misreading too.
                    && !form.words.contains { TitleMatching.isSameWord(word, $0) || (word.count >= 4 && word.sorted() == $0.sorted()) }
            }
            guard !spineOnly.isEmpty else { return true }
            // Words run together or split ("Water Shed"). A number that differs is another volume.
            return title.likeness(to: form, floor: 0.88) > 0 && !Self.differsInANumber(spineOnly, form.words)
        }
        if fits { return .same }
        // By the same author, and the catalogue has no subtitle of its own that says otherwise.
        return author == .same && book.main == nil && title.words.starts(with: book.full.words) ? .catalogueLacksSubtitle : .another
    }

    private static func differsInANumber(_ spineOnly: [String], _ words: [String]) -> Bool {
        spineOnly.contains { word in word.allSatisfy(\.isNumber) || words.contains { $0.allSatisfy(\.isNumber) } }
    }

    /// For a spine read by text recognition only. A title whose author isn't on the spine needs at least two words
    /// of its own there, since stray text matches short titles easily.
    private func textScore(_ lines: [TitleWords], for book: CatalogTitle, floor: Double) -> Double {
        let needed = floor - 0.15
        let allWords = lines[lines.count - 1].words
        var titleScore = 0.0
        for line in lines { titleScore = max(titleScore, book.similarity(to: line, floor: max(needed, titleScore))) }
        if book.isLong, titleScore < 0.95 {
            titleScore = max(titleScore, TitleMatching.coverage(of: book.tellingWords, in: allWords, floor: max(needed, titleScore) / 0.95) * 0.95)
        }
        guard titleScore + 0.15 >= floor else { return 0 }
        // "Middle School" or "Diary of a Wimpy Kid" alone names a series, not which book in it.
        if book.hasSubtitle, TitleMatching.coverage(of: book.tellingSubtitleWords, in: allWords) < 0.5 {
            titleScore = min(titleScore, 0.7)
        }
        if TitleMatching.authorAgreement(authorWords, surnames: book.surnames) == .same { return min(1, titleScore + 0.15) }
        return book.isLong ? titleScore : min(titleScore, 0.6)
    }
}

// MARK: - Local targets (library and wishlist)

/// A book the user already has a relationship with, matched on the device before any search.
struct ShelfTarget: Hashable, Sendable {
    let bookId: Int
    let title: String
    let authors: [String]
    let coverURL: String?
    let statusId: Int?
    let isOwned: Bool
    /// Wishlisted editions (publisher and format), for "Likely your edition".
    let wishedEditions: [WishedEdition]

    struct WishedEdition: Hashable, Sendable {
        let editionId: Int
        let publisher: String?
        let format: BookFormat?
        let coverURL: String?
    }

    var isWishlisted: Bool { !wishedEditions.isEmpty }
    var isWantToRead: Bool { statusId == ReadingStatus.wantToRead.rawValue }
    /// Something the user is looking for: a wishlisted edition or a Want to Read book they don't own.
    var isLookingFor: Bool { isWishlisted || (isWantToRead && !isOwned) }
}

enum LocalShelfMatcher {
    static let acceptScore = 0.82

    /// The best local target for a guess, when the match is confident.
    static func match(_ guess: SpineGuess, in targets: [ShelfTarget]) -> (target: ShelfTarget, score: Double)? {
        match(guess, in: targets, titles: targets.map { CatalogTitle($0.title, authors: $0.authors) })
    }

    private static func match(_ guess: SpineGuess, in targets: [ShelfTarget], titles: [CatalogTitle]) -> (target: ShelfTarget, score: Double)? {
        let spine = SpineWords(guess)
        var best: (target: ShelfTarget, score: Double)?
        for (target, title) in zip(targets, titles) {
            let score = spine.score(for: title, floor: best?.score ?? acceptScore)
            if score >= acceptScore, score > (best?.score ?? 0) { best = (target, score) }
        }
        return best
    }

    /// Matches many spines at once, away from the main thread: a big library against a full shelf takes a while.
    @concurrent
    static func matches(for guesses: [SpineGuess], in targets: [ShelfTarget]) async -> [UUID: (target: ShelfTarget, score: Double)] {
        guard !guesses.isEmpty, !targets.isEmpty else { return [:] }
        let titles = targets.map { CatalogTitle($0.title, authors: $0.authors) }
        var result: [UUID: (target: ShelfTarget, score: Double)] = [:]
        for guess in guesses {
            if Task.isCancelled { break }
            if let match = match(guess, in: targets, titles: titles) { result[guess.id] = match }
        }
        return result
    }
}

// MARK: - Edition likelihood

/// Whether the copy on the shelf is the edition the user wishlisted.
enum EditionLikelihood: String, Codable, Sendable {
    case likely
    case different
    case unknown

    var label: String {
        switch self {
        case .likely: return "Likely your edition"
        case .different: return "Different edition"
        case .unknown: return "Check the edition"
        }
    }

    /// Compares what the spine shows (publisher, format) with the wishlisted editions.
    static func assess(guess: SpineGuess, wished: [ShelfTarget.WishedEdition]) -> EditionLikelihood {
        guard !wished.isEmpty else { return .unknown }
        var sawEvidence = false
        for edition in wished {
            var publisherMatch: Bool?
            if let spine = guess.publisher, let publisher = edition.publisher, !spine.isEmpty, !publisher.isEmpty {
                publisherMatch = publishersMatch(spine, publisher)
            }
            var formatMatch: Bool?
            if guess.format != .unknown, let format = edition.format {
                switch (guess.format, format) {
                case (.hardcover, .hardback): formatMatch = true
                case (.paperback, .paperback), (.massMarket, .paperback): formatMatch = true
                case (_, .ebook), (_, .audiobook): formatMatch = false
                default: formatMatch = false
                }
            }
            if publisherMatch != nil || formatMatch != nil { sawEvidence = true }
            if publisherMatch != false && formatMatch != false && (publisherMatch == true || formatMatch == true) {
                return .likely
            }
        }
        return sawEvidence ? .different : .unknown
    }

    /// True when a publisher read off a spine ("TOR") names the catalogue publisher ("Tor Books"). Generic
    /// words like "Books" and "Press" don't count, so "Ace Books" and "Tor Books" don't match.
    static func publishersMatch(_ spine: String, _ publisher: String) -> Bool {
        let ignored: Set<String> = [
            "books", "book", "press", "publishing", "publishers", "publications", "group", "inc", "ltd", "llc", "company", "co", "and", "the",
            "of", "house", "university", "children", "childrens", "s", "young", "readers", "international", "classics", "editions", "new", "york"
        ]
        let lhs = Set(TitleMatching.words(spine)).subtracting(ignored)
        let rhs = Set(TitleMatching.words(publisher)).subtracting(ignored)
        return !lhs.isEmpty && !lhs.isDisjoint(with: rhs)
    }
}

// MARK: - Position text

enum ShelfPositionText {
    /// "Top shelf, 3rd from the left", "2nd shelf from the top, 2nd from the right", "Bottom shelf, far left".
    static func describe(row: Int, rowCount: Int, position: Int, countInRow: Int) -> String {
        "\(shelf(row: row, rowCount: rowCount)), \(place(position: position, count: countInRow))"
    }

    /// "Top shelf, left side": for a shelf that's still being read.
    static func describe(row: Int, rowCount: Int, place: CGRect?) -> String {
        guard let place else { return shelf(row: row, rowCount: rowCount) }
        let side = place.midX < 0.36 ? "left side" : place.midX > 0.64 ? "right side" : "middle"
        return "\(shelf(row: row, rowCount: rowCount)), \(side)"
    }

    static func shelf(row: Int, rowCount: Int) -> String {
        if rowCount <= 1 { return "On the shelf" }
        if row <= 1 { return "Top shelf" }
        if row >= rowCount { return "Bottom shelf" }
        if row - 1 <= rowCount - row {
            return "\(ordinal(row)) shelf from the top"
        }
        return "\(ordinal(rowCount - row + 1)) shelf from the bottom"
    }

    static func place(position: Int, count: Int) -> String {
        let count = max(count, position)
        if position <= 1 { return "far left" }
        if position >= count && count > 1 { return "far right" }
        let fromRight = count - position + 1
        if fromRight < position {
            return "\(ordinal(fromRight)) from the right"
        }
        return "\(ordinal(position)) from the left"
    }

    static func ordinal(_ number: Int) -> String {
        let suffix: String
        switch (number % 10, number % 100) {
        case (_, 11...13): suffix = "th"
        case (1, _): suffix = "st"
        case (2, _): suffix = "nd"
        case (3, _): suffix = "rd"
        default: suffix = "th"
        }
        return "\(number)\(suffix)"
    }
}

// MARK: - Locating spines in OCR output

/// A line of text found by Vision, with its box normalized to the original photo (top-left origin).
struct RecognizedTextBox: Codable, Equatable, Sendable {
    let text: String
    let box: CGRect
    /// Where the line runs. A leaning spine's box also covers its neighbours; the line doesn't.
    var line: TextLine?
    /// Vision's confidence, 0–1.
    var confidence: Double = 1

    /// Text found on a piece of a photo, at its place on the whole photo.
    /// - Parameter area: the piece, normalized to the photo.
    /// - Parameter heightPerWidth: the photo's shape. Lines are in units of the width on both axes.
    func placed(in area: CGRect, heightPerWidth: CGFloat) -> RecognizedTextBox {
        func place(_ point: CGPoint) -> CGPoint {
            CGPoint(x: area.minX + point.x * area.width, y: area.minY * heightPerWidth + point.y * area.width)
        }
        return RecognizedTextBox(
            text: text,
            box: CGRect(x: area.minX + box.minX * area.width, y: area.minY + box.minY * area.height, width: box.width * area.width, height: box.height * area.height),
            line: line.map { TextLine(start: place($0.start), end: place($0.end), thickness: $0.thickness * area.width) },
            confidence: confidence
        )
    }
}

enum SpineLocator {
    static let minimumSimilarity = 0.6

    /// Gives each guess the box of the OCR text that best matches its title, plus the author's box when it
    /// sits on the same spine. Each OCR box is used once.
    static func locate(_ guesses: [SpineGuess], in boxes: [RecognizedTextBox]) -> [SpineGuess] {
        var used = Set<Int>()
        var result = guesses
        // Most confident guesses claim boxes first.
        let order = guesses.indices.sorted { guesses[$0].confidence > guesses[$1].confidence }
        for index in order {
            let guess = guesses[index]
            var best: (Int, Double)?
            let area = guess.region?.insetBy(dx: -0.02, dy: -0.02)
            for (boxIndex, box) in boxes.enumerated() where !used.contains(boxIndex) {
                if let area, !area.contains(CGPoint(x: box.box.midX, y: box.box.midY)) { continue }
                let score = TitleMatching.titleSimilarity(box.text, guess.title)
                if score >= minimumSimilarity, score > (best?.1 ?? 0) { best = (boxIndex, score) }
            }
            guard let titleIndex = best?.0 else { continue }
            used.insert(titleIndex)
            var rect = boxes[titleIndex].box
            if let author = guess.author {
                for (boxIndex, box) in boxes.enumerated() where !used.contains(boxIndex) {
                    guard TitleMatching.authorMatches(box.text, [author]) == true,
                          sameSpine(rect, box.box) else { continue }
                    used.insert(boxIndex)
                    rect = rect.union(box.box)
                    break
                }
            }
            result[index].box = rect
        }
        return result
    }

    /// `locate`, away from the main thread.
    static func placed(_ guesses: [SpineGuess], in boxes: [RecognizedTextBox]) async -> [SpineGuess] {
        locate(guesses, in: boxes)
    }

    /// Two boxes on one vertical spine overlap horizontally; on one cover-out book they overlap vertically.
    static func sameSpine(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        let horizontalOverlap = min(lhs.maxX, rhs.maxX) - max(lhs.minX, rhs.minX)
        let verticalOverlap = min(lhs.maxY, rhs.maxY) - max(lhs.minY, rhs.minY)
        let narrower = min(lhs.width, rhs.width)
        if lhs.height > lhs.width, horizontalOverlap > narrower * 0.4 { return true }
        return horizontalOverlap > narrower * 0.4 && verticalOverlap > -0.15
    }
}

// MARK: - Rotation

/// Vision reads horizontal text best, and spines are vertical. The OCR runs on rotated copies of the photo,
/// and these map the boxes back. All rects are normalized with a top-left origin.
enum NormalizedRotation {
    /// A rect found in a copy rotated 90° clockwise, mapped back to the original.
    static func fromClockwise(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minY, y: 1 - rect.maxX, width: rect.height, height: rect.width)
    }

    /// A rect found in a copy rotated 90° counterclockwise, mapped back to the original.
    static func fromCounterclockwise(_ rect: CGRect) -> CGRect {
        CGRect(x: 1 - rect.maxY, y: rect.minX, width: rect.height, height: rect.width)
    }

    /// Vision's normalized rects have a bottom-left origin.
    static func flipToTopLeft(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: 1 - rect.maxY, width: rect.width, height: rect.height)
    }
}

// MARK: - OCR-only fallback

/// Turns OCR lines into spine guesses without a model: lines on one spine are grouped, the longest line is
/// taken as the title and a short line with a name shape as the author. Rows come from vertical position.
/// Rougher than the model, so these guesses are marked low confidence and must match Hardcover closely.
enum OCRShelfGrouper {
    static func guesses(from boxes: [RecognizedTextBox]) -> [SpineGuess] {
        var groups: [[RecognizedTextBox]] = []
        for box in boxes.sorted(by: { $0.box.minX < $1.box.minX }) {
            if let index = groups.firstIndex(where: { group in group.contains { SpineLocator.sameSpine($0.box, box.box) } }) {
                groups[index].append(box)
            } else {
                groups.append([box])
            }
        }

        let candidates: [(title: String, author: String?, box: CGRect)] = groups.compactMap { group in
            let lines = group.sorted { $0.text.count > $1.text.count }
            guard let titleLine = lines.first(where: { TitleMatching.words($0.text).count >= 1 && $0.text.count >= 3 }) else { return nil }
            let author = lines.first { $0 != titleLine && looksLikeName($0.text) }?.text
            let box = group.map(\.box).reduce(group[0].box) { $0.union($1) }
            return (titleLine.text, author, box)
        }

        let rows = rowIndexes(for: candidates.map(\.box))
        var positionsInRow: [Int: Int] = [:]
        return candidates.indices
            .sorted { lhs, rhs in
                rows[lhs] != rows[rhs] ? rows[lhs] < rows[rhs] : candidates[lhs].box.minX < candidates[rhs].box.minX
            }
            .map { index in
                let row = rows[index]
                positionsInRow[row, default: 0] += 1
                return SpineGuess(
                    title: candidates[index].title,
                    author: candidates[index].author,
                    shelfRow: row,
                    position: positionsInRow[row] ?? 1,
                    confidence: .low,
                    box: candidates[index].box
                )
            }
    }

    /// Groups boxes into shelves by their vertical centres. A gap larger than a third of the median box height
    /// between sorted centres starts a new shelf. Returns a 1-based row per box.
    static func rowIndexes(for boxes: [CGRect]) -> [Int] {
        guard !boxes.isEmpty else { return [] }
        let order = boxes.indices.sorted { boxes[$0].midY < boxes[$1].midY }
        let heights = boxes.map(\.height).sorted()
        let gapThreshold = max(0.04, heights[heights.count / 2] * 0.6)
        var rows = Array(repeating: 1, count: boxes.count)
        var row = 1
        var previousMid = boxes[order[0]].midY
        for index in order {
            if boxes[index].midY - previousMid > gapThreshold { row += 1 }
            rows[index] = row
            previousMid = boxes[index].midY
        }
        return rows
    }

    /// Two or three capitalized words, no digits: "Susanna Clarke", "N. K. Jemisin".
    static func looksLikeName(_ text: String) -> Bool {
        let parts = text.split(separator: " ")
        guard (2...4).contains(parts.count), !text.contains(where: \.isNumber) else { return false }
        return parts.allSatisfy { $0.first?.isUppercase == true }
    }
}

// MARK: - Watch list (series, brands, authors)

/// Something the user wants to spot on any shelf without naming a book: a series or brand ("American Girl",
/// "Star Trek") or an author. Kept on the device per account.
struct WatchTarget: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case series
        case author

        var title: String { self == .series ? "Series or Brand" : "Author" }
    }

    var id = UUID()
    var name: String
    var kind: Kind = .series
    /// Other spellings or names printed on spines ("The American Girls Collection").
    var aliases: [String] = []
    /// Hardcover series attached to this watch, by id and name.
    var hardcoverSeries: [AttachedSeries] = []
    /// Titles from the attached Hardcover series, matched on the device like the wishlist.
    var knownTitles: [String] = []

    struct AttachedSeries: Codable, Equatable, Hashable, Sendable {
        let id: Int
        let name: String
        /// The titles this series added. Nil in lists saved by older versions, until they are loaded again.
        var titles: [String]?
    }

    var names: [String] { [name] + aliases }
}

/// Why a spine counts as a watch-list hit, strongest first.
enum WatchEvidence: String, Codable, Sendable, Comparable {
    /// The series or brand is printed on the spine.
    case printedSeries
    /// The title is in an attached Hardcover series.
    case knownTitle
    /// The author matches an author watch.
    case author
    /// Only the model's judgment. Shown with "Possibly".
    case modelJudgment

    var rank: Int {
        switch self {
        case .printedSeries: return 0
        case .knownTitle: return 1
        case .author: return 2
        case .modelJudgment: return 3
        }
    }

    static func < (lhs: WatchEvidence, rhs: WatchEvidence) -> Bool { lhs.rank < rhs.rank }
}

struct WatchHit: Equatable, Sendable {
    let watchId: UUID
    let name: String
    let evidence: WatchEvidence
}

enum WatchMatcher {
    /// Known titles must match closely: series titles are short and many are alike ("Meet Molly", "Meet Kit").
    static let knownTitleScore = 0.9

    /// A watch with its titles split into words once: a series can have hundreds, and every spine is compared with
    /// all of them.
    struct PreparedWatch: Sendable {
        let watch: WatchTarget
        let titles: [CatalogTitle]

        init(_ watch: WatchTarget) {
            self.watch = watch
            titles = watch.knownTitles.map { CatalogTitle($0, authors: []) }
        }
    }

    /// The first hit among several readings of one spine, for each spine. Away from the main thread.
    @concurrent
    static func hits(for spines: [UUID: [SpineGuess]], in watches: [PreparedWatch]) async -> [UUID: WatchHit] {
        spines.compactMapValues { readings in
            for reading in readings {
                if let hit = match(reading, in: watches) { return hit }
            }
            return nil
        }
    }

    /// The strongest watch-list hit for a spine, or nil.
    static func match(_ guess: SpineGuess, in watches: [WatchTarget]) -> WatchHit? {
        match(guess, in: watches.map(PreparedWatch.init))
    }

    static func match(_ guess: SpineGuess, in watches: [PreparedWatch]) -> WatchHit? {
        let title = TitleWords(guess.title)
        var best: WatchHit?
        for prepared in watches {
            let watch = prepared.watch
            guard let evidence = evidence(for: guess, title: title, watch: prepared) else { continue }
            if best == nil || evidence < best!.evidence {
                best = WatchHit(watchId: watch.id, name: watch.name, evidence: evidence)
            }
        }
        return best
    }

    static func evidence(for guess: SpineGuess, watch: WatchTarget) -> WatchEvidence? {
        evidence(for: guess, title: TitleWords(guess.title), watch: PreparedWatch(watch))
    }

    private static func evidence(for guess: SpineGuess, title: TitleWords, watch prepared: PreparedWatch) -> WatchEvidence? {
        let watch = prepared.watch
        switch watch.kind {
        case .series:
            let printed = [guess.seriesText, guess.publisher, guess.title].compactMap { $0 }
            if printed.contains(where: { text in watch.names.contains { containsPhrase(text, $0) } }) {
                return .printedSeries
            }
            if prepared.titles.contains(where: { $0.similarity(to: title, floor: knownTitleScore) >= knownTitleScore }) {
                return .knownTitle
            }
        case .author:
            if TitleMatching.authorMatches(guess.author, [watch.name]) == true, fullNameMatches(guess.author, watch.name) {
                return .author
            }
        }
        if let hint = guess.watchHint, watch.names.contains(where: { containsPhrase(hint, $0) || containsPhrase($0, hint) }) {
            return .modelJudgment
        }
        return nil
    }

    /// True when `phrase` appears in `text` as whole words, ignoring case, accents and punctuation.
    static func containsPhrase(_ text: String, _ phrase: String) -> Bool {
        let words = TitleMatching.normalized(phrase)
        guard !words.isEmpty else { return false }
        return " \(TitleMatching.normalized(text)) ".contains(" \(words) ")
    }

    /// An author watch needs more than a shared surname: the first initial must agree when the spine shows one.
    private static func fullNameMatches(_ spine: String?, _ watched: String) -> Bool {
        guard let spine else { return false }
        let spineWords = TitleMatching.words(spine), watchedWords = TitleMatching.words(watched)
        guard spineWords.count >= 2, let first = watchedWords.first?.first else { return true }
        return spineWords.first?.first == first
    }
}
