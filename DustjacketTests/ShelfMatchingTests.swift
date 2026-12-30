#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation
import Testing
@testable import Dustjacket

/// Shelf scan matching, wishlist hits and placement, against spines transcribed from real shelf photos
/// (`ShelfFixtures`).
struct ShelfMatchingTests {
    // MARK: - Title matching

    @Test func titleSimilarityToleratesArticlesSubtitlesAndTypos() {
        #expect(TitleMatching.titleSimilarity("Who Moved My Cheese?", "Who Moved My Cheese?: An Amazing Way to Deal with Change in Your Work and in Your Life") >= 0.9)
        #expect(TitleMatching.titleSimilarity("Five Dysfunctions of a Team", "The Five Dysfunctions of a Team") >= 0.95)
        #expect(TitleMatching.titleSimilarity("The Bondage Breakr", "The Bondage Breaker") >= 0.85)
        #expect(TitleMatching.titleSimilarity("Rigged", "Contagious") < 0.4)
    }

    @Test func oneWordTitlesDontSwallowLongerOnes() {
        let giuliani = SpineGuess(title: "The Book on Leadership", shelfRow: 1, position: 1)
        #expect(TitleMatching.matchScore(guess: giuliani, title: "Leadership", authors: ["Rudolph W. Giuliani"]) < LocalShelfMatcher.acceptScore)
        let short = SpineGuess(title: "Leadership", author: "Rudolph Giuliani", shelfRow: 1, position: 1)
        #expect(TitleMatching.matchScore(guess: short, title: "The Book on Leadership", authors: ["John MacArthur"]) < 0.5)
        #expect(TitleMatching.matchScore(guess: short, title: "Leadership and Self-Deception", authors: ["The Arbinger Institute"]) < 0.5)
    }

    @Test func authorPrintedBeforeTheTitleStillMatches() {
        let spine = SpineGuess(title: "Made in America", author: "Sam Walton", shelfRow: 1, position: 1)
        #expect(TitleMatching.matchScore(guess: spine, title: "Sam Walton: Made in America", authors: ["Sam Walton", "John Huey"]) >= LocalShelfMatcher.acceptScore)
    }

    @Test func authorSurnamesMatchWithTypos() {
        #expect(TitleMatching.authorMatches("Cloud & Townsend", ["Henry Cloud", "John Townsend"]) == true)
        #expect(TitleMatching.authorMatches("Csikszentmihaly", ["Mihaly Csikszentmihalyi"]) == true)
        #expect(TitleMatching.authorMatches("Mel Robbins", ["Brené Brown"]) == false)
        #expect(TitleMatching.authorMatches(nil, ["Anyone"]) == nil)
    }

    @Test func levenshtein() {
        #expect(TitleMatching.levenshtein("kitten", "sitting") == 3)
        #expect(TitleMatching.levenshtein("", "abc") == 3)
        #expect(TitleMatching.levenshtein("same", "same") == 0)
    }

    // MARK: - Wishlist finder on real shelves

    private static func target(
        _ id: Int, _ title: String, _ authors: [String], status: ReadingStatus? = nil, owned: Bool = false,
        wished: [ShelfTarget.WishedEdition] = []
    ) -> ShelfTarget {
        ShelfTarget(bookId: id, title: title, authors: authors, coverURL: nil, statusId: status?.rawValue,
                    isOwned: owned, wishedEditions: wished)
    }

    /// A library that touches both photographed shelves, with decoys that share words with books on them.
    static let library: [ShelfTarget] = [
        target(1, "The Five Dysfunctions of a Team: A Leadership Fable", ["Patrick Lencioni"],
               wished: [.init(editionId: 11, publisher: "Jossey-Bass", format: .hardback, coverURL: nil)]),
        target(2, "Getting Things Done: The Art of Stress-Free Productivity", ["David Allen"], status: .read, owned: true),
        target(3, "Think and Grow Rich", ["Napoleon Hill"], status: .wantToRead),
        target(4, "Who Moved My Cheese?: An Amazing Way to Deal with Change in Your Work and in Your Life", ["Spencer Johnson"], status: .wantToRead),
        target(5, "Boundaries: When to Say Yes, How to Say No to Take Control of Your Life", ["Henry Cloud", "John Townsend"],
               wished: [.init(editionId: 55, publisher: "Zondervan", format: .paperback, coverURL: nil)]),
        target(6, "The Book on Leadership", ["John MacArthur"], status: .read),
        // Decoys: not on either shelf.
        target(7, "Leadership Is Language", ["L. David Marquet"], status: .wantToRead),
        target(8, "The First 100 Days", ["Someone Else"], status: .wantToRead),
        target(9, "Super Freakonomics", ["Steven D. Levitt"], status: .wantToRead),
    ]

    private static func matches(_ shelf: [SpineGuess]) -> [Int: SpineGuess] {
        var found: [Int: SpineGuess] = [:]
        for guess in shelf {
            if let match = LocalShelfMatcher.match(guess, in: library) { found[match.target.bookId] = guess }
        }
        return found
    }

    @Test func findsWishlistAndWantToReadBooksOnTheBusinessShelf() throws {
        let found = Self.matches(ShelfFixtures.moneyBusinessTopShelf)
        #expect(Set(found.keys) == [1, 2, 3, 6])
        let lencioni = try #require(found[1])
        #expect(ShelfPipeline.lookingFor(guess: lencioni, target: Self.library[0]) == .wishlist(.unknown))
        let hill = try #require(found[3])
        #expect(ShelfPipeline.lookingFor(guess: hill, target: Self.library[2]) == .wantToRead)
        // Owned and read: on the shelf, but not something the user is looking for.
        #expect(ShelfPipeline.lookingFor(guess: try #require(found[2]), target: Self.library[1]) == nil)
    }

    @Test func findsWishlistAndWantToReadBooksOnTheSelfHelpShelf() {
        let found = Self.matches(ShelfFixtures.selfHelpSecondShelf)
        #expect(Set(found.keys) == [4, 5])
    }

    @Test func noDecoyMatchesAcrossBothShelves() {
        let all = ShelfFixtures.moneyBusinessTopShelf + ShelfFixtures.selfHelpSecondShelf
        let found = Self.matches(all)
        #expect(found[7] == nil)
        #expect(found[8] == nil)
        #expect(found[9] == nil)
    }

    @Test func wishlistDirectionsDescribeTheSpot() throws {
        let items = ShelfPipeline.items(for: ShelfFixtures.moneyBusinessTopShelf)
        let lencioni = try #require(items.first { $0.guess.title == "The Five Dysfunctions of a Team" })
        // 28th of 46 legible spines: closer to the right end.
        #expect(lencioni.positionText == "On the shelf, 19th from the right")
        let first = try #require(items.first)
        #expect(first.positionText == "On the shelf, far left")
    }

    // MARK: - Edition likelihood

    @Test func editionLikelihoodUsesPublisherAndFormat() {
        let wished = [ShelfTarget.WishedEdition(editionId: 55, publisher: "Zondervan", format: .paperback, coverURL: nil)]
        var spine = SpineGuess(title: "Boundaries", author: "Cloud & Townsend", shelfRow: 2, position: 24)
        #expect(EditionLikelihood.assess(guess: spine, wished: wished) == .unknown)
        spine.publisher = "Zondervan"
        #expect(EditionLikelihood.assess(guess: spine, wished: wished) == .likely)
        spine.publisher = "Thomas Nelson"
        #expect(EditionLikelihood.assess(guess: spine, wished: wished) == .different)
        spine.publisher = nil
        spine.format = .hardcover
        #expect(EditionLikelihood.assess(guess: spine, wished: wished) == .different)
        spine.format = .massMarket
        #expect(EditionLikelihood.assess(guess: spine, wished: wished) == .likely)
        #expect(EditionLikelihood.assess(guess: spine, wished: []) == .unknown)
    }

    @Test func publisherWordsLikePressAreIgnored() {
        let wished = [ShelfTarget.WishedEdition(editionId: 1, publisher: "Jossey-Bass Publishers", format: nil, coverURL: nil)]
        let spine = SpineGuess(title: "The Five Dysfunctions of a Team", publisher: "Jossey-Bass", shelfRow: 1, position: 1)
        #expect(EditionLikelihood.assess(guess: spine, wished: wished) == .likely)
        let other = SpineGuess(title: "The Five Dysfunctions of a Team", publisher: "Wiley Press", shelfRow: 1, position: 1)
        #expect(EditionLikelihood.assess(guess: other, wished: wished) == .different)
    }

    // MARK: - Position text

    @Test func positionText() {
        #expect(ShelfPositionText.describe(row: 1, rowCount: 4, position: 3, countInRow: 40) == "Top shelf, 3rd from the left")
        #expect(ShelfPositionText.describe(row: 4, rowCount: 4, position: 39, countInRow: 40) == "Bottom shelf, 2nd from the right")
        #expect(ShelfPositionText.describe(row: 2, rowCount: 5, position: 1, countInRow: 10) == "2nd shelf from the top, far left")
        #expect(ShelfPositionText.describe(row: 4, rowCount: 5, position: 10, countInRow: 10) == "2nd shelf from the bottom, far right")
        #expect(ShelfPositionText.ordinal(11) == "11th")
        #expect(ShelfPositionText.ordinal(22) == "22nd")
        #expect(ShelfPositionText.ordinal(103) == "103rd")
    }

    // MARK: - Search order and search matching

    @Test func searchOrderPutsLikelyPicksFirst() {
        var guesses = ShelfFixtures.selfHelpSecondShelf
        guesses[5].interest = .high
        guesses[0].interest = .low
        guesses[1].interest = .medium
        guesses[2].confidence = .low
        let order = ShelfPipeline.searchOrder(ShelfPipeline.items(for: guesses))
        #expect(order.first?.title == guesses[5].title)
        #expect(order[1].title == guesses[1].title)
        #expect(order.last?.title == guesses[0].title)
    }

    /// Letters are counted, not bytes: a Japanese letter is three bytes.
    @Test func aShortWordInAnotherScriptMustMatchExactly() {
        #expect(!TitleMatching.isSameWord("東京", "東北"))
        #expect(TitleMatching.isSameWord("東京", "東京"))
        #expect(TitleMatching.isSameWord("wonder", "wonden"))
        #expect(!TitleMatching.isSameWord("cat", "car"))
    }

    // MARK: - Another book with a similar title

    private static func isAccepted(_ title: String, by author: String?, as catalogue: String, by authors: [String]) -> Bool {
        let spine = SpineGuess(title: title, author: author, shelfRow: 1, position: 1, confidence: .high)
        let result = HardcoverSearchResult(id: 1, title: catalogue, slug: nil, imageURL: nil, authorNames: authors)
        return ShelfPipeline.bestSearchMatch(for: spine, in: [result]) != nil
    }

    @Test(arguments: [
        ("Countdown", "Deborah Wiles", "Countdown", ["Ben Bova"]),
        ("If It Bleeds", "Stephen King", "It", ["Stephen King"]),
        ("The One and Only Bob", "Katherine Applegate", "The One and Only Ivan", ["Katherine Applegate"]),
        ("City of Ashes", "Cassandra Clare", "City of Bones", ["Cassandra Clare"]),
        ("Too Far to Go", "John Updike", "Too Far", []),
        ("Maximum Ride: The Manga, Vol. 6", "James Patterson", "Maximum Ride: The Manga, Vol. 9", ["James Patterson"]),
        ("Explorer Academy The Falcon's Feather", "Trudi Trueit", "Explorer Academy: The Star Dunes", ["Trudi Trueit"]),
    ])
    func aSimilarBookIsNotAccepted(title: String, author: String, catalogue: String, authors: [String]) {
        #expect(!Self.isAccepted(title, by: author, as: catalogue, by: authors))
    }

    @Test(arguments: [
        ("Countdown", "Deborah Wiles", "Countdown", ["Deborah Wiles"]),
        ("Countdown", nil, "Countdown", ["Deborah Wiles"]),
        ("Flora & Ulysses", "Kate DiCamilo", "Flora and Ulysses", ["Kate DiCamillo"]),
        // Two letters misread in the name: not taken as another author.
        ("Countdown", "Deborah Willsen", "Countdown", ["Deborah Wilson"]),
        // A long title is one book, whoever the spine names.
        ("The Adventures of Tom Sawyer", "Retold by Ann Smith", "The Adventures of Tom Sawyer", ["Mark Twain"]),
        // Hardcover often keeps the subtitle apart.
        ("Sapiens A Brief History of Humankind", "Yuval Noah Harari", "Sapiens", ["Yuval Noah Harari"]),
        ("Who Moved My Cheese?", "Spencer Johnson", "Who Moved My Cheese?: An Amazing Way to Deal with Change", ["Spencer Johnson"]),
        ("Water Shed", "Ann Smith", "Watershed", ["Ann Smith"]),
    ] as [(String, String?, String, [String])])
    func theRightBookIsStillAccepted(title: String, author: String?, catalogue: String, authors: [String]) {
        #expect(Self.isAccepted(title, by: author, as: catalogue, by: authors))
    }

    /// Matching skips comparisons that can't reach the score it needs. That must never change a score it does use.
    @Test func skippingHopelessComparisonsKeepsEveryScore() {
        let titles = [
            ("The One and Only Ivan", ["Katherine Applegate"]), ("Handbook to the Galar Region", []), ("It", ["Stephen King"]),
            ("Diary of a Wimpy Kid: Hard Luck", ["Jeff Kinney"]), ("Diary of a Wimpy Kid", ["Jeff Kinney"]), ("Wonder", ["R.J. Palacio"]),
            ("Sam Walton: Made in America", ["Sam Walton", "John Huey"]), ("The Story of O", []), ("", ["Nobody"]), ("東京", ["村上春樹"]),
        ]
        let read = [("One and Only Ivan", "Applegate"), ("Diary of a Wimpy Kid Hard Luck", "Kinney"), ("Made in America", "Sam Walton"), ("東京", nil), ("", nil), ("Wonder", "Palacio")]
            .map { SpineGuess(title: $0.0, author: $0.1, shelfRow: 1, position: 1) }
        let text = ["HANDROOH 15 TRE GALAR REGION", "Diary +F • Wimpy Kid\nLAST STREN • KINNEY", "WONDER\nPALACIO", "TNE ONE AND ONLY IVAN\nAPPLEGATE", "xx"]
            .map { SpineGuess(title: $0, shelfRow: 1, position: 1, spineText: $0) }
        for guess in read + text {
            for (title, authors) in titles {
                let full = TitleMatching.matchScore(guess: guess, title: title, authors: authors)
                for floor in [0.5, 0.78, 0.82, 0.95] {
                    let quick = SpineWords(guess).score(for: CatalogTitle(title, authors: authors), floor: floor)
                    #expect(full >= floor ? abs(quick - full) < 0.000_001 : quick < floor, "\(guess.searchQuery) and \(title) at \(floor)")
                }
            }
        }
    }

    @Test func bestSearchMatchPicksTheRightHitAndRejectsWeakOnes() {
        let spine = SpineGuess(title: "The 5 Second Rule", author: "Mel Robbins", shelfRow: 2, position: 26)
        let results = [
            HardcoverSearchResult(id: 1, title: "The 5 Second Journal", slug: nil, imageURL: nil, authorNames: ["Mel Robbins"]),
            HardcoverSearchResult(id: 2, title: "The 5 Second Rule: Transform Your Life, Work, and Confidence with Everyday Courage", slug: nil, imageURL: nil, authorNames: ["Mel Robbins"]),
            HardcoverSearchResult(id: nil, title: "The 5 Second Rule", slug: nil, imageURL: nil, authorNames: []),
        ]
        #expect(ShelfPipeline.bestSearchMatch(for: spine, in: results)?.bookId == 2)
        let weak = [HardcoverSearchResult(id: 3, title: "Rules of Life", slug: nil, imageURL: nil, authorNames: ["Richard Templar"])]
        #expect(ShelfPipeline.bestSearchMatch(for: spine, in: weak) == nil)
    }

    @Test func lowConfidenceReadingsNeedACloserMatch() {
        // Two letters swapped: close enough for a clear reading, not for a partly guessed one.
        var spine = SpineGuess(title: "Super Brian", shelfRow: 2, position: 13)
        let results = [HardcoverSearchResult(id: 9, title: "Super Brain", slug: nil, imageURL: nil, authorNames: ["Deepak Chopra"])]
        let medium = ShelfPipeline.bestSearchMatch(for: spine, in: results)
        spine.confidence = .low
        let low = ShelfPipeline.bestSearchMatch(for: spine, in: results)
        #expect(medium != nil)
        #expect(low == nil)
    }

    // MARK: - Locating spines in OCR output

    @Test func rotationMapsBoxesBackToTheOriginal() {
        // A point near the original's top-left, after a clockwise turn, sits near the top-right.
        let inRotated = CGRect(x: 0.8, y: 0.1, width: 0.1, height: 0.05)
        let back = NormalizedRotation.fromClockwise(inRotated)
        #expect(abs(back.minX - 0.1) < 0.0001 && abs(back.minY - 0.1) < 0.0001)
        #expect(abs(back.width - 0.05) < 0.0001 && abs(back.height - 0.1) < 0.0001)
        let ccw = NormalizedRotation.fromCounterclockwise(CGRect(x: 0.1, y: 0.8, width: 0.1, height: 0.05))
        #expect(abs(ccw.minX - 0.15) < 0.0001 && abs(ccw.minY - 0.1) < 0.0001)
        let flipped = NormalizedRotation.flipToTopLeft(CGRect(x: 0.2, y: 0.7, width: 0.1, height: 0.2))
        #expect(abs(flipped.minY - 0.1) < 0.0001)
    }

    @Test func locatorGivesEachSpineItsTitleBoxPlusAuthor() {
        let guesses = [
            SpineGuess(title: "Lost Connections", author: "Johann Hari", shelfRow: 2, position: 9, confidence: .high),
            SpineGuess(title: "The Bondage Breaker", author: "Anderson", shelfRow: 2, position: 12, confidence: .medium),
        ]
        let boxes = [
            RecognizedTextBox(text: "LOST CONNECTIONS", box: CGRect(x: 0.30, y: 0.40, width: 0.02, height: 0.20)),
            RecognizedTextBox(text: "JOHANN HARI", box: CGRect(x: 0.30, y: 0.30, width: 0.02, height: 0.08)),
            RecognizedTextBox(text: "THE BONDAGE BREAKER", box: CGRect(x: 0.40, y: 0.40, width: 0.02, height: 0.22)),
            RecognizedTextBox(text: "Anderson", box: CGRect(x: 0.40, y: 0.65, width: 0.02, height: 0.06)),
            RecognizedTextBox(text: "HARI", box: CGRect(x: 0.80, y: 0.30, width: 0.02, height: 0.05)),
        ]
        let located = SpineLocator.locate(guesses, in: boxes)
        let hari = located[0].box
        #expect(hari != nil)
        #expect(abs((hari?.minY ?? 0) - 0.30) < 0.001)
        #expect(abs((hari?.maxY ?? 0) - 0.60) < 0.001)
        #expect(abs((located[1].box?.maxY ?? 0) - 0.71) < 0.001)
    }

    @Test func ocrGrouperBuildsRowsAndSpines() {
        let boxes = [
            RecognizedTextBox(text: "THINK AND GROW RICH", box: CGRect(x: 0.10, y: 0.10, width: 0.02, height: 0.20)),
            RecognizedTextBox(text: "Napoleon Hill", box: CGRect(x: 0.10, y: 0.31, width: 0.02, height: 0.06)),
            RecognizedTextBox(text: "CONTAGIOUS", box: CGRect(x: 0.20, y: 0.12, width: 0.02, height: 0.15)),
            RecognizedTextBox(text: "BOUNDARIES", box: CGRect(x: 0.15, y: 0.60, width: 0.02, height: 0.15)),
        ]
        let guesses = OCRShelfGrouper.guesses(from: boxes)
        #expect(guesses.count == 3)
        let hill = guesses.first { $0.title == "THINK AND GROW RICH" }
        #expect(hill?.author == "Napoleon Hill")
        #expect(hill?.shelfRow == 1 && hill?.position == 1)
        #expect(guesses.first { $0.title == "CONTAGIOUS" }?.position == 2)
        #expect(guesses.first { $0.title == "BOUNDARIES" }?.shelfRow == 2)
        #expect(guesses.allSatisfy { $0.confidence == .low })
    }

    @Test func namesLookLikeNames() {
        #expect(OCRShelfGrouper.looksLikeName("Susanna Clarke"))
        #expect(OCRShelfGrouper.looksLikeName("N. K. Jemisin"))
        #expect(!OCRShelfGrouper.looksLikeName("THE 5 SECOND RULE"))
        #expect(!OCRShelfGrouper.looksLikeName("boundaries"))
    }

    // MARK: - Explanations without a model

    @Test func citedTitlesAreLimitedToTheEvidence() {
        let allowed = ["The Martian", "Project Hail Mary"]
        let cited = ["the martian", "Dune", "Project Hail Mary", "The Martian"]
        #expect(VerdictExplainer.validatedTitles(cited, allowed: allowed) == ["The Martian", "Project Hail Mary"])
    }

    @Test func fallbackExplanationUsesTagsAndEvidence() {
        let verdict = TasteVerdict(
            bookId: 1, title: "X", score: 80, tier: .wheelhouse, confidence: 0.8,
            likedTags: ["Humor", "Space"], dislikedTags: [],
            lovedEvidence: [VerdictEvidence(bookId: 2, title: "The Martian", authors: [], coverURL: nil, rating: 5,
                                            statusId: 3, similarity: 0.9, liked: [], disliked: [])],
            warningEvidence: [], watchOuts: [], relation: nil
        )
        let text = VerdictExplainer.fallback(for: verdict)
        #expect(text.reasoning.contains("humor and space"))
        #expect(text.reasoning.contains("The Martian, which you rated 5★"))
        #expect(text.engine == nil)
    }

    // MARK: - Watch list

    static let starTrek = WatchTarget(name: "Star Trek")
    static let americanGirl = WatchTarget(
        name: "American Girl",
        aliases: ["The American Girls Collection"],
        knownTitles: ["Meet Molly", "Molly Learns a Lesson", "Changes for Samantha", "Meet Kit", "Happy Birthday, Josefina!"]
    )

    @Test func starTrekWatchFindsEveryPrintedSpineAndNoDecoys() {
        let hits = ShelfFixtures.sciFiTopShelf.compactMap { guess in
            WatchMatcher.match(guess, in: [Self.starTrek, Self.americanGirl]).map { (guess.title, $0) }
        }
        #expect(hits.count == 12)
        #expect(hits.allSatisfy { $0.1.name == "Star Trek" && $0.1.evidence == .printedSeries })
        #expect(!hits.contains { $0.0 == "The Best of Trek" || $0.0 == "Child of Thunder" })
    }

    @Test func americanGirlByBrandTitleOrModel() {
        let logo = SpineGuess(title: "Molly Saves the Day", shelfRow: 1, position: 1, seriesText: "American Girl")
        #expect(WatchMatcher.match(logo, in: [Self.americanGirl])?.evidence == .printedSeries)
        let collection = SpineGuess(title: "Meet Felicity", publisher: "Pleasant Company", shelfRow: 1, position: 2,
                                    seriesText: "The American Girls Collection")
        #expect(WatchMatcher.match(collection, in: [Self.americanGirl])?.evidence == .printedSeries)
        let titleOnly = SpineGuess(title: "Molly Learns a Lesson", shelfRow: 1, position: 3)
        #expect(WatchMatcher.match(titleOnly, in: [Self.americanGirl])?.evidence == .knownTitle)
        let modelOnly = SpineGuess(title: "Kit Saves the Day", shelfRow: 1, position: 4, watchHint: "American Girl")
        let hit = WatchMatcher.match(modelOnly, in: [Self.americanGirl])
        #expect(hit?.evidence == .modelJudgment)
        #expect(ShelfItem.LookingFor.watch(hit!.name, hit!.evidence).title == "Possibly American Girl")
    }

    @Test func americanGirlDoesNotMatchLookalikes() {
        // A character name alone is not enough: "Molly's Story" (IMG_5510) is W. Bruce Cameron's dog book, not American Girl.
        let lookalikes = [
            SpineGuess(title: "Molly's Story", shelfRow: 4, position: 20),
            SpineGuess(title: "Meet the Robinsons", shelfRow: 1, position: 1),
            SpineGuess(title: "An American Plague", author: "Jim Murphy", shelfRow: 1, position: 2),
            SpineGuess(title: "Girl Warrior", author: "Joy Harjo", shelfRow: 2, position: 3),
            SpineGuess(title: "The Girl Who Drank the Moon", shelfRow: 2, position: 4, seriesText: "Newbery Medal"),
        ]
        #expect(lookalikes.allSatisfy { WatchMatcher.match($0, in: [Self.americanGirl]) == nil })
    }

    @Test func authorWatchNeedsTheRightPerson() {
        let watch = WatchTarget(name: "Peter David", kind: .author)
        let hits = ShelfFixtures.sciFiTopShelf.filter { WatchMatcher.match($0, in: [watch]) != nil }.map(\.title)
        #expect(hits == ["Q-in-Law", "A Rock and a Hard Place"])
        let other = SpineGuess(title: "Some Book", author: "Larry David", shelfRow: 1, position: 1)
        #expect(WatchMatcher.match(other, in: [watch]) == nil)
    }

    @Test func watchHitsAreSearchedFirst() {
        var items = ShelfPipeline.items(for: ShelfFixtures.sciFiTopShelf)
        items[0].guess.interest = .high
        items[16].lookingFor = .watch("Star Trek", .printedSeries)
        let order = ShelfPipeline.searchOrder(items)
        #expect(order.first?.title == "A Rock and a Hard Place")
        #expect(order[1].title == "Child of Thunder")
    }

    @Test func phraseContainmentIsWholeWords() {
        #expect(WatchMatcher.containsPhrase("Star Trek: The Next Generation", "star trek"))
        #expect(!WatchMatcher.containsPhrase("Startrekking Tales", "Star Trek"))
        #expect(WatchMatcher.containsPhrase("THE AMERICAN GIRLS COLLECTION", "American Girls Collection"))
    }

    /// IMG_2015: run the scan's watch-list step on a real shelf with American Girl books.
    @Test func findsTheAmericanGirlBooksOnIMG2015() {
        var items = ShelfPipeline.items(for: ShelfFixtures.americanGirlShelf)
        for index in items.indices {
            if let hit = WatchMatcher.match(items[index].guess, in: [Self.americanGirl, Self.starTrek]) {
                items[index].lookingFor = .watch(hit.name, hit.evidence)
            }
        }
        let found = items.filter { $0.lookingFor != nil }
        for item in found {
            print("FOUND \(item.guess.title) | \(item.lookingFor!.title) | \(item.lookingFor!.detail ?? "") | \(item.positionText)")
        }
        #expect(found.map(\.guess.title) == [
            "Meet Molly", "Brave Emily", "Meet Felicity", "A Smart Girl's Guide: Friendship Troubles", "Unreadable spine",
        ])
        #expect(found.allSatisfy { $0.lookingFor == .watch("American Girl", .printedSeries) })
        #expect(found.first?.positionText == "Top shelf, 10th from the right")
        // Searched first, so they get covers before anything else on the shelf.
        #expect(ShelfPipeline.searchOrder(items).prefix(5).allSatisfy { $0.seriesText == "American Girl" })
    }
}
