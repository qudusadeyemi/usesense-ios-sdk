import XCTest

/// Human at Address stays out of the core: only UseSenseAddress links
/// CoreLocation, MapKit, BackgroundTasks and UserNotifications, and the
/// release ships it next to the core at the core's version.
final class AddressPackagingTests: XCTestCase {
    static let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func read(_ path: String) throws -> String {
        try String(contentsOf: Self.root.appendingPathComponent(path), encoding: .utf8)
    }

    private func swiftSources(_ dir: String) -> [(String, String)] {
        let base = Self.root.appendingPathComponent(dir)
        let files = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return files.filter { $0.pathExtension == "swift" }.compactMap { url in
            (try? String(contentsOf: url, encoding: .utf8)).map { (url.lastPathComponent, $0) }
        }
    }

    func testCoreNeverLinksTheAddressFrameworks() throws {
        let core = swiftSources("Sources/UseSense")
        XCTAssertGreaterThan(core.count, 50)
        for (name, text) in core {
            for framework in ["CoreLocation", "MapKit", "BackgroundTasks", "UserNotifications"] {
                XCTAssertFalse(text.contains("import \(framework)"), "\(name) imports \(framework)")
            }
        }
        let podspec = try read("UseSenseSDK.podspec")
        let frameworks = podspec.components(separatedBy: "\n").filter { $0.contains("frameworks") }.joined()
        XCTAssertFalse(frameworks.contains("CoreLocation"))
        XCTAssertFalse(frameworks.contains("MapKit"))
        let address = try read("UseSenseAddress.podspec")
        XCTAssertTrue(address.contains("'CoreLocation'"))
        XCTAssertTrue(address.contains("'MapKit'"))
        XCTAssertTrue(address.contains("s.dependency 'UseSenseSDK'"))
        XCTAssertTrue(try read("UseSenseAR.podspec").contains("s.dependency 'UseSenseAddress'"))
        let package = try read("Package.swift")
        XCTAssertTrue(package.contains("name: \"UseSenseAddress\""))
    }

    func testReleaseShipsUseSenseAddressAtTheCoreVersion() throws {
        let workflow = try read(".github/workflows/release-ios.yml")
        XCTAssertTrue(try read("scripts/build-xcframeworks.sh").contains("UseSenseSDK UseSenseAddress UseSenseAR"))
        XCTAssertTrue(workflow.contains("build/UseSenseAddress.xcframework.zip"))
        XCTAssertFalse(workflow.contains("pod trunk push UseSenseAddress"))

        func version(_ text: String, after marker: String) -> String? {
            guard let r = text.range(of: marker) else { return nil }
            let rest = text[r.upperBound...]
            guard let open = rest.firstIndex(where: { $0 == "'" || $0 == "\"" }) else { return nil }
            let tail = rest[rest.index(after: open)...]
            return tail.firstIndex(where: { $0 == "'" || $0 == "\"" }).map { String(tail[..<$0]) }
        }
        let core = try XCTUnwrap(version(try read("Sources/UseSense/UseSense.swift"), after: "public static let version ="))
        XCTAssertEqual(version(try read("UseSenseAddress.podspec"), after: "s.version"), core)
        let project = try read("XCFrameworkBuild/project.yml")
        let target = String(project[try XCTUnwrap(project.range(of: "\n  UseSenseAddress:")).lowerBound...])
        // The framework takes the core's version at build time
        // (scripts/build-xcframeworks.sh exports USESENSE_VERSION from
        // UseSense.version, and fails when a podspec disagrees).
        XCTAssertEqual(version(target, after: "CFBundleShortVersionString:"), "${USESENSE_VERSION}")
        XCTAssertEqual(version(target, after: "MARKETING_VERSION:"), "${USESENSE_VERSION}")
        XCTAssertTrue(try read("scripts/build-xcframeworks.sh").contains("export USESENSE_VERSION=\"$VERSION\""))
        XCTAssertTrue(try read("RELEASING.md").contains("UseSenseAddress.podspec"))
    }

    /// The module's own manifest ships with it.
    func testTheModuleShipsItsPrivacyManifest() throws {
        XCTAssertTrue(FileManager.default.fileExists(atPath: Self.root.appendingPathComponent("Sources/UseSenseAddress/Resources/PrivacyInfo.xcprivacy").path))
        XCTAssertTrue(try read("UseSenseAddress.podspec").contains("Sources/UseSenseAddress/Resources/**/*.xcprivacy"))
        XCTAssertTrue(try read("XCFrameworkBuild/project.yml").contains("../Sources/UseSenseAddress/Resources/PrivacyInfo.xcprivacy"))
    }
}
