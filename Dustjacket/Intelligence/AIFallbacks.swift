import Foundation

// The parts of the AI layer that don't need FoundationModels: engine and error types, and the wording used
// when no model is available. Pure, so they are unit-tested on any platform.

/// Which Apple Foundation Model ran a request.
enum AIEngine: String, Sendable {
    /// `PrivateCloudComputeLanguageModel` (iOS 27): 32K context, image input, per-user daily quota.
    case cloud
    /// `SystemLanguageModel` on the device: small context, no quota, works offline.
    case onDevice
}

enum AIError: LocalizedError, Equatable {
    case unavailable(String)
    case quotaReached
    case contextTooLarge
    case declined
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let reason): return reason
        case .quotaReached: return "You've reached today's Apple Intelligence limit. It resets tomorrow."
        case .contextTooLarge: return "That was too much for the model to read at once."
        case .declined: return "Apple Intelligence declined this request."
        case .failed(let message): return message
        }
    }

    /// Worth retrying on the other engine.
    var allowsFallback: Bool {
        switch self {
        case .quotaReached, .unavailable, .contextTooLarge, .failed: return true
        case .declined: return false
        }
    }
}

/// The prose for a "Would I like this?" verdict.
struct VerdictExplanation: Equatable, Sendable {
    var reasoning: String
    var lovedComparisons: [String]
    var watchOuts: [String]
    /// Nil when written in code without a model.
    var engine: AIEngine?
}

/// Explains a verdict in prose. The model-backed `explain` lives in TasteNarration.swift.
enum VerdictExplainer {
    /// Keeps only titles that are in the evidence, returned in the evidence's spelling.
    static func validatedTitles(_ cited: [String], allowed: [String]) -> [String] {
        var result: [String] = []
        for title in cited {
            let match = allowed
                .map { ($0, TitleMatching.titleSimilarity(title, $0)) }
                .filter { $0.1 >= 0.85 }
                .max { $0.1 < $1.1 }?.0
            if let match, !result.contains(match) { result.append(match) }
        }
        return result
    }

    /// The explanation written in code, for devices without Apple Intelligence or when the model fails.
    static func fallback(for verdict: TasteVerdict) -> VerdictExplanation {
        var sentences: [String] = []
        if !verdict.likedTags.isEmpty {
            sentences.append("It leans \(ListText.join(verdict.likedTags.map { $0.lowercased() })), which you usually enjoy.")
        }
        if let top = verdict.lovedEvidence.first {
            sentences.append("It's closest to \(top.title), which you \(top.relationText).")
        }
        if !verdict.dislikedTags.isEmpty {
            sentences.append("It's also \(ListText.join(verdict.dislikedTags.map { $0.lowercased() })), which you tend to avoid.")
        } else if let warning = verdict.warningEvidence.first {
            sentences.append("It has things in common with \(warning.title), which you \(warning.relationText).")
        }
        if sentences.isEmpty {
            sentences.append("There isn't much in your library to compare it with yet, so this is a rough guess.")
        }
        return VerdictExplanation(
            reasoning: sentences.joined(separator: " "),
            lovedComparisons: verdict.lovedEvidence.map(\.title),
            watchOuts: verdict.watchOuts,
            engine: nil
        )
    }
}

/// Writes the taste summary. The model-backed `write` lives in TasteNarration.swift.
enum TasteSummaryWriter {
    /// A plain summary built in code, for devices without Apple Intelligence.
    static func fallback(for profile: TasteProfile) -> String? {
        let loved = profile.topTags(positive: true, limit: 4).map(\.name)
        let avoided = profile.topTags(positive: false, limit: 3).map(\.name)
        guard !loved.isEmpty || !avoided.isEmpty else { return nil }
        var parts: [String] = []
        if !loved.isEmpty { parts.append("You gravitate to \(ListText.join(loved.map { $0.lowercased() })).") }
        if !avoided.isEmpty { parts.append("You tend to bounce off \(ListText.join(avoided.map { $0.lowercased() })).") }
        return parts.joined(separator: " ")
    }
}

enum ListText {
    /// "a", "a and b", "a, b and c".
    static func join(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        default: return items.dropLast().joined(separator: ", ") + " and " + items.last!
        }
    }
}
