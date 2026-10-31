import Foundation

/// Builds a `TasteProfile` from library books. Pure and deterministic, so it is unit-tested with fixture
/// libraries. The AI layer only adds review traits and the prose summary on top.
enum TasteProfileBuilder {
    /// Below this many books with a clear signal, verdicts are marked low confidence.
    static let minimumSignalBooks = 8
    /// Pulls rarely seen tags toward zero. A tag on one loved book should not outweigh one on ten.
    static let tagSmoothing = 1.5
    static let authorSmoothing = 1.0
    static let longBookPages = 500

    static func build(
        library: [TasteBook],
        previousTraits: [Int: ReviewTraitsRecord] = [:],
        userId: Int? = nil,
        now: Date = .now
    ) -> TasteProfile {
        let ratings = library.compactMap(\.rating).filter { $0 > 0 }
        let meanRating = ratings.isEmpty ? 3.5 : ratings.reduce(0, +) / Double(ratings.count)
        let spread = standardDeviation(ratings, mean: meanRating)

        let signalBooks: [SignalBook] = library.compactMap { book in
            guard let (signal, confidence) = signal(for: book, meanRating: meanRating, spread: spread) else { return nil }
            return SignalBook(book: book, signal: signal, confidence: confidence)
        }

        // Tag affinity: a confidence- and strength-weighted mean of signals, shrunk toward 0 for rare tags.
        var tagSums: [String: (weighted: Double, weight: Double)] = [:]
        var tagNames: [String: String] = [:]
        for entry in signalBooks {
            for tag in entry.book.tags {
                let weight = entry.confidence * tag.weight
                let current = tagSums[tag.key] ?? (0, 0)
                tagSums[tag.key] = (current.weighted + entry.signal * weight, current.weight + weight)
                if tagNames[tag.key] == nil { tagNames[tag.key] = tag.name }
            }
        }
        let tagAffinity = tagSums.compactMapValues { sums -> Double? in
            guard sums.weight > 0.3 else { return nil }
            return clamp(sums.weighted / (sums.weight + tagSmoothing))
        }

        var authorSums: [String: (weighted: Double, weight: Double)] = [:]
        for entry in signalBooks {
            for author in entry.book.authors {
                let key = foldedAuthor(author)
                let current = authorSums[key] ?? (0, 0)
                authorSums[key] = (current.weighted + entry.signal * entry.confidence, current.weight + entry.confidence)
            }
        }
        let authorAffinity = authorSums.mapValues { clamp($0.weighted / ($0.weight + authorSmoothing)) }

        var seriesSums: [Int: (weighted: Double, weight: Double)] = [:]
        for entry in signalBooks {
            guard let seriesId = entry.book.seriesId else { continue }
            let current = seriesSums[seriesId] ?? (0, 0)
            seriesSums[seriesId] = (current.weighted + entry.signal * entry.confidence, current.weight + entry.confidence)
        }
        let seriesAffinity = seriesSums.mapValues { clamp($0.weighted / ($0.weight + 0.5)) }

        // Keep traits only for reviews that still exist and have not changed.
        var traits: [Int: ReviewTraitsRecord] = [:]
        for book in library {
            guard let review = book.trimmedReview, let record = previousTraits[book.id],
                  record.reviewHash == reviewHash(review) else { continue }
            traits[book.id] = record
        }

        return TasteProfile(
            builtAt: now,
            userId: userId,
            meanRating: meanRating,
            tagAffinity: tagAffinity,
            tagNames: tagNames.filter { tagAffinity[$0.key] != nil },
            authorAffinity: authorAffinity,
            seriesAffinity: seriesAffinity,
            signalBooks: signalBooks,
            reviewTraits: traits,
            length: lengthPreference(signalBooks)
        )
    }

    // MARK: - Signals

    /// A library book's signal (−1…1) and confidence (0…1), or nil when it says nothing about taste.
    static func signal(for book: TasteBook, meanRating: Double, spread: Double) -> (Double, Double)? {
        let ratingSignal: Double? = book.rating.flatMap { rating in
            guard rating > 0 else { return nil }
            var value = (rating - meanRating) / max(spread, 0.75)
            // Absolute anchors, so a 5★ is always a love and a 1.5★ always a dislike.
            if rating >= 4.5 { value = max(value, 0.7) }
            if rating <= 2 { value = min(value, -0.6) }
            return clamp(value)
        }

        switch book.status {
        case .didNotFinish:
            return (min(-0.6, ratingSignal ?? -0.8), 1.0)
        case .ignored:
            return (-0.5, 0.6)
        case .read:
            if let ratingSignal { return (ratingSignal, 1.0) }
            return (0.25, 0.5)
        case .currentlyReading:
            return (ratingSignal ?? 0.15, ratingSignal == nil ? 0.3 : 0.8)
        case .paused:
            return (ratingSignal ?? -0.1, 0.3)
        case .wantToRead:
            return (0.2, 0.25)
        case nil:
            if let ratingSignal { return (ratingSignal, 0.9) }
            return nil
        }
    }

    // MARK: - Length

    static func lengthPreference(_ books: [SignalBook]) -> LengthPreference {
        let liked = books.filter { $0.signal > 0.2 }.compactMap(\.book.pageCount).filter { $0 > 0 }.sorted()
        let finished = books.filter { $0.book.status == .read }.compactMap(\.book.pageCount).filter { $0 > 0 }.sorted()
        let long = books.filter { ($0.book.pageCount ?? 0) > longBookPages }
        let longRelevant = long.filter { $0.book.status == .read || $0.book.status == .didNotFinish }
        let dnfRate: Double? = longRelevant.count >= 3
            ? Double(longRelevant.filter { $0.book.status == .didNotFinish }.count) / Double(longRelevant.count)
            : nil
        return LengthPreference(
            medianLikedPages: liked.count >= 3 ? liked[liked.count / 2] : nil,
            longFinishedPages: finished.count >= 5 ? finished[Int(Double(finished.count - 1) * 0.9)] : nil,
            longBookDNFRate: dnfRate
        )
    }

    // MARK: - Helpers

    static func foldedAuthor(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// A stable hash of review text (FNV-1a), so cached traits survive relaunches. `hashValue` is seeded per
    /// process and cannot be stored.
    static func reviewHash(_ text: String) -> Int {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return Int(truncatingIfNeeded: hash)
    }

    static func clamp(_ value: Double, _ low: Double = -1, _ high: Double = 1) -> Double {
        min(max(value, low), high)
    }

    private static func standardDeviation(_ values: [Double], mean: Double) -> Double {
        guard values.count > 1 else { return 1 }
        let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count - 1)
        return variance.squareRoot()
    }
}
