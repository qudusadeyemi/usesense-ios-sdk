import XCTest
import CoreLocation
import ImageIO
import UIKit
@testable import UseSenseSDK

/// The `check_in` kind (check_in_v1): decoding, the burst in the server's
/// CheckInBurst shape, and the collector that keeps the fixer's readings.
final class CheckInCaptureTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func reading(_ lat: Double, _ lng: Double, acc: Double = 12, ago: TimeInterval = 2, simulated: Bool = false) -> LocationReading {
        LocationReading(latitude: lat, longitude: lng, accuracyM: acc, timestamp: now.addingTimeInterval(-ago), simulated: simulated)
    }

    func test_decodesTheCheckInAction_andHoldsTheBurstToTwentySeconds() throws {
        let action = try PendingAction.decode(["kind": "capture", "capture": "check_in", "toolId": "residency_digital", "locationMaxWaitMs": 45_000, "locationAccuracyTargetM": 25])
        XCTAssertEqual(action, .captureCheckIn(spec: CheckInCaptureSpec(toolId: "residency_digital", accuracyTargetM: 25, maxWaitMs: 20_000)))
        XCTAssertEqual(CheckInCaptureSpec.decode([:]).maxWaitMs, 20_000)
        XCTAssertEqual(CheckInCaptureSpec(maxWaitMs: 0).maxWaitMs, 1_000)
    }

    func test_payloadIsTheBurstAndTheFaceSession_andNothingElse() throws {
        let inputs = CheckInCapture.buildInputs(
            sessionId: "sess_1", burstId: "b1",
            readings: [reading(6.6401, 3.3712, ago: 3), reading(6.6402, 3.3713, acc: 8, ago: 1)],
            now: now
        )
        XCTAssertEqual(Set(inputs.keys), ["session_id", "burst"], "the client never sends a result (SDK-34)")
        XCTAssertEqual(inputs["session_id"] as? String, "sess_1")
        let burst = try XCTUnwrap(inputs["burst"] as? [String: Any])
        XCTAssertEqual(burst["burst_id"] as? String, "b1")
        let readings = try XCTUnwrap(burst["readings"] as? [[String: Any]])
        XCTAssertEqual(readings.count, 2)
        XCTAssertEqual(Set(readings[0].keys), ["lat", "lng", "accuracy_m", "captured_at", "mock"])
        XCTAssertEqual(readings[0]["lat"] as? Double, 6.6401, "oldest first")
        XCTAssertEqual(readings[1]["accuracy_m"] as? Double, 8)
        XCTAssertEqual(readings[0]["mock"] as? Bool, false)
        XCTAssertNotNil(ISO8601DateFormatter.withFractions.date(from: readings[0]["captured_at"] as! String))
    }

    func test_aSimulatedReadingIsSentMarked_notDropped() throws {
        // SDK-34: the server decides what a mocked reading means.
        let burst = CheckInCapture.burst(id: "b", readings: [reading(6.64, 3.37, simulated: true)], now: now)
        let readings = try XCTUnwrap(burst["readings"] as? [[String: Any]])
        XCTAssertEqual(readings.first?["mock"] as? Bool, true)
    }

    func test_oldAndUnusableReadingsAreDroppedOnTheDevice() throws {
        let burst = CheckInCapture.burst(id: "b", readings: [
            reading(6.64, 3.37, ago: 61),          // SDK-13: older than 60 s
            reading(0, 0),                          // null island
            reading(6.64, 3.37, acc: -1),           // invalid accuracy
            reading(6.64, 3.37, ago: 59),
        ], now: now)
        XCTAssertEqual((burst["readings"] as? [[String: Any]])?.count, 1)
    }

    func test_noReadingsStillSubmits() throws {
        // A denied permission is a check-in the server answers, never a block.
        let inputs = CheckInCapture.buildInputs(sessionId: "s", burstId: "b", readings: [], now: now)
        XCTAssertEqual(((inputs["burst"] as? [String: Any])?["readings"] as? [Any])?.count, 0)
    }

    func test_burstIdsAreFreshAndWithinTheServersLimit() {
        let a = CheckInCapture.newBurstId()
        XCTAssertNotEqual(a, CheckInCapture.newBurstId())
        XCTAssertLessThanOrEqual(a.count, 64)
    }
}

extension ISO8601DateFormatter {
    static let withFractions: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

/// The collector keeps every reading the fixer held and settles bounded.
@MainActor
final class LocationBurstCollectorTests: XCTestCase {
    private final class FakeManager: LocationManaging {
        weak var delegate: CLLocationManagerDelegate?
        var desiredAccuracy: CLLocationAccuracy = 0
        var authorizationStatus: CLAuthorizationStatus = .authorizedWhenInUse
        var accuracyAuthorization: CLAccuracyAuthorization = .fullAccuracy
        func requestWhenInUseAuthorization() {}
        func startUpdatingLocation() {}
        func stopUpdatingLocation() {}
    }

    private var scheduled: [DispatchWorkItem] = []

    private func makeFixer(_ manager: FakeManager) -> LocationFixer {
        var env = LocationFixer.Environment()
        env.servicesEnabled = { done in done(true) }
        env.schedule = { [unowned self] _, work in self.scheduled.append(work) }
        return LocationFixer(manager: manager, environment: env)
    }

    func test_keepsEveryHeldReading_andSettlesWhenTheBurstEnds() async {
        let fixer = makeFixer(FakeManager())
        let collector = LocationBurstCollector(fixer: fixer)
        collector.start(timeoutMs: 20_000, accuracyTargetM: nil)
        let t = Date()
        fixer.handleLocations([
            CLLocation(coordinate: .init(latitude: 6.64, longitude: 3.37), altitude: 0, horizontalAccuracy: 30, verticalAccuracy: 0, timestamp: t),
            CLLocation(coordinate: .init(latitude: 6.6401, longitude: 3.3701), altitude: 0, horizontalAccuracy: 20, verticalAccuracy: 0, timestamp: t),
        ])
        XCTAssertEqual(collector.readings.count, 2, "readings, not one reduced fix")
        XCTAssertFalse(collector.finished)
        scheduled.forEach { $0.perform() } // the wait budget runs out
        XCTAssertTrue(collector.finished)
        let settled = await collector.settle(timeoutNs: 1_000_000_000)
        XCTAssertEqual(settled.count, 2)
    }

    func test_settleNeverWaitsPastItsBound() async {
        let collector = LocationBurstCollector(fixer: makeFixer(FakeManager()))
        collector.start(timeoutMs: 20_000, accuracyTargetM: nil)
        let started = Date()
        let readings = await collector.settle(timeoutNs: 50_000_000)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(readings, [])
    }

    func test_cancelKeepsWhatWasHeld() {
        let fixer = makeFixer(FakeManager())
        let collector = LocationBurstCollector(fixer: fixer)
        collector.start(timeoutMs: 20_000, accuracyTargetM: nil)
        fixer.handleLocations([CLLocation(coordinate: .init(latitude: 6.64, longitude: 3.37), altitude: 0, horizontalAccuracy: 30, verticalAccuracy: 0, timestamp: Date())])
        collector.cancel()
        XCTAssertEqual(collector.readings.count, 1)
        XCTAssertTrue(collector.finished)
    }
}

/// The `door` photo kind (door_photo_v1, 9.6).
final class DoorPhotoCaptureTests: XCTestCase {
    func test_decodesTheDoorAction_andHoldsItToOneToThreePhotos() throws {
        let action = try PendingAction.decode(["kind": "capture", "capture": "door", "toolId": "residency_digital", "maxPhotos": 9])
        XCTAssertEqual(action, .captureDoorPhoto(spec: DoorPhotoCaptureSpec(toolId: "residency_digital", minPhotos: 1, maxPhotos: 3)))
        XCTAssertEqual(DoorPhotoCaptureSpec(minPhotos: 0, maxPhotos: 0), DoorPhotoCaptureSpec(minPhotos: 1, maxPhotos: 1))
        XCTAssertEqual(DoorPhotoCaptureSpec(minPhotos: 5, maxPhotos: 2).minPhotos, 2)
    }

    func test_uploadsAsTheServersStoreOnlyFrontageType() {
        XCTAssertEqual(DoorPhotoCapture.documentType, "frontage")
    }

    private func photo(_ size: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    func test_encodesAt960OnTheLongEdge_quality80_withNoExif() throws {
        let data = try XCTUnwrap(DoorPhotoCapture.encode(photo(CGSize(width: 4032, height: 3024))))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        XCTAssertEqual(props[kCGImagePropertyPixelWidth as String] as? Int, 960)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight as String] as? Int, 720)
        XCTAssertNil(props[kCGImagePropertyGPSDictionary as String], "no position in the file")
        let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        XCTAssertNil(exif[kCGImagePropertyExifDateTimeOriginal as String])
        XCTAssertNil(props[kCGImagePropertyTIFFDictionary as String].flatMap { ($0 as? [String: Any])?[kCGImagePropertyTIFFModel as String] })
        XCTAssertEqual(DoorPhotoCapture.jpegQuality, 0.8)
    }

    func test_aSmallPhotoIsNotUpscaled() throws {
        let data = try XCTUnwrap(DoorPhotoCapture.encode(photo(CGSize(width: 600, height: 800))))
        let image = try XCTUnwrap(UIImage(data: data))
        XCTAssertEqual(image.size, CGSize(width: 600, height: 800))
    }

    func test_aPhotoKeepsOnlyReadingsWithinTenSecondsOfTheShutter() {
        let shutter = Date(timeIntervalSince1970: 1_800_000_000)
        let r = { (dt: TimeInterval) in LocationReading(latitude: 6.64, longitude: 3.37, accuracyM: 10, timestamp: shutter.addingTimeInterval(dt), simulated: false) }
        XCTAssertEqual(DoorPhotoCapture.readings([r(-11), r(-10), r(0), r(9.9), r(10.5)], shutterAt: shutter).count, 3)
    }

    func test_shutterTimeComesFromTheCameraWhenItIsSane() {
        let fallback = Date(timeIntervalSince1970: 1_800_000_030)
        let exif: [String: Any] = ["{Exif}": ["DateTimeOriginal": "2027:01:15 08:00:05", "OffsetTimeOriginal": "+00:00", "SubsecTimeOriginal": "5"]]
        let shutter = DoorPhotoCapture.shutterTime(metadata: exif, fallback: fallback)
        XCTAssertEqual(shutter.timeIntervalSince1970, 1_800_000_005.5, accuracy: 0.01)
        // No metadata, or a clock far off: the pick time.
        XCTAssertEqual(DoorPhotoCapture.shutterTime(metadata: nil, fallback: fallback), fallback)
        let off: [String: Any] = ["{Exif}": ["DateTimeOriginal": "2020:01:01 00:00:00", "OffsetTimeOriginal": "+00:00"]]
        XCTAssertEqual(DoorPhotoCapture.shutterTime(metadata: off, fallback: fallback), fallback)
    }

    func test_payloadCarriesEachPhotoWithItsBurst() throws {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        let inputs = DoorPhotoCapture.buildInputs([
            DoorPhotoCapture.Photo(documentId: "doc_1", capturedAt: t, burstId: "b1",
                                   readings: [LocationReading(latitude: 6.64, longitude: 3.37, accuracyM: 9, timestamp: t, simulated: false)]),
            DoorPhotoCapture.Photo(documentId: "doc_2", capturedAt: t, burstId: "b2", readings: []),
        ], now: t)
        XCTAssertEqual(inputs["capability"] as? String, "photo", "DR-5: no AR module, so photo")
        let photos = try XCTUnwrap(inputs["photos"] as? [[String: Any]])
        XCTAssertEqual(photos.map { $0["document_id"] as? String }, ["doc_1", "doc_2"])
        XCTAssertEqual(((photos[0]["burst"] as? [String: Any])?["readings"] as? [Any])?.count, 1)
        XCTAssertEqual(((photos[1]["burst"] as? [String: Any])?["readings"] as? [Any])?.count, 0, "a photo without a fix still goes up")
    }

    func test_theCameraShowsTheAccuracyAndNeverBlames() {
        XCTAssertEqual(DoorPhotoCapture.accuracyText(LocationFixer.Update(fix: LocationFix(latitude: 6.6, longitude: 3.3, accuracyM: 14.4), state: .ready, approximate: false)), "Location accurate to about 14 m")
        XCTAssertTrue(DoorPhotoCapture.accuracyText(LocationFixer.Update(fix: nil, state: .denied, approximate: false)).contains("without it"))
        XCTAssertFalse(DoorPhotoCapture.guidance.isEmpty)
    }

    @MainActor
    func test_continueNeedsAPhoto_andAtMostThreeCanBeTaken() {
        let model = DoorPhotoModel(spec: DoorPhotoCaptureSpec())
        model.announce = { _ in }
        XCTAssertFalse(model.canContinue)
        let p = DoorPhotoCapture.Photo(documentId: "d", capturedAt: Date(), burstId: "b", readings: [])
        for _ in 0..<3 { model.add(.init(thumbnail: UIImage(), photo: p)) }
        XCTAssertTrue(model.canContinue)
        XCTAssertFalse(model.canTakeMore)
        model.uploading = true
        XCTAssertFalse(model.canContinue, "not while a photo is still uploading")
    }
}
