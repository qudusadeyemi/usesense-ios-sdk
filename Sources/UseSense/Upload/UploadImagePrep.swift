#if canImport(UIKit)
import UIKit

// MARK: - One image prep for every upload (UPLOAD-v1 section 6)
//
// Rotate by EXIF (drawn upright), strip every metadata block (location
// included: a re-drawn bitmap carries none), resize by kind, JPEG quality
// 0.8, and cap the bytes. PDFs are sent as they are, capped at 12 MB.

@_spi(UseSenseAddress) public enum UploadImagePrep {
    /// Longest edge kept for each kind.
    public static func maxEdge(for kind: UploadKind) -> CGFloat {
        switch kind {
        case .document, .proofOfAddress: return 2000
        case .frontagePhoto: return 1600
        case .doorPhoto, .doorKeyframe: return 960
        case .faceScan, .video: return 960
        }
    }

    /// The byte cap for each kind (a document's endpoint takes 5 MB).
    public static func maxBytes(for kind: UploadKind) -> Int {
        switch kind {
        case .document, .proofOfAddress: return 5 * 1024 * 1024
        case .frontagePhoto, .doorPhoto, .doorKeyframe: return 4 * 1024 * 1024
        case .faceScan, .video: return 4 * 1024 * 1024
        }
    }

    public static let quality: CGFloat = 0.8
    /// PDFs over this are refused with the too-large words.
    public static let maxPDFBytes = 12 * 1024 * 1024

    /// A prepared image: JPEG bytes and the size drawn.
    public struct Prepared: Equatable {
        public let data: Data
        public let pixelSize: CGSize
        public let mimeType = "image/jpeg"
    }

    /// The upright, resized, metadata-free JPEG for `kind`, at quality 0.8,
    /// stepping quality down only if the cap would be passed. Nil only for
    /// an image that cannot be encoded at all.
    public static func prepare(_ image: UIImage, kind: UploadKind) -> Prepared? {
        let drawn = upright(image, maxEdge: maxEdge(for: kind))
        let cap = maxBytes(for: kind)
        for q in [quality, 0.7, 0.55, 0.4, 0.3] {
            guard let data = drawn.jpegData(compressionQuality: q) else { continue }
            if data.count <= cap {
                return Prepared(data: data, pixelSize: CGSize(width: drawn.size.width * drawn.scale, height: drawn.size.height * drawn.scale))
            }
        }
        return nil
    }

    /// Draws the image upright (EXIF orientation applied) at scale 1, no
    /// larger than `maxEdge` on its longest side. Never upscales.
    public static func upright(_ image: UIImage, maxEdge: CGFloat) -> UIImage {
        let pixelW = image.size.width * image.scale
        let pixelH = image.size.height * image.scale
        let longest = max(pixelW, pixelH)
        let ratio = longest > maxEdge && longest > 0 ? maxEdge / longest : 1
        let target = CGSize(width: (pixelW * ratio).rounded(), height: (pixelH * ratio).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    /// A small square-ish preview for trays and cards.
    public static func thumbnail(_ image: UIImage, maxEdge: CGFloat = 240) -> UIImage {
        upright(image, maxEdge: maxEdge)
    }

    /// A PDF is sent as it is when it is under the cap.
    public static func acceptsPDF(_ data: Data) -> Bool {
        data.count <= maxPDFBytes && data.starts(with: Array("%PDF".utf8))
    }
}
#endif
