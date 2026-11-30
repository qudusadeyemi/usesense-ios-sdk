import XCTest
@testable import UseSenseSDK

/// The privacy manifest must declare the location data the `location` capture
/// kind sends, or a host app's App Store privacy report is wrong.
final class LocationPrivacyManifestTests: XCTestCase {

    private func collectedTypes() throws -> [[String: Any]] {
        let url = try XCTUnwrap(
            Bundle.useSenseResources.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"),
            "PrivacyInfo.xcprivacy is not in the SDK's resource bundle"
        )
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        let root = try XCTUnwrap(plist as? [String: Any])
        return try XCTUnwrap(root["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
    }

    func test_declaresPreciseAndCoarseLocation_linked_notTracking_forAppFunctionality() throws {
        let types = try collectedTypes()
        // Precise for a normal grant; coarse for a person who grants
        // approximate location only.
        for name in ["NSPrivacyCollectedDataTypePreciseLocation", "NSPrivacyCollectedDataTypeCoarseLocation"] {
            let entry = try XCTUnwrap(
                types.first { $0["NSPrivacyCollectedDataType"] as? String == name },
                "\(name) is not declared"
            )
            XCTAssertEqual(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool, true)
            XCTAssertEqual(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
            XCTAssertEqual(
                entry["NSPrivacyCollectedDataTypePurposes"] as? [String],
                ["NSPrivacyCollectedDataTypePurposeAppFunctionality"]
            )
        }
    }

    /// Phase 2: motion activity (fitness) during background observation.
    /// The system boot time API stays declared because the device signals
    /// (DeviceSignalCollector uptime_ms) read systemUptime; the address
    /// module does not.
    func test_declaresFitness_andSystemBootTime_forObservation() throws {
        let entry = try XCTUnwrap(
            try collectedTypes().first { $0["NSPrivacyCollectedDataType"] as? String == "NSPrivacyCollectedDataTypeFitness" },
            "NSPrivacyCollectedDataTypeFitness is not declared"
        )
        XCTAssertEqual(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool, true)
        XCTAssertEqual(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
        let url = try XCTUnwrap(Bundle.useSenseResources.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let root = try XCTUnwrap(try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        let apis = try XCTUnwrap(root["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        XCTAssertNotNil(apis.first { $0["NSPrivacyAccessedAPIType"] as? String == "NSPrivacyAccessedAPICategorySystemBootTime" })
    }

    func test_declaresPhotos_forTheFrontageAndDocumentPhotos() throws {
        let entry = try XCTUnwrap(
            try collectedTypes().first { $0["NSPrivacyCollectedDataType"] as? String == "NSPrivacyCollectedDataTypePhotosorVideos" },
            "NSPrivacyCollectedDataTypePhotosorVideos is not declared"
        )
        XCTAssertEqual(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool, true)
        XCTAssertEqual(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
        XCTAssertEqual(
            entry["NSPrivacyCollectedDataTypePurposes"] as? [String],
            ["NSPrivacyCollectedDataTypePurposeAppFunctionality"]
        )
    }

    func test_declaresPhysicalAddress_forTheAddressCapture() throws {
        // The `address` kind collects the address the person types (7.1).
        let entry = try XCTUnwrap(
            try collectedTypes().first { $0["NSPrivacyCollectedDataType"] as? String == "NSPrivacyCollectedDataTypePhysicalAddress" },
            "NSPrivacyCollectedDataTypePhysicalAddress is not declared"
        )
        XCTAssertEqual(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool, true)
        XCTAssertEqual(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
        XCTAssertEqual(
            entry["NSPrivacyCollectedDataTypePurposes"] as? [String],
            ["NSPrivacyCollectedDataTypePurposeAppFunctionality"]
        )
    }

    /// Apple's 35 values for NSPrivacyCollectedDataType. A string outside this
    /// list is not recognised, so the data it was meant to declare goes
    /// undeclared in the host app's privacy report.
    private static let appleDataTypes: Set<String> = Set([
        "Name", "EmailAddress", "PhoneNumber", "PhysicalAddress", "OtherUserContactInfo",
        "Health", "Fitness", "PaymentInfo", "CreditInfo", "OtherFinancialInfo",
        "PreciseLocation", "CoarseLocation", "SensitiveInfo", "Contacts", "EmailsOrTextMessages",
        "PhotosorVideos", "AudioData", "GameplayContent", "CustomerSupport", "OtherUserContent",
        "BrowsingHistory", "SearchHistory", "UserID", "DeviceID", "PurchaseHistory",
        "ProductInteraction", "AdvertisingData", "OtherUsageData", "CrashData", "PerformanceData",
        "OtherDiagnosticData", "EnvironmentScanning", "Hands", "Head", "OtherDataTypes",
    ].map { "NSPrivacyCollectedDataType" + $0 })

    func test_everyDeclaredDataTypeIsOneAppleDefines() throws {
        for entry in try collectedTypes() {
            let name = try XCTUnwrap(entry["NSPrivacyCollectedDataType"] as? String)
            XCTAssertTrue(Self.appleDataTypes.contains(name), "\(name) is not an Apple-defined data type")
        }
    }

    func test_declaresBiometricDataAsSensitiveInfo_forTheFaceCapture() throws {
        // Apple has no face or likeness type; its Sensitive Info type covers
        // biometric data, which is what liveness and face matching collect.
        let entry = try XCTUnwrap(
            try collectedTypes().first { $0["NSPrivacyCollectedDataType"] as? String == "NSPrivacyCollectedDataTypeSensitiveInfo" },
            "NSPrivacyCollectedDataTypeSensitiveInfo is not declared"
        )
        XCTAssertEqual(entry["NSPrivacyCollectedDataTypeLinked"] as? Bool, true)
        XCTAssertEqual(entry["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
        XCTAssertEqual(
            entry["NSPrivacyCollectedDataTypePurposes"] as? [String],
            ["NSPrivacyCollectedDataTypePurposeAppFunctionality"]
        )
    }

    func test_theSdkStillDeclaresNoTracking() throws {
        let url = try XCTUnwrap(Bundle.useSenseResources.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let root = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any]
        )
        XCTAssertEqual(root["NSPrivacyTracking"] as? Bool, false)
    }
}
