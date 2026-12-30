import Foundation

/// Similarity math for the taste engine. Pure, so it is tested without NaturalLanguage.
enum VectorMath {
    static func cosine(_ lhs: [Float], _ rhs: [Float]) -> Double {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return 0 }
        var dot: Float = 0, lhsNorm: Float = 0, rhsNorm: Float = 0
        for index in lhs.indices {
            dot += lhs[index] * rhs[index]
            lhsNorm += lhs[index] * lhs[index]
            rhsNorm += rhs[index] * rhs[index]
        }
        guard lhsNorm > 0, rhsNorm > 0 else { return 0 }
        return Double(dot / (lhsNorm.squareRoot() * rhsNorm.squareRoot()))
    }

    /// Cosine similarity of two weighted tag sets.
    static func tagCosine(_ lhs: [BookTag], _ rhs: [BookTag]) -> Double {
        TagWeights(lhs).cosine(with: TagWeights(rhs))
    }

    /// A book's tags, ready for comparing with many others.
    struct TagWeights: Sendable {
        private let weights: [String: Double]
        private let norm: Double

        init(_ tags: [BookTag]) {
            weights = Dictionary(tags.map { ($0.key, $0.weight) }, uniquingKeysWith: max)
            norm = weights.values.reduce(0) { $0 + $1 * $1 }.squareRoot()
        }

        func cosine(with other: TagWeights) -> Double {
            guard norm > 0, other.norm > 0 else { return 0 }
            var dot = 0.0
            for (key, weight) in weights {
                if let match = other.weights[key] { dot += weight * match }
            }
            return dot / (norm * other.norm)
        }
    }
}
