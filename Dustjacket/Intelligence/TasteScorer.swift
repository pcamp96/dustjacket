import Foundation

/// Scores a candidate book against a `TasteProfile`. Pure and deterministic: the score is the decision,
/// and the language model only explains it. See docs/AI_RECOMMENDATIONS.md.
struct TasteScorer: Sendable {
    let profile: TasteProfile
    /// Description vectors by book id, for library books and the candidate. Empty disables that part.
    let embeddings: [Int: [Float]]
    /// The library books worth comparing with, prepared once, because every scored book is compared with all of them.
    private let compared: [Compared]

    private struct Compared: Sendable {
        let entry: SignalBook
        let tags: VectorMath.TagWeights
        let authors: Set<String>
        let vector: [Float]?
    }

    init(profile: TasteProfile, embeddings: [Int: [Float]] = [:]) {
        self.profile = profile
        self.embeddings = embeddings
        compared = profile.signalBooks.filter { abs($0.signal) >= 0.2 }.map { entry in
            Compared(
                entry: entry,
                tags: VectorMath.TagWeights(entry.book.tags),
                authors: Set(entry.book.authors.map(TasteProfileBuilder.foldedAuthor)),
                vector: embeddings[entry.book.id]
            )
        }
    }

    // Component weights. Missing components drop out and the rest are renormalized. Series is a bonus on top.
    static let tagWeight = 0.35
    static let neighborWeight = 0.35
    static let authorWeight = 0.2
    /// Added to the combined value for a book in a series the user has an opinion on (times that opinion).
    static let seriesBonus = 0.25
    static let evidenceLimit = 3

    /// - Parameter relation: set by the caller when the book is already read, owned, wanted and so on.
    func verdict(for candidate: TasteBook, relation: LibraryRelation? = nil) -> TasteVerdict {
        var components: [(value: Double, weight: Double)] = []

        // Tags: weighted mean affinity of the candidate's tags that the profile knows.
        let knownTags = candidate.tags.filter { profile.tagAffinity[$0.key] != nil }
        let totalTagWeight = candidate.tags.reduce(0) { $0 + $1.weight }
        let knownTagWeight = knownTags.reduce(0) { $0 + $1.weight }
        let tagCoverage = totalTagWeight > 0 ? knownTagWeight / totalTagWeight : 0
        if knownTagWeight > 0 {
            let value = knownTags.reduce(0) { $0 + (profile.tagAffinity[$1.key] ?? 0) * $1.weight } / knownTagWeight
            // Thin coverage counts for less.
            components.append((value, Self.tagWeight * (0.4 + 0.6 * tagCoverage)))
        }

        // Neighbors: the most similar library books, weighted by similarity.
        let neighbors = nearestNeighbors(to: candidate, limit: 6)
        if !neighbors.isEmpty {
            let weightSum = neighbors.reduce(0) { $0 + $1.similarity * $1.entry.confidence }
            if weightSum > 0 {
                let value = neighbors.reduce(0) { $0 + $1.entry.signal * $1.similarity * $1.entry.confidence } / weightSum
                let strength = min(1, neighbors.map(\.similarity).max() ?? 0)
                components.append((value, Self.neighborWeight * (0.3 + 0.7 * strength)))
            }
        }

        // Authors: the strongest opinion among the candidate's authors.
        let authorValues = candidate.authors.compactMap { name in
            profile.authorAffinity[TasteProfileBuilder.foldedAuthor(name)].map { (name: name, value: $0) }
        }
        if let strongest = authorValues.map(\.value).max(by: { abs($0) < abs($1) }) {
            components.append((strongest, Self.authorWeight))
        }

        let weightTotal = components.reduce(0) { $0 + $1.weight }
        var raw = weightTotal > 0 ? components.reduce(0) { $0 + $1.value * $1.weight } / weightTotal : 0

        // Series: how the user felt about earlier books in it. Added on top rather than averaged in, because
        // "next in a series I love" (or one I gave up on) predicts more than any tag overlap.
        if let seriesId = candidate.seriesId, let value = profile.seriesAffinity[seriesId] {
            raw += value * Self.seriesBonus
        }

        // Map −1…1 onto 0…100 with a slight stretch, since averages compress toward the middle.
        let stretched = TasteProfileBuilder.clamp(raw * 1.35)
        let score = Int((50 + 50 * stretched).rounded())

        let signalCount = profile.signalBooks.filter { abs($0.signal) >= 0.2 }.count
        let librarySignal = min(1, Double(signalCount) / Double(TasteProfileBuilder.minimumSignalBooks * 3))
        let evidenceStrength = min(1, weightTotal / (Self.tagWeight + Self.neighborWeight))
        let confidence = TasteProfileBuilder.clamp(0.5 * librarySignal + 0.5 * evidenceStrength, 0, 1)

        let loved = neighbors.filter { $0.entry.signal > 0.2 }.prefix(Self.evidenceLimit).map(evidence)
        let warnings = neighbors.filter { $0.entry.signal < -0.2 }.prefix(Self.evidenceLimit).map(evidence)

        let likedTags = knownTags
            .filter { (profile.tagAffinity[$0.key] ?? 0) > 0.15 }
            .sorted { (profile.tagAffinity[$0.key] ?? 0) * $0.weight > (profile.tagAffinity[$1.key] ?? 0) * $1.weight }
            .prefix(4).map(\.name)
        let dislikedTags = knownTags
            .filter { (profile.tagAffinity[$0.key] ?? 0) < -0.15 }
            .sorted { (profile.tagAffinity[$0.key] ?? 0) * $0.weight < (profile.tagAffinity[$1.key] ?? 0) * $1.weight }
            .prefix(4).map(\.name)

        return TasteVerdict(
            bookId: candidate.id,
            title: candidate.title,
            score: score,
            tier: TasteTier(score: score),
            confidence: confidence,
            likedTags: Array(likedTags),
            dislikedTags: Array(dislikedTags),
            lovedEvidence: Array(loved),
            warningEvidence: Array(warnings),
            watchOuts: watchOuts(for: candidate, authorValues: authorValues),
            relation: relation
        )
    }

    // MARK: - Neighbors

    struct Neighbor {
        let entry: SignalBook
        let similarity: Double
    }

    func nearestNeighbors(to candidate: TasteBook, limit: Int) -> [Neighbor] {
        let candidateVector = embeddings[candidate.id]
        let candidateAuthors = Set(candidate.authors.map(TasteProfileBuilder.foldedAuthor))
        let candidateTags = VectorMath.TagWeights(candidate.tags)
        let scored: [Neighbor] = compared.compactMap { known in
            let entry = known.entry
            guard entry.book.id != candidate.id else { return nil }
            let tagSimilarity = candidateTags.cosine(with: known.tags)
            var parts: [(Double, Double)] = []
            if !candidate.tags.isEmpty && !entry.book.tags.isEmpty { parts.append((tagSimilarity, 0.6)) }
            if let candidateVector, let vector = known.vector {
                // Sentence-embedding cosines cluster high; rescale so 0.5 reads as unrelated.
                let cosine = VectorMath.cosine(candidateVector, vector)
                parts.append((TasteProfileBuilder.clamp((cosine - 0.5) * 2, 0, 1), 0.4))
            }
            var similarity = parts.isEmpty ? 0 : parts.reduce(0) { $0 + $1.0 * $1.1 } / parts.reduce(0) { $0 + $1.1 }
            // Same author or same series is a strong link even with sparse tags.
            if !candidateAuthors.isDisjoint(with: known.authors) {
                similarity = max(similarity, 0.6)
            }
            if let seriesId = candidate.seriesId, seriesId == entry.book.seriesId {
                similarity = max(similarity, 0.8)
            }
            return similarity >= 0.2 ? Neighbor(entry: entry, similarity: similarity) : nil
        }
        return Array(scored.sorted { lhs, rhs in
            let left = lhs.similarity * (0.5 + 0.5 * abs(lhs.entry.signal))
            let right = rhs.similarity * (0.5 + 0.5 * abs(rhs.entry.signal))
            return left != right ? left > right : lhs.entry.book.id < rhs.entry.book.id
        }.prefix(limit))
    }

    private func evidence(_ neighbor: Neighbor) -> VerdictEvidence {
        let book = neighbor.entry.book
        let traits = profile.reviewTraits[book.id]
        return VerdictEvidence(
            bookId: book.id,
            title: book.title,
            authors: book.authors,
            coverURL: book.coverURL,
            rating: book.rating,
            statusId: book.statusId,
            similarity: neighbor.similarity,
            liked: traits?.liked ?? [],
            disliked: traits?.disliked ?? []
        )
    }

    // MARK: - Watch-outs

    private func watchOuts(for candidate: TasteBook, authorValues: [(name: String, value: Double)]) -> [String] {
        var notes: [String] = []
        if let pages = candidate.pageCount, pages > TasteProfileBuilder.longBookPages {
            if let rate = profile.length.longBookDNFRate, rate >= 0.3 {
                notes.append("It's \(pages) pages, and you've left \(Int((rate * 100).rounded()))% of long books unfinished.")
            } else if let longest = profile.length.longFinishedPages, pages > Int(Double(longest) * 1.25) {
                notes.append("At \(pages) pages, it's longer than almost anything you've finished.")
            }
        }
        if let worst = authorValues.min(by: { $0.value < $1.value }), worst.value < -0.3 {
            notes.append("You haven't enjoyed \(worst.name) before.")
        }
        let avoided = candidate.tags
            .filter { $0.category == .contentWarning && (profile.tagAffinity[$0.key] ?? 0) < -0.25 }
            .prefix(2).map(\.name)
        if !avoided.isEmpty {
            notes.append("Content you tend to avoid: \(avoided.joined(separator: ", ")).")
        }
        return notes
    }
}
