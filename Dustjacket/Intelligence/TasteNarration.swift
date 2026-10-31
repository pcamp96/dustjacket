import Foundation
import FoundationModels

// The language side of the taste engine: reading reviews, summarizing taste and explaining verdicts.
// The model never decides a score. It explains the evidence `TasteScorer` produced, and every title it
// cites is checked against that evidence.

// MARK: - Review traits

@MainActor
enum ReviewTraitMiner {
    /// Reviews longer than this are cut. Openings and conclusions carry most of the opinion.
    static let maxReviewCharacters = 2_000
    /// Reviews mined per profile build, newest first. The rest follow on later builds.
    static let maxReviewsPerRun = 60

    static let instructions = """
    You read a reader's own book review and pull out what they liked and disliked about the book, as short \
    phrases in plain words. Use only what the review says. Never invent opinions.
    """

    /// Mines traits for reviewed books that have none yet. Runs on the device (no quota), one review per call.
    static func mineMissing(
        in library: [TasteBook],
        existing: [Int: ReviewTraitsRecord],
        progress: (Int, Int) -> Void = { _, _ in }
    ) async -> [Int: ReviewTraitsRecord] {
        var result = existing
        let pending = library
            .filter { book in
                guard let review = book.trimmedReview, review.count >= 40 else { return false }
                return existing[book.id]?.reviewHash != TasteProfileBuilder.reviewHash(review)
            }
            .sorted { ($0.userBookId ?? 0) > ($1.userBookId ?? 0) }
            .prefix(maxReviewsPerRun)
        guard !pending.isEmpty else { return result }

        var done = 0
        progress(done, pending.count)
        for book in pending {
            if Task.isCancelled { break }
            guard let review = book.trimmedReview else { continue }
            let prompt = """
            Book: \(book.title)\(book.authors.isEmpty ? "" : " by \(book.authors.joined(separator: ", "))")
            Their rating: \(book.rating.map { "\(HalfStarText.format($0)) of 5" } ?? "none")

            Review:
            \(String(review.prefix(maxReviewCharacters)))
            """
            do {
                let (output, _) = try await LanguageModelRouter.run(prefer: .onDevice, allowFallback: false, instructions: instructions) { session, _ in
                    try await session.respond(to: prompt, generating: ReviewTraitsOutput.self).content
                }
                result[book.id] = ReviewTraitsRecord(
                    reviewHash: TasteProfileBuilder.reviewHash(review),
                    liked: output.liked.map(Self.cleanPhrase).filter { !$0.isEmpty },
                    disliked: output.disliked.map(Self.cleanPhrase).filter { !$0.isEmpty }
                )
            } catch AIError.unavailable {
                break
            } catch {
                // One bad review (declined, too long) should not stop the rest.
            }
            done += 1
            progress(done, pending.count)
        }
        return result
    }

    static func cleanPhrase(_ phrase: String) -> String {
        phrase.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters)).prefix(60).lowercased()
    }
}

// MARK: - Taste summary

@MainActor
extension TasteSummaryWriter {
    static let instructions = """
    You describe a reader's taste in books for them, warmly and specifically, based only on the data given.
    """

    static func prompt(for profile: TasteProfile) -> String {
        let loved = profile.topTags(positive: true, limit: 12).map(\.name)
        let avoided = profile.topTags(positive: false, limit: 8).map(\.name)
        let authors = profile.authorAffinity.filter { $0.value > 0.3 }.sorted { $0.value > $1.value }.prefix(6)
            .compactMap { key, _ in profile.signalBooks.flatMap(\.book.authors).first { TasteProfileBuilder.foldedAuthor($0) == key } }
        let favorites = profile.signalBooks.filter { $0.signal >= 0.6 }.sorted { $0.signal > $1.signal }.prefix(10)
            .map { "\($0.book.title)\($0.book.authors.first.map { " (\($0))" } ?? "")" }
        let liked = profile.reviewTraits.values.flatMap(\.liked).prefix(15)
        let disliked = profile.reviewTraits.values.flatMap(\.disliked).prefix(10)
        var lines: [String] = []
        if !loved.isEmpty { lines.append("Tags on books they rate highly: \(loved.joined(separator: ", "))") }
        if !avoided.isEmpty { lines.append("Tags on books they rate low or don't finish: \(avoided.joined(separator: ", "))") }
        if !authors.isEmpty { lines.append("Favorite authors: \(authors.joined(separator: ", "))") }
        if !favorites.isEmpty { lines.append("Some favorites: \(favorites.joined(separator: "; "))") }
        if !liked.isEmpty { lines.append("Things they praise in reviews: \(liked.joined(separator: ", "))") }
        if !disliked.isEmpty { lines.append("Things they complain about in reviews: \(disliked.joined(separator: ", "))") }
        if let rate = profile.length.longBookDNFRate, rate >= 0.3 { lines.append("They often leave long books unfinished.") }
        return lines.joined(separator: "\n")
    }

    /// The summary, written on Private Cloud Compute when available and on the device otherwise.
    static func write(for profile: TasteProfile) async throws -> String {
        let prompt = prompt(for: profile)
        guard !prompt.isEmpty else { throw AIError.failed("Not enough reading history yet.") }
        let (output, _) = try await LanguageModelRouter.run(prefer: .cloud, instructions: instructions) { session, _ in
            try await session.respond(to: prompt, generating: TasteSummaryOutput.self).content
        }
        return output.summary.trimmingCharacters(in: .whitespacesAndNewlines)
    }

}

// MARK: - Verdict explanation


@MainActor
extension VerdictExplainer {
    static let instructions = """
    You help a reader decide whether a book suits them, using their own reading history. A scoring system \
    has already made the call; explain it in plain, friendly words. Cite only books listed in the prompt, \
    exactly as written. Never invent books, ratings or facts about the book beyond what is given.
    """

    /// Description characters sent. Keeps the on-device fallback inside its context window.
    static let maxDescriptionCharacters = 700

    static func prompt(verdict: TasteVerdict, candidate: TasteBook, profile: TasteProfile) -> String {
        var lines: [String] = []
        lines.append("BOOK: \(candidate.title)\(candidate.authors.isEmpty ? "" : " by \(candidate.authors.joined(separator: ", "))")")
        if let pages = candidate.pageCount { lines.append("Length: \(pages) pages") }
        let tags = candidate.tags.prefix(10).map(\.name)
        if !tags.isEmpty { lines.append("Tags: \(tags.joined(separator: ", "))") }
        if let description = candidate.description {
            lines.append("About: \(String(description.prefix(maxDescriptionCharacters)))")
        }
        lines.append("")
        lines.append("VERDICT: \(verdict.tier.title) (\(verdict.score)/100)")
        if !verdict.likedTags.isEmpty { lines.append("Matches what they like: \(verdict.likedTags.joined(separator: ", "))") }
        if !verdict.dislikedTags.isEmpty { lines.append("Matches what they avoid: \(verdict.dislikedTags.joined(separator: ", "))") }
        if let summary = profile.summary { lines.append("Their taste: \(summary)") }
        lines.append("")
        lines.append("LOVED (similar books they liked):")
        lines.append(contentsOf: verdict.lovedEvidence.map(evidenceLine))
        if verdict.lovedEvidence.isEmpty { lines.append("- none") }
        lines.append("DISLIKED (similar books they disliked or didn't finish):")
        lines.append(contentsOf: verdict.warningEvidence.map(evidenceLine))
        if verdict.warningEvidence.isEmpty { lines.append("- none") }
        if !verdict.watchOuts.isEmpty {
            lines.append("WATCH-OUTS: \(verdict.watchOuts.joined(separator: " "))")
        }
        return lines.joined(separator: "\n")
    }

    private static func evidenceLine(_ evidence: VerdictEvidence) -> String {
        var line = "- \(evidence.title) (\(evidence.relationText))"
        if !evidence.liked.isEmpty { line += "; liked: \(evidence.liked.prefix(3).joined(separator: ", "))" }
        if !evidence.disliked.isEmpty { line += "; disliked: \(evidence.disliked.prefix(3).joined(separator: ", "))" }
        return line
    }

    static func explain(verdict: TasteVerdict, candidate: TasteBook, profile: TasteProfile) async throws -> VerdictExplanation {
        let prompt = prompt(verdict: verdict, candidate: candidate, profile: profile)
        let (output, engine) = try await LanguageModelRouter.run(prefer: .cloud, instructions: instructions) { session, _ in
            try await session.respond(to: prompt, generating: VerdictExplanationOutput.self).content
        }
        let allowed = verdict.lovedEvidence.map(\.title)
        return VerdictExplanation(
            reasoning: output.reasoning.trimmingCharacters(in: .whitespacesAndNewlines),
            lovedComparisons: validatedTitles(output.lovedComparisons, allowed: allowed),
            watchOuts: output.watchOuts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty },
            engine: engine
        )
    }


}
