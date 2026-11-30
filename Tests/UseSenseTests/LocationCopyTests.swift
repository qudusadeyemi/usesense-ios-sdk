import XCTest
@testable import UseSenseSDK

/// `copy.location`: the key the web SDK's FlowCopy contract has and the iOS
/// mirror was missing, so an operator's wording for the location surface was
/// dropped on iOS.
final class LocationCopyTests: XCTestCase {

    func test_decodesTheSameKeysTheWebContractUses() {
        let copy = FlowCopy.decodeFromJSONObject([
            "location": [
                "title": "Where is your shop?",
                "subtitle": "Do this at the shop if you can.",
                "retry": "Try again",
                "frontageLabel": "Photo of the shopfront",
                "frontageHint": "Optional.",
                "frontageDone": "Got it.",
                "frontageFailed": "No luck. Carry on without it.",
            ],
        ])
        XCTAssertEqual(copy?.location, FlowCopy.Location(
            title: "Where is your shop?",
            subtitle: "Do this at the shop if you can.",
            retry: "Try again",
            frontageLabel: "Photo of the shopfront",
            frontageHint: "Optional.",
            frontageDone: "Got it.",
            frontageFailed: "No luck. Carry on without it."
        ))
    }

    func test_aPayloadWithoutLocationStillDecodes() {
        let copy = FlowCopy.decodeFromJSONObject(["form": ["title": "Details"]])
        XCTAssertNotNil(copy)
        XCTAssertNil(copy?.location)
    }

    func test_mergeIsPerField_codeOverDashboard_blankIsUnset() {
        let code = FlowCopy(location: FlowCopy.Location(title: "From code", frontageLabel: "   "))
        let dashboard = FlowCopy(location: FlowCopy.Location(
            title: "From dashboard", subtitle: "Dashboard subtitle", frontageLabel: "Dashboard label"
        ))
        let merged = FlowCopy.merge(high: code, low: dashboard)
        XCTAssertEqual(merged?.location?.title, "From code")
        XCTAssertEqual(merged?.location?.subtitle, "Dashboard subtitle")
        XCTAssertEqual(merged?.location?.frontageLabel, "Dashboard label")
        XCTAssertNil(merged?.location?.frontageDone)
    }

    @MainActor
    func test_theResolverFallsBackToTheBuiltInCopy() {
        FlowCopyResolver.set(FlowCopy(location: FlowCopy.Location(frontageDone: "Got it.")))
        defer { FlowCopyResolver.reset() }
        XCTAssertEqual(FlowCopyResolver.text(\.location?.frontageDone, default: "Photo added."), "Got it.")
        XCTAssertEqual(
            FlowCopyResolver.text(\.location?.frontageLabel, default: "Add a photo of the building"),
            "Add a photo of the building"
        )
    }
}
