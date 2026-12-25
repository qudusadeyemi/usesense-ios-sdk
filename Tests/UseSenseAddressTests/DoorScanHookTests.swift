import XCTest
@_spi(UseSenseAddress) @testable import UseSenseSDK
@_spi(UseSenseAR) @testable import UseSenseAddress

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
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    var saved: DoorScanProvider?
    override func setUp() { saved = UseSenseDoorScan.provider; UseSenseDoorScan.provider = nil }
    override func tearDown() { UseSenseDoorScan.provider = saved }

    let host = AddressCapability.Host(hasLocationPurposeString: true, hasCameraPurposeString: true, hasFrontCamera: true, hasRearCamera: true)

    func testNoProviderReportsPhotoAndNoScanCapability() {
        XCTAssertEqual(UseSenseDoorScan.capability, "photo")
        XCTAssertFalse(UseSenseDoorScan.offers(Data("{\"retries_left\":2}".utf8)))
        let caps = AddressCapability.declared(host: host)
        XCTAssertTrue(caps.contains("door_photo_v1"))
        XCTAssertFalse(caps.contains("door_scan_v1"))
    }

    func testScanAnnouncedOnlyWhenTheProviderCanScan() {
        var h = host
        h.canScan = true
        XCTAssertTrue(AddressCapability.declared(host: h).contains("door_scan_v1"))
        XCTAssertTrue(AddressCapability.declared(host: h).contains("door_photo_v1"))
        // No rear camera or camera purpose string: neither door kind.
        h.hasRearCamera = false
        XCTAssertFalse(AddressCapability.declared(host: h).contains("door_scan_v1"))
    }

    func testCurrentHostReadsTheProvider() {
        let fake = FakeDoorScanProvider()
        UseSenseDoorScan.provider = fake
        XCTAssertTrue(AddressCapability.currentHost.canScan)
        fake.capability = "scan_depth"
        XCTAssertEqual(UseSenseDoorScan.capability, "scan_depth")
        fake.capability = "photo"
        XCTAssertFalse(AddressCapability.currentHost.canScan)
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
        XCTAssertEqual(PendingAction.decodeLenient(["kind": "capture", "capture": "door", "min_photos": 1, "max_photos": 3]).doorSpec,
                       DoorPhotoCaptureSpec())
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

/// Door capture out of a run (contract section 6): the window's routes.
final class AddressDoorRoutesTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private let base = URL(string: "https://api.usesense.ai")!
    private let token = AddressToken(token: "obs_secret", windowId: "win_1", claimId: nil, expiresAt: nil, firstSeenAt: Date(), apiBaseURL: "https://api.usesense.ai")

    private func client(status: Int = 200, body: Any?, captured: LockedBox<URLRequest>) -> AddressModuleClient {
        AddressModuleClient(baseURL: base) { request in
            captured.set(request)
            let data = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
            return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    func testProgressAnnouncesCapabilities() async throws {
        let captured = LockedBox<URLRequest>()
        let c = client(body: ["window_id": "win_1", "next_action": ["kind": "door_capture", "scan": ["retries_left": 2]]], captured: captured)
        let p = try await c.progress(token: token, caps: ["door_photo_v1", "door_scan_v1"])
        XCTAssertNotNil(p.nextAction.scan)
        let url = try XCTUnwrap(captured.value?.url)
        XCTAssertEqual(url.path, "/v1/address/windows/win_1/progress")
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                       [URLQueryItem(name: "caps", value: "door_photo_v1,door_scan_v1")])
        // The phone, for the per-model door scan switch.
        XCTAssertEqual(captured.value?.value(forHTTPHeaderField: "X-UseSense-Device"), "Apple/" + ClientDevice.model)
    }

    func testFrontageUploadIsMultipartFileAndCaptureMethodCamera() async throws {
        let captured = LockedBox<URLRequest>()
        let id = try await client(body: ["document_id": "doc_1"], captured: captured).frontageUpload(token: token, jpeg: Data([0xFF, 0xD8]), captureMethod: "camera")
        XCTAssertEqual(id.id, "doc_1")
        XCTAssertNil(id.seen, "no vision answer, nothing said")
        let r = try XCTUnwrap(captured.value)
        XCTAssertEqual(r.url?.path, "/v1/address/windows/win_1/frontage-uploads")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Bearer obs_secret")
        XCTAssertTrue(r.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
        let text = String(decoding: r.httpBody ?? Data(), as: UTF8.self)
        XCTAssertTrue(text.contains("name=\"captureMethod\"\r\n\r\ncamera\r\n"))
        XCTAssertTrue(text.contains("name=\"file\"; filename=\"frontage.jpg\"\r\nContent-Type: image/jpeg"))
    }

    func testDoorCaptureSendsThePhotoAnswer() async throws {
        let captured = LockedBox<URLRequest>()
        let c = client(body: ["outcome": "accepted", "message_key": "door.photos_received", "rescan_allowed": false, "retries_left": 0], captured: captured)
        let inputs = DoorPhotoCapture.buildInputs([], cameraError: .unavailable)
        let answer = try await c.doorCapture(token: token, body: inputs)
        XCTAssertEqual(captured.value?.url?.path, "/v1/address/windows/win_1/door-captures")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: captured.value?.httpBody ?? Data()) as? [String: Any])
        XCTAssertEqual(body["capability"] as? String, "photo")
        XCTAssertEqual(body["camera_error"] as? String, "unavailable")
        XCTAssertEqual(AddressDoorWords.message(answer["message_key"] as? String), "Thank you. We've received your photos.")
    }

    func testDoorCaptureRefusalKeepsTheServerCode() async {
        let captured = LockedBox<URLRequest>()
        do {
            _ = try await client(status: 409, body: ["error": "no", "code": "door_not_pending"], captured: captured).doorCapture(token: token, body: [:])
            XCTFail("expected a throw")
        } catch let e as FlowError {
            XCTAssertEqual(e.serverCode, "door_not_pending")
            XCTAssertEqual(AddressDoorWords.refusal(e), "Your door doesn't need to be captured now.")
        } catch { XCTFail("\(error)") }
    }

    func testMessageKeyWording() {
        let generic = AddressDoorWords.message("door.new_key")
        for key in ["door.photos_received", "door.camera_unavailable", "door.scan_accepted", "door.scan_received", "door.scan_photos_only"] {
            XCTAssertNotEqual(AddressDoorWords.message(key), generic, key)
            XCTAssertFalse(AddressDoorWords.message(key).lowercased().contains("blur"))
        }
        XCTAssertEqual(AddressDoorWords.message(nil), generic)
        XCTAssertTrue(AddressDoorWords.message("door.camera_unavailable").contains("camera"))
    }
}

/// No SwiftUI `@Environment` read in the core (its inlined getter puts an
/// os_log string on its own page of the framework, SDK-1).
final class CoreSizeGuardTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    func testNoEnvironmentPropertyReads() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/UseSense")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        var checked = 0
        for url in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertFalse(text.contains("@SwiftUI.Environment(") || text.contains("@Environment("), url.lastPathComponent)
            checked += 1
        }
        XCTAssertGreaterThan(checked, 50)
    }
}
