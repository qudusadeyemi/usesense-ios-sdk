//
//  DoorScanImages.swift
//  UseSenseAR
//
//  Keyframes (JPEG, 960 px long edge, quality 80, no EXIF: DR-9, DR-17) and
//  the depth summary at the door (spec 9.4), free of ARKit so both can be
//  tested.
//

import CoreGraphics
import CoreImage
import Foundation
import ImageIO
#if canImport(UIKit)
import UIKit
#endif

public enum DoorScanKeyframeEncoder {
    public static let maxEdge = 960
    public static let quality = 0.8

    /// The size a `width` x `height` image is drawn at: 960 px on the long
    /// edge, never enlarged.
    public static func targetSize(width: Int, height: Int) -> (width: Int, height: Int) {
        let longest = max(width, height)
        guard longest > maxEdge, longest > 0 else { return (width, height) }
        let ratio = Double(maxEdge) / Double(longest)
        return (max(1, Int((Double(width) * ratio).rounded())), max(1, Int((Double(height) * ratio).rounded())))
    }

    /// The JPEG. The image is redrawn into a new bitmap and written with
    /// only the compression quality, so it carries no EXIF, GPS or TIFF
    /// metadata.
    public static func jpeg(_ image: CGImage) -> Data? {
        let size = targetSize(width: image.width, height: image.height)
        guard let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        guard let redrawn = context.makeImage() else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out as CFMutableData, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, redrawn, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return stripMetadata(out as Data)
    }

    /// One Core Image context for every keyframe (making one is costly).
    static let context = CIContext(options: [.cacheIntermediates: false])

    /// The camera image straight to the keyframe, off the main thread:
    /// turned to `orientation`, scaled by Core Image so only the 960 px
    /// image is ever rendered, and encoded at once. The caller keeps the
    /// JPEG only; the rendered image is let go here.
    public static func jpeg(_ camera: CIImage, orientation: CGImagePropertyOrientation) -> Data? {
        let oriented = camera.oriented(orientation)
        let extent = oriented.extent
        guard extent.width >= 1, extent.height >= 1, extent.width.isFinite, extent.height.isFinite else { return nil }
        let size = targetSize(width: Int(extent.width.rounded()), height: Int(extent.height.rounded()))
        let scaled = oriented
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(size.width) / extent.width, y: CGFloat(size.height) / extent.height))
        let rect = CGRect(x: 0, y: 0, width: size.width, height: size.height)
        guard let rendered = context.createCGImage(scaled, from: rect, format: .RGBA8,
                                                   colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        return jpeg(rendered)
    }

    /// The long edge of a review thumbnail.
    public static let thumbnailEdge = 240

    /// A review thumbnail decoded from a keyframe's JPEG, so no full image
    /// is kept for the review.
    public static func thumbnail(_ jpeg: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailEdge,
        ] as CFDictionary)
    }

    #if canImport(UIKit)
    /// ARKit's camera image is landscape-right whatever the interface
    /// does: the turn that shows it upright in `interface`.
    public static func orientation(for interface: UIInterfaceOrientation) -> CGImagePropertyOrientation {
        switch interface {
        case .landscapeRight: return .up
        case .landscapeLeft: return .down
        case .portraitUpsideDown: return .left
        default: return .right
        }
    }
    #endif

    /// ImageIO still writes a small Exif block (the pixel size). Every APP1
    /// to APP15 and comment segment before the image data is dropped, so no
    /// EXIF of any kind leaves the phone; JFIF (APP0) and the image stay.
    public static func stripMetadata(_ jpeg: Data) -> Data {
        let b = [UInt8](jpeg)
        guard b.count > 4, b[0] == 0xFF, b[1] == 0xD8 else { return jpeg }
        var out: [UInt8] = [0xFF, 0xD8]
        var i = 2
        while i + 4 <= b.count, b[i] == 0xFF {
            let marker = b[i + 1]
            if marker == 0xDA { break }
            let length = Int(b[i + 2]) << 8 | Int(b[i + 3])
            guard length >= 2, i + 2 + length <= b.count else { return jpeg }
            let drop = (0xE1...0xEF).contains(marker) || marker == 0xFE
            if !drop { out += b[i..<(i + 2 + length)] }
            i += 2 + length
        }
        out += b[i...]
        return Data(out)
    }
}

public enum DoorScanDepthSummary {
    /// Points within this of the fitted plane count as on it.
    public static let planeToleranceM: Float = 0.05

    /// The depth summary from a depth map (metres, row-major) and the
    /// camera intrinsics scaled to the map. `confidence` (ARConfidenceLevel
    /// raw values), when given, keeps medium and high only.
    /// - door_distance_m: the median depth in the centre tenth of the map;
    /// - range_m: the 95th minus the 5th percentile of the valid depths;
    /// - planarity: the share of points within 5 cm of the least-squares
    ///   plane through them (1 is a flat surface, like a screen).
    public static func compute(depths: [Float], confidence: [UInt8]? = nil, width: Int, height: Int,
                               fx: Float, fy: Float, cx: Float, cy: Float, stride: Int = 4) -> DoorScanDepth {
        guard width > 0, height > 0, depths.count >= width * height, fx > 0, fy > 0 else {
            return DoorScanDepth(mode: "lidar", doorDistanceM: nil, rangeM: nil, planarity: nil)
        }
        func valid(_ i: Int) -> Bool {
            let d = depths[i]
            guard d.isFinite, d > 0.05, d < 50 else { return false }
            if let confidence, i < confidence.count, confidence[i] < 1 { return false }
            return true
        }
        var all: [Float] = []
        var points: [SIMD3<Float>] = []
        var centre: [Float] = []
        let x0 = width * 45 / 100, x1 = max(x0 + 1, width * 55 / 100)
        let y0 = height * 45 / 100, y1 = max(y0 + 1, height * 55 / 100)
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                guard valid(i) else { continue }
                let d = depths[i]
                if x >= x0, x < x1, y >= y0, y < y1 { centre.append(d) }
                if x % stride == 0, y % stride == 0 {
                    all.append(d)
                    points.append(SIMD3((Float(x) - cx) * d / fx, (Float(y) - cy) * d / fy, d))
                }
            }
        }
        let distance = median(centre)
        var range: Double?
        if all.count >= 10 {
            let sorted = all.sorted()
            range = Double(percentile(sorted, 0.95) - percentile(sorted, 0.05))
        }
        return DoorScanDepth(mode: "lidar", doorDistanceM: distance.map(Double.init), rangeM: range, planarity: planarity(points))
    }

    /// With no depth source (`mode` none, contract section 4): the distance
    /// between the nearest and the farthest tracked plane or feature point
    /// from the camera at the door keyframe; nil with fewer than two.
    public static func trackedRange(distances: [Double]) -> Double? {
        let d = distances.filter { $0.isFinite && $0 >= 0 }
        guard d.count >= 2, let lo = d.min(), let hi = d.max() else { return nil }
        return hi - lo
    }

    static func median(_ values: [Float]) -> Float? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    static func percentile(_ sorted: [Float], _ p: Float) -> Float {
        let i = Int((Float(sorted.count - 1) * p).rounded())
        return sorted[max(0, min(sorted.count - 1, i))]
    }

    /// Least squares z = a x + b y + c; the share of points within the
    /// tolerance of it. Nil with fewer than 10 points or a degenerate fit.
    static func planarity(_ points: [SIMD3<Float>]) -> Double? {
        guard points.count >= 10 else { return nil }
        var sxx: Double = 0, sxy: Double = 0, sx: Double = 0, syy: Double = 0, sy: Double = 0
        var sxz: Double = 0, syz: Double = 0, sz: Double = 0
        let n = Double(points.count)
        for p in points {
            let x = Double(p.x), y = Double(p.y), z = Double(p.z)
            sxx += x * x; sxy += x * y; sx += x; syy += y * y; sy += y
            sxz += x * z; syz += y * z; sz += z
        }
        // [sxx sxy sx; sxy syy sy; sx sy n] [a b c] = [sxz syz sz]
        let m = [[sxx, sxy, sx], [sxy, syy, sy], [sx, sy, n]]
        let r = [sxz, syz, sz]
        func det(_ a: [[Double]]) -> Double {
            a[0][0] * (a[1][1] * a[2][2] - a[1][2] * a[2][1])
                - a[0][1] * (a[1][0] * a[2][2] - a[1][2] * a[2][0])
                + a[0][2] * (a[1][0] * a[2][1] - a[1][1] * a[2][0])
        }
        let d = det(m)
        guard abs(d) > 1e-9 else { return nil }
        func replaced(_ col: Int) -> [[Double]] {
            (0..<3).map { row in (0..<3).map { $0 == col ? r[row] : m[row][$0] } }
        }
        let a = det(replaced(0)) / d, b = det(replaced(1)) / d, c = det(replaced(2)) / d
        let norm = (a * a + b * b + 1).squareRoot()
        let tolerance = Double(planeToleranceM)
        let on = points.filter { abs(a * Double($0.x) + b * Double($0.y) + c - Double($0.z)) / norm <= tolerance }.count
        return Double(on) / n
    }
}
