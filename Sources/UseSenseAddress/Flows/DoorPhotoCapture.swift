//
//  DoorPhotoCapture.swift
//  UseSenseAddress
//
//  The `door` capture kind, photo route (door_photo_v1, 9.6 and 9.7): one to
//  three frontage photos, in-app camera only, each tied to a location burst
//  taken within 10 seconds of the shutter (DR-15), sent as JPEG at 960 px on
//  the long edge, quality 80, with no EXIF (DR-17).
//
//  Wire shapes follow haa-phase1-contract.md: the action carries
//  `min_photos` and `max_photos`; photos go up through the run's document
//  upload as `frontage` (store only), each with its own burst started at the
//  shutter; the advance is `{capability, photos, camera_error?}`.
//

import Foundation
@_spi(UseSenseAddress) import UseSenseSDK
#if canImport(AVFoundation)
import AVFoundation
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Everything a `door` capture step asks for. Decoding never throws.
public struct DoorPhotoCaptureSpec: Sendable, Equatable {
    public let toolId: String?
    /// DR-15: at least one photo.
    public let minPhotos: Int
    /// DR-15: at most three.
    public let maxPhotos: Int
    /// Phase 2b: the action's `scan` block (numbers), when the server offers
    /// a scan.
    var scan: Data? = nil

    public init(toolId: String? = nil, minPhotos: Int = 1, maxPhotos: Int = 3) {
        let maxP = min(max(maxPhotos, 1), 3)
        self.toolId = toolId
        self.maxPhotos = maxP
        self.minPhotos = min(max(minPhotos, 1), maxP)
    }

    static func decode(_ raw: [String: Any]) -> DoorPhotoCaptureSpec {
        var spec = DoorPhotoCaptureSpec(
            toolId: raw["toolId"] as? String,
            minPhotos: ((raw["min_photos"] ?? raw["minPhotos"]) as? NSNumber)?.intValue ?? 1,
            maxPhotos: ((raw["max_photos"] ?? raw["maxPhotos"]) as? NSNumber)?.intValue ?? 3
        )
        spec.scan = UseSenseDoorScan.block(raw["scan"])
        return spec
    }
}

enum DoorPhotoCapture {
    /// The documentType the photos are uploaded as. The server has no door
    /// type; `frontage` is its store-only type for a photo of the building
    /// front, never read as an ID document.
    static let documentType = "frontage"
    /// DR-17.
    static let maxEdge: CGFloat = 960
    static let jpegQuality: CGFloat = 0.8
    /// DR-15: the burst a photo is tied to is taken within this of the shutter.
    static let burstWindowS: TimeInterval = 10
    /// The contract: each photo's own burst starts at the shutter and runs
    /// up to 10 s.
    static let photoBurstMs = 10_000
    /// The reading shown in the camera while it is open (display only).
    static let cameraBurstMs = 60_000

    /// Why no photo could be taken (contract `camera_error`).
    enum CameraError: String, Equatable {
        case denied, unavailable
    }

    /// What our screen says before the camera (PR-3), recorded as
    /// `address.door_capture` at `AddressConsent.doorCapture.textVersion`.
    /// No client may say the photos are blurred until a blur service exists
    /// (contract, R13), so nothing here does.
    static let explanationBullets = [
        "Photos are taken with the camera here. You cannot pick one from your gallery.",
        "We note your location when each photo is taken.",
    ]

    /// DR-16 on the review screen: what the address vision check saw, from
    /// the upload's `vision {class, blurred, ...}`; that faces and number
    /// plates were blurred only when the service says it blurred the photo.
    static func seen(_ vision: Any?) -> String? {
        guard let v = vision as? [String: Any], let label = v["class"] as? String else { return nil }
        let words = ["dwelling_front": "a house front", "shop_front": "a shop front", "gate": "a gate", "street": "a street",
                     "interior": "an inside room", "screen": "a screen"][label] ?? "something else"
        return "We saw " + words + "." + (v["blurred"] as? Bool == true ? " Faces and number plates were blurred." : "")
    }

    /// The vision refusals of an upload (422, 503), as retake or try-again
    /// words; nil for any other failure.
    static func visionRefusal(_ error: Error?) -> String? {
        switch (error as? FlowError)?.serverCode {
        case "not_checked:frontage_blur": return FlowCopyResolver.text(help: "door.retake.blur_failed", "We couldn't check that photo. Please take it again.")
        case "interior_image": return FlowCopyResolver.text(help: "door.retake.interior", "That photo looks like it was taken inside. Take it from outside, showing the front of the building.")
        case "vision_unavailable": return FlowCopyResolver.text(help: "door.vision_unavailable", "We can't check photos right now. Please try again in a few minutes.")
        default: return nil
        }
    }

    /// DR-16: the in-camera framing guidance.
    static let guidance = "Step back so the door and any signboard fit in the picture."

    /// The accuracy line under the guidance in the camera.
    static func accuracyText(_ update: LocationFixer.Update?) -> String {
        guard let update else { return "Finding your location..." }
        switch update.state {
        case .ready:
            if update.approximate { return "Approximate location only" }
            if let a = update.fix?.accuracyM, a.isFinite { return "Location accurate to about \(Int(a.rounded())) m" }
            return "Location found"
        case .acquiring, .idle, .awaitingPermission: return "Finding your location..."
        case .denied: return "Location is off. The photo will be sent without it."
        case .unavailable, .unconfirmed: return "Location could not be confirmed. You can still take the photo."
        }
    }

    /// What the camera's accuracy line says, in kinds VoiceOver is told
    /// about: a new number of metres is not a new kind.
    enum AccuracyKind: Equatable {
        case finding, found, approximate, off, notConfirmed
    }

    static func accuracyKind(_ update: LocationFixer.Update?) -> AccuracyKind {
        guard let update else { return .finding }
        switch update.state {
        case .ready: return update.approximate ? .approximate : .found
        case .acquiring, .idle, .awaitingPermission: return .finding
        case .denied: return .off
        case .unavailable, .unconfirmed: return .notConfirmed
        }
    }

    /// When the shutter fired, from the camera's EXIF (`DateTimeOriginal`,
    /// with its sub-seconds and offset when given), else `fallback`. The
    /// camera's review step ("Use Photo") can come well after the shutter,
    /// and the 10-second rule is about the shutter.
    static func shutterTime(metadata: [String: Any]?, fallback: Date) -> Date {
        guard let exif = metadata?["{Exif}"] as? [String: Any],
              let original = exif["DateTimeOriginal"] as? String else { return fallback }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        var text = original
        var format = "yyyy:MM:dd HH:mm:ss"
        if let offset = exif["OffsetTimeOriginal"] as? String, !offset.isEmpty {
            text += " " + offset
            format += " xxx"
        } else {
            f.timeZone = .current
        }
        f.dateFormat = format
        guard var date = f.date(from: text) else { return fallback }
        if let sub = exif["SubsecTimeOriginal"] as? String, let value = Double("0." + sub) {
            date = date.addingTimeInterval(value)
        }
        // A clock that disagrees by more than a minute is not trusted.
        return abs(date.timeIntervalSince(fallback)) <= 60 ? date : fallback
    }

    #if canImport(AVFoundation)
    /// Why the camera cannot be used now, or nil when it can. Not yet asked
    /// is not an error: the system prompt comes after our screen.
    static func cameraError(sourceAvailable: Bool, authorization: AVAuthorizationStatus) -> CameraError? {
        guard sourceAvailable else { return .unavailable }
        switch authorization {
        case .denied, .restricted: return .denied
        default: return nil
        }
    }
    #endif

    /// The readings tied to a photo (contract: its burst starts at the
    /// shutter and runs up to 10 s): those taken from the shutter to 10
    /// seconds after it, never before it, each once, oldest first. The camera
    /// can sit on its review screen ("Use Photo") for a while, so these come
    /// from what the camera's own burst saw after the shutter as well as the
    /// burst started once the photo was picked.
    static func readings(_ all: [LocationReading], shutterAt: Date) -> [LocationReading] {
        var seen = Set<String>()
        return all
            .filter {
                let dt = $0.timestamp.timeIntervalSince(shutterAt)
                return dt >= 0 && dt <= burstWindowS
            }
            .sorted { $0.timestamp < $1.timestamp }
            .filter { seen.insert("\($0.timestamp.timeIntervalSince1970)|\($0.latitude)|\($0.longitude)").inserted }
    }

    /// How long the burst started at "Use Photo" still has to run: up to 10
    /// seconds after the shutter, nothing once that has passed.
    static func remainingBurstMs(shutterAt: Date, now: Date) -> Int {
        max(0, Int((shutterAt.addingTimeInterval(burstWindowS).timeIntervalSince(now) * 1000).rounded(.down)))
    }

    /// One photo taken and uploaded.
    struct Photo: Equatable {
        let documentId: String
        let capturedAt: Date
        let burstId: String
        let readings: [LocationReading]
        /// When this photo's burst ended. Its readings are aged against this,
        /// never against the moment the step is sent.
        let burstEndedAt: Date
    }

    /// The `inputs` of the door advance, exactly the contract's:
    /// `{capability: "photo", photos: [{document_id, captured_at, burst}],
    /// camera_error?}`. `camera_error` only when no photo could be taken, and
    /// then `photos` is `[]`.
    static func buildInputs(_ photos: [Photo], cameraError: CameraError? = nil) -> [String: Any] {
        var out: [String: Any] = [
            "capability": "photo",
            "photos": photos.map { p -> [String: Any] in
                [
                    "document_id": p.documentId,
                    "captured_at": CheckInCapture.isoString(p.capturedAt),
                    "burst": CheckInCapture.burst(id: p.burstId, readings: p.readings, endedAt: p.burstEndedAt),
                ]
            },
        ]
        if photos.isEmpty, let cameraError { out["camera_error"] = cameraError.rawValue }
        return out
    }

    #if canImport(UIKit)
    /// DR-17: 960 px on the long edge, quality 80. The image is redrawn into
    /// a new bitmap, so no metadata from the camera (EXIF, GPS) survives:
    /// the JPEG carries only what UIKit writes for a plain bitmap.
    static func encode(_ image: UIImage) -> Data? {
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { return nil }
        let ratio = min(1, maxEdge / longest)
        let target = CGSize(width: (image.size.width * ratio).rounded(), height: (image.size.height * ratio).rounded())
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        format.opaque = true
        let redrawn = UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
        return redrawn.jpegData(compressionQuality: jpegQuality)
    }

    /// A small preview for the review list, held in memory only.
    static func thumbnail(_ image: UIImage, maxEdge: CGFloat = 160) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > maxEdge, longest > 0 else { return image }
        let ratio = maxEdge / longest
        let target = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }
    #endif
}

#if canImport(UIKit)
/// Delegate for the door camera. Separate from the document and frontage
/// pickers, so a door photo can never be taken for either. It reads the
/// shutter time before the picker is dismissed.
final class DoorPickerCoordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate, UIAdaptivePresentationControllerDelegate {
    /// The photo and when its shutter fired.
    var onPick: ((UIImage, Date) -> Void)?
    /// The camera is gone, whichever way it went.
    var onEnd: (() -> Void)?

    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        let image = info[.originalImage] as? UIImage
        let shutterAt = DoorPhotoCapture.shutterTime(metadata: info[.mediaMetadata] as? [String: Any], fallback: Date())
        picker.dismiss(animated: true) { [weak self] in
            if let image { self?.onPick?(image, shutterAt) }
            self?.onEnd?()
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true) { [weak self] in self?.onEnd?() }
    }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        onEnd?()
    }
}
#endif
