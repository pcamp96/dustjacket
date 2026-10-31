import CoreGraphics
import Foundation
import FoundationModels
import UIKit
import Vision

// MARK: - Photo preparation

enum ShelfImagePreparation {
    /// Long edge sent to the model. Larger images cost more tokens and time (WWDC26 session 241); spine text
    /// needs detail, so this stays high. Tune in the spike.
    static let modelMaxDimension: CGFloat = 2_048
    /// Long edge for OCR. Vision copes with large images and small spine text needs the pixels.
    static let ocrMaxDimension: CGFloat = 3_000

    /// The photo upright (camera photos carry an orientation flag) and no larger than `maxDimension`.
    /// Every later step (OCR boxes, model reading, overlay) uses this one image, so coordinates agree.
    static func upright(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let scale = min(1, maxDimension / max(size.width, size.height))
        let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        if image.imageOrientation == .up, scale == 1 { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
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

/// Finds text on a shelf photo with Vision, in three passes: as shot, and turned each way for spines.
/// Used to place highlight boxes on the photo, and as the fallback reader without image-capable models.
enum SpineTextRecognizer {
    static let minimumConfidence: Float = 0.35

    static func recognize(_ image: CGImage) async -> [RecognizedTextBox] {
        // Sequential: the passes share one image, and Vision already uses several cores per pass.
        var all = await pass(image, mapBack: { $0 })
        all += await pass(ShelfImagePreparation.rotated(image, clockwise: true), mapBack: NormalizedRotation.fromClockwise)
        all += await pass(ShelfImagePreparation.rotated(image, clockwise: false), mapBack: NormalizedRotation.fromCounterclockwise)
        return deduplicated(all)
    }

    private static func pass(_ image: CGImage?, mapBack: (CGRect) -> CGRect) async -> [RecognizedTextBox] {
        guard let image else { return [] }
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        guard let observations = try? await request.perform(on: image) else { return [] }
        return observations.compactMap { observation in
            guard let candidate = observation.topCandidates(1).first,
                  candidate.confidence >= minimumConfidence else { return nil }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 2 else { return nil }
            let rect = NormalizedRotation.flipToTopLeft(observation.boundingBox.cgRect)
            return RecognizedTextBox(text: text, box: mapBack(rect))
        }
    }

    /// The same words found in two passes (a cover read upright and sideways) are kept once, the longer reading.
    static func deduplicated(_ boxes: [RecognizedTextBox]) -> [RecognizedTextBox] {
        var kept: [RecognizedTextBox] = []
        for box in boxes.sorted(by: { $0.text.count > $1.text.count }) {
            let duplicate = kept.contains { other in
                let overlap = other.box.intersection(box.box)
                guard !overlap.isNull else { return false }
                let smaller = min(other.box.width * other.box.height, box.box.width * box.box.height)
                return smaller > 0 && (overlap.width * overlap.height) / smaller > 0.6
                    && TitleMatching.titleSimilarity(box.text, other.text) > 0.6
            }
            if !duplicate { kept.append(box) }
        }
        return kept
    }
}

// MARK: - Model reading (image input)

enum ShelfReader {
    static let instructions = """
    You read bookshelves in photos. List every book whose title you can read, exactly as printed. \
    Report each book's shelf (top shelf is 1) and its place on that shelf (leftmost is 1). Do not guess \
    titles you cannot see, and do not list the same book twice.
    """

    /// Reads the shelf with Private Cloud Compute, falling back to the on-device model (both take images on
    /// iOS 27). Throws when neither can run, so the caller can use the OCR fallback.
    /// A shelf reading: the books, any section labels, and the model that read it.
    struct Reading {
        var guesses: [SpineGuess]
        var sectionLabels: [String]
        var engine: AIEngine
    }

    /// - Parameter tasteHint: a few lines on the reader's taste, so the model can mark each book's likely
    ///   interest. Only orders the Hardcover searches; nil marks every book unknown.
    @available(iOS 27, *)
    @MainActor
    static func read(_ image: UIImage, tasteHint: String?, lookFor: [String] = []) async throws -> Reading {
        var parts: [String] = []
        if let tasteHint { parts.append("READER TASTE:\n\(tasteHint)") }
        if !lookFor.isEmpty {
            parts.append("LOOK FOR (series, brands and authors the reader collects):\n" + lookFor.map { "- \($0)" }.joined(separator: "\n"))
        }
        parts.append(tasteHint == nil
            ? "List the books on these shelves. Mark every book's interest as medium."
            : "List the books on these shelves.")
        let request = parts.joined(separator: "\n\n")
        let (output, engine) = try await LanguageModelRouter.run(prefer: .cloud, instructions: instructions) { session, engine in
            // The on-device model's context is small; send it a smaller image.
            let sized = engine == .cloud ? image : ShelfImagePreparation.upright(image, maxDimension: 1_024)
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
