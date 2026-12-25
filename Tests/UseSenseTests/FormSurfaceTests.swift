import XCTest
@_spi(UseSenseAddress) @testable import UseSenseSDK

/// What a render does with the form or location surface already on screen.
///
/// Before this, both presenters treated any surface that was up as their own
/// step's re-render. A location step next to a form step (or two forms, or two
/// location steps, in a row) kept the first step's surface and then dismissed
/// it, leaving a blank runner or the first step's fields and fix.
final class FormSurfaceTests: XCTestCase {

    /// An extension that shows `capture:location` on a held surface keyed by
    /// its descriptor fields, as the address module does.
    private final class LocationSteps: FlowStepExtension {
        let actionKinds: Set<String> = ["capture:location"]
        func capabilities() -> [String] { [] }
        func surface(kind: String, action: Data) -> FlowStepSurface? {
            let raw = (try? JSONSerialization.jsonObject(with: action)) as? [String: Any] ?? [:]
            return FlowStepSurface(kind: "location", fieldKeys: (raw["descriptorFields"] as? [[String: Any]] ?? []).compactMap { $0["key"] as? String })
        }
        @MainActor func makeRunHandler(host: FlowStepHost) -> FlowStepRunHandler { fatalError("not rendered") }
    }

    private let steps = LocationSteps()
    override func setUp() { super.setUp(); FlowStepExtensions.register(steps) }
    override func tearDown() { FlowStepExtensions.unregister(steps); super.tearDown() }

    private func field(_ key: String) -> FormField {
        FormField.decode(["key": key, "type": "text", "label": key])
    }

    private func form(_ step: String?, _ keys: [String] = ["first_name"]) -> FormSurface.Key? {
        FormSurface.key(for: .captureForm(fields: keys.map(field)), stepId: step)
    }

    private func location(_ step: String?, _ keys: [String] = ["street_name"]) -> FormSurface.Key? {
        let raw: [String: Any] = ["kind": "capture", "capture": "location", "descriptorFields": keys.map { ["key": $0] }]
        return FormSurface.key(for: try? PendingAction.decode(raw), stepId: step)
    }

    // MARK: - Keys

    func test_onlyFormAndExtensionSurfaceActionsHaveAKey() {
        XCTAssertEqual(form("s1")?.kind, "form")
        XCTAssertEqual(location("s2")?.kind, "location")
        XCTAssertEqual(location("s2")?.fieldKeys, ["street_name"])
        XCTAssertNil(FormSurface.key(for: .captureFace(toolId: nil), stepId: "s3"))
        XCTAssertNil(FormSurface.key(for: .captureIdNumber(idTypes: []), stepId: "s3"))
        XCTAssertNil(FormSurface.key(for: .awaitReview(stepId: "s3", instructions: nil), stepId: "s3"))
        XCTAssertNil(FormSurface.key(for: nil, stepId: "s3"))
    }

    // MARK: - The five sequences

    func test_formToLocation_replaces() {
        XCTAssertEqual(FormSurface.decide(current: form("s1"), next: location("s2")), .replace)
    }

    func test_locationToForm_replaces() {
        XCTAssertEqual(FormSurface.decide(current: location("s1"), next: form("s2")), .replace)
    }

    func test_locationToLocation_replaces_soTheSecondStepGetsItsOwnFieldsAndFix() {
        XCTAssertEqual(FormSurface.decide(current: location("home"), next: location("shop")), .replace)
    }

    func test_formToForm_replaces() {
        XCTAssertEqual(FormSurface.decide(current: form("s1"), next: form("s2", ["email"])), .replace)
    }

    func test_sameStepAgain_afterInvalidInput_reusesTheSurface() {
        // The person's typing must survive a server rejection.
        XCTAssertEqual(FormSurface.decide(current: form("s1"), next: form("s1")), .reuse)
        XCTAssertEqual(FormSurface.decide(current: location("s1"), next: location("s1")), .reuse)
    }

    // MARK: - Around the edges

    func test_sameStepIdButAnotherKind_replaces() {
        XCTAssertEqual(FormSurface.decide(current: form("s1", ["a"]), next: location("s1", ["a"])), .replace)
    }

    func test_withNoStepIds_differentFieldsStillTellStepsApart() {
        XCTAssertEqual(FormSurface.decide(current: form(nil, ["a"]), next: form(nil, ["b"])), .replace)
        XCTAssertEqual(FormSurface.decide(current: form(nil, ["a"]), next: form(nil, ["a"])), .reuse)
    }

    func test_nothingUp_presentsOrDoesNothing() {
        XCTAssertEqual(FormSurface.decide(current: nil, next: form("s1")), .present)
        XCTAssertEqual(FormSurface.decide(current: nil, next: location("s1")), .present)
        XCTAssertEqual(FormSurface.decide(current: nil, next: nil), FormSurface.Decision.none)
    }

    func test_formToSomethingThatIsNotAForm_takesTheFormDownFirst() {
        // A face step, a result screen or a wait: the form has to go before
        // anything else can be presented.
        XCTAssertEqual(FormSurface.decide(current: form("s1"), next: nil), .dismiss)
        XCTAssertEqual(FormSurface.decide(current: location("s1"), next: nil), .dismiss)
    }
}
