#if canImport(UIKit) && canImport(SwiftUI)
import SwiftUI
import XCTest
@_spi(UseSenseAddress) @testable import UseSenseSDK
@testable import UseSenseAddress

@MainActor
final class AddressIllustrationTests: XCTestCase {
    // MARK: Data (drawn by the core renderer)

    /// Every layer of every address illustration parses with nothing left
    /// over, stays on the 240 x 180 canvas and paints something.
    func testEveryIllustrationParses() {
        XCTAssertEqual(AddressIllustrationData.all.count, 19)
        XCTAssertEqual(AddressArt.set.problems(), [])
        for (name, layers) in AddressIllustrationData.all {
            XCTAssertEqual(AddressArt.set.shapes(name).count, layers.count, name)
        }
    }

    func testEveryNameIsInTheDataAndBack() {
        XCTAssertEqual(Set(AddressArt.allCases.map(\.rawValue)), Set(AddressIllustrationData.all.keys))
    }

    func testTheAddressSetIsParsedOnce() {
        let a = AddressArt.set.shapes("address")
        let b = AddressArt.set.shapes("address")
        XCTAssertFalse(a.isEmpty)
        XCTAssertTrue(a.first?.path === b.first?.path)
    }

    // MARK: Which page gets which

    func testSetupPagesGetTheirIllustration() {
        let power = ObservationPower(batteryPct: nil, charging: nil, lowPowerMode: true, backgroundRefresh: "denied")
        let expected: [(ObservationSetupFlow.Screen, AddressArt)] = [
            (.explain, .address),
            (.whenInUse, .location),
            (.always, .locationAlways),
            (.precision, .precise),
            (.motion, .motion),
            (.notifications, .reminders),
            (.keepWorking(power), .overnight),
            (.slot(hours: 2, starts: ["08:00"]), .usualTimes),
            (.working, .settingUp),
            (.done(route: "passive"), .allSet),
            (.done(route: "check_in"), .checkInInstead),
            (.ended, .ended),
            (.failed("x"), .error),
        ]
        for (screen, art) in expected {
            for profile in ["home", "shop"] {
                XCTAssertEqual(ObservationSetupCopy.page(screen, profile: profile).illustration, art, ObservationSetupFlow.name(screen))
            }
        }
    }

    func testAddressEntryPagesGetTheirIllustration() {
        typealias S = AddressCaptureScreen
        XCTAssertEqual(S.illustration(for: .intro, mapShowing: false, hasSuggestions: false), .address)
        XCTAssertEqual(S.illustration(for: .typed, mapShowing: false, hasSuggestions: false), .address)
        XCTAssertEqual(S.illustration(for: .map, mapShowing: false, hasSuggestions: false), .mapSearch)
        XCTAssertNil(S.illustration(for: .map, mapShowing: false, hasSuggestions: true), "suggestions take the room")
        XCTAssertNil(S.illustration(for: .map, mapShowing: true, hasSuggestions: false), "the map fills the page")
        for screen: AddressCaptureModel.Screen in [.country, .placeType, .region(0), .hours, .hereNow, .confirm] {
            XCTAssertNil(S.illustration(for: screen, mapShowing: false, hasSuggestions: false))
        }
    }

    func testProgressScreenArt() {
        XCTAssertEqual(AddressProgressScreen.illustration(ended: false), .progress)
        XCTAssertEqual(AddressProgressScreen.illustration(ended: true), .ended)
    }

    func testOtherPagesNameArtThatExists() {
        XCTAssertEqual(CaptureExplanationView.checkInArt, .checkIn)
        XCTAssertEqual(CaptureExplanationView.doorArt, .door)
        XCTAssertEqual(CaptureExplanationView.locationBlockedArt, .location)
        XCTAssertEqual(AddressProgressScreen.remindersArt, .reminders)
        for art in AddressArt.allCases {
            XCTAssertNotNil(AddressIllustrationData.all[art.rawValue], art.rawValue)
        }
    }
}
#endif

#if canImport(UIKit) && canImport(SwiftUI)
/// Renders illustrated pages to PNGs for a look at layout, tint and dark
/// mode. Only when ADDRESS_ILLUSTRATION_SNAPSHOTS names a folder (pass it
/// as TEST_RUNNER_ADDRESS_ILLUSTRATION_SNAPSHOTS to xcodebuild); otherwise
/// it does nothing.
@MainActor
final class AddressIllustrationSnapshotTests: XCTestCase {
    func testRenderIllustratedPages() throws {
        guard let dir = ProcessInfo.processInfo.environment["ADDRESS_ILLUSTRATION_SNAPSHOTS"], !dir.isEmpty else { return }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let power = ObservationPower(batteryPct: nil, charging: nil, lowPowerMode: true, backgroundRefresh: "denied")
        let pages: [(String, ObservationSetupFlow.Screen)] = [
            ("location", .whenInUse), ("location_always", .always), ("reminders", .notifications),
            ("overnight", .keepWorking(power)), ("setting_up", .working), ("all_set", .done(route: "passive")),
            ("error", .failed("We couldn't finish setting up. Check your connection and try again.")),
        ]
        let brands: [(String, FlowAppearance?)] = [
            ("sense", nil),
            ("green", FlowAppearance(colors: AppearanceColors(primary: "#1F7A4D"))),
        ]
        for (brand, appearance) in brands {
            FlowAppearanceResolver.set(appearance)
            defer { FlowAppearanceResolver.reset() }
            for (name, screen) in pages where brand == "sense" || name == "location_always" {
                let page = ObservationSetupCopy.page(screen, profile: "home")
                let view = CaptureExplanationView(
                    title: page.title, message: page.message, bullets: page.bullets, primaryTitle: page.primary,
                    secondaryTitle: page.secondary, brandColor: USColors.primary, branding: nil,
                    illustration: page.illustration, isBusy: screen == .working, onPrimary: {}, onSecondary: page.secondary == nil ? nil : {})
                for size in [("", CGSize(width: 390, height: 844)), ("-se", CGSize(width: 375, height: 667))] where size.0.isEmpty || name == "location_always" {
                    for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
                        try render(view, scheme: scheme, size: size.1, to: "\(dir)/\(brand)-\(name)\(size.0)-\(mode).png")
                    }
                }
            }
        }
        for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            let door = DoorPhotoScreen(model: DoorPhotoModel(spec: DoorPhotoCaptureSpec.decode([:])), brandColor: USColors.primary, branding: nil,
                                       onExplained: {}, onDecline: {}, onTakePhoto: {}, onContinue: {})
            try render(door, scheme: scheme, size: CGSize(width: 390, height: 844), to: "\(dir)/sense-door-\(mode).png")
            UseSenseIllustrationLayout.categoryOverride = .accessibilityExtraLarge
            defer { UseSenseIllustrationLayout.categoryOverride = nil }
            let large = CaptureExplanationView(title: "Allow location", message: "Large text check.", bullets: [], primaryTitle: "Continue",
                                               secondaryTitle: "Not now", brandColor: USColors.primary, branding: nil,
                                               illustration: .location, onPrimary: {}, onSecondary: {})
            try render(large, scheme: scheme, size: CGSize(width: 390, height: 844), to: "\(dir)/sense-location-ax2-\(mode).png")
        }
    }

    private func render<V: View>(_ view: V, scheme: ColorScheme, size: CGSize, to path: String) throws {
        let host = UIHostingController(rootView: view.environment(\.colorScheme, scheme))
        host.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow()
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = host.overrideUserInterfaceStyle
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let image = UIGraphicsImageRenderer(size: size).image { ctx in
            if scene != nil {
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            } else {
                host.view.layer.render(in: ctx.cgContext)
            }
        }
        try XCTUnwrap(image.pngData()).write(to: URL(fileURLWithPath: path))
        window.isHidden = true
        print("snapshot \(path) scene=\(scene != nil)")
    }
}
#endif
