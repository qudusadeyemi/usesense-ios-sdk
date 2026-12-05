import XCTest
import UIKit
import SwiftUI
@_spi(UseSenseAddress) @testable import UseSenseSDK
@_spi(UseSenseAR) @testable import UseSenseAddress

/// The module's hook into the Flow runner: unregistered, the core treats an
/// address step as unsupported and announces none of the address
/// capabilities; registered, the module renders the step and the runner
/// announces exactly what it did when the steps were in the core.
@MainActor
final class AddressFlowStepsTests: XCTestCase {

    private let address: [String: Any] = [
        "kind": "capture", "capture": "address", "toolId": "address_capture",
        "addressConfig": ["countries": ["NG"], "entry_modes": ["typed"]],
    ]

    override func tearDown() {
        AddressCheck.register()
        super.tearDown()
    }

    func test_unregistered_anAddressActionIsUnsupported_andNoAddressCapabilityIsAnnounced() {
        FlowStepExtensions.unregister(AddressFlowSteps.shared)
        XCTAssertFalse(AddressCheck.isRegistered)
        XCTAssertEqual(PendingAction.decodeLenient(address), .unsupported(kind: "capture:address"))
        XCTAssertEqual(PendingAction.decodeLenient(["kind": "observation", "window_id": "w1"]), .unsupported(kind: "observation"))
        let caps = FlowRunnerCapability.current
        XCTAssertEqual(caps, ["device_signals_v1"])
        for haa in [AddressCapability.locationV1, AddressCapability.addressCaptureV1, AddressCapability.checkInV1,
                    AddressCapability.doorPhotoV1, AddressCapability.agentVisitV1] {
            XCTAssertFalse(caps.contains(haa), haa)
        }
    }

    func test_registered_theRunnerAnnouncesWhatTheHostCanDo() {
        AddressCheck.register()
        XCTAssertTrue(AddressCheck.isRegistered)
        // The same list, in the same order, as before the module was split
        // out: the core's Device Trust, then the address kinds.
        XCTAssertEqual(FlowRunnerCapability.current, AddressCapability.declared(host: AddressCapability.currentHost))
        XCTAssertEqual(FlowRunnerCapability.current.first, "device_signals_v1")
        XCTAssertTrue(FlowRunnerCapability.current.contains(AddressCapability.addressCaptureV1))
        XCTAssertTrue(FlowRunnerCapability.current.contains(AddressCapability.agentVisitV1))
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "t", apiBaseURL: URL(string: "https://api.usesense.ai")!) { _ in
            throw URLError(.cancelled)
        }
        XCTAssertEqual(client.capabilities, FlowRunnerCapability.current)
    }

    func test_registered_everyAddressKindIsTheModules() throws {
        AddressCheck.register()
        for kind in AddressFlowSteps.kinds {
            XCTAssertTrue(FlowStepExtensions.handler(for: kind) === AddressFlowSteps.shared, kind)
        }
        XCTAssertEqual(try PendingAction.decode(address).addressSpec?.countries, ["NG"])
    }

    func test_registered_theModuleRendersTheAddressStep() throws {
        AddressCheck.register()
        let host = FakeHost()
        let handler = AddressFlowSteps.shared.makeRunHandler(host: host)
        guard case .extended(let kind, let data) = try PendingAction.decode(address) else { return XCTFail("not extended") }
        XCTAssertFalse(handler.holdsSurface)
        handler.present(kind: kind, action: data)
        XCTAssertTrue(handler.holdsSurface, "the address surface holds the person's answers")
        XCTAssertEqual(host.surfaces, ["capture:address"])
        XCTAssertTrue(host.presented is UIHostingController<AddressCaptureScreen>)
        XCTAssertTrue(host.unsupported.isEmpty)
        handler.tearDown()
        XCTAssertFalse(handler.holdsSurface)
    }

    func test_theResultScreenOffersADisputeOnlyForAReviewedAddressStep() throws {
        let handler = AddressFlowSteps.shared.makeRunHandler(host: FakeHost())
        func view(_ verdict: String) throws -> FlowRunView {
            try FlowRunView.decode([
                "flowRun": ["id": "fr_1", "state": "completed", "outcome": "review", "cursorStepId": NSNull(),
                            "environment": "production", "pendingAction": NSNull()],
                "stepRuns": [["stepId": "addr", "verdict": verdict, "signals": ["address": ["claim_id": "clm_1"]]]],
            ])
        }
        var screen = FlowResultView(kind: .review, continueTitle: "Done", onContinue: {})
        XCTAssertTrue(handler.configureResult(&screen, view: try view("review"), presenter: { nil }))
        XCTAssertNotNil(screen.onWrong)
        var passed = FlowResultView(kind: .success, continueTitle: "Done", onContinue: {})
        XCTAssertFalse(handler.configureResult(&passed, view: try view("pass"), presenter: { nil }))
        XCTAssertNil(passed.onWrong)
    }
}

/// A `FlowStepHost` that records what the module asks of the runner.
@MainActor
private final class FakeHost: FlowStepHost {
    final class Presenter: UIViewController {
        var shown: UIViewController?
        override func present(_ vc: UIViewController, animated: Bool, completion: (() -> Void)? = nil) { shown = vc }
    }

    let root = Presenter()
    var presented: UIViewController? { root.shown }
    var surfaces: [String] = []
    var unsupported: [String] = []

    var presenter: UIViewController { root }
    let client = FlowsClient(flowRunId: "fr_1", sdkToken: "t", apiBaseURL: URL(string: "https://api.usesense.ai")!) { _ in
        throw URLError(.cancelled)
    }
    let options = RunFlowOptions(flowRunId: "fr_1", sdkToken: "t")
    var currentView: FlowRunView?
    var brandingHeader: USBrandingHeader? { nil }
    var fieldErrors: [String: String] = [:]

    func advance(inputs: [String: Any], intercept: ((FlowError) async -> Bool)?, beforeRender: ((FlowRunView, @escaping () -> Void) -> Void)?) async {}
    func load() async {}
    func reload() async -> Bool { false }
    func render() {}
    func cancelRun() async {}
    func finish(_ result: Result<FlowRunResult, FlowError>) {}
    func presentTerminalError(_ error: FlowError) {}
    func presentUnsupported(kind: String) { unsupported.append(kind) }
    func showSpinner(message: String?) {}
    func hideSpinner() {}
    func surfacePresented(kind: String, action: Data) { surfaces.append(kind) }
    func tearDownSurface(_ completion: @escaping () -> Void) { completion() }
    func presentFaceCapture(toolId: String?, purpose: String?, onCaptured: @escaping (String) -> Void) {}
}
