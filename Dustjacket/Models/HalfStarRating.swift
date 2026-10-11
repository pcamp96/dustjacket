import Foundation

/// Half-star ratings. Hardcover stores ratings from 0.5 to 5.0 in steps of 0.5.
enum HalfStarRating {
    static let maximum = 5.0
    static let step = 0.5

    /// Clamps to 0...5 and rounds to the nearest half star. A nil value means no rating yet.
    static func snapped(_ value: Double?) -> Double {
        guard let value, value.isFinite else { return 0 }
        let clamped = min(max(value, 0), maximum)
        return (clamped / step).rounded() * step
    }

    /// The rating for a tap on the left (`isHalf` true) or right half of star `star` (1...5).
    static func rating(forStar star: Int, isHalf: Bool) -> Double {
        let full = Double(min(max(star, 1), Int(maximum)))
        return isHalf ? full - step : full
    }

    /// The rating one accessibility increment or decrement away from `value`.
    static func adjusted(_ value: Double?, by direction: Int) -> Double {
        snapped(snapped(value) + Double(direction) * step)
    }

    /// Text for VoiceOver, such as "3.5 of 5 stars".
    static func accessibilityText(_ value: Double?) -> String {
        let rounded = snapped(value)
        if rounded == 0 { return "No rating" }
        let number = rounded.truncatingRemainder(dividingBy: 1) == 0
            ? String(Int(rounded))
            : String(rounded)
        return "\(number) of 5 stars"
    }
}
