import XCTest

/// ARKit stays in UseSenseAR; the module reads no required-reason API.
final class DoorScanPackagingTests: XCTestCase {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    func swiftSources(_ dir: String) throws -> [(String, String)] {
        let base = Self.root.appendingPathComponent(dir)
        let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return try files.filter { $0.pathExtension == "swift" }.map { ($0.lastPathComponent, try String(contentsOf: $0, encoding: .utf8)) }
    }

    func testCoreNeverImportsARKit() throws {
        let core = try swiftSources("Sources/UseSense")
        XCTAssertGreaterThan(core.count, 50)
        for (name, text) in core {
            XCTAssertFalse(text.contains("import ARKit"), name)
            XCTAssertFalse(text.contains("ARWorldTrackingConfiguration"), name)
        }
        let podspec = try String(contentsOf: Self.root.appendingPathComponent("UseSenseSDK.podspec"), encoding: .utf8)
        let frameworks = podspec.components(separatedBy: "\n").filter { $0.contains("frameworks") }.joined()
        XCTAssertFalse(frameworks.contains("ARKit"))
        let ar = try String(contentsOf: Self.root.appendingPathComponent("UseSenseAR.podspec"), encoding: .utf8)
        XCTAssertTrue(ar.contains("'ARKit'"))
        XCTAssertTrue(ar.contains("s.dependency 'UseSenseSDK'"))
        let package = try String(contentsOf: Self.root.appendingPathComponent("Package.swift"), encoding: .utf8)
        XCTAssertEqual(package.components(separatedBy: ".linkedFramework(\"ARKit\")").count, 2)
    }

    /// CocoaPods Trunk is read-only from 2026-12-02: UseSenseAR is never
    /// pushed there, ships on the GitHub release and through SwiftPM, and
    /// carries the core's version wherever a release writes one.
    func testReleaseShipsUseSenseARWithoutTrunkAtTheCoreVersion() throws {
        func read(_ path: String) throws -> String {
            try String(contentsOf: Self.root.appendingPathComponent(path), encoding: .utf8)
        }
        let workflow = try read(".github/workflows/release-ios.yml")
        XCTAssertFalse(workflow.contains("pod trunk push UseSenseAR"))
        XCTAssertFalse(workflow.contains("publish-ar:"))
        XCTAssertTrue(workflow.contains("build/UseSenseAR.xcframework.zip"))
        XCTAssertTrue(try read("Package.swift").contains("name: \"UseSenseAR\""))

        func version(_ text: String, after marker: String) -> String? {
            guard let r = text.range(of: marker) else { return nil }
            let rest = text[r.upperBound...]
            guard let open = rest.firstIndex(where: { $0 == "'" || $0 == "\"" }) else { return nil }
            let tail = rest[rest.index(after: open)...]
            return tail.firstIndex(where: { $0 == "'" || $0 == "\"" }).map { String(tail[..<$0]) }
        }
        let core = try XCTUnwrap(version(try read("Sources/UseSense/UseSense.swift"), after: "public static let version ="))
        XCTAssertEqual(version(try read("UseSenseAR.podspec"), after: "s.version"), core)
        // The framework takes the core's version at build time
        // (scripts/build-xcframeworks.sh exports USESENSE_VERSION from
        // UseSense.version, and fails when a podspec disagrees).
        let project = try read("XCFrameworkBuild/project.yml")
        let arTarget = String(project[try XCTUnwrap(project.range(of: "\n  UseSenseAR:")).lowerBound...])
        XCTAssertEqual(version(arTarget, after: "CFBundleShortVersionString:"), "${USESENSE_VERSION}")
        XCTAssertEqual(version(arTarget, after: "MARKETING_VERSION:"), "${USESENSE_VERSION}")
        let script = try read("scripts/build-xcframeworks.sh")
        XCTAssertTrue(script.contains("for spec in UseSenseSDK UseSenseMediaPipe UseSenseAddress UseSenseAR"))
        // The release checklist bumps UseSenseAR with the core.
        XCTAssertTrue(try read("RELEASING.md").contains("UseSenseAR.podspec"))
    }

    func testNoRequiredReasonAPIsAndAnEmptyAccessedList() throws {
        let banned = ["UserDefaults", "systemUptime", "mach_absolute_time", "attributesOfFileSystem", "systemFreeSize",
                      "creationDate", "modificationDate", "contentModificationDate", "activeInputModes", "fileModificationDate"]
        for (name, text) in try swiftSources("Sources/UseSenseAR") {
            for api in banned { XCTAssertFalse(text.contains(api), "\(name) uses \(api)") }
        }
        let url = Self.root.appendingPathComponent("Sources/UseSenseAR/Resources/PrivacyInfo.xcprivacy")
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual((plist["NSPrivacyAccessedAPITypes"] as? [Any])?.count, 0)
        let collected = (plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]])?.compactMap { $0["NSPrivacyCollectedDataType"] as? String } ?? []
        XCTAssertTrue(collected.contains("NSPrivacyCollectedDataTypePreciseLocation"))
        XCTAssertTrue(collected.contains("NSPrivacyCollectedDataTypePhotosorVideos"))
    }

    /// No copy may say or imply images are blurred or anonymised.
    func testNoBlurClaims() throws {
        for (name, text) in try swiftSources("Sources/UseSenseAR") {
            let strings = text.components(separatedBy: "\"").enumerated().filter { $0.offset % 2 == 1 }.map { $0.element.lowercased() }
            for s in strings {
                XCTAssertFalse(s.contains("blur") || s.contains("anonymi") || s.contains("masked"), "\(name): \(s)")
            }
        }
    }
}
