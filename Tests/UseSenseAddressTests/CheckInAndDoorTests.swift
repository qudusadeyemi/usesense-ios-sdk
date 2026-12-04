import XCTest
import CoreLocation
import ImageIO
import UIKit
@_spi(UseSenseAddress) @testable import UseSenseSDK
@_spi(UseSenseAR) @testable import UseSenseAddress

/// The `check_in` kind (check_in_v1): decoding, the burst in the server's
/// CheckInBurst shape, and the collector that keeps the fixer's readings.
final class CheckInCaptureTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func reading(_ lat: Double, _ lng: Double, acc: Double = 12, ago: TimeInterval = 2, simulated: Bool = false) -> LocationReading {
        LocationReading(latitude: lat, longitude: lng, accuracyM: acc, timestamp: now.addingTimeInterval(-ago), simulated: simulated)
    }

    func test_decodesTheContractsCheckInAction() throws {
        let action = try PendingAction.decode([
            "kind": "capture", "capture": "check_in", "toolId": "residency_digital", "window_id": "win_1",
            "checkInConfig": ["slot": ["opens_at": "2027-01-15T18:00:00Z", "closes_at": "2027-01-15T21:00:00Z"],
                              "unannounced": true, "expires_at": "2027-01-15T20:00:00.000Z"],
        ])
        guard let spec = action.checkInSpec else { return XCTFail("\(action)") }
        XCTAssertEqual(spec.toolId, "residency_digital")
        XCTAssertEqual(spec.windowId, "win_1")
        XCTAssertEqual(spec.slotOpensAt, Date(timeIntervalSince1970: 1_800_036_000))
        XCTAssertEqual(spec.slotClosesAt, Date(timeIntervalSince1970: 1_800_046_800))
        XCTAssertTrue(spec.unannounced)
        XCTAssertEqual(spec.expiresAt, Date(timeIntervalSince1970: 1_800_043_200))
        XCTAssertEqual(spec.maxWaitMs, 20_000, "a burst is up to 20 s")
        XCTAssertEqual(CheckInCaptureSpec.decode([:]), CheckInCaptureSpec())
    }

    /// The contract's in-run action now carries whose address this is and
    /// the D1 nonce; every field is pinned, and each may be absent or null.
    func test_decodesWhoseAddressAndTheAttestationNonce() throws {
        let action = try PendingAction.decode([
            "kind": "capture", "capture": "check_in", "toolId": "residency_digital", "window_id": "win_1",
            "checkInConfig": ["attestation_nonce": "an_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG",
                              "attestation_nonce_expires_at": "2027-01-15T08:10:00Z"],
            "subject_address": ["area": "Ikeja", "region": "Lagos"],
            "operator_name": "Acme Bank",
        ])
        guard let spec = action.checkInSpec else { return XCTFail("\(action)") }
        XCTAssertEqual(spec.subjectArea, "Ikeja")
        XCTAssertEqual(spec.subjectRegion, "Lagos")
        XCTAssertEqual(spec.operatorName, "Acme Bank")
        XCTAssertEqual(spec.attestationNonce, "an_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG")
        XCTAssertEqual(spec.attestationNonceExpiresAt, Date(timeIntervalSince1970: 1_800_000_600))
        XCTAssertEqual(CheckInCapture.explanationBullets(area: spec.subjectArea, region: spec.subjectRegion, operatorName: spec.operatorName).first,
                       "Checking in for your address in Ikeja, Lagos, for Acme Bank.")

        let bare = CheckInCaptureSpec.decode(["subject_address": NSNull(), "operator_name": NSNull()])
        XCTAssertNil(bare.subjectRegion)
        XCTAssertNil(bare.operatorName)
        XCTAssertNil(bare.attestationNonce)
        XCTAssertEqual(CheckInCapture.explanationBullets(area: nil, region: nil, operatorName: nil).count, 3, "nothing said when nothing sent")
        XCTAssertEqual(AddressProgressCopy.checkingInFor(area: nil, region: "Lagos", operatorName: nil), "Checking in for your address in Lagos.")
        XCTAssertEqual(AddressProgressCopy.checkingInFor(area: nil, region: nil, operatorName: "Acme Bank"), "Checking in for your address, for Acme Bank.")
    }

    func test_advanceInputsAreExactlyBurstAndSessionId() throws {
        let inputs = CheckInCapture.buildInputs(
            sessionId: "sess_1", burstId: "b1",
            readings: [reading(6.6401, 3.3712, ago: 3), reading(6.6402, 3.3713, acc: 8, ago: 1)],
            burstEndedAt: now
        )
        XCTAssertEqual(Set(inputs.keys), ["session_id", "burst"], "the client never sends a result (SDK-34)")
        XCTAssertEqual(inputs["session_id"] as? String, "sess_1")
        let burst = try XCTUnwrap(inputs["burst"] as? [String: Any])
        XCTAssertEqual(Set(burst.keys), ["burst_id", "readings"])
        XCTAssertEqual(burst["burst_id"] as? String, "b1")
        let readings = try XCTUnwrap(burst["readings"] as? [[String: Any]])
        XCTAssertEqual(readings.count, 2)
        XCTAssertEqual(Set(readings[0].keys), ["lat", "lng", "accuracy_m", "captured_at"], "no mock key when iOS gave no source information; never attested")
        XCTAssertEqual(readings[0]["lat"] as? Double, 6.6401, "oldest first")
        XCTAssertEqual(readings[1]["accuracy_m"] as? Double, 8)
        let at = try XCTUnwrap(readings[0]["captured_at"] as? String)
        XCTAssertTrue(at.hasSuffix("Z"), "UTC")
        XCTAssertEqual(ISO8601DateFormatter.withFractions.date(from: at), now.addingTimeInterval(-3))
    }

    func test_aSimulatedReadingIsSentAsMockTrue_notDropped() throws {
        // SDK-34: the server decides what a mocked reading means.
        let burst = CheckInCapture.burst(id: "b", readings: [reading(6.64, 3.37, simulated: true)], endedAt: now)
        let readings = try XCTUnwrap(burst["readings"] as? [[String: Any]])
        XCTAssertEqual(readings.first?["mock"] as? Bool, true)
    }

    func test_mockIsFalseWhenIOSSaysNotSimulated_andAbsentWhenUnknown() {
        let known = LocationReading(latitude: 6.64, longitude: 3.37, accuracyM: 10, timestamp: now, simulated: false, simulationKnown: true)
        XCTAssertEqual(CheckInCapture.reading(known)["mock"] as? Bool, false)
        let unknown = LocationReading(latitude: 6.64, longitude: 3.37, accuracyM: 10, timestamp: now, simulated: false, simulationKnown: false)
        XCTAssertNil(CheckInCapture.reading(unknown)["mock"])
        let simulated = LocationReading(latitude: 6.64, longitude: 3.37, accuracyM: 10, timestamp: now, simulated: true, simulationKnown: true)
        XCTAssertEqual(CheckInCapture.reading(simulated)["mock"] as? Bool, true)
    }

    func test_aCoreLocationReadingWithSourceInformationIsKnown() {
        func location(simulated: Bool) -> CLLocation {
            CLLocation(
                coordinate: .init(latitude: 6.64, longitude: 3.37), altitude: 0, horizontalAccuracy: 10, verticalAccuracy: 0,
                course: 0, courseAccuracy: 0, speed: 0, speedAccuracy: 0, timestamp: now,
                sourceInfo: CLLocationSourceInformation(softwareSimulationState: simulated, andExternalAccessoryState: false)
            )
        }
        let real = LocationCapture.reading(from: location(simulated: false))
        XCTAssertTrue(real.simulationKnown)
        XCTAssertEqual(CheckInCapture.reading(real)["mock"] as? Bool, false)
        XCTAssertEqual(CheckInCapture.reading(LocationCapture.reading(from: location(simulated: true)))["mock"] as? Bool, true)
    }

    func test_unknownAccuracyIsNull_andDoesNotDropTheReading() throws {
        let burst = CheckInCapture.burst(id: "b", readings: [reading(6.64, 3.37, acc: -1), reading(6.64, 3.37, acc: .nan)], endedAt: now)
        let readings = try XCTUnwrap(burst["readings"] as? [[String: Any]])
        XCTAssertEqual(readings.count, 2)
        XCTAssertTrue(readings.allSatisfy { $0["accuracy_m"] is NSNull })
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: burst), "null serialises")
    }

    func test_theContractsDropsHappenOnTheDevice() throws {
        let burst = CheckInCapture.burst(id: "b", readings: [
            reading(6.64, 3.37, ago: 61),           // more than 60 s before the burst ended
            reading(0.00005, -0.00009),             // within 0.0001 degrees of 0,0
            reading(.infinity, 3.37),               // non-finite
            reading(91, 3.37),                      // out of range
            reading(6.64, 181),                     // out of range
            reading(0.0002, 0),                     // near the equator, not null island: kept
            reading(6.64, 3.37, ago: 60),           // exactly 60 s: kept
        ], endedAt: now)
        XCTAssertEqual((burst["readings"] as? [[String: Any]])?.count, 2)
    }

    func test_aBurstWithNoUsableReadingIsSentEmpty_neverOmitted() throws {
        let inputs = CheckInCapture.buildInputs(sessionId: "s", burstId: "b", readings: [reading(0, 0)], burstEndedAt: now)
        let burst = try XCTUnwrap(inputs["burst"] as? [String: Any])
        XCTAssertEqual(burst["burst_id"] as? String, "b")
        XCTAssertEqual((burst["readings"] as? [Any])?.count, 0)
    }

    func test_theResultIsReadFromCheckInAtTheTopLevel() throws {
        let view = try FlowRunView.decode([
            "flowRun": ["id": "fr_1", "state": "in_progress", "environment": "production", "pendingAction": NSNull()],
            "check_in": ["result": "counted", "unit_date": "2027-01-15", "message_key": "check_in.counted"],
        ])
        XCTAssertEqual(view.checkIn, CheckInResult(result: "counted", unitDate: "2027-01-15", messageKey: "check_in.counted"))
        XCTAssertEqual(view.checkIn?.message, "Check-in counted. Thank you.")
        let plain = try FlowRunView.decode(["flowRun": ["id": "fr_1", "state": "in_progress", "environment": "production"]])
        XCTAssertNil(plain.checkIn)
        XCTAssertNotNil(CheckInResult.decode(["result": "not_at_place", "message_key": "check_in.not_at_place"])?.message)
        XCTAssertEqual(CheckInResult.decode(["result": "x"])?.messageKey, "check_in.x")
    }

    func test_theFaceInitSessionSaysCheckIn_andTheFaceStepSaysNothing() async throws {
        let captured = LockedBox<URLRequest>()
        let body: [String: Any] = [
            "session_id": "s", "session_token": "t", "nonce": "n",
            "policy": [:], "upload": [:],
        ]
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "tok", apiBaseURL: URL(string: "https://api.usesense.ai")!) { request in
            captured.set(request)
            return (try JSONSerialization.data(withJSONObject: body), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        _ = try? await client.initSession(toolId: "residency_digital", deviceBinding: nil, purpose: CheckInCapture.purpose)
        var sent = try JSONSerialization.jsonObject(with: captured.value!.httpBody!) as? [String: Any]
        XCTAssertEqual(sent?["purpose"] as? String, "check_in")
        _ = try? await client.initSession(toolId: "face", deviceBinding: nil)
        sent = try JSONSerialization.jsonObject(with: captured.value!.httpBody!) as? [String: Any]
        XCTAssertNil(sent?["purpose"])
    }

    func test_burstIdsAreFreshUuidV4s() {
        let a = CheckInCapture.newBurstId()
        XCTAssertNotEqual(a, CheckInCapture.newBurstId())
        let uuid = try? XCTUnwrap(UUID(uuidString: a))
        XCTAssertNotNil(uuid)
        XCTAssertEqual(Array(a)[14], "4", "version 4")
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
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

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

    /// I1: a burst is aged against its own end, not the submit. A selfie
    /// that takes two minutes must not drop the burst's readings.
    func test_aBurstIsAgedAgainstItsOwnEnd_notTheSubmit() throws {
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let fixer = makeFixer(FakeManager())
        let collector = LocationBurstCollector(fixer: fixer, now: { clock })
        collector.start(timeoutMs: 20_000, accuracyTargetM: nil)
        fixer.handleLocations([CLLocation(coordinate: .init(latitude: 6.64, longitude: 3.37), altitude: 0, horizontalAccuracy: 12, verticalAccuracy: 0, timestamp: Date())])
        let readingAt = try XCTUnwrap(collector.readings.first?.timestamp)
        clock = readingAt.addingTimeInterval(15)
        scheduled.forEach { $0.perform() } // the burst's budget runs out
        XCTAssertEqual(collector.endedAt, clock, "the end is stamped when the burst ends")
        clock = clock.addingTimeInterval(120) // the selfie takes two minutes
        collector.cancel()
        XCTAssertEqual(collector.endedAt, readingAt.addingTimeInterval(15), "a later cancel does not move the end")
        let inputs = CheckInCapture.buildInputs(
            sessionId: "s", burstId: "b", readings: collector.readings, burstEndedAt: try XCTUnwrap(collector.endedAt)
        )
        XCTAssertEqual(((inputs["burst"] as? [String: Any])?["readings"] as? [Any])?.count, 1)
        // Aged against the submit instead, the reading would have been dropped.
        XCTAssertEqual((CheckInCapture.burst(id: "b", readings: collector.readings, endedAt: clock)["readings"] as? [Any])?.count, 0)
    }

    /// I6: the door photo reads its burst by time, so the collector logs
    /// every reading, including the ones the burst's best five passed over.
    func test_logsEveryReadingInArrivalOrder_notOnlyTheBestFive() {
        let fixer = makeFixer(FakeManager())
        let collector = LocationBurstCollector(fixer: fixer)
        collector.start(timeoutMs: 20_000, accuracyTargetM: nil)
        let t = Date()
        let accuracies: [Double] = [5, 6, 7, 8, 9, 40, -1]
        fixer.handleLocations(accuracies.enumerated().map { i, acc in
            CLLocation(coordinate: .init(latitude: 6.64, longitude: 3.37), altitude: 0, horizontalAccuracy: acc, verticalAccuracy: 0,
                       timestamp: t.addingTimeInterval(Double(i) * 0.1))
        })
        XCTAssertEqual(collector.readings.count, 5, "the burst keeps its best five")
        XCTAssertEqual(collector.log.map(\.accuracyM), [5, 6, 7, 8, 9, 40], "the log keeps the sixth too; an invalid position is not logged")
        collector.cancel()
        XCTAssertEqual(collector.log.count, 6, "kept after cancel")
    }

    /// I8: location refused, or off on the phone, stops the check-in before
    /// the selfie; a burst that sampled and found nothing yet goes on.
    func test_aCheckInWithLocationRefusedOrOffStopsBeforeTheSelfie() {
        let denied = FakeManager()
        denied.authorizationStatus = .denied
        let refused = LocationBurstCollector(fixer: makeFixer(denied))
        refused.start(timeoutMs: 20_000, accuracyTargetM: nil)
        XCTAssertEqual(CheckInCapture.locationBlock(state: refused.lastUpdate?.state, sampled: refused.sampled), .denied)

        var env = LocationFixer.Environment()
        env.servicesEnabled = { done in done(false) }
        let off = LocationBurstCollector(fixer: LocationFixer(manager: FakeManager(), environment: env))
        off.start(timeoutMs: 20_000, accuracyTargetM: nil)
        XCTAssertEqual(CheckInCapture.locationBlock(state: off.lastUpdate?.state, sampled: off.sampled), .off)

        let allowed = LocationBurstCollector(fixer: makeFixer(FakeManager()))
        allowed.start(timeoutMs: 20_000, accuracyTargetM: nil)
        XCTAssertTrue(allowed.sampled)
        scheduled.forEach { $0.perform() } // sampled, found nothing, out of time
        XCTAssertEqual(allowed.lastUpdate?.state, .unavailable)
        XCTAssertNil(CheckInCapture.locationBlock(state: allowed.lastUpdate?.state, sampled: allowed.sampled),
                     "the server decides what an empty burst means")
        XCTAssertNil(CheckInCapture.locationBlock(state: .unconfirmed, sampled: true), "a simulated burst is the server's to judge")
        XCTAssertTrue(CheckInCapture.LocationBlock.denied.message.contains("Settings"))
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
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    func test_decodesTheDoorAction_andHoldsItToOneToThreePhotos() throws {
        let action = try PendingAction.decode(["kind": "capture", "capture": "door", "toolId": "residency_digital", "min_photos": 2, "max_photos": 9])
        XCTAssertEqual(action.doorSpec, (DoorPhotoCaptureSpec(toolId: "residency_digital", minPhotos: 2, maxPhotos: 3)))
        let contract = try PendingAction.decode(["kind": "capture", "capture": "door", "toolId": "address_capture", "min_photos": 1, "max_photos": 3])
        XCTAssertEqual(contract.doorSpec, (DoorPhotoCaptureSpec(toolId: "address_capture", minPhotos: 1, maxPhotos: 3)))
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
        // I6: the burst starts at the shutter, so nothing from before it.
        XCTAssertEqual(DoorPhotoCapture.readings([r(-11), r(-10), r(-3), r(0), r(9.9), r(10.5)], shutterAt: shutter).map(\.timestamp),
                       [shutter, shutter.addingTimeInterval(9.9)])
        // The camera's burst and the one started at "Use Photo" can both hold
        // a reading: it is sent once, oldest first.
        XCTAssertEqual(DoorPhotoCapture.readings([r(4), r(1), r(4)], shutterAt: shutter).map(\.timestamp),
                       [shutter.addingTimeInterval(1), shutter.addingTimeInterval(4)])
    }

    /// I6: "Use Photo" can come long after the shutter; the burst started
    /// then only covers what is left of the shutter's 10 seconds.
    func test_theBurstAfterUsePhotoOnlyRunsToTenSecondsAfterTheShutter() {
        let shutter = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(DoorPhotoCapture.remainingBurstMs(shutterAt: shutter, now: shutter.addingTimeInterval(4)), 6_000)
        XCTAssertEqual(DoorPhotoCapture.remainingBurstMs(shutterAt: shutter, now: shutter.addingTimeInterval(25)), 0)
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

    func test_advanceInputsAreExactlyTheContracts() throws {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        let inputs = DoorPhotoCapture.buildInputs([
            DoorPhotoCapture.Photo(documentId: "doc_1", capturedAt: t, burstId: "b1",
                                   readings: [LocationReading(latitude: 6.64, longitude: 3.37, accuracyM: 9, timestamp: t, simulated: false)],
                                   burstEndedAt: t),
            DoorPhotoCapture.Photo(documentId: "doc_2", capturedAt: t, burstId: "b2", readings: [], burstEndedAt: t),
        ], cameraError: .denied)
        XCTAssertEqual(Set(inputs.keys), ["capability", "photos"], "camera_error only when there are no photos")
        XCTAssertEqual(inputs["capability"] as? String, "photo")
        let photos = try XCTUnwrap(inputs["photos"] as? [[String: Any]])
        XCTAssertEqual(Set(photos[0].keys), ["document_id", "captured_at", "burst"])
        XCTAssertEqual(photos.map { $0["document_id"] as? String }, ["doc_1", "doc_2"])
        XCTAssertEqual(photos[0]["captured_at"] as? String, "2027-01-15T08:00:00.000Z")
        XCTAssertEqual(((photos[0]["burst"] as? [String: Any])?["readings"] as? [Any])?.count, 1)
        XCTAssertEqual((photos[1]["burst"] as? [String: Any])?["burst_id"] as? String, "b2", "an empty burst is still sent")
        XCTAssertEqual(((photos[1]["burst"] as? [String: Any])?["readings"] as? [Any])?.count, 0)
    }

    /// I1: each photo's burst is aged against that burst's end, so a photo
    /// taken minutes before Continue keeps its readings.
    func test_aPhotosBurstIsAgedAgainstItsOwnEnd() throws {
        let t = Date().addingTimeInterval(-600)
        let inputs = DoorPhotoCapture.buildInputs([
            DoorPhotoCapture.Photo(documentId: "doc_1", capturedAt: t, burstId: "b1",
                                   readings: [LocationReading(latitude: 6.64, longitude: 3.37, accuracyM: 9, timestamp: t.addingTimeInterval(2), simulated: false)],
                                   burstEndedAt: t.addingTimeInterval(10)),
        ])
        let photos = try XCTUnwrap(inputs["photos"] as? [[String: Any]])
        XCTAssertEqual(((photos[0]["burst"] as? [String: Any])?["readings"] as? [Any])?.count, 1)
    }

    /// I2 (R13): nothing on the door screen says the photos are blurred,
    /// and the text version moved on with the words.
    func test_theDoorScreenMakesNoBlurClaim_andItsTextVersionMovedOn() {
        for bullet in DoorPhotoCapture.explanationBullets {
            XCTAssertFalse(bullet.lowercased().contains("blur"), bullet)
        }
        XCTAssertEqual(AddressConsent.doorCapture.textVersion, "ios-door-capture-2")
    }

    /// I9: the camera overlay tells VoiceOver when the kind of reading
    /// changes, not every time the accuracy moves by a metre.
    @MainActor func test_theCameraOverlayAnnouncesAChangeOfKind_notEveryMetre() {
        let overlay = DoorCameraOverlay(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        var heard: [String] = []
        overlay.announce = { heard.append($0) }
        func ready(_ m: Double, approximate: Bool = false) -> LocationFixer.Update {
            LocationFixer.Update(fix: LocationFix(latitude: 6.64, longitude: 3.37, accuracyM: m, attested: false, simulated: false),
                                 state: .ready, approximate: approximate)
        }
        overlay.setAccuracy(LocationFixer.Update(fix: nil, state: .acquiring, approximate: false))
        overlay.setAccuracy(ready(30))
        overlay.setAccuracy(ready(22))
        overlay.setAccuracy(ready(14))
        XCTAssertEqual(overlay.accuracyText, "Location accurate to about 14 m", "the label still follows every change")
        overlay.setAccuracy(LocationFixer.Update(fix: nil, state: .denied, approximate: false))
        XCTAssertEqual(heard, ["Location accurate to about 30 m", "Location is off. The photo will be sent without it."])
    }

    func test_noPhotoPossible_sendsCameraErrorWithEmptyPhotos() throws {
        for error in [DoorPhotoCapture.CameraError.denied, .unavailable] {
            let inputs = DoorPhotoCapture.buildInputs([], cameraError: error)
            XCTAssertEqual(Set(inputs.keys), ["capability", "photos", "camera_error"])
            XCTAssertEqual(inputs["camera_error"] as? String, error.rawValue)
            XCTAssertEqual((inputs["photos"] as? [Any])?.count, 0)
        }
        XCTAssertEqual(DoorPhotoCapture.CameraError.denied.rawValue, "denied")
        XCTAssertEqual(DoorPhotoCapture.CameraError.unavailable.rawValue, "unavailable")
    }

    func test_cameraErrorFromTheDevice() {
        XCTAssertEqual(DoorPhotoCapture.cameraError(sourceAvailable: false, authorization: .authorized), .unavailable)
        XCTAssertEqual(DoorPhotoCapture.cameraError(sourceAvailable: true, authorization: .denied), .denied)
        XCTAssertEqual(DoorPhotoCapture.cameraError(sourceAvailable: true, authorization: .restricted), .denied)
        XCTAssertNil(DoorPhotoCapture.cameraError(sourceAvailable: true, authorization: .notDetermined), "the prompt comes after our screen")
        XCTAssertNil(DoorPhotoCapture.cameraError(sourceAvailable: true, authorization: .authorized))
    }

    func test_eachPhotoHasItsOwnBurstOfUpToTenSeconds() {
        XCTAssertEqual(DoorPhotoCapture.photoBurstMs, 10_000)
        XCTAssertEqual(DoorPhotoCapture.documentType, "frontage")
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
        let p = DoorPhotoCapture.Photo(documentId: "d", capturedAt: Date(), burstId: "b", readings: [], burstEndedAt: Date())
        for _ in 0..<3 { model.add(.init(thumbnail: UIImage(), photo: p)) }
        XCTAssertTrue(model.canContinue)
        XCTAssertFalse(model.canTakeMore)
        model.uploading = true
        XCTAssertFalse(model.canContinue, "not while a photo is still uploading")
    }

    @MainActor
    func test_withNoCamera_theIntroOffersToContinueWithoutPhotos() {
        let model = DoorPhotoModel(spec: DoorPhotoCaptureSpec())
        model.announce = { _ in }
        XCTAssertFalse(model.offersContinueWithoutPhotos)
        model.cameraError = .denied
        XCTAssertTrue(model.offersContinueWithoutPhotos)
        XCTAssertTrue(model.canContinue)
        model.add(.init(thumbnail: UIImage(), photo: DoorPhotoCapture.Photo(documentId: "d", capturedAt: Date(), burstId: "b", readings: [], burstEndedAt: Date())))
        XCTAssertFalse(model.offersContinueWithoutPhotos, "a photo was taken after all")
    }
}

/// D1: the App Attest assertion on a check-in, exactly as the contract's
/// "Attestation" section defines it.
final class CheckInAttestationTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private let nonce = "an_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG"
    private let burstId = "0b6f7c1e-8d1a-4c3b-9f2e-1a2b3c4d5e6f"
    private let sessionId = "sess_ABC"
    private var inputs: [String: Any] { ["session_id": sessionId, "burst": ["burst_id": burstId, "readings": [[String: Any]]()]] }

    private struct InvalidKey: Error {}

    private final class FakeService: AppAttestService {
        var isSupported = true
        var keys = 0
        var attestHashes: [Data] = []
        var assertionHashes: [Data] = []
        var assertionError: Error?
        /// Assertions refused as an invalid key, this many times.
        var invalidKeyAssertions = 0
        func generateKey() async throws -> String { keys += 1; return keys == 1 ? "a2V5LWlkLTAwMDE=" : "a2V5LWlkLTAwMDI=" }
        func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data { attestHashes.append(clientDataHash); return Data("attestation-object".utf8) }
        func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data {
            if invalidKeyAssertions > 0 { invalidKeyAssertions -= 1; throw InvalidKey() }
            if let assertionError { throw assertionError }
            assertionHashes.append(clientDataHash)
            return Data("assertion-object".utf8)
        }
    }

    private func attestor(_ service: FakeService?) -> CheckInAttestor {
        CheckInAttestor(service: service, store: Self.memoryStore(), isInvalidKey: { $0 is InvalidKey })
    }

    static func memoryStore() -> AppAttestKeyStore {
        AppAttestKeyStore(keyId: InMemoryAddressSecretStorage(), attestation: InMemoryAddressSecretStorage(),
                          registration: InMemoryAddressSecretStorage())
    }

    private func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    /// FS1: the contract's worked example, pinned. R is formatted with the
    /// POSIX locale whatever the device's locale.
    func test_theContractsWorkedExample() throws {
        let readings: [[String: Any]] = [
            ["lat": 6.601234, "lng": 3.351511, "accuracy_m": 12.5, "captured_at": "2026-12-01T19:00:01.000Z", "mock": false],
            ["lat": -0.5, "lng": 3.35, "accuracy_m": NSNull(), "captured_at": "2026-12-01T19:00:02.000Z"],
        ]
        let r = CheckInAttestation.readingsText(readings)
        XCTAssertEqual(r, "6.601234,3.351511,12.5,2026-12-01T19:00:01.000Z,0\n-0.500000,3.350000,,2026-12-01T19:00:02.000Z,")
        XCTAssertEqual(hex(CheckInAttestation.sha256(r)), "67637819fe0543c5b958f05221043072296de4d1d125ead0f7d68bd04cb2f3fa")
        let d = CheckInAttestation.attestedData(nonce: "an_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", burstId: "3f2b8c1e-9a4d-4e7b-8c2a-1d5e6f7a8b9c",
                                                sessionId: "ses_7Qx2Lm9Pz", readingsText: r)
        XCTAssertEqual(d, "an_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA|3f2b8c1e-9a4d-4e7b-8c2a-1d5e6f7a8b9c|ses_7Qx2Lm9Pz|67637819fe0543c5b958f05221043072296de4d1d125ead0f7d68bd04cb2f3fa")
        XCTAssertEqual(hex(CheckInAttestation.clientDataHash(nonce: "an_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", burstId: "3f2b8c1e-9a4d-4e7b-8c2a-1d5e6f7a8b9c",
                                                             sessionId: "ses_7Qx2Lm9Pz", readingsText: r)),
                       "5326645ffe826081e9f2d65902f0973ff4311b2e5b9fe2ea50faf47e5f1eed21")
        XCTAssertEqual(CheckInAttestation.readingsText([]), "", "no readings: R is empty")
        XCTAssertEqual(CheckInAttestation.readingsText([["lat": 1.0, "lng": 2.0, "accuracy_m": 3.0, "captured_at": "t", "mock": true]]),
                       "1.000000,2.000000,3.0,t,1")
    }

    /// FS1: the readings go rounded, so the server's formatting of what it
    /// parses gives back the same R; R comes from the readings as sent.
    func test_readingsAreSentRounded_andRIsBuiltFromWhatIsSent() throws {
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        let sent = CheckInCapture.reading(LocationReading(latitude: 6.60123449, longitude: -3.35151151, accuracyM: 12.46, timestamp: t, simulated: false, simulationKnown: true))
        XCTAssertEqual(sent["lat"] as? Double, 6.601234)
        XCTAssertEqual(sent["lng"] as? Double, -3.351512)
        XCTAssertEqual(sent["accuracy_m"] as? Double, 12.5)
        XCTAssertEqual(CheckInCapture.rounded(-0.0000001, places: 6).sign, .plus, "never -0")
        let body = try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: sent)) as? [String: Any]
        XCTAssertEqual(CheckInAttestation.readingsText([try XCTUnwrap(body)]), "6.601234,-3.351512,12.5,2027-01-15T08:00:00.000Z,0",
                       "the text after a JSON round trip is the same")
    }

    func test_RIsTheSameInAnyLocale() {
        // String(format:) without a locale is the C locale today; the POSIX
        // locale is pinned so a comma-decimal locale can never leak in.
        let r = [["lat": 6.5, "lng": 3.25, "accuracy_m": 1234.5, "captured_at": "t"] as [String: Any]]
        XCTAssertEqual(CheckInAttestation.readingsText(r), "6.500000,3.250000,1234.5,t,")
        XCTAssertEqual(CheckInAttestation.fixed(1234567.25, places: 1), "1234567.2", "no grouping")
    }

    func test_theNonceShape_andANonceTooCloseToItsExpiryIsNotUsed() {
        XCTAssertTrue(CheckInAttestation.isNonce(nonce))
        for bad in ["an_short", "xx_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG", "an_abcdefghijklmnopqrstuvwxyz0123456789ABCDE=G"] {
            XCTAssertFalse(CheckInAttestation.isNonce(bad), bad)
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(CheckInAttestation.usableNonce(nonce, expiresAt: now.addingTimeInterval(300), now: now), nonce)
        XCTAssertNil(CheckInAttestation.usableNonce(nonce, expiresAt: now.addingTimeInterval(5), now: now))
        XCTAssertNil(CheckInAttestation.usableNonce(nil, expiresAt: nil, now: now))
    }

    func test_inARun_anExpiredNonceIsReplacedByTheNewestFromRereadingTheRun() async {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var spec = CheckInCaptureSpec()
        spec.attestationNonce = nonce
        spec.attestationNonceExpiresAt = now.addingTimeInterval(-1)
        var fresh = CheckInCaptureSpec()
        fresh.attestationNonce = "an_ZYXWVUTSRQPONMLKJIHGFEDCBA9876543210zyxwvut"
        fresh.attestationNonceExpiresAt = now.addingTimeInterval(600)
        var rereads = 0
        let used = await CheckInAttestation.runNonce(spec, now: now) { rereads += 1; return fresh }
        XCTAssertEqual(used, fresh.attestationNonce)
        XCTAssertEqual(rereads, 1)
        spec.attestationNonceExpiresAt = now.addingTimeInterval(600)
        let kept = await CheckInAttestation.runNonce(spec, now: now) { rereads += 1; return fresh }
        XCTAssertEqual(kept, nonce, "a live nonce is used as it is")
        XCTAssertEqual(rereads, 1)
    }

    /// FS6: a slow re-read of the run is inside the attestation's deadline,
    /// so it cannot hold the check-in up.
    func test_aSlowNonceRereadIsBoundedByTheDeadline() async {
        let a = attestor(FakeService())
        let nonce = self.nonce
        let started = Date()
        let out = await a.attach(to: inputs, nonce: {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            return nonce
        }, scope: "s", timeout: 0.3) { _, _ in }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertNil(out["attestation"])
        XCTAssertEqual(out["session_id"] as? String, sessionId)
    }

    func test_registersOncePerScope_thenAssertsOverH_andSendsTheContractsInput() async throws {
        let service = FakeService()
        let attestor = attestor(service)
        let registrations = LockedBox<[String]>()
        registrations.set([])
        let register: CheckInAttestor.Register = { keyId, attestation in
            registrations.set((registrations.value ?? []) + ["\(keyId) \(attestation)"])
        }
        let nonce = self.nonce
        let out = await attestor.attach(to: inputs, nonce: { nonce }, scope: "window:w1", register: register)
        let attestation = try XCTUnwrap(out["attestation"] as? [String: Any])
        XCTAssertEqual(Set(attestation.keys), ["kind", "nonce", "token", "key_id"])
        XCTAssertEqual(attestation["kind"] as? String, "app_attest")
        XCTAssertEqual(attestation["nonce"] as? String, nonce)
        XCTAssertEqual(attestation["key_id"] as? String, "a2V5LWlkLTAwMDE=")
        XCTAssertEqual(attestation["token"] as? String, Data("assertion-object".utf8).base64EncodedString())
        XCTAssertEqual(service.assertionHashes, [CheckInAttestation.clientDataHash(nonce: nonce, burstId: burstId, sessionId: sessionId, readingsText: "")])
        XCTAssertEqual(hex(service.assertionHashes[0]), "efc1c857176c7f5c2a69cf13a7a8cb777d18ceb799ad17f2aff2d5945ba43be7", "H over the burst id and session id as sent, R empty")
        XCTAssertEqual(service.attestHashes, [CheckInAttestation.registrationClientDataHash(keyId: "a2V5LWlkLTAwMDE=")])
        XCTAssertEqual(registrations.value, ["a2V5LWlkLTAwMDE= \(Data("attestation-object".utf8).base64EncodedString())"])

        _ = await attestor.attach(to: inputs, nonce: { nonce }, scope: "window:w1", register: register)
        XCTAssertEqual(registrations.value?.count, 1, "registered once per scope")
        _ = await attestor.attach(to: inputs, nonce: { nonce }, scope: "window:w2", register: register)
        XCTAssertEqual(registrations.value?.count, 2, "another window may be another organisation")
        XCTAssertEqual(service.attestHashes.count, 1, "Apple attests the key once; the attestation is reused")
        XCTAssertEqual(service.keys, 1)
    }

    func test_theAssertionCoversTheReadingsSent() async throws {
        let service = FakeService()
        let nonce = self.nonce
        let withReading: [String: Any] = ["session_id": sessionId, "burst": ["burst_id": burstId, "readings": [
            ["lat": 6.601234, "lng": 3.351511, "accuracy_m": 12.5, "captured_at": "2026-12-01T19:00:01.000Z", "mock": false],
        ]]]
        _ = await attestor(service).attach(to: withReading, nonce: { nonce }, scope: "s") { _, _ in }
        XCTAssertEqual(service.assertionHashes, [CheckInAttestation.clientDataHash(
            nonce: nonce, burstId: burstId, sessionId: sessionId, readingsText: "6.601234,3.351511,12.5,2026-12-01T19:00:01.000Z,0")])
    }

    func test_neverBlocks_withoutSupportANonceOrAnAssertion() async {
        let unsupported = FakeService()
        unsupported.isSupported = false
        let nonce = self.nonce
        let r1 = await attestor(unsupported).attach(to: inputs, nonce: { nonce }, scope: "s") { _, _ in }
        XCTAssertNil(r1["attestation"], "a simulator or an unsupported device sends the check-in without one")
        XCTAssertEqual(unsupported.keys, 0)

        let service = FakeService()
        let b = attestor(service)
        let r2 = await b.attach(to: inputs, nonce: { nil }, scope: "s") { _, _ in }
        XCTAssertNil(r2["attestation"], "no nonce, no attestation")
        service.assertionError = URLError(.timedOut)
        let r3 = await b.attach(to: inputs, nonce: { nonce }, scope: "s") { _, _ in throw URLError(.notConnectedToInternet) }
        XCTAssertNil(r3["attestation"])
        XCTAssertEqual(r3["session_id"] as? String, sessionId, "the check-in itself is unchanged")
    }

    /// FS5: after a reinstall the stored key is invalid; the key is replaced
    /// and the same check-in is attested with the new one.
    func test_aKeyGoneAfterAReinstallIsReplacedAndTheCheckInStillAttested() async {
        let service = FakeService()
        service.invalidKeyAssertions = 1
        let made = await attestor(service).attestation(nonce: nonce, burstId: burstId, sessionId: sessionId, readingsText: "", scope: "s") { _, _ in }
        XCTAssertEqual(made?["key_id"] as? String, "a2V5LWlkLTAwMDI=", "retried once with a new key")
        XCTAssertEqual(service.keys, 2)
        XCTAssertEqual(service.attestHashes.count, 2, "the new key is registered")
    }

    func test_aKeyTheServerRefusesIsReplacedAndRetriedOnce() async {
        let service = FakeService()
        let refusals = LockedBox<Int>()
        refusals.set(0)
        let made = await attestor(service).attestation(nonce: nonce, burstId: burstId, sessionId: sessionId, readingsText: "", scope: "s") { _, _ in
            refusals.set((refusals.value ?? 0) + 1)
            if refusals.value == 1 { throw FlowError(code: .unknown, message: "bad", serverCode: "attestation_invalid") }
        }
        XCTAssertEqual(made?["key_id"] as? String, "a2V5LWlkLTAwMDI=", "a new key, registered afresh, same check-in")
        let never = FakeService()
        let none = await attestor(never).attestation(nonce: nonce, burstId: burstId, sessionId: sessionId, readingsText: "", scope: "s") { _, _ in
            throw FlowError(code: .unknown, message: "bad", serverCode: "attestation_invalid")
        }
        XCTAssertNil(none, "only once: a second refusal sends the check-in without")
        XCTAssertEqual(never.keys, 2)
    }

    func test_theRegistrationRoutesAndTheOutOfRunNonce() async throws {
        let captured = LockedBox<URLRequest>()
        let run = FlowsClient(flowRunId: "run_1", sdkToken: "sdk_tok", apiBaseURL: URL(string: "https://api.usesense.ai")!) { request in
            captured.set(request)
            return (Data("{\"registered\":true,\"environment\":\"production\"}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        try await run.registerAppAttestKey(keyId: "a2V5LWlkLTAwMDE=", attestation: "YXR0")
        var r = try XCTUnwrap(captured.value)
        XCTAssertEqual(r.url?.path, "/v1/sdk/flow-runs/run_1/address/attestation/app-attest-key")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: r.httpBody!) as? [String: String], ["key_id": "a2V5LWlkLTAwMDE=", "attestation": "YXR0"])

        let token = AddressToken(token: "obs_1", tokenType: "observation", windowId: "win_1", claimId: nil, expiresAt: nil, firstSeenAt: Date(), apiBaseURL: "https://api.usesense.ai")
        let window = AddressModuleClient(baseURL: URL(string: "https://api.usesense.ai")!) { request in
            captured.set(request)
            let body: [String: Any] = request.url!.path.hasSuffix("init-session")
                ? ["session_id": "sess_1", "session_token": "t", "nonce": "n", "policy": ["requires_audio": false, "requires_stepup": false, "challenge_type": "none"] as [String: Any],
                   "upload": ["max_frames": 30, "target_fps": 3, "capture_duration_ms": 8000] as [String: Any], "environment": "sandbox",
                   "attestation_nonce": "an_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG", "attestation_nonce_expires_at": "2027-01-15T08:10:00Z"]
                : ["registered": true, "environment": "development"]
            return (try JSONSerialization.data(withJSONObject: body), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        try await window.registerAppAttestKey(token: token, keyId: "a2V5LWlkLTAwMDE=", attestation: "YXR0")
        r = try XCTUnwrap(captured.value)
        XCTAssertEqual(r.url?.path, "/v1/address/windows/win_1/attestation/app-attest-key")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Bearer obs_1")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: r.httpBody!) as? [String: String], ["key_id": "a2V5LWlkLTAwMDE=", "attestation": "YXR0"])
        if let started = try? await window.checkInInitSession(token: token) {
            XCTAssertEqual(started.attestationNonce, "an_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG")
            XCTAssertEqual(started.attestationNonceExpiresAt, Date(timeIntervalSince1970: 1_800_000_600))
            XCTAssertEqual(started.environment, "sandbox")
        } else {
            XCTFail("init-session did not decode")
        }
    }
}

/// FS2: a refused try never ends the run, and the consent grant is answered
/// before the step that needs it is sent.
@MainActor
final class CheckInRefusalTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private enum Failure: Error { case offline }

    func test_theRefusalsOfOneTryAreKnown_andNothingElse() {
        for code in ["consent_required", "session_invalid", "session_used", "window_ended"] {
            XCTAssertNotNil(CheckInRefusal.notice(for: FlowError(code: .unknown, message: "", serverCode: code)), code)
        }
        for code in ["invalid_input", "bad_burst", "forbidden", "rate_limited"] {
            XCTAssertNil(CheckInRefusal.notice(for: FlowError(code: .unknown, message: "", serverCode: code)), code)
        }
        XCTAssertNil(CheckInRefusal.notice(for: FlowError(code: .tokenExpired, message: "")))
    }

    func test_a403ConsentRequiredIsNotABadToken() {
        XCTAssertNotEqual(FlowsClient.translate(status: 403, code: "consent_required", message: "").code, .tokenInvalid)
        XCTAssertEqual(FlowsClient.translate(status: 403, code: "consent_required", message: "").serverCode, "consent_required")
        XCTAssertEqual(FlowsClient.translate(status: 403, code: nil, message: "").code, .tokenInvalid, "other 403s are unchanged")
    }

    func test_theGrantIsAwaitedBeforeTheStepIsSent() async {
        var recorded = 0
        let gate = ConsentGate { _ in
            try await Task.sleep(nanoseconds: 200_000_000)
            recorded += 1
        }
        gate.start(AddressConsent.checkIn)
        XCTAssertEqual(recorded, 0)
        let ok = await gate.ensure(AddressConsent.checkIn)
        XCTAssertTrue(ok)
        XCTAssertEqual(recorded, 1, "answered before ensure returns, and not sent twice")
        _ = await gate.ensure(AddressConsent.checkIn)
        XCTAssertEqual(recorded, 1)
    }

    func test_aFailedGrantIsRetriedOnce_thenReported() async {
        var calls = 0
        let flaky = ConsentGate { _ in calls += 1; if calls == 1 { throw Failure.offline } }
        flaky.start(AddressConsent.doorCapture)
        let retried = await flaky.ensure(AddressConsent.doorCapture)
        XCTAssertTrue(retried)
        XCTAssertEqual(calls, 2)

        var downCalls = 0
        let down = ConsentGate { _ in downCalls += 1; throw Failure.offline }
        down.start(AddressConsent.checkIn)
        let failed = await down.ensure(AddressConsent.checkIn)
        XCTAssertFalse(failed, "the caller shows an inline error")
        XCTAssertEqual(downCalls, 2, "tried once more, no more")
    }

    func test_afterConsentRequiredTheGrantIsRecordedAgain() async {
        var calls = 0
        let gate = ConsentGate { _ in calls += 1 }
        _ = await gate.ensure(AddressConsent.checkIn)
        gate.forget(AddressConsent.checkIn)
        _ = await gate.ensure(AddressConsent.checkIn)
        XCTAssertEqual(calls, 2)
    }
}


#if canImport(DeviceCheck) && canImport(CryptoKit)
import CryptoKit

/// "One phone for the burst and the selfie": the check-in's attestation
/// key_id is the key the face capture attests and signs its binding v2
/// assertion with, for one install and organisation, and a key reset gives
/// both the same new key.
final class SharedAppAttestKeyTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private let nonce = "an_abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG"
    private let digest = String(repeating: "ab", count: 32)
    private struct InvalidKey: Error {}

    /// Thread-safe: the face capture and the check-in may call at once.
    private final class Service: AppAttestService, @unchecked Sendable {
        private let lock = NSLock()
        private var _keys = 0
        private var _attested: [(String, Data)] = []
        private var _asserted: [(String, Data)] = []
        private var _invalidKeyAssertions = 0
        var generateDelayNs: UInt64 = 0
        var isSupported = true
        var keys: Int { lock.lock(); defer { lock.unlock() }; return _keys }
        var attested: [(String, Data)] { lock.lock(); defer { lock.unlock() }; return _attested }
        var asserted: [(String, Data)] { lock.lock(); defer { lock.unlock() }; return _asserted }
        func refuseNextAssertionAsInvalidKey() { lock.lock(); _invalidKeyAssertions += 1; lock.unlock() }

        func generateKey() async throws -> String {
            if generateDelayNs > 0 { try? await Task.sleep(nanoseconds: generateDelayNs) }
            lock.lock(); defer { lock.unlock() }
            _keys += 1
            return Data("key-\(_keys)".utf8).base64EncodedString()
        }
        func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data {
            lock.lock(); defer { lock.unlock() }
            _attested.append((keyId, clientDataHash))
            return Data("attestation-of-\(keyId)".utf8)
        }
        func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data {
            lock.lock(); defer { lock.unlock() }
            if _invalidKeyAssertions > 0 { _invalidKeyAssertions -= 1; throw InvalidKey() }
            _asserted.append((keyId, clientDataHash))
            return Data("assertion-\(_asserted.count)".utf8)
        }
    }

    private func pair(_ service: Service, _ store: AppAttestKeyStore) -> (AppAttestManager, CheckInAttestor) {
        (AppAttestManager(service: service, store: store, isInvalidKey: { $0 is InvalidKey }),
         CheckInAttestor(service: service, store: store, isInvalidKey: { $0 is InvalidKey }))
    }

    private func checkIn(_ attestor: CheckInAttestor, registrations: LockedBox<[String]>? = nil) async -> [String: Any]? {
        await attestor.attestation(nonce: nonce, burstId: "burst-1", sessionId: "ses_1", readingsText: "", scope: "window:w1") { keyId, _ in
            registrations?.set((registrations?.value ?? []) + [keyId])
        }
    }

    private func sha(_ s: String) -> Data { Data(SHA256.hash(data: Data(s.utf8))) }

    /// The usual order: the selfie (session assertion N, binding v2 assertion
    /// N+1), then the check-in (N+2), all with one key. The face capture's
    /// attestation registered the key with this organisation, so the
    /// registration route (which could not verify it) is not called.
    func test_theCheckInSignsWithTheKeyTheFaceCapturesBindingV2Used() async throws {
        let service = Service()
        let store = CheckInAttestationTests.memoryStore()
        let (manager, attestor) = pair(service, store)

        let fields = await manager.getAttestFields(sessionNonce: "session-nonce")
        let faceKey = try XCTUnwrap(fields["app_attest_key_id"] as? String)
        XCTAssertNotNil(fields["app_attest_attestation"])
        XCTAssertNotNil(fields["app_attest_assertion"])
        _ = try await manager.generateAssertion(keyId: faceKey, clientData: digest)

        let registrations = LockedBox<[String]>()
        registrations.set([])
        let checkedIn = await checkIn(attestor, registrations: registrations)
        let made = try XCTUnwrap(checkedIn)
        XCTAssertEqual(made["key_id"] as? String, faceKey, "the check-in's key_id is the face capture's binding v2 key")
        XCTAssertEqual(service.keys, 1, "one key per install")
        XCTAssertEqual(service.attested.count, 1, "Apple attests the key once")
        XCTAssertEqual(registrations.value, [], "attested by the face capture: counts as registered")

        let asserted = service.asserted
        XCTAssertEqual(asserted.map(\.0), [faceKey, faceKey, faceKey])
        XCTAssertEqual(asserted.map(\.1), [
            sha("session-nonce"), sha(digest),
            CheckInAttestation.clientDataHash(nonce: nonce, burstId: "burst-1", sessionId: "ses_1", readingsText: ""),
        ], "session assertion, then binding v2, then the check-in: the counter only goes up")
    }

    /// A check-in that finds no key makes, attests and registers it; the next
    /// face capture uses that key and its kept attestation, never a second.
    func test_aKeyTheCheckInMadeIsTheFaceCapturesKey() async throws {
        let service = Service()
        let store = CheckInAttestationTests.memoryStore()
        let (manager, attestor) = pair(service, store)
        let registrations = LockedBox<[String]>()
        registrations.set([])

        let checkedIn = await checkIn(attestor, registrations: registrations)
        let made = try XCTUnwrap(checkedIn)
        let key = try XCTUnwrap(made["key_id"] as? String)
        XCTAssertEqual(registrations.value, [key])
        XCTAssertEqual(service.attested.map(\.1), [CheckInAttestation.registrationClientDataHash(keyId: key)])

        let fields = await manager.getAttestFields(sessionNonce: "session-nonce")
        XCTAssertEqual(fields["app_attest_key_id"] as? String, key)
        XCTAssertEqual(fields["app_attest_attestation"] as? String, Data("attestation-of-\(key)".utf8).base64EncodedString(),
                       "the kept attestation, not a second attestKey")
        XCTAssertEqual(service.attested.count, 1)
        XCTAssertEqual(service.keys, 1)
        let attestedKey = await manager.attestedKeyId()
        XCTAssertEqual(attestedKey, key, "a face capture whose attest fields timed out still binds with it")
    }

    /// A lost key (DCError.invalidKey after a reinstall or restore) found by
    /// either side is replaced once, and both use the new key.
    func test_aKeyResetGivesTheFaceCaptureAndTheCheckInOneNewKey() async throws {
        let service = Service()
        let store = CheckInAttestationTests.memoryStore()
        let (manager, attestor) = pair(service, store)

        let firstFields = await manager.getAttestFields(sessionNonce: "s1")
        let first = try XCTUnwrap(firstFields["app_attest_key_id"] as? String)

        // Lost, found by the check-in: replaced, and the same check-in made.
        service.refuseNextAssertionAsInvalidKey()
        let checkedIn = await checkIn(attestor)
        let made = try XCTUnwrap(checkedIn)
        let second = try XCTUnwrap(made["key_id"] as? String)
        XCTAssertNotEqual(second, first)
        let faceKey = await manager.getAttestFields(sessionNonce: "s2")["app_attest_key_id"] as? String
        XCTAssertEqual(faceKey, second, "the face capture uses the check-in's new key")

        // Lost, found by the face capture: rotated for the next session and
        // the next check-in alike.
        service.refuseNextAssertionAsInvalidKey()
        let refused = await manager.getAttestFields(sessionNonce: "s3")
        XCTAssertNil(refused["app_attest_assertion"])
        XCTAssertNil(store.keyId, "the lost key is forgotten")
        let thirdIn = await checkIn(attestor)
        let third = try XCTUnwrap(thirdIn?["key_id"] as? String)
        XCTAssertNotEqual(third, second)
        let faceKey3 = await manager.getAttestFields(sessionNonce: "s4")["app_attest_key_id"] as? String
        XCTAssertEqual(faceKey3, third)
        XCTAssertEqual(service.keys, 3)
    }

    /// A face capture still making the key when the check-in starts is
    /// waited for: one key, one attestation.
    func test_theFaceCaptureAndACheckInAtOnceMakeOneKey() async throws {
        let service = Service()
        service.generateDelayNs = 200_000_000
        let store = CheckInAttestationTests.memoryStore()
        let (manager, attestor) = pair(service, store)
        async let face = manager.getAttestFields(sessionNonce: "session-nonce")
        async let made = checkIn(attestor)
        let (fields, input) = await (face, made)
        XCTAssertEqual(service.keys, 1)
        XCTAssertEqual(service.attested.count, 1)
        XCTAssertEqual(input?["key_id"] as? String, fields["app_attest_key_id"] as? String)
    }

    /// No App Attest (a simulator, an old device): nothing changes, no key.
    func test_withoutAppAttestNeitherSideMakesAKey() async {
        let service = Service()
        service.isSupported = false
        let store = CheckInAttestationTests.memoryStore()
        let (manager, attestor) = pair(service, store)
        let fields = await manager.getAttestFields(sessionNonce: "s")
        XCTAssertEqual(fields["app_attest_supported"] as? Bool, false)
        XCTAssertNil(fields["app_attest_key_id"])
        let made = await checkIn(attestor)
        XCTAssertNil(made)
        XCTAssertEqual(service.keys, 0)
        let attestedKey = await manager.attestedKeyId()
        XCTAssertNil(attestedKey)
    }

    /// The face capture and the check-in read the same Keychain items.
    func test_theSharedStoreIsTheDeepSenseKeychainKey() {
        let store = AppAttestKeyStore.shared
        XCTAssertTrue(store.keyIdStorage is KeychainHelperSecretStorage)
        XCTAssertTrue(store.attestationStorage is KeychainHelperSecretStorage)
    }
}
#endif
