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
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        let left = Dictionary(lhs.map { ($0.key, $0.weight) }, uniquingKeysWith: max)
        let right = Dictionary(rhs.map { ($0.key, $0.weight) }, uniquingKeysWith: max)
        var dot = 0.0
        for (key, weight) in left {
            if let other = right[key] { dot += weight * other }
        }
        let leftNorm = left.values.reduce(0) { $0 + $1 * $1 }.squareRoot()
        let rightNorm = right.values.reduce(0) { $0 + $1 * $1 }.squareRoot()
        guard leftNorm > 0, rightNorm > 0 else { return 0 }
        return dot / (leftNorm * rightNorm)
    }
}
