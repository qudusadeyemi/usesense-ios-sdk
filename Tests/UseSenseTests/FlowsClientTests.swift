import XCTest
@testable import UseSenseSDK

/// Tests the SDK-Runner HTTP client. Two things are load-bearing:
///
///   1. Auth: Bearer header on every request; sdkToken never lands in the URL.
///   2. Error translation: server HTTP/JSON envelope maps to the FlowError
///      taxonomy host apps catch on per code.
final class FlowsClientTests: XCTestCase {
    private let baseURL = URL(string: "https://api.usesense.ai")!

    private func makeFetcher(status: Int, body: [String: Any]) -> FlowsClient.Fetcher {
        return { request in
            let data = try JSONSerialization.data(withJSONObject: body)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (data, response)
        }
    }

    private func sample(state: String) -> [String: Any] {
        return [
            "flowRun": [
                "id": "fr_1",
                "state": state,
                "outcome": NSNull(),
                "cursorStepId": NSNull(),
                "environment": "production",
                "pendingAction": NSNull(),
            ],
            "definitionSteps": [],
            "stepRuns": [],
            "branding": NSNull(),
        ]
    }

    func test_get_sendsBearerHeader_andTokenNeverInURL() async throws {
        let captured = LockedBox<URLRequest>()
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "tok_abc", apiBaseURL: baseURL) { request in
            captured.set(request)
            let body = self.sample(state: "pending")
            let data = try JSONSerialization.data(withJSONObject: body)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (data, response)
        }
        _ = try await client.get()
        let req = captured.value!
        XCTAssertEqual(req.url?.path, "/v1/sdk/flow-runs/fr_1")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer tok_abc")
        XCTAssertFalse(req.url?.absoluteString.contains("tok_abc") ?? false, "token must not appear in the URL")
    }

    func test_advance_postsInputsAsJSONBody() async throws {
        let captured = LockedBox<URLRequest>()
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "t", apiBaseURL: baseURL) { request in
            captured.set(request)
            let body = self.sample(state: "in_progress")
            let data = try JSONSerialization.data(withJSONObject: body)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (data, response)
        }
        _ = try await client.advance(inputs: ["document_id": "doc_1"])
        let req = captured.value!
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.path, "/v1/sdk/flow-runs/fr_1/advance")
        let parsed = try JSONSerialization.jsonObject(with: req.httpBody!) as? [String: Any]
        let inputs = parsed?["inputs"] as? [String: Any]
        XCTAssertEqual(inputs?["document_id"] as? String, "doc_1")
    }

    func test_401_translatesTo_tokenExpired() async {
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "t", apiBaseURL: baseURL,
                                 fetcher: makeFetcher(status: 401, body: ["error": "SDK token has expired", "code": "token_expired"]))
        do {
            _ = try await client.get()
            XCTFail("expected throw")
        } catch let e as FlowError {
            XCTAssertEqual(e.code, .tokenExpired)
        } catch {
            XCTFail("wrong error type")
        }
    }

    func test_403_translatesTo_tokenInvalid() async {
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "t", apiBaseURL: baseURL,
                                 fetcher: makeFetcher(status: 403, body: ["error": "Invalid token", "code": "forbidden"]))
        do { _ = try await client.get(); XCTFail() } catch let e as FlowError {
            XCTAssertEqual(e.code, .tokenInvalid)
        } catch { XCTFail() }
    }

    func test_5xx_translatesTo_providerUnavailable() async {
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "t", apiBaseURL: baseURL,
                                 fetcher: makeFetcher(status: 503, body: ["error": "unavailable"]))
        do { _ = try await client.advance(inputs: [:]); XCTFail() } catch let e as FlowError {
            XCTAssertEqual(e.code, .providerUnavailable)
        } catch { XCTFail() }
    }

    func test_initSession_decodesAsCreateSessionResponse_andInjectsSyntheticExpiresAt() async throws {
        let body: [String: Any] = [
            "session_id": "sess_abc",
            "session_token": "tok_xyz",
            "nonce": "nonce_1",
            "policy": [
                "requires_audio": false,
                "requires_stepup": false,
                "challenge_type": "none",
                "challenge": NSNull(),
                "audio_challenge": NSNull(),
                "policy_source": "flow",
                "inline_step_up": NSNull(),
                "geometricCoherence": NSNull(),
                "screenIllumination": NSNull(),
                "meshIntegrity": NSNull(),
            ],
            "upload": [
                "max_frames": 24,
                "target_fps": 6,
                "capture_duration_ms": 4000,
            ],
            "geometric_coherence": NSNull(),
        ]
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "t", apiBaseURL: baseURL,
                                 fetcher: makeFetcher(status: 200, body: body))
        let response = try await client.initSession(toolId: nil)
        XCTAssertEqual(response.sessionId, "sess_abc")
        XCTAssertEqual(response.sessionToken, "tok_xyz")
        XCTAssertEqual(response.nonce, "nonce_1")
        XCTAssertEqual(response.upload.maxFrames, 24)
        XCTAssertEqual(response.upload.targetFps, 6)
        // expires_at is missing from the wire payload; the client synthesises it
        // to satisfy the Codable model. Anything non-empty is enough for the
        // session pipeline, which doesn't consume the value.
        XCTAssertFalse(response.expiresAt.isEmpty)
    }

    func test_transportError_translatesTo_networkUnavailable() async {
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "t", apiBaseURL: baseURL) { _ in
            throw URLError(.notConnectedToInternet)
        }
        do { _ = try await client.cancel(); XCTFail() } catch let e as FlowError {
            XCTAssertEqual(e.code, .networkUnavailable)
        } catch { XCTFail() }
    }
}

/// Tiny Sendable container so a fetcher closure can record the URLRequest it
/// saw without violating the Sendable boundary of the @Sendable Fetcher type.
final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    func set(_ value: T) { lock.lock(); stored = value; lock.unlock() }
    var value: T? { lock.lock(); defer { lock.unlock() }; return stored }
}

/// Camera-free Device Trust: capability declaration, the device-signals call,
/// server-code passthrough and tolerant decoding of the device action.
final class FlowsDeviceTrustTests: XCTestCase {
    private let baseURL = URL(string: "https://api.usesense.ai")!

    private func view(pendingAction: Any = NSNull()) -> [String: Any] {
        return [
            "flowRun": [
                "id": "fr_1", "state": "in_progress", "outcome": NSNull(), "cursorStepId": "device",
                "environment": "production", "pendingAction": pendingAction,
            ],
            "definitionSteps": [], "stepRuns": [], "branding": NSNull(),
        ]
    }

    private func client(status: Int = 200, body: [String: Any]? = nil, capture: LockedBox<URLRequest>) -> FlowsClient {
        let payload = body ?? view()
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "t", apiBaseURL: baseURL) { request in
            capture.set(request)
            let data = try JSONSerialization.data(withJSONObject: payload)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            return (data, response)
        }
        // Pinned: the default also depends on the host app's Info.plist (see
        // FlowRunnerCapabilityTests), and the simulator's test host has a
        // location purpose string.
        client.capabilities = FlowRunnerCapability.declared(hasLocationPurposeString: false)
        return client
    }

    func test_get_declaresDeviceSignalsCapability() async throws {
        let captured = LockedBox<URLRequest>()
        _ = try await client(capture: captured).get()
        let url = captured.value!.url!
        XCTAssertEqual(url.path, "/v1/sdk/flow-runs/fr_1")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items?.first(where: { $0.name == "caps" })?.value, "device_signals_v1")
        // A body-less run view carries the phone as a header.
        XCTAssertEqual(captured.value?.value(forHTTPHeaderField: "X-UseSense-Device"), "Apple/" + ClientDevice.model)
    }

    func test_deviceHeaderIsPrintableASCIITrimmed() {
        XCTAssertEqual(ClientDevice.header(model: " iPhone15,2\u{7}\u{e9}\n"), "Apple/iPhone15,2")
        XCTAssertEqual(ClientDevice.header, ClientDevice.header(model: ClientDevice.model))
    }

    func test_advance_declaresDeviceSignalsCapability() async throws {
        let captured = LockedBox<URLRequest>()
        _ = try await client(capture: captured).advance(inputs: [:])
        let parsed = try JSONSerialization.jsonObject(with: captured.value!.httpBody!) as? [String: Any]
        let clientInfo = parsed?["client"] as? [String: Any]
        XCTAssertEqual(clientInfo?["capabilities"] as? [String], ["device_signals_v1"])
        XCTAssertNotNil(parsed?["inputs"] as? [String: Any])
    }

    /// The phone rides with the capabilities, for the server's per-model
    /// door scan switch (Phase 2b contract, DR-7).
    func test_advanceAndDeviceSignals_sendClientDevice() async throws {
        let captured = LockedBox<URLRequest>()
        let c = client(capture: captured)
        _ = try await c.advance(inputs: [:])
        let advance = try JSONSerialization.jsonObject(with: captured.value!.httpBody!) as? [String: Any]
        let device = (advance?["client"] as? [String: Any])?["device"] as? [String: String]
        XCTAssertEqual(device?["manufacturer"], "Apple")
        XCTAssertEqual(device?["model"], ClientDevice.model)
        XCTAssertFalse(ClientDevice.model.isEmpty)
        XCTAssertEqual(Set(device?.keys ?? [:].keys), ["manufacturer", "model"])
        _ = try await c.submitDeviceSignals(nonce: "dn_1", channelIntegrity: [:])
        let signals = try JSONSerialization.jsonObject(with: captured.value!.httpBody!) as? [String: Any]
        XCTAssertEqual((signals?["client"] as? [String: Any])?["device"] as? [String: String], device)
    }

    func test_submitDeviceSignals_postsNonceAndChannelIntegrity() async throws {
        let captured = LockedBox<URLRequest>()
        _ = try await client(capture: captured).submitDeviceSignals(nonce: "dn_1", channelIntegrity: ["is_jailbroken": false])
        let req = captured.value!
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.url?.path, "/v1/sdk/flow-runs/fr_1/device-signals")
        let parsed = try JSONSerialization.jsonObject(with: req.httpBody!) as? [String: Any]
        XCTAssertEqual(parsed?["nonce"] as? String, "dn_1")
        XCTAssertEqual((parsed?["channel_integrity"] as? [String: Any])?["is_jailbroken"] as? Bool, false)
        XCTAssertEqual((parsed?["client"] as? [String: Any])?["capabilities"] as? [String], ["device_signals_v1"])
    }

    func test_staleNonce_keepsServerCode_andIsReloadable() async {
        let captured = LockedBox<URLRequest>()
        let c = client(status: 400, body: ["error": "Nonce does not match", "code": "nonce_mismatch"], capture: captured)
        do {
            _ = try await c.submitDeviceSignals(nonce: "dn_old", channelIntegrity: [:])
            XCTFail("expected throw")
        } catch let e as FlowError {
            XCTAssertEqual(e.serverCode, "nonce_mismatch")
            XCTAssertTrue(DeviceSignalsCapability.needsReload(serverCode: e.serverCode))
        } catch {
            XCTFail("wrong error type")
        }
        XCTAssertTrue(DeviceSignalsCapability.needsReload(serverCode: "device_step_not_pending"))
        XCTAssertFalse(DeviceSignalsCapability.needsReload(serverCode: "invalid_input"))
    }

    func test_deviceAction_decodes() async throws {
        let captured = LockedBox<URLRequest>()
        let body = view(pendingAction: ["kind": "capture", "capture": "device", "toolId": "device_trust_check", "nonce": "dn_9"])
        let v = try await client(body: body, capture: captured).get()
        XCTAssertEqual(v.pendingAction, .captureDevice(toolId: "device_trust_check", nonce: "dn_9"))
    }

    func test_deviceAction_withoutNonce_reloadsOnceThenFails() {
        XCTAssertEqual(DeviceSignalsCapability.onMissingNonce(alreadyReloaded: false), .reload)
        XCTAssertEqual(DeviceSignalsCapability.onMissingNonce(alreadyReloaded: true), .fail)
    }

    func test_deviceAction_withoutNonce_stillDecodes() throws {
        let action = try PendingAction.decode(["kind": "capture", "capture": "device"])
        XCTAssertEqual(action, .captureDevice(toolId: nil, nonce: nil))
    }

    #if canImport(UIKit)
    func test_deviceSignals_dropCameraAndMicrophoneFields() {
        XCTAssertTrue(DeviceTrustSignals.captureOnlyKeys.contains("camera_permission_granted"))
        XCTAssertTrue(DeviceTrustSignals.captureOnlyKeys.contains("microphone_permission_granted"))
        XCTAssertTrue(DeviceTrustSignals.captureOnlyKeys.contains("camera_resolution"))
        XCTAssertFalse(DeviceTrustSignals.captureOnlyKeys.contains("is_jailbroken"))
    }
    #endif
}

/// Face init-session device binding: what is sent and that old callers still work.
final class FlowsDeviceBindingTests: XCTestCase {
    private let baseURL = URL(string: "https://api.usesense.ai")!

    private func client(capture: LockedBox<URLRequest>) -> FlowsClient {
        let session: [String: Any] = [
            "session_id": "s", "session_token": "t", "nonce": "n",
            "policy": ["requires_audio": false, "requires_stepup": false, "challenge_type": "none", "policy_source": "flow"],
            "upload": ["max_frames": 24, "target_fps": 6, "capture_duration_ms": 4000],
        ]
        return FlowsClient(flowRunId: "fr_1", sdkToken: "t", apiBaseURL: baseURL) { request in
            capture.set(request)
            let data = try JSONSerialization.data(withJSONObject: session)
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    func test_body_picksOnlyFingerprintKeys_andAddsAppAttestKeyId() {
        let ci: [String: Any] = [
            "screen_resolution": "1179x2556", "platform": "ios", "timezone": "Europe/Lisbon",
            "hardware_concurrency": 6, "battery_level": 0.4, "is_jailbroken": false, "canvas_hash": NSNull(),
        ]
        let body = DeviceBinding.body(channelIntegrity: ci, appAttestKeyId: "key_1")
        let components = body?["components"] as? [String: Any]
        XCTAssertEqual(Set(components?.keys.map { $0 } ?? []), ["screen_resolution", "platform", "timezone", "hardware_concurrency"])
        XCTAssertEqual(body?["app_attest_key_id"] as? String, "key_1")
    }

    func test_body_isNil_whenNothingToSend() {
        XCTAssertNil(DeviceBinding.body(channelIntegrity: ["battery_level": 1], appAttestKeyId: nil))
        XCTAssertNil(DeviceBinding.body(channelIntegrity: [:], appAttestKeyId: ""))
    }

    func test_fingerprintKeys_matchServer() {
        XCTAssertEqual(DeviceBinding.fingerprintKeys, [
            "canvas_hash", "webgl_renderer", "webgl_vendor", "webgl_extensions",
            "screen_resolution", "hardware_concurrency", "device_memory", "max_touch_points",
            "platform", "color_depth", "timezone", "audio_fingerprint",
        ])
    }

    func test_initSession_sendsDeviceBinding_onlyWhenGiven() async throws {
        let captured = LockedBox<URLRequest>()
        let c = client(capture: captured)
        _ = try await c.initSession(toolId: "face_liveness_enrollment", deviceBinding: ["components": ["platform": "ios"]])
        let withBinding = try JSONSerialization.jsonObject(with: captured.value!.httpBody!) as? [String: Any]
        XCTAssertEqual(((withBinding?["device_binding"] as? [String: Any])?["components"] as? [String: Any])?["platform"] as? String, "ios")
        _ = try await c.initSession(toolId: "face_liveness_enrollment")
        let without = try JSONSerialization.jsonObject(with: captured.value!.httpBody!) as? [String: Any]
        XCTAssertNil(without?["device_binding"])
        XCTAssertEqual(without?["toolId"] as? String, "face_liveness_enrollment")
    }
}

/// `location_v1`: declared only by an install that can take a position, and
/// sent the same two ways `device_signals_v1` is.
final class FlowRunnerCapabilityTests: XCTestCase {
    private let baseURL = URL(string: "https://api.usesense.ai")!

    func test_declaresLocation_whenTheHostHasThePurposeString() {
        XCTAssertEqual(
            FlowRunnerCapability.declared(hasLocationPurposeString: true),
            ["device_signals_v1", "location_v1"]
        )
    }

    func test_doesNotDeclareLocation_withoutThePurposeString() {
        // iOS never shows the prompt without the key, so the server must not
        // send this install a location capture.
        XCTAssertEqual(FlowRunnerCapability.declared(hasLocationPurposeString: false), ["device_signals_v1"])
    }

    func test_purposeStringCheck_readsTheBundle() {
        // The test bundle itself has no location purpose string.
        XCTAssertFalse(FlowRunnerCapability.hasLocationPurposeString(in: Bundle(for: FlowRunnerCapabilityTests.self)))
        XCTAssertEqual(FlowRunnerCapability.locationPurposeStringKey, "NSLocationWhenInUseUsageDescription")
    }

    func test_aNewClientDeclaresWhatItsHostAppSupports() {
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "t", apiBaseURL: baseURL) { _ in throw URLError(.cancelled) }
        XCTAssertEqual(client.capabilities, FlowRunnerCapability.current)
        XCTAssertEqual(
            client.capabilities.contains("location_v1"),
            FlowRunnerCapability.hasLocationPurposeString(in: .main)
        )
        XCTAssertTrue(client.capabilities.contains("device_signals_v1"))
    }

    func test_capabilitiesGoOutInCapsAndInClientCapabilities() async throws {
        let captured = LockedBox<URLRequest>()
        let payload: [String: Any] = [
            "flowRun": [
                "id": "fr_1", "state": "in_progress", "outcome": NSNull(), "cursorStepId": "address",
                "environment": "production", "pendingAction": NSNull(),
            ],
            "definitionSteps": [], "stepRuns": [], "branding": NSNull(),
        ]
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "t", apiBaseURL: baseURL) { request in
            captured.set(request)
            let data = try JSONSerialization.data(withJSONObject: payload)
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        client.capabilities = FlowRunnerCapability.declared(hasLocationPurposeString: true)

        _ = try await client.get()
        let items = URLComponents(url: captured.value!.url!, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items?.first(where: { $0.name == "caps" })?.value, "device_signals_v1,location_v1")

        _ = try await client.advance(inputs: ["latitude": 6.4281])
        let parsed = try JSONSerialization.jsonObject(with: captured.value!.httpBody!) as? [String: Any]
        XCTAssertEqual(
            (parsed?["client"] as? [String: Any])?["capabilities"] as? [String],
            ["device_signals_v1", "location_v1"]
        )
    }
}
