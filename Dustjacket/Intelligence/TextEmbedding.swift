import Foundation
import NaturalLanguage

/// Turns a book description into a vector, for "this reads like books you loved" similarity.
/// A protocol so tests can use a fixed embedder.
protocol TextEmbedding: Sendable {
    func vector(for text: String) -> [Float]?
}

/// Apple's on-device sentence embedding (NaturalLanguage). No network, no quota.
final class SentenceEmbedder: TextEmbedding, @unchecked Sendable {
    /// Descriptions are trimmed to this many characters. Openings carry most of the premise and tone.
    static let maxCharacters = 1_200

    private let lock = NSLock()
    private let embedding: NLEmbedding?

    init(language: NLLanguage = .english) {
        embedding = NLEmbedding.sentenceEmbedding(for: language)
    }

    var isAvailable: Bool { embedding != nil }

    func vector(for text: String) -> [Float]? {
        let trimmed = String(text.prefix(Self.maxCharacters)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // NLEmbedding is not documented as thread-safe.
        return lock.withLock {
            embedding?.vector(for: trimmed).map { $0.map(Float.init) }
        }
    }
}
