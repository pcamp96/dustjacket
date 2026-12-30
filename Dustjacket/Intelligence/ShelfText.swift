#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation

/// The middle of a line of text, from its first letter to its last. In units of the photo's width on both axes,
/// so angles and distances are true whatever the photo's shape.
struct TextLine: Codable, Equatable, Sendable {
    var start: CGPoint
    var end: CGPoint
    var thickness: CGFloat

    var length: CGFloat { hypot(end.x - start.x, end.y - start.y) }
    var middle: CGPoint { CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2) }
    /// Runs up or down the photo, like the text on a spine.
    var isUpright: Bool { abs(end.y - start.y) > abs(end.x - start.x) }

    /// How far `point` is from this line's axis, and how far along the axis it sits (0 at the start).
    func offset(of point: CGPoint) -> (across: CGFloat, along: CGFloat) {
        let length = max(self.length, 0.0001)
        let ux = (end.x - start.x) / length, uy = (end.y - start.y) / length
        let dx = point.x - start.x, dy = point.y - start.y
        return (abs(dx * uy - dy * ux), dx * ux + dy * uy)
    }

    /// The share of the shorter line that the two lines run side by side for.
    func overlap(with other: TextLine) -> CGFloat {
        let a = offset(of: other.start).along, b = offset(of: other.end).along
        let shared = min(length, max(a, b)) - max(0, min(a, b))
        return max(0, shared) / max(min(length, other.length), 0.0001)
    }

    /// Both lines sit on one axis, within `tolerance` of the thicker line's height.
    func isInLine(with other: TextLine, tolerance: CGFloat) -> Bool {
        let longer = length >= other.length ? self : other
        let shorter = length >= other.length ? other : self
        let limit = max(thickness, other.thickness) * tolerance
        return longer.offset(of: shorter.middle).across < limit
            && longer.offset(of: shorter.start).across < limit * 1.6
            && longer.offset(of: shorter.end).across < limit * 1.6
    }
}

/// Turns the lines text recognition finds on a shelf photo into spines, without a model.
enum SpineText {
    /// Each printed line once. The photo is read in overlapping squares and turned both ways, so most lines
    /// come back more than once, some cut short and some as nonsense read upside down.
    static func deduplicated(_ boxes: [RecognizedTextBox]) -> [RecognizedTextBox] {
        var kept: [RecognizedTextBox] = []
        let ranked = boxes.sorted { lhs, rhs in
            let left = lhs.confidence * Double(lhs.text.count), right = rhs.confidence * Double(rhs.text.count)
            return left != right ? left > right : lhs.text < rhs.text
        }
        for box in ranked {
            let repeated = kept.contains { other in
                guard other.box.intersects(box.box) else { return false }
                if let line = box.line, let otherLine = other.line {
                    return otherLine.isInLine(with: line, tolerance: 0.5) && otherLine.overlap(with: line) > 0.4
                }
                let overlap = other.box.intersection(box.box)
                let smaller = min(other.box.width * other.box.height, box.box.width * box.box.height)
                return smaller > 0 && (overlap.width * overlap.height) / smaller > 0.6
                    && TitleMatching.titleSimilarity(box.text, other.text) > 0.6
            }
            if !repeated { kept.append(box) }
        }
        return kept
    }

    /// One guess per spine, top shelf first and left to right. `row` is the shelf's number in `bands`.
    static func spines(from boxes: [RecognizedTextBox], bands: [ClosedRange<CGFloat>]?) -> [SpineGuess] {
        let bands = bands ?? [0...1]
        var result: [SpineGuess] = []
        for (index, band) in bands.enumerated() {
            let onShelf = boxes.filter { box in
                guard let line = box.line, line.isUpright, isReadable(box.text) else { return false }
                return box.box.midY >= band.lowerBound && (box.box.midY < band.upperBound || band.upperBound >= 1)
            }
            var groups: [[RecognizedTextBox]] = []
            for box in onShelf.sorted(by: { ($0.line?.length ?? 0) > ($1.line?.length ?? 0) }) {
                let home = groups.firstIndex { group in
                    group.count < 4 && group.allSatisfy { other in
                        guard let line = other.line, let mine = box.line else { return false }
                        return line.isInLine(with: mine, tolerance: 0.7) && line.overlap(with: mine) < 0.25
                    }
                }
                if let home { groups[home].append(box) } else { groups.append([box]) }
            }
            let spines = groups
                .map { group in (group: group, box: group.dropFirst().reduce(group[0].box) { $0.union($1.box) }) }
                .sorted { $0.box.midX < $1.box.midX }
            for (position, spine) in spines.enumerated() {
                let lines = spine.group.sorted { $0.text.count > $1.text.count }.map(\.text)
                let author = lines.dropFirst().first(where: OCRShelfGrouper.looksLikeName)
                result.append(SpineGuess(
                    title: lines[0],
                    author: author,
                    shelfRow: index + 1,
                    position: position + 1,
                    confidence: .low,
                    box: spine.box,
                    spineText: lines.joined(separator: "\n"),
                    legibility: spine.group.reduce(0) { $0 + $1.confidence * Double($1.text.filter(\.isLetter).count) }
                ))
            }
        }
        return result
    }

    /// Text that could be a title or a name: at least four letters, mostly letters, and vowels where words have
    /// them. Drops stickers, prices and text read upside down.
    static func isReadable(_ text: String) -> Bool {
        let letters = text.filter(\.isLetter)
        guard letters.count >= 4, Double(letters.count) >= Double(text.filter { !$0.isWhitespace }.count) * 0.7 else { return false }
        let vowels = letters.lowercased().folding(options: .diacriticInsensitive, locale: nil).filter { "aeiouy".contains($0) }.count
        return Double(vowels) >= Double(letters.count) * 0.2 && Double(vowels) <= Double(letters.count) * 0.75
    }
}
