import XCTest
@_spi(UseSenseAddress) @testable import UseSenseSDK
@_spi(UseSenseAR) @testable import UseSenseAddress

/// The address vision check on frontage and door photos (vision contract
/// section 4): what it saw on the review screen (DR-16), and its refusals.
final class AddressVisionTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    func test_whatTheCheckSaw_blurredOnlyWhenTheServiceSaysSo() {
        XCTAssertEqual(DoorPhotoCapture.seen(["class": "dwelling_front", "confidence": 0.9, "blurred": true, "faces": 1, "plates": 0]),
                       "We saw a house front. Faces and number plates were blurred.")
        XCTAssertEqual(DoorPhotoCapture.seen(["class": "shop_front", "blurred": false]), "We saw a shop front.")
        XCTAssertEqual(DoorPhotoCapture.seen(["class": "gate"]), "We saw a gate.", "no blur claim without blurred: true")
        XCTAssertEqual(DoorPhotoCapture.seen(["class": "something_new", "blurred": true]), "We saw something else. Faces and number plates were blurred.")
        XCTAssertNil(DoorPhotoCapture.seen(nil), "vision off: nothing said")
        XCTAssertNil(DoorPhotoCapture.seen(["blurred": true]))
    }

    func test_theRefusalsAskForARetakeOrALaterTry() {
        func words(_ code: String) -> String? { DoorPhotoCapture.visionRefusal(FlowError(code: .unknown, message: "x", serverCode: code)) }
        XCTAssertEqual(words("not_checked:frontage_blur"), "We couldn't check that photo. Please take it again.")
        XCTAssertEqual(words("interior_image"), "That photo looks like it was taken inside. Take it from outside, showing the front of the building.")
        XCTAssertEqual(words("vision_unavailable"), "We can't check photos right now. Please try again in a few minutes.")
        XCTAssertNil(words("consent_required"))
        XCTAssertNil(DoorPhotoCapture.visionRefusal(nil))
        XCTAssertEqual(AddressDoorWords.refusal(FlowError(code: .unknown, message: "x", serverCode: "interior_image")),
                       "That photo looks like it was taken inside. Take it from outside, showing the front of the building.")
        XCTAssertEqual(AddressDoorWords.message("door.retake.shop_front"), "We need a photo of the shop front. Please take it again from outside the shop.")
    }

    @MainActor func test_copyOverrides() {
        FlowCopyResolver.set(FlowCopy(help: ["door.vision_unavailable": "Try later."]))
        defer { FlowCopyResolver.reset() }
        XCTAssertEqual(DoorPhotoCapture.visionRefusal(FlowError(code: .unknown, message: "x", serverCode: "vision_unavailable")), "Try later.")
    }

    private func client(_ status: Int, _ body: [String: Any]) -> FlowsClient {
        FlowsClient(flowRunId: "fr_1", sdkToken: "t", apiBaseURL: URL(string: "https://api.usesense.ai")!) { request in
            (try JSONSerialization.data(withJSONObject: body), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    /// In a run: the upload answer's vision, and each refusal's code kept.
    func test_theRunsUploadCarriesTheVisionAndItsRefusals() async throws {
        let ok = try await client(201, ["document_id": "doc_1", "status": "stored",
                                        "vision": ["class": "dwelling_front", "confidence": 0.8, "blurred": true, "faces": 0, "plates": 1]])
            .uploadDocument(data: "AA==", mimeType: "image/jpeg", side: "single", documentType: "frontage", captureMethod: "camera")
        XCTAssertEqual(DoorPhotoCapture.seen(ok.vision), "We saw a house front. Faces and number plates were blurred.")
        for (status, code) in [(422, "not_checked:frontage_blur"), (422, "interior_image"), (503, "vision_unavailable")] {
            do {
                _ = try await client(status, ["error": "x", "code": code]).uploadDocument(data: "AA==", mimeType: "image/jpeg", side: "single", documentType: "frontage")
                XCTFail("expected \(code)")
            } catch {
                XCTAssertNotNil(DoorPhotoCapture.visionRefusal(error), code)
                XCTAssertNotEqual((error as? FlowError)?.code, .tokenInvalid, "never ends the run")
            }
        }
    }

    /// Out of a run: the window's frontage upload says what was seen.
    func test_theWindowsUploadSaysWhatWasSeen() async throws {
        let client = AddressModuleClient(baseURL: URL(string: "https://api.usesense.ai")!) { request in
            (try JSONSerialization.data(withJSONObject: ["document_id": "doc_2", "vision": ["class": "shop_front", "blurred": true]]),
             HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!)
        }
        let token = AddressToken(token: "obs_1", tokenType: "observation", windowId: "win_1", claimId: nil, expiresAt: nil, firstSeenAt: Date(), apiBaseURL: "https://api.usesense.ai")
        let up = try await client.frontageUpload(token: token, jpeg: Data([0xFF, 0xD8]), captureMethod: "camera")
        XCTAssertEqual(up.id, "doc_2")
        XCTAssertEqual(up.seen, "We saw a shop front. Faces and number plates were blurred.")
    }

    @MainActor func test_aShopRetakeSetsThePhotosAside() {
        let model = DoorPhotoModel(spec: DoorPhotoCaptureSpec())
        model.add(DoorPhotoModel.Taken(thumbnail: UIImage(), photo: DoorPhotoCapture.Photo(documentId: "d", capturedAt: Date(), burstId: "b", readings: [], burstEndedAt: Date()), seen: "We saw a gate."))
        XCTAssertEqual(model.taken.first?.seen, "We saw a gate.")
        model.clear()
        XCTAssertTrue(model.taken.isEmpty)
        XCTAssertFalse(model.canContinue, "new photos are needed")
    }
}
