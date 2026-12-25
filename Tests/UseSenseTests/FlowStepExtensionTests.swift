import XCTest
@_spi(UseSenseAddress) @testable import UseSenseSDK

/// The runner's extension point: with nothing registered, an optional
/// module's kinds are unsupported and its capabilities are not announced;
/// with an extension registered, they decode as `.extended` and its
/// capabilities follow the core's.
final class FlowStepExtensionTests: XCTestCase {

    private final class FakeSteps: FlowStepExtension {
        let actionKinds: Set<String> = ["capture:address", "observation"]
        func capabilities() -> [String] { ["device_signals_v1", "address_capture_v1", "fake_v1"] }
        func surface(kind: String, action: Data) -> FlowStepSurface? {
            kind == "capture:address" ? FlowStepSurface(kind: "address") : nil
        }
        @MainActor func makeRunHandler(host: FlowStepHost) -> FlowStepRunHandler { fatalError("not rendered") }
    }

    /// Whatever another test bundle in this process registered, put back
    /// afterwards.
    private var saved: [FlowStepExtension] = []

    override func setUp() {
        super.setUp()
        saved = FlowStepExtensions.all
        saved.forEach(FlowStepExtensions.unregister)
    }

    override func tearDown() {
        FlowStepExtensions.all.forEach(FlowStepExtensions.unregister)
        saved.forEach(FlowStepExtensions.register)
        super.tearDown()
    }

    private let address: [String: Any] = ["kind": "capture", "capture": "address", "toolId": "address_capture"]
    private let observation: [String: Any] = ["kind": "observation", "window_id": "w1"]

    // MARK: - Without an extension

    func test_withoutAnExtension_anAddressActionIsUnsupported() {
        XCTAssertEqual(PendingAction.decodeLenient(address), .unsupported(kind: "capture:address"))
        XCTAssertEqual(PendingAction.decodeLenient(observation), .unsupported(kind: "observation"))
        XCTAssertEqual(PendingAction.decodeLenient(["kind": "capture", "capture": "location"]), .unsupported(kind: "capture:location"))
        XCTAssertThrowsError(try PendingAction.decode(address))
    }

    func test_withoutAnExtension_onlyTheCoreCapabilitiesAreAnnounced() {
        XCTAssertEqual(FlowRunnerCapability.current, ["device_signals_v1"])
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "t", apiBaseURL: URL(string: "https://api.usesense.ai")!) { _ in
            throw URLError(.cancelled)
        }
        XCTAssertEqual(client.capabilities, ["device_signals_v1"])
        for haa in ["location_v1", "address_capture_v1", "check_in_v1", "door_photo_v1", "agent_visit_v1", "residency_observation_v1"] {
            XCTAssertFalse(client.capabilities.contains(haa), haa)
        }
    }

    // MARK: - With an extension

    func test_withAnExtension_itsKindsDecodeAsExtended() throws {
        FlowStepExtensions.register(FakeSteps())
        guard case .extended(let kind, let data) = try PendingAction.decode(address) else { return XCTFail("not extended") }
        XCTAssertEqual(kind, "capture:address")
        let raw = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(raw["toolId"] as? String, "address_capture")
        guard case .extended("observation", _) = try PendingAction.decode(observation) else { return XCTFail("not extended") }
        // A kind no extension claims is still unsupported.
        XCTAssertEqual(PendingAction.decodeLenient(["kind": "capture", "capture": "location"]), .unsupported(kind: "capture:location"))
    }

    func test_withAnExtension_itsCapabilitiesFollowTheCoresOnce() {
        FlowStepExtensions.register(FakeSteps())
        XCTAssertEqual(FlowRunnerCapability.current, ["device_signals_v1", "address_capture_v1", "fake_v1"])
    }

    func test_registeringTwice_registersOnce() {
        let steps = FakeSteps()
        FlowStepExtensions.register(steps)
        FlowStepExtensions.register(steps)
        XCTAssertEqual(FlowStepExtensions.all.count, 1)
        XCTAssertTrue(FlowStepExtensions.handler(for: "capture:address") === steps)
        XCTAssertNil(FlowStepExtensions.handler(for: "capture:face"))
    }

    func test_anExtensionSurfaceIsKeyedByItsKindAndStep() throws {
        FlowStepExtensions.register(FakeSteps())
        let key = FormSurface.key(for: try PendingAction.decode(address), stepId: "s1")
        XCTAssertEqual(key?.kind, "address")
        XCTAssertEqual(FormSurface.decide(current: key, next: key), .reuse)
        XCTAssertNil(FormSurface.key(for: try PendingAction.decode(observation), stepId: "s1"))
    }
}
