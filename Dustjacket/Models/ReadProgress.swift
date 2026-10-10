import Foundation

/// Converts percentage progress into the units Hardcover stores (pages or audio seconds).
enum ReadProgress {
    static func clampedPercent(_ percent: Double) -> Double {
        min(max(percent, 0), 100)
    }

    /// Pages read for a percentage of a book with `totalPages` pages.
    static func pages(forPercent percent: Double, totalPages: Int) -> Int {
        guard totalPages > 0 else { return 0 }
        return Int((Double(totalPages) * clampedPercent(percent) / 100).rounded())
    }

    /// Seconds listened for a percentage of an audiobook lasting `totalSeconds`.
    static func seconds(forPercent percent: Double, totalSeconds: Int) -> Int {
        guard totalSeconds > 0 else { return 0 }
        return Int((Double(totalSeconds) * clampedPercent(percent) / 100).rounded())
    }

    /// Percentage complete for `pages` read out of `totalPages`.
    static func percent(pages: Int, totalPages: Int) -> Double? {
        guard totalPages > 0 else { return nil }
        return min(max(Double(pages) / Double(totalPages) * 100, 0), 100)
    }
}
