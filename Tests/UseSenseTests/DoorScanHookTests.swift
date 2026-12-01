import XCTest
@_spi(UseSenseAR) @testable import UseSenseSDK

/// A provider standing in for UseSenseAR.
final class FakeDoorScanProvider: DoorScanProvider {
    var capability = "scan"
    var offered: [Data] = []
    var scans: [(Data, FlowsClient?, [String]?)] = []
    func offers(_ scan: Data) -> Bool {
        offered.append(scan)
        let block = (try? JSONSerialization.jsonObject(with: scan)) as? [String: Any]
        return capability != "photo" && ((block?["retries_left"] as? NSNumber)?.intValue ?? 0) > 0
    }
    func scan(from presenter: UIViewController, scan: Data, run: FlowsClient?, window: [String]?, done: @escaping (Bool) -> Void) {
        scans.append((scan, run, window))
        done(false)
    }
}

/// Phase 2b: the core's discovery hook. Without UseSenseAR the core
/// behaves as Phase 1 (photos, no door_scan_v1).
final class DoorScanHookTests: XCTestCase {
    var saved: DoorScanProvider?
    override func setUp() { saved = UseSenseDoorScan.provider; UseSenseDoorScan.provider = nil }
    override func tearDown() { UseSenseDoorScan.provider = saved }

    let host = FlowRunnerCapability.Host(hasLocationPurposeString: true, hasCameraPurposeString: true, hasFrontCamera: true, hasRearCamera: true)

    func testNoProviderReportsPhotoAndNoScanCapability() {
        XCTAssertEqual(UseSenseDoorScan.capability, "photo")
        XCTAssertFalse(UseSenseDoorScan.offers(Data("{\"retries_left\":2}".utf8)))
        let caps = FlowRunnerCapability.declared(host: host)
        XCTAssertTrue(caps.contains("door_photo_v1"))
        XCTAssertFalse(caps.contains("door_scan_v1"))
    }

    func testScanAnnouncedOnlyWhenTheProviderCanScan() {
        var h = host
        h.canScan = true
        XCTAssertTrue(FlowRunnerCapability.declared(host: h).contains("door_scan_v1"))
        XCTAssertTrue(FlowRunnerCapability.declared(host: h).contains("door_photo_v1"))
        // No rear camera or camera purpose string: neither door kind.
        h.hasRearCamera = false
        XCTAssertFalse(FlowRunnerCapability.declared(host: h).contains("door_scan_v1"))
    }

    func testCurrentHostReadsTheProvider() {
        let fake = FakeDoorScanProvider()
        UseSenseDoorScan.provider = fake
        XCTAssertTrue(FlowRunnerCapability.currentHost.canScan)
        fake.capability = "scan_depth"
        XCTAssertEqual(UseSenseDoorScan.capability, "scan_depth")
        fake.capability = "photo"
        XCTAssertFalse(FlowRunnerCapability.currentHost.canScan)
    }

    func testOfferAsksTheProviderWithTheBlock() {
        let fake = FakeDoorScanProvider()
        UseSenseDoorScan.provider = fake
        XCTAssertFalse(UseSenseDoorScan.offers(nil))
        XCTAssertTrue(fake.offered.isEmpty)
        let spec = DoorPhotoCaptureSpec.decode(["kind": "capture", "capture": "door", "min_photos": 1, "max_photos": 3,
                                                "scan": ["min_path_m": 5, "max_path_m": 150, "retries_left": 2]])
        XCTAssertTrue(UseSenseDoorScan.offers(spec.scan))
        let block = try? JSONSerialization.jsonObject(with: fake.offered[0]) as? [String: Any]
        XCTAssertEqual((block?["max_path_m"] as? NSNumber)?.intValue, 150)
        let none = DoorPhotoCaptureSpec.decode(["kind": "capture", "capture": "door", "scan": ["retries_left": 0]])
        XCTAssertFalse(UseSenseDoorScan.offers(none.scan))
    }

    /// Phase 1 photo behaviour is unchanged: same spec, same inputs.
    func testPhotoActionWithoutScanIsPhase1() {
        let spec = DoorPhotoCaptureSpec.decode(["kind": "capture", "capture": "door", "toolId": "residency_digital", "min_photos": 1, "max_photos": 3])
        XCTAssertNil(spec.scan)
        XCTAssertEqual(spec, DoorPhotoCaptureSpec(toolId: "residency_digital", minPhotos: 1, maxPhotos: 3))
        XCTAssertEqual(PendingAction.decodeLenient(["kind": "capture", "capture": "door", "min_photos": 1, "max_photos": 3]),
                       .captureDoorPhoto(spec: DoorPhotoCaptureSpec()))
        let inputs = DoorPhotoCapture.buildInputs([], cameraError: .denied)
        XCTAssertEqual(Set(inputs.keys), ["capability", "photos", "camera_error"])
        XCTAssertEqual(inputs["capability"] as? String, "photo")
    }

    func testAdvanceDoorObjectDecodes() throws {
        let view = try FlowRunView.decode([
            "flowRun": ["id": "fr", "state": "pending", "environment": "sandbox"],
            "door": ["outcome": "rescan", "retries_left": 1, "rescan_allowed": true],
        ])
        XCTAssertEqual(view.door?["outcome"] as? String, "rescan")
        XCTAssertNil(try FlowRunView.decode(["flowRun": ["id": "fr", "state": "pending", "environment": "sandbox"]]).door)
    }

    func testProgressCarriesTheDoorScanBlock() throws {
        let p = try XCTUnwrap(AddressProgress.decode([
            "window_id": "w", "next_action": ["kind": "door_capture", "scan": ["retries_left": 1]],
        ]))
        let block = try XCTUnwrap(p.nextAction.scan.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual((block["retries_left"] as? NSNumber)?.intValue, 1)
        XCTAssertNil(AddressProgress.decode(["window_id": "w", "next_action": ["kind": "door_capture"]])?.nextAction.scan)
    }
}
