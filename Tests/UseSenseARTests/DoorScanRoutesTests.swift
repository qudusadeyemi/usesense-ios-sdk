import CoreImage
import ImageIO
import XCTest
@_spi(UseSenseAddress) @testable import UseSenseSDK
@_spi(UseSenseAR) @testable import UseSenseAddress
@testable import UseSenseAR

final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URLRequest] = []
    func add(_ r: URLRequest) { lock.lock(); items.append(r); lock.unlock() }
    var all: [URLRequest] { lock.lock(); defer { lock.unlock() }; return items }
}

final class DoorScanRoutesTests: XCTestCase {
    func response(_ status: Int, _ json: String, _ r: URLRequest) -> (Data, URLResponse) {
        (Data(json.utf8), HTTPURLResponse(url: r.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    func window(_ log: RequestLog, status: Int = 200, body: String) -> DoorScanWindowAPI {
        var api = DoorScanWindowAPI(base: URL(string: "https://api.example.test")!, token: "obs_abc", windowId: "win_1")
        api.fetch = { [self] r in log.add(r); return response(status, body, r) }
        return api
    }

    func testDoorCaptureRoute() async throws {
        let log = RequestLog()
        let api = window(log, body: #"{"outcome":"accepted","checks":{"at_place":"pass"},"message_key":"door.scan_accepted","rescan_allowed":false,"retries_left":0}"#)
        let raw = try await api.doorCapture(["capability": "scan", "scan": "{}"])
        XCTAssertEqual(DoorScanAnswer(raw).outcome, .accepted)
        let r = try XCTUnwrap(log.all.first)
        XCTAssertEqual(r.url?.absoluteString, "https://api.example.test/v1/address/windows/win_1/door-captures")
        XCTAssertEqual(r.httpMethod, "POST")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Bearer obs_abc")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: r.httpBody ?? Data()) as? [String: String])
        XCTAssertEqual(body, ["capability": "scan", "scan": "{}"])
    }

    func testScanNotOfferedCarriesTheServerCode() async {
        let log = RequestLog()
        let api = window(log, status: 409, body: #"{"error":"no scan","code":"scan_not_offered"}"#)
        do {
            _ = try await api.doorCapture([:])
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual((error as? FlowError)?.serverCode, "scan_not_offered")
        }
        XCTAssertEqual(DoorScanWindowAPI.error(status: 410, body: ["code": "window_ended"]).code, .tokenInvalid)
        XCTAssertEqual(DoorScanWindowAPI.error(status: 401, body: [:]).code, .tokenExpired)
    }

    func testFrontageUploadIsMultipartFileAndCaptureMethod() async throws {
        let log = RequestLog()
        let api = window(log, body: #"{"document_id":"doc_9"}"#)
        let id = try await api.upload(Data([0xFF, 0xD8, 0xFF, 0xD9]))
        XCTAssertEqual(id, "doc_9")
        let r = try XCTUnwrap(log.all.first)
        XCTAssertEqual(r.url?.path, "/v1/address/windows/win_1/frontage-uploads")
        let type = try XCTUnwrap(r.value(forHTTPHeaderField: "Content-Type"))
        XCTAssertTrue(type.hasPrefix("multipart/form-data; boundary="))
        let text = String(decoding: r.httpBody ?? Data(), as: UTF8.self)
        XCTAssertTrue(text.contains("name=\"captureMethod\"\r\n\r\nscan_keyframe\r\n"))
        XCTAssertTrue(text.contains("name=\"file\"; filename=\"keyframe.jpg\"\r\nContent-Type: image/jpeg"))
        XCTAssertFalse(text.contains("documentType"))
    }

    func testFrontageUploadRefusesOverFourMiB() async {
        let log = RequestLog()
        let api = window(log, body: #"{"document_id":"doc_9"}"#)
        do {
            _ = try await api.upload(Data(count: 4 * 1024 * 1024 + 1))
            XCTFail("expected a throw")
        } catch {}
        XCTAssertTrue(log.all.isEmpty)
    }

    func testWindowConsentAndKeyRegistration() async throws {
        let log = RequestLog()
        let api = window(log, body: "")
        try await api.consent(textVersion: DoorScanSubmission.consentTextVersion, screenId: DoorScanSubmission.consentScreenId)
        try await api.registerKey(keyId: "k", attestation: "YQ==")
        let consent = try XCTUnwrap(JSONSerialization.jsonObject(with: log.all[0].httpBody ?? Data()) as? [String: String])
        XCTAssertEqual(log.all[0].url?.path, "/v1/address/windows/win_1/consents")
        XCTAssertEqual(consent["purpose"], "address.door_capture")
        XCTAssertEqual(consent["action"], "granted")
        XCTAssertEqual(consent["screen_id"], "ios/address/door-scan-intro")
        // The same locale as the core's own address consents.
        XCTAssertEqual(consent["locale"], AddressConsent.locale)
        XCTAssertEqual(log.all[1].url?.path, "/v1/address/windows/win_1/attestation/app-attest-key")
    }

    /// In a run: consent, keyframe upload and the advance through the run's client.
    func testRunRoutes() async throws {
        let log = RequestLog()
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "tok", apiBaseURL: URL(string: "https://api.example.test")!) { [self] r in
            log.add(r)
            if r.url?.path.hasSuffix("/documents") == true { return response(200, #"{"document_id":"doc_k","status":"stored"}"#, r) }
            if r.url?.path.hasSuffix("/advance") == true {
                return response(200, #"{"flowRun":{"id":"fr_1","state":"pending","environment":"sandbox"},"door":{"outcome":"rescan","rescan_allowed":true,"retries_left":1,"message_key":"door.scan_retry.at_place"}}"#, r)
            }
            return response(204, "", r)
        }
        let core = DoorScanCoreAdapter(run: client, window: nil, attestor: CheckInAttestor(service: nil, store: AppAttestKeyStore.shared))
        try await core.recordConsent(textVersion: "v", screenId: "s")
        let id = try await core.uploadKeyframe(Data([1, 2, 3]))
        XCTAssertEqual(id, "doc_k")
        let answer = DoorScanAnswer(try await core.send(["capability": "scan", "scan": "{}"]))
        XCTAssertEqual(answer.next, .offerRescan)
        let consent = try XCTUnwrap(JSONSerialization.jsonObject(with: log.all[0].httpBody ?? Data()) as? [String: String])
        XCTAssertEqual(consent["purpose"], "address.door_capture")
        XCTAssertEqual(consent["text_version"], "v")
        let upload = try XCTUnwrap(JSONSerialization.jsonObject(with: log.all[1].httpBody ?? Data()) as? [String: String])
        XCTAssertEqual(upload["documentType"], "frontage")
        XCTAssertEqual(upload["captureMethod"], "scan_keyframe")
        XCTAssertEqual(upload["data"], Data([1, 2, 3]).base64EncodedString())
        // No App Attest here (simulator): the scan goes without an assertion.
        let none = await core.assertion(Data(count: 32))
        XCTAssertNil(none)
    }
}

final class DoorScanImageTests: XCTestCase {
    func image(width: Int, height: Int) -> CGImage {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    func testKeyframeJpeg960NoExif() throws {
        let data = try XCTUnwrap(DoorScanKeyframeEncoder.jpeg(image(width: 1440, height: 1920)))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.jpeg")
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 720)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 960)
        XCTAssertNil(props[kCGImagePropertyExifDictionary])
        XCTAssertNil(props[kCGImagePropertyGPSDictionary])
        XCTAssertNil(props[kCGImagePropertyTIFFDictionary])
        // No APP1 (Exif) segment at all.
        let bytes = [UInt8](data)
        XCTAssertFalse(zip(bytes, bytes.dropFirst()).contains { $0 == 0xFF && $1 == 0xE1 })
        XCTAssertEqual(DoorScanKeyframeEncoder.quality, 0.8)
        XCTAssertTrue(DoorScanKeyframeEncoder.targetSize(width: 640, height: 480) == (640, 480))
    }

    /// The camera image goes straight to 960 px through Core Image, turned
    /// to the interface orientation, with no Exif.
    func testCameraImageRenderedStraightTo960() throws {
        let camera = CIImage(color: CIColor(red: 0.2, green: 0.5, blue: 0.7)).cropped(to: CGRect(x: 0, y: 0, width: 1920, height: 1440))
        let portrait = try XCTUnwrap(DoorScanKeyframeEncoder.jpeg(camera, orientation: .right))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(portrait as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 720)
        XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 960)
        XCTAssertNil(props[kCGImagePropertyExifDictionary])
        let landscape = try XCTUnwrap(DoorScanKeyframeEncoder.jpeg(camera, orientation: .up))
        let lp = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(try XCTUnwrap(CGImageSourceCreateWithData(landscape as CFData, nil)), 0, nil) as? [CFString: Any])
        XCTAssertEqual(lp[kCGImagePropertyPixelWidth] as? Int, 960)
        XCTAssertEqual(lp[kCGImagePropertyPixelHeight] as? Int, 720)
        // The review thumbnail comes from the JPEG; nothing larger is kept.
        let thumb = try XCTUnwrap(DoorScanKeyframeEncoder.thumbnail(portrait))
        XCTAssertEqual(max(thumb.width, thumb.height), DoorScanKeyframeEncoder.thumbnailEdge)
    }

    #if canImport(UIKit)
    /// ARKit's camera image is landscape-right: keyframes turn by the
    /// interface orientation.
    func testKeyframeOrientationFollowsTheInterface() {
        XCTAssertEqual(DoorScanKeyframeEncoder.orientation(for: .portrait), .right)
        XCTAssertEqual(DoorScanKeyframeEncoder.orientation(for: .portraitUpsideDown), .left)
        XCTAssertEqual(DoorScanKeyframeEncoder.orientation(for: .landscapeRight), .up)
        XCTAssertEqual(DoorScanKeyframeEncoder.orientation(for: .landscapeLeft), .down)
        XCTAssertEqual(DoorScanKeyframeEncoder.orientation(for: .unknown), .right)
    }
    #endif

    func testDepthSummaryOfAFlatWallAndOfASteppedScene() {
        let w = 64, h = 48
        let flat = [Float](repeating: 2.0, count: w * h)
        let wall = DoorScanDepthSummary.compute(depths: flat, width: w, height: h, fx: 50, fy: 50, cx: 32, cy: 24)
        XCTAssertEqual(wall.mode, "lidar")
        XCTAssertEqual(wall.doorDistanceM ?? 0, 2, accuracy: 1e-6)
        XCTAssertEqual(wall.rangeM ?? -1, 0, accuracy: 1e-6)
        XCTAssertEqual(wall.planarity ?? 0, 1, accuracy: 1e-6)
        var stepped = flat
        for y in 0..<h { for x in 0..<w where x >= w / 2 { stepped[y * w + x] = 6 } }
        let scene = DoorScanDepthSummary.compute(depths: stepped, width: w, height: h, fx: 50, fy: 50, cx: 32, cy: 24)
        XCTAssertEqual(scene.rangeM ?? 0, 4, accuracy: 1e-6)
        XCTAssertLessThan(scene.planarity ?? 1, 0.5)
        // Low-confidence pixels are left out.
        let unsure = DoorScanDepthSummary.compute(depths: stepped, confidence: [UInt8](repeating: 0, count: w * h), width: w, height: h,
                                                  fx: 50, fy: 50, cx: 32, cy: 24)
        XCTAssertNil(unsure.doorDistanceM)
        XCTAssertNil(unsure.rangeM)
    }

    /// mode none: nearest to farthest tracked point; null with fewer than two.
    func testTrackedRange() {
        XCTAssertEqual(DoorScanDepthSummary.trackedRange(distances: [1.2, 4.5, 3.0]) ?? 0, 3.3, accuracy: 1e-9)
        XCTAssertNil(DoorScanDepthSummary.trackedRange(distances: [2]))
        XCTAssertNil(DoorScanDepthSummary.trackedRange(distances: []))
    }
}
