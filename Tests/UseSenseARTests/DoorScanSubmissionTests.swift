import XCTest
import UseSenseSDK
@_spi(UseSenseAR) import UseSenseAddress
@testable import UseSenseAR

/// A core that records the order of calls.
final class FakeDoorScanCore: DoorScanCore {
    var events: [String] = []
    var sent: [[String: Any]] = []
    var hashes: [Data] = []
    var attestation: (keyId: String, assertion: String)? = ("key-1", "QVNTRVJU")
    var answers: [Result<[String: Any], Error>] = [.success(["outcome": "accepted", "message_key": "door.scan_accepted"])]
    var uploads: [Data] = []
    /// Upload numbers (1-based) that fail once with a network error.
    var failUploads: Set<Int> = []

    func recordConsent(textVersion: String, screenId: String) async throws { events.append("consent:\(textVersion)|\(screenId)") }
    func uploadKeyframe(_ jpeg: Data) async throws -> String {
        events.append("upload")
        uploads.append(jpeg)
        if failUploads.remove(uploads.count) != nil { throw FlowError(code: .networkUnavailable, message: "offline") }
        return "doc_\(uploads.count)"
    }
    func beginSend() async { events.append("begin") }
    func endSend() async { events.append("end") }
    func assertion(_ clientDataHash: Data) async -> (keyId: String, assertion: String)? {
        events.append("assert")
        hashes.append(clientDataHash)
        return attestation
    }
    func send(_ inputs: [String: Any]) async throws -> [String: Any] {
        events.append("send")
        sent.append(inputs)
        let next = answers.count > 1 ? answers.removeFirst() : answers[0]
        return try next.get()
    }
}

final class DoorScanSubmissionTests: XCTestCase {
    let scanId = "11111111-2222-4333-8444-555555555555"
    let text = #"{"kind":"door_scan"}"#

    func testAttestedStringAndHash() {
        XCTAssertEqual(DoorScanSubmission.attestedString(scanId: scanId, text: text),
                       "usesense-door-scan-v1|11111111-2222-4333-8444-555555555555|93f4081132dfc2b5231a2eb8851158b2c1b8ec57d5c39febbbbea9ff8833170c")
        XCTAssertEqual(DoorScanSubmission.hex(DoorScanSubmission.clientDataHash(scanId: scanId, text: text)),
                       "c5e683f0496627dac7a0379cdab9a8892e2aad387cb408544b0dd2d61fe56773")
    }

    func testGateOrderAndInputs() async throws {
        let core = FakeDoorScanCore()
        let answer = try await DoorScanSubmission.send(core, scanId: scanId, capability: "scan", text: text)
        XCTAssertEqual(core.events, ["begin", "assert", "send", "end"])
        XCTAssertEqual(core.hashes, [DoorScanSubmission.clientDataHash(scanId: scanId, text: text)])
        let inputs = try XCTUnwrap(core.sent.first)
        XCTAssertEqual(Set(inputs.keys), ["capability", "scan", "scan_attestation"])
        XCTAssertEqual(inputs["capability"] as? String, "scan")
        XCTAssertEqual(inputs["scan"] as? String, text)
        XCTAssertEqual(inputs["scan_attestation"] as? [String: String], ["kind": "app_attest", "key_id": "key-1", "assertion": "QVNTRVJU"])
        XCTAssertEqual(answer.outcome, .accepted)
    }

    func testNoAssertionSendsWithoutAttestation() async throws {
        let core = FakeDoorScanCore()
        core.attestation = nil
        _ = try await DoorScanSubmission.send(core, scanId: scanId, capability: "scan_depth", text: text)
        XCTAssertEqual(Set(core.sent[0].keys), ["capability", "scan"])
    }

    func testGateClosesOnFailure() async {
        let core = FakeDoorScanCore()
        core.answers = [.failure(FlowError(code: .unknown, message: "no", serverCode: "scan_not_offered"))]
        do {
            _ = try await DoorScanSubmission.send(core, scanId: scanId, capability: "scan", text: text)
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual((error as? FlowError)?.serverCode, "scan_not_offered")
        }
        XCTAssertEqual(core.events, ["begin", "assert", "send", "end"])
    }

    /// A lost response is sent once more with the same text and scan_id.
    func testLostResponseResentWithTheSameText() async throws {
        let core = FakeDoorScanCore()
        core.answers = [.failure(FlowError(code: .networkUnavailable, message: "offline")), .success(["outcome": "accepted"])]
        _ = try await DoorScanSubmission.send(core, scanId: scanId, capability: "scan", text: text)
        XCTAssertEqual(core.events, ["begin", "assert", "send", "end", "begin", "assert", "send", "end"])
        XCTAssertEqual(core.sent[0]["scan"] as? String, core.sent[1]["scan"] as? String)
        XCTAssertEqual(core.hashes[0], core.hashes[1])
    }

    func testAnswerHandling() {
        XCTAssertEqual(DoorScanAnswer(["outcome": "accepted"]).next, .done)
        XCTAssertEqual(DoorScanAnswer(["outcome": "replay_suspected"]).next, .done)
        XCTAssertEqual(DoorScanAnswer(["outcome": "rescan", "rescan_allowed": true, "retries_left": 1]).next, .offerRescan)
        XCTAssertEqual(DoorScanAnswer(["outcome": "rescan", "rescan_allowed": false, "retries_left": 0]).next, .photos)
        // Another scan is offered only when the server says rescan_allowed.
        XCTAssertEqual(DoorScanAnswer(["outcome": "rescan", "retries_left": 1]).next, .photos)
        XCTAssertEqual(DoorScanAnswer(["outcome": "photos_only", "rescan_allowed": true, "retries_left": 1]).next, .photos)
        XCTAssertEqual(DoorScanAnswer(["outcome": "photos_only"]).next, .photos)
        XCTAssertEqual(DoorScanAnswer([:]).next, .done)
        let a = DoorScanAnswer(["outcome": "rescan", "checks": ["door_plane": "fail", "at_place": "pass"], "message_key": "door.scan_retry.door_plane",
                                "rescan_allowed": true, "retries_left": 1])
        XCTAssertEqual(a.checks["door_plane"], "fail")
        XCTAssertEqual(a.retriesLeft, 1)
        XCTAssertTrue(a.message.contains("door or wall"))
    }

    func testEveryMessageKeyHasWordingAndUnknownKeysAGenericLine() {
        let generic = DoorScanAnswer.wording("door.something_new")
        let keys = ["door.scan_accepted", "door.scan_received", "door.scan_retry.limits", "door.scan_photos_only",
                    "door.photos_received", "door.camera_unavailable"]
            + ["tracking_quality", "ground_plane", "scale", "heading", "depth_parallax", "door_plane", "at_place", "frontage_vision"]
                .map { "door.scan_retry.\($0)" }
        for key in keys {
            let words = DoorScanAnswer.wording(key)
            XCTAssertNotEqual(words, generic, key)
            XCTAssertFalse(words.lowercased().contains("blur"), key)
            XCTAssertFalse(words.lowercased().contains("anonymi"), key)
        }
        XCTAssertFalse(DoorScanAnswer.wording("door.scan_retry.attestation").isEmpty)
        // A suspected replay reads as neutral as a received scan.
        XCTAssertEqual(DoorScanAnswer(["outcome": "replay_suspected", "message_key": "door.scan_received"]).message,
                       DoorScanAnswer.wording("door.scan_received"))
        XCTAssertFalse(DoorScanAnswer(["outcome": "replay_suspected"]).message.lowercased().contains("fraud"))
    }

    func testScanNotOfferedFallsBackToPhotos() {
        let words = DoorScanAnswer.failureMessage(FlowError(code: .unknown, message: "x", serverCode: "scan_not_offered"))
        XCTAssertTrue(words.contains("photos"))
    }
}

/// One finished scan on its way: keyframes up once, the text made once, and
/// "Try again" after a lost response sends the very same scan.
@MainActor
final class DoorScanOutboxTests: XCTestCase {
    let jpegs = [Data("start".utf8), Data("mid".utf8), Data("door".utf8)]
    var builds = 0

    func outbox(_ core: FakeDoorScanCore, scanId: String = UUID().uuidString.lowercased()) -> DoorScanOutbox {
        DoorScanOutbox(core: core, capability: "scan", scanId: scanId,
                       keyframes: [(0, jpegs[0]), (9_000, jpegs[1]), (20_000, jpegs[2])]) { [unowned self] scanId, keyframes in
            self.builds += 1
            return #"{"scan_id":"\#(scanId)","keyframes":"\#(keyframes.map { "\($0.role)=\($0.documentId)@\($0.t)" }.joined(separator: ","))","n":\#(self.builds)}"#
        }
    }

    func testTryAgainAfterALostResponseResendsTheSameScan() async throws {
        let core = FakeDoorScanCore()
        let offline = FlowError(code: .networkUnavailable, message: "offline")
        core.answers = [.failure(offline), .failure(offline), .success(["outcome": "accepted"])]
        let box = outbox(core, scanId: "11111111-2222-4333-8444-555555555555")
        do {
            _ = try await box.send()
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual((error as? FlowError)?.code, .networkUnavailable)
        }
        let answer = try await box.send()
        XCTAssertEqual(answer.outcome, .accepted)
        // The keyframes went up once; the text was made once.
        XCTAssertEqual(core.uploads, jpegs)
        XCTAssertEqual(builds, 1)
        XCTAssertEqual(core.sent.count, 3)
        let texts = Set(core.sent.compactMap { $0["scan"] as? String })
        XCTAssertEqual(texts.count, 1)
        XCTAssertTrue(texts.first?.contains("11111111-2222-4333-8444-555555555555") == true)
        XCTAssertTrue(texts.first?.contains("start=doc_1@0,mid=doc_2@9000,door=doc_3@20000") == true)
        XCTAssertEqual(Set(core.sent.compactMap { $0["capability"] as? String }), ["scan"])
        // A fresh assertion every time, inside the gate.
        XCTAssertEqual(core.events.filter { $0 != "upload" },
                       ["begin", "assert", "send", "end", "begin", "assert", "send", "end", "begin", "assert", "send", "end"])
        XCTAssertEqual(Set(core.hashes).count, 1)
    }

    /// Keyframes go up right after the scan; the send reuses their ids.
    func testUploadAfterTheScanThenSendDoesNotUploadAgain() async throws {
        let core = FakeDoorScanCore()
        let box = outbox(core)
        let ids = try await box.upload()
        XCTAssertEqual(ids, ["doc_1", "doc_2", "doc_3"])
        _ = try await box.send()
        XCTAssertEqual(core.uploads.count, 3)
        XCTAssertEqual(core.events, ["upload", "upload", "upload", "begin", "assert", "send", "end"])
    }

    /// A failed upload retries only the keyframes not yet up.
    func testFailedUploadRetriesOnlyTheMissingKeyframes() async throws {
        let core = FakeDoorScanCore()
        core.failUploads = [2]
        let box = outbox(core)
        do {
            _ = try await box.send()
            XCTFail("expected a throw")
        } catch {}
        XCTAssertEqual(builds, 0)
        _ = try await box.send()
        XCTAssertEqual(core.uploads, [jpegs[0], jpegs[1], jpegs[1], jpegs[2]])
        XCTAssertEqual(box.documentIds, ["doc_1", "doc_3", "doc_4"])
    }

    /// A fresh scan is a fresh outbox: a new scan_id and new keyframe ids.
    func testAFreshScanNeverReusesTheScanIdOrKeyframeIds() async throws {
        let core = FakeDoorScanCore()
        let first = outbox(core)
        _ = try await first.send()
        let second = outbox(core)
        _ = try await second.send()
        XCTAssertNotEqual(first.scanId, second.scanId)
        XCTAssertTrue(Set(first.documentIds.compactMap { $0 }).isDisjoint(with: second.documentIds.compactMap { $0 }))
        XCTAssertEqual(core.uploads.count, 6)
    }

    func testTooLargeIsNotSent() async {
        let core = FakeDoorScanCore()
        let box = DoorScanOutbox(core: core, capability: "scan", keyframes: [(0, jpegs[0]), (1, jpegs[1]), (2, jpegs[2])]) { _, _ in
            String(repeating: "x", count: DoorScanPayload.maxBytes + 1)
        }
        do {
            _ = try await box.send()
            XCTFail("expected a throw")
        } catch {
            XCTAssertEqual(error as? DoorScanOutbox.Failure, .tooLarge)
        }
        XCTAssertFalse(core.events.contains("send"))
    }
}

final class DoorScanCapabilityTests: XCTestCase {
    func block(_ retries: Int?) -> Data {
        var b: [String: Any] = ["min_path_m": 5, "max_path_m": 150, "min_duration_s": 15, "max_duration_s": 120]
        if let retries { b["retries_left"] = retries }
        return try! JSONSerialization.data(withJSONObject: b)
    }

    func testDecide() {
        XCTAssertEqual(DoorScanCapability.decide(ARSupport(worldTracking: false, sceneDepth: false)), "photo")
        XCTAssertEqual(DoorScanCapability.decide(ARSupport(worldTracking: false, sceneDepth: true)), "photo")
        XCTAssertEqual(DoorScanCapability.decide(ARSupport(worldTracking: true, sceneDepth: false)), "scan")
        XCTAssertEqual(DoorScanCapability.decide(ARSupport(worldTracking: true, sceneDepth: true)), "scan_depth")
    }

    func testOffersOnlyWithRetriesLeftOnAPhoneThatCanScan() {
        XCTAssertTrue(DoorScanCapability.offers(capability: "scan", scan: block(2)))
        XCTAssertFalse(DoorScanCapability.offers(capability: "scan", scan: block(0)))
        XCTAssertFalse(DoorScanCapability.offers(capability: "scan", scan: block(nil)))
        XCTAssertFalse(DoorScanCapability.offers(capability: "scan", scan: Data()))
        XCTAssertFalse(DoorScanCapability.offers(capability: "photo", scan: block(2)))
    }

    func testRegistrationPresentAndAbsent() {
        let saved = UseSenseDoorScan.provider
        defer { UseSenseDoorScan.provider = saved }
        UseSenseDoorScan.provider = nil
        XCTAssertFalse(UseSenseAR.isRegistered)
        UseSenseAR.register()
        XCTAssertTrue(UseSenseAR.isRegistered)
        let provider = ARDoorScanProvider.shared
        let support = provider.support
        defer { provider.support = support }
        provider.support = { ARSupport(worldTracking: true, sceneDepth: true) }
        XCTAssertEqual(UseSenseDoorScan.provider?.capability, "scan_depth")
        XCTAssertEqual(UseSenseDoorScan.provider?.offers(block(1)), true)
        provider.support = { ARSupport(worldTracking: false, sceneDepth: false) }
        XCTAssertEqual(UseSenseDoorScan.provider?.capability, "photo")
        XCTAssertEqual(UseSenseDoorScan.provider?.offers(block(2)), false)
        // A phone that cannot scan never opens the scan.
        var result: Bool?
        provider.scan(from: UIViewController(), scan: block(2), run: nil, window: nil) { result = $0 }
        XCTAssertEqual(result, false)
    }

    /// The simulator has no world tracking: it reports photo.
    func testSimulatorReportsPhoto() {
        #if targetEnvironment(simulator)
        XCTAssertEqual(DoorScanCapability.decide(.device), "photo")
        #endif
    }
}

#if canImport(UIKit) && canImport(ARKit)
@MainActor
final class DoorScanScreenTests: XCTestCase {
    func testPortraitOnly() {
        let screen = DoorScanViewController(core: FakeDoorScanCore(), limits: DoorScanLimits(), capability: "scan") { _ in }
        XCTAssertEqual(screen.supportedInterfaceOrientations, .portrait)
        XCTAssertEqual(screen.preferredInterfaceOrientationForPresentation, .portrait)
    }

    /// A permission alert resigns the app: that stops only a walk under way.
    /// Going to the background stops the start and the walk.
    func testWhatStopsTheScan() {
        let resign = UIApplication.willResignActiveNotification
        let background = UIApplication.didEnterBackgroundNotification
        XCTAssertFalse(DoorScanViewController.stops(resign, at: .intro))
        XCTAssertFalse(DoorScanViewController.stops(resign, at: .start))
        XCTAssertTrue(DoorScanViewController.stops(resign, at: .walking))
        XCTAssertTrue(DoorScanViewController.stops(background, at: .start))
        XCTAssertTrue(DoorScanViewController.stops(background, at: .walking))
        XCTAssertFalse(DoorScanViewController.stops(background, at: .review))
    }

    /// Vision contract section 4: a refused keyframe offers a new scan (or
    /// photos); an outage offers the same scan again, never a failure.
    func testVisionRefusalsOfAKeyframe() {
        func e(_ code: String) -> FlowError { FlowError(code: .unknown, message: "x", serverCode: code) }
        XCTAssertEqual(DoorScanAnswer.retry(e("not_checked:frontage_blur")), .newScan)
        XCTAssertEqual(DoorScanAnswer.retry(e("interior_image")), .newScan)
        XCTAssertEqual(DoorScanAnswer.retry(e("vision_unavailable")), .sameScan)
        XCTAssertEqual(DoorScanAnswer.retry(FlowError(code: .networkUnavailable, message: "x")), .sameScan)
        XCTAssertEqual(DoorScanAnswer.retry(e("scan_not_offered")), .none)
        XCTAssertTrue(DoorScanAnswer.failureMessage(e("interior_image")).contains("inside"))
        XCTAssertEqual(DoorScanAnswer.failureMessage(e("vision_unavailable")), "We can't check photos right now. Please try again in a few minutes.")
        XCTAssertFalse(DoorScanAnswer.failureMessage(e("not_checked:frontage_blur")).contains("blurred"))
    }
}
#endif
