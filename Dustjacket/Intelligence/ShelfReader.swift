import CoreGraphics
import Foundation
import FoundationModels
import UIKit
import Vision

// MARK: - Photo preparation

enum ShelfImagePreparation {
    /// Long edge sent to the model in one request. Larger images cost more tokens and time (WWDC26 session
    /// 241). Maximum detail sends tiles of this size cut from the full-resolution photo instead of shrinking it.
    static let modelMaxDimension: CGFloat = ShelfTiling.maxTilePixels
    /// The photo is kept at up to this size (48 MP is 8064 px), so tiles come from the original pixels.
    static let fullResolutionLimit: CGFloat = 8_192
    /// Long edge of the copy shown on screen with the highlights.
    static let displayMaxDimension: CGFloat = 2_400

    /// The photo upright (camera photos carry an orientation flag) and no larger than `maxDimension`.
    /// Every later step (OCR boxes, model reading, overlay) uses this one image, so coordinates agree.
    static func upright(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let scale = min(1, maxDimension / max(size.width, size.height))
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        if image.imageOrientation == .up, scale == 1 { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        // 8 bits per channel. The automatic range can pick 16-bit float for wide-color HEIC photos, which
        // doubles the memory of a 48 MP copy for no gain in reading text.
        format.preferredRange = .standard
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    /// The image resized so its long edge is `longEdge`, larger or smaller.
    static func scaled(_ image: CGImage, longEdge: CGFloat) -> CGImage? {
        let scale = longEdge / CGFloat(max(image.width, image.height))
        guard abs(scale - 1) > 0.01 else { return image }
        let width = Int((CGFloat(image.width) * scale).rounded()), height = Int((CGFloat(image.height) * scale).rounded())
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// The image turned 90°, clockwise or counterclockwise. Used for OCR of vertical spine text.
    static func rotated(_ image: CGImage, clockwise: Bool) -> CGImage? {
        let width = image.width, height = image.height
        guard let context = CGContext(
            data: nil,
            width: height,
            height: width,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        if clockwise {
            context.translateBy(x: 0, y: CGFloat(width))
            context.rotate(by: -.pi / 2)
        } else {
            context.translateBy(x: CGFloat(height), y: 0)
            context.rotate(by: .pi / 2)
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }
}

// MARK: - OCR (Vision)

/// Finds text on a shelf photo with Vision. The photo is read in overlapping squares, each turned so the spines
/// lie flat: read whole, Vision finds only the largest titles (on eight real shelf photos, 24 to 77 lines instead
/// of 245 to 340). Used to show the first finds, find the shelves, place highlight boxes, and read the shelf
/// without an image-capable model.
enum SpineTextRecognizer {
    static let minimumConfidence: Float = 0.3
    /// Long edge the photo is read at. Smaller photos are enlarged to it, which also finds more small text.
    static let readingEdge: CGFloat = 4_096
    static let squareEdge: CGFloat = 1_024
    /// Squares read at once. Each holds a few megabytes of pixels.
    static let concurrentSquares = 4

    private enum Turn: Sendable { case clockwise, counterclockwise }

    static func recognize(_ image: CGImage) async -> [RecognizedTextBox] {
        await recognize(image, longEdge: readingEdge, turns: [.clockwise, .counterclockwise])
    }

    /// A quick look at a photo of several shelves, to tell them apart. Misses most small titles.
    static func skim(_ image: CGImage) async -> [RecognizedTextBox] {
        await recognize(image, longEdge: readingEdge / 2, turns: [.clockwise])
    }

    private static func recognize(_ image: CGImage, longEdge: CGFloat, turns: [Turn]) async -> [RecognizedTextBox] {
        guard let scaled = ShelfImagePreparation.scaled(image, longEdge: longEdge) else { return [] }
        let size = CGSize(width: scaled.width, height: scaled.height)
        var squares: [(CGRect, Turn)] = []
        for turn in turns {
            for y in ShelfTiling.spans(length: size.height, tile: squareEdge, overlap: squareEdge * 0.3) {
                for x in ShelfTiling.spans(length: size.width, tile: squareEdge, overlap: squareEdge * 0.12) {
                    let rect = CGRect(x: x.lowerBound, y: y.lowerBound, width: x.upperBound - x.lowerBound, height: y.upperBound - y.lowerBound)
                    squares.append((rect.integral.intersection(CGRect(origin: .zero, size: size)), turn))
                }
            }
        }

        let work = squares
        let lines = await withTaskGroup(of: [RecognizedTextBox].self) { group in
            var next = 0
            while next < min(concurrentSquares, work.count) {
                let (rect, turn) = work[next]
                next += 1
                group.addTask { await read(rect, turned: turn, of: scaled) }
            }
            var found: [RecognizedTextBox] = []
            for await lines in group {
                found += lines
                guard next < work.count, !Task.isCancelled else { continue }
                let (rect, turn) = work[next]
                next += 1
                group.addTask { await read(rect, turned: turn, of: scaled) }
            }
            return found
        }
        return SpineText.deduplicated(lines)
    }

    private static func read(_ rect: CGRect, turned turn: Turn, of image: CGImage) async -> [RecognizedTextBox] {
        guard let square = image.cropping(to: rect),
              let turned = ShelfImagePreparation.rotated(square, clockwise: turn == .clockwise) else { return [] }
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        guard let observations = try? await request.perform(on: turned) else { return [] }
        let width = CGFloat(image.width), height = CGFloat(image.height)

        /// A point in the turned square (Vision's bottom-left origin), on the photo (top-left origin, normalized).
        func place(_ point: NormalizedPoint) -> CGPoint {
            let x = point.x, y = 1 - point.y
            let inSquare: CGPoint
            switch turn {
            case .clockwise: inSquare = CGPoint(x: y, y: 1 - x)
            case .counterclockwise: inSquare = CGPoint(x: 1 - y, y: x)
            }
            return CGPoint(x: (rect.minX + inSquare.x * rect.width) / width, y: (rect.minY + inSquare.y * rect.height) / height)
        }

        return observations.compactMap { observation in
            guard let candidate = observation.topCandidates(1).first, candidate.confidence >= minimumConfidence else { return nil }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 2 else { return nil }
            let corners = [observation.topLeft, observation.topRight, observation.bottomRight, observation.bottomLeft].map(place)
            let xs = corners.map(\.x), ys = corners.map(\.y)
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return nil }
            // In widths of the photo, so leaning spines keep their angle.
            let even = corners.map { CGPoint(x: $0.x, y: $0.y * height / width) }
            func middle(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2) }
            return RecognizedTextBox(
                text: text,
                box: CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY),
                line: TextLine(
                    start: middle(even[0], even[3]),
                    end: middle(even[1], even[2]),
                    thickness: hypot(even[0].x - even[3].x, even[0].y - even[3].y)
                ),
                confidence: Double(candidate.confidence)
            )
        }
    }
}

// MARK: - Model reading (image input)

enum ShelfReader {
    static let instructions = """
    You read bookshelves in photos. List every book whose title you can read, exactly as printed. \
    Report each book's shelf (top shelf is 1) and its place on that shelf (leftmost is 1). Do not guess \
    titles you cannot see, and do not list the same book twice.
    """

    /// A shelf reading: the books, any section labels, and the model that read it.
    struct Reading {
        var guesses: [SpineGuess]
        var sectionLabels: [String]
        var engine: AIEngine
    }

    /// Reads the shelf with Private Cloud Compute, falling back to the on-device model (both take images on
    /// iOS 27). Throws when neither can run, so the caller can use the OCR fallback.
    /// - Parameter tasteHint: a few lines on the reader's taste, so the model can mark each book's likely
    ///   interest. Only orders the Hardcover searches; nil marks every book unknown.
    /// - Parameter scope: what the image shows. A section is one tile of a larger photo.
    /// - Parameter allowFallback: whether the on-device model may stand in when the cloud request fails.
    @available(iOS 27, *)
    @MainActor
    static func read(_ image: UIImage, tasteHint: String?, lookFor: [String] = [], scope: Scope = .wholePhoto, allowFallback: Bool = true) async throws -> Reading {
        var parts: [String] = []
        if scope != .wholePhoto {
            parts.append(
                (scope == .oneShelf
                    ? "This image is one section of a larger shelf photo, showing one shelf. List its books from left to right. "
                    : "This image is one section of a larger shelf photo. Count shelves and places within this section only. ")
                    + "Skip books cut off at the left or right edge unless their title is readable, and ignore books cut off "
                    + "at the top or bottom edge, which belong to the shelf above or below."
            )
        }
        if let tasteHint { parts.append("READER TASTE:\n\(tasteHint)") }
        if !lookFor.isEmpty {
            parts.append("LOOK FOR (series, brands and authors the reader collects):\n" + lookFor.map { "- \($0)" }.joined(separator: "\n"))
        }
        parts.append(tasteHint == nil
            ? "List the books on these shelves. Mark every book's interest as medium."
            : "List the books on these shelves.")
        let request = parts.joined(separator: "\n\n")
        let (output, engine) = try await LanguageModelRouter.run(prefer: .cloud, allowFallback: allowFallback, instructions: instructions) { session, engine in
            // The on-device model's context is small; send it a smaller image.
            let sized = engine == .cloud ? image : ShelfImagePreparation.upright(image, maxDimension: 1_024)
            if scope == .oneShelf {
                return ShelfReadingOutput(section: try await session.respond(generating: SectionReadingOutput.self) {
                    request
                    Attachment(sized)
                }.content)
            }
            return try await session.respond(generating: ShelfReadingOutput.self) {
                request
                Attachment(sized)
            }.content
        }
        var guesses = output.books
            .map(SpineGuess.init(output:))
            .filter { !$0.title.isEmpty }
        if tasteHint == nil {
            for index in guesses.indices { guesses[index].interest = .unknown }
        }
        let labels = output.sectionLabels.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var uniqueLabels: [String] = []
        for label in labels where !uniqueLabels.contains(where: { $0.caseInsensitiveCompare(label) == .orderedSame }) {
            uniqueLabels.append(label)
        }
        return Reading(guesses: deduplicated(guesses), sectionLabels: uniqueLabels, engine: engine)
    }

    /// What an image sent to the model shows.
    enum Scope: Sendable {
        case wholePhoto
        /// A tile that may hold several shelves.
        case section
        /// A tile of one shelf.
        case oneShelf
    }

    /// Tile requests in flight at once: each mostly waits on the server, so this cuts the wall time.
    static let maxConcurrentTiles = 3

    /// One tile of the photo, at native resolution. Tiles are at most `maxTilePixels`, so this only shrinks when
    /// the tile cap made them larger.
    static func image(of tile: ShelfTile, in photo: CGImage) -> UIImage? {
        let size = CGSize(width: photo.width, height: photo.height)
        guard let cropped = photo.cropping(to: tile.pixelRect(in: size)) else { return nil }
        return ShelfImagePreparation.upright(UIImage(cgImage: cropped), maxDimension: ShelfTiling.maxTilePixels)
    }

    /// The reader's taste in a few lines, for the interest hint. Short, to leave the context for the books.
    static func tasteHint(from profile: TasteProfile?) -> String? {
        guard let profile, profile.hasUsefulSignal else { return nil }
        var lines: [String] = []
        if let summary = profile.summary { lines.append(summary) }
        let loved = profile.topTags(positive: true, limit: 10).map(\.name)
        let avoided = profile.topTags(positive: false, limit: 6).map(\.name)
        if !loved.isEmpty { lines.append("Likes: \(loved.joined(separator: ", "))") }
        if !avoided.isEmpty { lines.append("Avoids: \(avoided.joined(separator: ", "))") }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The model sometimes lists a cover-out book twice (title and series). Keep the first reading.
    static func deduplicated(_ guesses: [SpineGuess]) -> [SpineGuess] {
        var kept: [SpineGuess] = []
        for guess in guesses {
            let duplicate = kept.contains {
                $0.shelfRow == guess.shelfRow && abs($0.position - guess.position) <= 1
                    && TitleMatching.titleSimilarity($0.title, guess.title) > 0.9
            }
            if !duplicate { kept.append(guess) }
        }
        return kept
    }
}
