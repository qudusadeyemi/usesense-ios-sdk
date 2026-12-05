import XCTest
@_spi(UseSenseAddress) @testable import UseSenseSDK

/// The core SDK's privacy manifest declares what the core collects: the face
/// capture (biometric data as Sensitive Info), the voice challenge's audio
/// and document photos. Location, motion and a typed address are the
/// optional UseSenseAddress module's, declared in its own manifest.
final class PrivacyManifestTests: XCTestCase {

    private func root() throws -> [String: Any] {
        let url = try XCTUnwrap(
            Bundle.useSenseResources.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"),
            "PrivacyInfo.xcprivacy is not in the SDK's resource bundle"
        )
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        return try XCTUnwrap(plist as? [String: Any])
    }

    private func collectedTypes() throws -> [String] {
        let types = try XCTUnwrap(try root()["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        return types.compactMap { $0["NSPrivacyCollectedDataType"] as? String }
    }

    func test_declaresExactlyWhatTheCoreCollects() throws {
        XCTAssertEqual(Set(try collectedTypes()), [
            "NSPrivacyCollectedDataTypeSensitiveInfo",
            "NSPrivacyCollectedDataTypeAudioData",
            "NSPrivacyCollectedDataTypePhotosorVideos",
        ])
    }

    func test_declaresNoAddressModuleDataTypes() throws {
        let types = Set(try collectedTypes())
        for name in ["PreciseLocation", "CoarseLocation", "Fitness", "PhysicalAddress"] {
            XCTAssertFalse(types.contains("NSPrivacyCollectedDataType" + name), "\(name) belongs to UseSenseAddress")
        }
    }

    /// UserDefaults (CA92.1, debug flags) and the boot clock (35F9.1,
    /// capture durations measured on the device only); nothing derived from
    /// either leaves the device, and no Disk Space reason is declared because
    /// no disk space API is read.
    func test_declaresExactlyTheRequiredReasonAPIsReadOnDevice() throws {
        let apis = try XCTUnwrap(try root()["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        var declared: [String: [String]] = [:]
        for api in apis {
            declared[api["NSPrivacyAccessedAPIType"] as? String ?? ""] = api["NSPrivacyAccessedAPITypeReasons"] as? [String]
        }
        XCTAssertEqual(declared, [
            "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"],
            "NSPrivacyAccessedAPICategorySystemBootTime": ["35F9.1"],
        ])
    }

    func test_theSdkStillDeclaresNoTracking() throws {
        XCTAssertEqual(try root()["NSPrivacyTracking"] as? Bool, false)
    }
}
