import XCTest
@_spi(UseSenseAR) import UseSenseSDK
@testable import UseSenseAR

/// A core that records the order of calls.
final class FakeDoorScanCore: DoorScanCore {
    var events: [String] = []
    var sent: [[String: Any]] = []
    var hashes: [Data] = []
    var attestation: (keyId: String, assertion: String)? = ("key-1", "QVNTRVJU")
    var answers: [Result<[String: Any], Error>] = [.success(["outcome": "accepted", "message_key": "door.scan_accepted"])]

    func recordConsent(textVersion: String, screenId: String) async throws { events.append("consent:\(textVersion)|\(screenId)") }
    func uploadKeyframe(_ jpeg: Data) async throws -> String { events.append("upload"); return "doc_\(events.count)" }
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
        XCTAssertEqual(DoorScanAnswer(["outcome": "rescan", "rescan_allowed": true, "retries_left": 0]).next, .photos)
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
