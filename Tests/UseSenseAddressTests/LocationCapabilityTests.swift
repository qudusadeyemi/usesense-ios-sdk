import XCTest
@_spi(UseSenseAddress) @testable import UseSenseSDK
@_spi(UseSenseAR) @testable import UseSenseAddress

/// `location_v1`: declared only by an install that can take a position, and
/// sent the same two ways `device_signals_v1` is.
final class LocationCapabilityTests: XCTestCase {
    private let baseURL = URL(string: "https://api.usesense.ai")!

    func test_declaresLocation_whenTheHostHasThePurposeString() {
        XCTAssertEqual(
            AddressCapability.declared(hasLocationPurposeString: true),
            ["device_signals_v1", "location_v1"]
        )
    }

    func test_doesNotDeclareLocation_withoutThePurposeString() {
        // iOS never shows the prompt without the key, so the server must not
        // send this install a location capture.
        XCTAssertEqual(AddressCapability.declared(hasLocationPurposeString: false), ["device_signals_v1"])
    }

    func test_purposeStringCheck_readsTheBundle() {
        // The test bundle itself has no location purpose string.
        XCTAssertFalse(AddressCapability.hasLocationPurposeString(in: Bundle(for: LocationCapabilityTests.self)))
        XCTAssertEqual(AddressCapability.locationPurposeStringKey, "NSLocationWhenInUseUsageDescription")
    }

    func test_aNewClientDeclaresWhatItsHostAppSupports() {
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "t", apiBaseURL: baseURL) { _ in throw URLError(.cancelled) }
        XCTAssertEqual(client.capabilities, FlowRunnerCapability.current)
        XCTAssertEqual(
            client.capabilities.contains("location_v1"),
            AddressCapability.hasLocationPurposeString(in: .main)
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
        client.capabilities = AddressCapability.declared(hasLocationPurposeString: true)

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
