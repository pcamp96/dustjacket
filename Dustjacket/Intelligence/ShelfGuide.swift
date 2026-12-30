import UIKit

/// The camera's guide for one shelf: a wide strip across the middle of the photo. The user fits the shelf in it, and
/// the photo is cut to it, so only that shelf is read.
enum ShelfGuide {
    /// A full shelf with some room above and below is about this tall for its width.
    static let heightPerWidth: CGFloat = 0.4

    /// The strip in an upright photo, or a preview of it, of this size.
    static func strip(in size: CGSize) -> CGRect {
        let height = min(size.height, size.width * heightPerWidth)
        return CGRect(x: 0, y: (size.height - height) / 2, width: size.width, height: height)
    }

    /// The same strip on a portrait screen. With the phone held sideways, the shelf runs up the screen.
    static func strip(onScreen size: CGSize, isSideways: Bool) -> CGRect {
        guard isSideways else { return strip(in: size) }
        let turned = strip(in: CGSize(width: size.height, height: size.width))
        return CGRect(x: turned.minY, y: turned.minX, width: turned.height, height: turned.width)
    }

    /// The part of an upright photo inside the guide.
    static func cut(_ photo: UIImage) -> UIImage? {
        guard let pixels = photo.cgImage else { return nil }
        let area = strip(in: CGSize(width: pixels.width, height: pixels.height)).integral
        return pixels.cropping(to: area).map { UIImage(cgImage: $0) }
    }
}
