import Foundation
import Testing
@testable import Dustjacket

/// The deterministic taste engine: tag parsing, profile building and scoring. See docs/AI_RECOMMENDATIONS.md.
struct TasteEngineTests {
    // MARK: - Fixture library

    private static func tags(_ names: [String], category: TagCategory = .genre) -> [BookTag] {
        names.enumerated().map { index, name in
            BookTag(name: name, category: category, strength: max(0.3, 1 - Double(index) * 0.2))
        }
    }

    private static func book(
        _ id: Int, _ title: String, author: String, tags: [BookTag],
        status: ReadingStatus? = .read, rating: Double? = nil, pages: Int? = 350, seriesId: Int? = nil
    ) -> TasteBook {
        TasteBook(
            id: id, title: title, authors: [author], tags: tags, seriesId: seriesId,
            pageCount: pages, userBookId: id * 10, statusId: status?.rawValue, rating: rating
        )
    }

    /// A reader who loves funny, character-driven science fiction and cozy fantasy, and abandons slow literary
    /// fiction and grimdark.
    static let library: [TasteBook] = [
        book(1, "Project Hail Mary", author: "Andy Weir", tags: tags(["Science Fiction", "Humor", "Space"]), rating: 5),
        book(2, "The Martian", author: "Andy Weir", tags: tags(["Science Fiction", "Humor", "Survival"]), rating: 5),
        book(3, "Legends & Lattes", author: "Travis Baldree", tags: tags(["Fantasy", "Cozy", "Found Family"]), rating: 4.5),
        book(4, "The House in the Cerulean Sea", author: "TJ Klune", tags: tags(["Fantasy", "Cozy", "Found Family", "Humor"]), rating: 5),
        book(5, "A Psalm for the Wild-Built", author: "Becky Chambers", tags: tags(["Science Fiction", "Cozy", "Philosophy"]), rating: 4.5),
        book(6, "The Long Way to a Small, Angry Planet", author: "Becky Chambers", tags: tags(["Science Fiction", "Found Family", "Space"]), rating: 4),
        book(7, "Dungeon Crawler Carl", author: "Matt Dinniman", tags: tags(["Science Fiction", "Humor", "LitRPG"]), rating: 4.5, seriesId: 900),
        book(8, "Klara and the Sun", author: "Kazuo Ishiguro", tags: tags(["Literary Fiction", "Slow", "Science Fiction"]), status: .didNotFinish),
        book(9, "The Goldfinch", author: "Donna Tartt", tags: tags(["Literary Fiction", "Slow", "Coming of Age"]), status: .didNotFinish, pages: 771),
        book(10, "The Blade Itself", author: "Joe Abercrombie", tags: tags(["Fantasy", "Grimdark", "Violence"]), rating: 1.5),
        book(11, "Prince of Thorns", author: "Mark Lawrence", tags: tags(["Fantasy", "Grimdark", "Violence"]), status: .didNotFinish),
        book(12, "Normal People", author: "Sally Rooney", tags: tags(["Literary Fiction", "Romance", "Slow"]), rating: 2),
        book(13, "Red Rising", author: "Pierce Brown", tags: tags(["Science Fiction", "Space", "Violence"]), rating: 3.5),
        book(14, "The Count of Monte Cristo", author: "Alexandre Dumas", tags: tags(["Classics", "Adventure"]), rating: 4, pages: 1276),
        book(15, "A Little Life", author: "Hanya Yanagihara", tags: tags(["Literary Fiction", "Slow", "Trauma"]), status: .didNotFinish, pages: 814),
        book(16, "Mistborn", author: "Brandon Sanderson", tags: tags(["Fantasy", "Magic", "Adventure"]), rating: 4, pages: 541),
        book(17, "The Hobbit", author: "J.R.R. Tolkien", tags: tags(["Fantasy", "Adventure", "Classics"]), rating: 4, pages: 310),
        book(18, "Children of Time", author: "Adrian Tchaikovsky", tags: tags(["Science Fiction", "Space", "Philosophy"]), status: .wantToRead),
    ]

    static var profile: TasteProfile { TasteProfileBuilder.build(library: library) }

    // MARK: - Tags

    @Test func parsesCachedTagsByCategoryWithRelativeStrength() {
        let json: HardcoverJSONValue = .object([
            "Genre": .array([
                .object(["tag": .string("Fantasy"), "count": .number(120)]),
                .object(["tag": .string("Romance"), "count": .number(12)]),
            ]),
            "Mood": .array([.object(["tag": .string("adventurous"), "count": .number(40)])]),
            "Content Warning": .array([.string("Violence")]),
            "Unexpected": .string("ignored"),
        ])
        let parsed = BookTagsParser.parse(json)
        let fantasy = parsed.first { $0.name == "Fantasy" }
        let romance = parsed.first { $0.name == "Romance" }
        #expect(fantasy?.category == .genre)
        #expect(fantasy?.strength == 1)
        #expect(romance?.strength == BookTagsParser.minimumStrength)
        #expect(parsed.contains { $0.name == "adventurous" && $0.category == .mood })
        #expect(parsed.contains { $0.name == "Violence" && $0.category == .contentWarning })
        #expect(parsed.first?.name == "Fantasy")
    }

    @Test func parsingMissingOrOddTagsGivesNothing() {
        #expect(BookTagsParser.parse(nil).isEmpty)
        #expect(BookTagsParser.parse(.array([])).isEmpty)
        #expect(BookTagsParser.parse(.object(["Genre": .number(3)])).isEmpty)
    }

    @Test func tagKeysFoldCaseAndAccents() {
        #expect(BookTag.key(name: "Café Fiction", category: .tag) == BookTag.key(name: "cafe fiction", category: .tag))
    }

    // MARK: - Profile

    @Test func profileLearnsLikesAndDislikes() {
        let profile = Self.profile
        let humor = profile.tagAffinity[BookTag.key(name: "Humor", category: .genre)] ?? 0
        let grimdark = profile.tagAffinity[BookTag.key(name: "Grimdark", category: .genre)] ?? 0
        let literary = profile.tagAffinity[BookTag.key(name: "Literary Fiction", category: .genre)] ?? 0
        #expect(humor > 0.3)
        #expect(grimdark < -0.3)
        #expect(literary < -0.3)
        #expect(profile.topTags(positive: true, limit: 3).map(\.name).contains("Humor"))
        #expect(profile.topTags(positive: false, limit: 4).map(\.name).contains("Grimdark"))
        #expect((profile.authorAffinity["andy weir"] ?? 0) > 0.3)
        #expect(profile.hasUsefulSignal)
    }

    @Test func didNotFinishIsAStrongNegative() throws {
        let profile = Self.profile
        let klara = try #require(profile.signalBooks.first { $0.book.id == 8 })
        #expect(klara.signal <= -0.6)
        #expect(klara.confidence == 1)
    }

    @Test func ratingsAreReadAgainstTheUsersOwnAverage() {
        let harsh = (1...6).map { Self.book($0, "Book \($0)", author: "A", tags: [], rating: 2.5) }
            + [Self.book(7, "Best", author: "B", tags: [], rating: 3.5)]
        let profile = TasteProfileBuilder.build(library: harsh)
        let best = profile.signalBooks.first { $0.book.id == 7 }
        #expect((best?.signal ?? 0) > 0.3)
    }

    @Test func lengthHabitsAreRecorded() {
        let length = Self.profile.length
        // 3 long books finished or abandoned with 2 DNFs (The Goldfinch, A Little Life) and 2 finished.
        #expect((length.longBookDNFRate ?? 0) >= 0.4)
        #expect(length.medianLikedPages != nil)
    }

    @Test func reviewTraitsSurviveOnlyWhileTheReviewIsUnchanged() {
        var library = Self.library
        library[0].review = "Loved the science and the jokes. The ending dragged a bit."
        let hash = TasteProfileBuilder.reviewHash(library[0].review!)
        let record = ReviewTraitsRecord(reviewHash: hash, liked: ["the science"], disliked: ["slow ending"])
        let kept = TasteProfileBuilder.build(library: library, previousTraits: [1: record])
        #expect(kept.reviewTraits[1] == record)

        library[0].review = "Changed my mind entirely."
        let dropped = TasteProfileBuilder.build(library: library, previousTraits: [1: record])
        #expect(dropped.reviewTraits[1] == nil)
    }

    @Test func reviewHashIsStable() {
        #expect(TasteProfileBuilder.reviewHash("abc") == TasteProfileBuilder.reviewHash("abc"))
        #expect(TasteProfileBuilder.reviewHash("abc") != TasteProfileBuilder.reviewHash("abd"))
    }

    // MARK: - Scoring

    @Test func funnySpaceBookScoresInTheWheelhouse() {
        let candidate = TasteBook(id: 100, title: "The Hitchhiker's Guide to the Galaxy", authors: ["Douglas Adams"],
                                  tags: Self.tags(["Science Fiction", "Humor", "Space"]))
        let verdict = TasteScorer(profile: Self.profile).verdict(for: candidate)
        #expect(verdict.tier == .wheelhouse || verdict.tier == .worthATry)
        #expect(verdict.score >= 65)
        #expect(verdict.likedTags.contains("Humor"))
        #expect(verdict.lovedEvidence.contains { $0.title == "The Martian" || $0.title == "Project Hail Mary" })
        #expect(verdict.lovedEvidence.count <= TasteScorer.evidenceLimit)
    }

    @Test func slowLiteraryDoorstopIsNotForThem() {
        let candidate = TasteBook(id: 101, title: "The Remains of the Day", authors: ["Kazuo Ishiguro"],
                                  tags: Self.tags(["Literary Fiction", "Slow"]), pageCount: 900)
        let verdict = TasteScorer(profile: Self.profile).verdict(for: candidate)
        #expect(verdict.tier == .notForYou)
        #expect(verdict.warningEvidence.contains { $0.title == "Klara and the Sun" })
        #expect(verdict.watchOuts.contains { $0.contains("900 pages") })
        #expect(verdict.watchOuts.contains { $0.contains("Kazuo Ishiguro") })
    }

    @Test func theAuthorTheyDislikedIsTheOneNamed() {
        let candidate = TasteBook(id: 106, title: "Together", authors: ["Someone New", "Kazuo Ishiguro"], tags: Self.tags(["Slow"]))
        let verdict = TasteScorer(profile: Self.profile).verdict(for: candidate)
        #expect(verdict.watchOuts.contains("You haven't enjoyed Kazuo Ishiguro before."))
    }

    @Test func nextInALovedSeriesGetsABoost() {
        let withSeries = TasteBook(id: 102, title: "Carl's Doomsday Scenario", authors: ["Matt Dinniman"],
                                   tags: Self.tags(["Science Fiction", "LitRPG"]), seriesId: 900)
        let withoutSeries = TasteBook(id: 103, title: "Some LitRPG", authors: ["Someone Else"],
                                      tags: Self.tags(["Science Fiction", "LitRPG"]))
        let scorer = TasteScorer(profile: Self.profile)
        #expect(scorer.verdict(for: withSeries).score > scorer.verdict(for: withoutSeries).score)
    }

    @Test func untaggedUnknownBookIsLowConfidenceCoinFlip() {
        let candidate = TasteBook(id: 104, title: "Mystery Item", authors: ["Nobody Known"])
        let verdict = TasteScorer(profile: Self.profile).verdict(for: candidate)
        #expect(verdict.tier == .coinFlip)
        #expect(verdict.isLowConfidence)
    }

    @Test func relationIsPassedThrough() {
        let candidate = Self.library[0]
        let verdict = TasteScorer(profile: Self.profile).verdict(for: candidate, relation: .read)
        #expect(verdict.relation == .read)
    }

    @Test func tiersFollowScoreBands() {
        #expect(TasteTier(score: 90) == .wheelhouse)
        #expect(TasteTier(score: 72) == .wheelhouse)
        #expect(TasteTier(score: 60) == .worthATry)
        #expect(TasteTier(score: 50) == .coinFlip)
        #expect(TasteTier(score: 20) == .notForYou)
    }

    /// The quality bar from the plan: hide some rated books, score them against a profile built without them,
    /// and check that loved books outrank disliked ones.
    @Test func heldOutLovedBooksOutrankHeldOutDislikes() {
        let heldOutIds: Set<Int> = [2, 4, 9, 11]
        let training = Self.library.filter { !heldOutIds.contains($0.id) }
        let profile = TasteProfileBuilder.build(library: training)
        let scorer = TasteScorer(profile: profile)
        func score(_ id: Int) -> Int {
            var book = Self.library.first { $0.id == id }!
            book.statusId = nil
            book.rating = nil
            return scorer.verdict(for: book).score
        }
        let loved = [score(2), score(4)]
        let disliked = [score(9), score(11)]
        #expect(loved.min()! > disliked.max()!)
    }

    // MARK: - Vectors

    @Test func cosineAndTagCosine() {
        #expect(abs(VectorMath.cosine([1, 0], [1, 0]) - 1) < 0.0001)
        #expect(abs(VectorMath.cosine([1, 0], [0, 1])) < 0.0001)
        #expect(VectorMath.cosine([1], [1, 2]) == 0)
        let sciFi = Self.tags(["Science Fiction", "Humor"])
        #expect(VectorMath.tagCosine(sciFi, sciFi) > 0.99)
        #expect(VectorMath.tagCosine(sciFi, Self.tags(["Romance"])) == 0)
    }

    @Test func embeddingsPullSimilarDescriptionsTogether() {
        let profile = Self.profile
        let candidate = TasteBook(id: 105, title: "Untagged Space Comedy", authors: ["New Author"])
        var embeddings: [Int: [Float]] = [:]
        for entry in profile.signalBooks { embeddings[entry.book.id] = [0, 0, 1] }
        embeddings[1] = [1, 0, 0]
        embeddings[2] = [1, 0.05, 0]
        embeddings[105] = [1, 0, 0]
        let verdict = TasteScorer(profile: profile, embeddings: embeddings).verdict(for: candidate)
        #expect(verdict.lovedEvidence.first.map { [1, 2].contains($0.bookId) } == true)
        #expect(verdict.score > 50)
    }

    // MARK: - Text helpers

    @Test func listJoining() {
        #expect(ListText.join([]) == "")
        #expect(ListText.join(["a"]) == "a")
        #expect(ListText.join(["a", "b"]) == "a and b")
        #expect(ListText.join(["a", "b", "c"]) == "a, b and c")
    }

    @Test func halfStarText() {
        #expect(HalfStarText.format(4) == "4")
        #expect(HalfStarText.format(4.5) == "4.5")
        #expect(HalfStarText.format(4.26) == "4.5")
    }

    @Test func evidenceRelationText() {
        let dnf = VerdictEvidence(bookId: 1, title: "A", authors: [], coverURL: nil, rating: nil,
                                  statusId: ReadingStatus.didNotFinish.rawValue, similarity: 1, liked: [], disliked: [])
        let rated = VerdictEvidence(bookId: 2, title: "B", authors: [], coverURL: nil, rating: 4.5,
                                    statusId: ReadingStatus.read.rawValue, similarity: 1, liked: [], disliked: [])
        #expect(dnf.relationText == "didn't finish")
        #expect(rated.relationText == "rated 4.5★")
    }
}
