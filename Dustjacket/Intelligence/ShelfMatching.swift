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
        let guessWords = words(guess)
        let candidates = [title, mainTitle(title)]
        var best = 0.0
        for candidate in candidates {
            let titleWords = words(candidate)
            guard !guessWords.isEmpty, !titleWords.isEmpty else { continue }
            let guessSet = Set(guessWords), titleSet = Set(titleWords)
            let jaccard = Double(guessSet.intersection(titleSet).count) / Double(guessSet.union(titleSet).count)
            let lhs = guessWords.joined(separator: " "), rhs = titleWords.joined(separator: " ")
            let edit = 1 - Double(levenshtein(lhs, rhs)) / Double(max(lhs.count, rhs.count))
            // Every title word appears on the spine (the spine also shows the author or a series name). A one-word
            // title ("Leadership") is inside too many other titles to count as strongly.
            let containment = titleSet.isSubset(of: guessSet) ? (titleWords.count >= 2 ? 0.9 : 0.7) : 0
            best = max(best, jaccard, edit, containment)
        }
        return best
    }

    /// True when the guessed author plausibly names one of the book's authors (surname match, typo-tolerant).
    static func authorMatches(_ guess: String?, _ authors: [String]) -> Bool? {
        guard let guess, !words(guess).isEmpty else { return nil }
        guard !authors.isEmpty else { return nil }
        let guessWords = Set(words(guess))
        for author in authors {
            guard let surname = words(author).last else { continue }
            if guessWords.contains(surname) { return true }
            if guessWords.contains(where: { $0.count > 3 && levenshtein($0, surname) <= 1 }) { return true }
        }
        return false
    }

    /// Combined confidence that a guess is this book, 0–1.
    static func matchScore(guess: SpineGuess, title: String, authors: [String]) -> Double {
        if let spineText = guess.spineText {
            return spineTextScore(spineText, title: title, authors: authors)
        }
        var titleScore = titleSimilarity(guess.title, title)
        // Some catalogue titles lead with the name the spine prints as the author ("Sam Walton: Made in America").
        if let author = guess.author {
            titleScore = max(titleScore, titleSimilarity("\(guess.title) \(author)", title))
        }
        switch authorMatches(guess.author, authors) {
        case true?: return min(1, titleScore + 0.15)
        case false?: return titleScore - 0.2
        case nil: return titleScore
        }
    }

    /// The share of the title's letters found on the spine, word by word, allowing for misread letters
    /// ("HANDROOH 15 TRE GALAR REGION" has all of "Handbook to the Galar Region").
    static func coverage(of title: String, in spineText: String) -> Double {
        let spineWords = words(spineText)
        // Small words are misread most and say least, unless the title is mostly small words.
        let long = words(title).filter { $0.count > 3 }
        let titleWords = long.joined().count >= 8 ? long : words(title)
        let total = titleWords.reduce(0) { $0 + $1.count }
        guard total > 0 else { return 0 }
        let found = titleWords.reduce(0) { sum, word in
            let allowed = word.count <= 3 ? 0 : word.count <= 6 ? 1 : word.count <= 9 ? 2 : 3
            let isThere = spineWords.contains { abs($0.count - word.count) <= allowed && levenshtein($0, word) <= allowed }
            return isThere ? sum + word.count : sum
        }
        return Double(found) / Double(total)
    }

    /// `matchScore` for a spine read by text recognition only. A title whose author isn't on the spine needs at
    /// least two words of its own there, since stray text matches short titles easily.
    static func spineTextScore(_ spineText: String, title: String, authors: [String]) -> Double {
        let readings = spineText.components(separatedBy: "\n") + [spineText]
        var titleScore = readings.map { titleSimilarity($0, title) }.max() ?? 0
        let main = mainTitle(title), mainWords = words(main)
        let isLong = mainWords.count >= 2 && mainWords.joined().count >= 8
        if isLong { titleScore = max(titleScore, coverage(of: title, in: spineText) * 0.95) }
        // "Middle School" or "Diary of a Wimpy Kid" alone names a series, not which book in it.
        let subtitle = words(title).dropFirst(mainWords.count).joined(separator: " ")
        if words(title).count >= mainWords.count + 2, coverage(of: subtitle, in: spineText) < 0.5 {
            titleScore = min(titleScore, 0.7)
        }
        if authorMatches(spineText, authors) == true { return min(1, titleScore + 0.15) }
        return isLong ? titleScore : min(titleScore, 0.6)
    }

    static func levenshtein(_ lhs: String, _ rhs: String) -> Int {
        let left = Array(lhs), right = Array(rhs)
        guard !left.isEmpty else { return right.count }
        guard !right.isEmpty else { return left.count }
        var previous = Array(0...right.count)
        var current = Array(repeating: 0, count: right.count + 1)
        for i in 1...left.count {
            current[0] = i
            for j in 1...right.count {
                let cost = left[i - 1] == right[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return previous[right.count]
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
        var best: (ShelfTarget, Double)?
        for target in targets {
            let score = TitleMatching.matchScore(guess: guess, title: target.title, authors: target.authors)
            if score >= acceptScore, score > (best?.1 ?? 0) {
                best = (target, score)
            }
        }
        return best.map { (target: $0.0, score: $0.1) }
    }

    /// Matches many spines at once, away from the main thread: a big library against a full shelf takes a while.
    static func matches(for guesses: [SpineGuess], in targets: [ShelfTarget]) async -> [UUID: (target: ShelfTarget, score: Double)] {
        var result: [UUID: (target: ShelfTarget, score: Double)] = [:]
        for guess in guesses {
            if Task.isCancelled { break }
            if let match = match(guess, in: targets) { result[guess.id] = match }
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
        let ignored: Set<String> = ["books", "press", "publishing", "publishers", "group", "inc", "ltd", "and", "the"]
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

    /// The strongest watch-list hit for a spine, or nil.
    static func match(_ guess: SpineGuess, in watches: [WatchTarget]) -> WatchHit? {
        var best: WatchHit?
        for watch in watches {
            guard let evidence = evidence(for: guess, watch: watch) else { continue }
            if best == nil || evidence < best!.evidence {
                best = WatchHit(watchId: watch.id, name: watch.name, evidence: evidence)
            }
        }
        return best
    }

    static func evidence(for guess: SpineGuess, watch: WatchTarget) -> WatchEvidence? {
        switch watch.kind {
        case .series:
            let printed = [guess.seriesText, guess.publisher, guess.title].compactMap { $0 }
            if printed.contains(where: { text in watch.names.contains { containsPhrase(text, $0) } }) {
                return .printedSeries
            }
            if watch.knownTitles.contains(where: { TitleMatching.titleSimilarity(guess.title, $0) >= knownTitleScore }) {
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
