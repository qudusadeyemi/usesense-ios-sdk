#if canImport(UIKit) && canImport(SwiftUI)
import SwiftUI
import XCTest
@_spi(UseSenseAddress) @testable import UseSenseSDK
@testable import UseSenseAddress

@MainActor
final class AddressIllustrationTests: XCTestCase {
    typealias P = AddressIllustrationPath

    // MARK: Parser

    func testParsesMoveLineCurveClose() throws {
        let segments = try P.parse("M10 20 L30,40 C1 2 3 4 5 6 Z")
        XCTAssertEqual(segments, [
            .move(CGPoint(x: 10, y: 20)),
            .line(CGPoint(x: 30, y: 40)),
            .curve(CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4), CGPoint(x: 5, y: 6)),
            .close,
        ])
    }

    func testCommandsNextToNumbersAndSignsSplitNumbers() throws {
        XCTAssertEqual(try P.parse("M-1.5-2L.5.25z"), [
            .move(CGPoint(x: -1.5, y: -2)),
            .line(CGPoint(x: 0.5, y: 0.25)),
            .close,
        ])
    }

    func testRepeatedGroupsRepeatTheCommandAndMoveRepeatsAsLine() throws {
        XCTAssertEqual(try P.parse("M0 0 1 1 L2 2 3 3"), [
            .move(.zero), .line(CGPoint(x: 1, y: 1)), .line(CGPoint(x: 2, y: 2)), .line(CGPoint(x: 3, y: 3)),
        ])
    }

    func testLeftoverNumbersAreAnError() {
        XCTAssertThrowsError(try P.parse("M0 0 L1")) { XCTAssertEqual($0 as? P.ParseError, .leftover(command: "L", count: 1)) }
        XCTAssertThrowsError(try P.parse("M0 0 C1 2 3 4 5")) { XCTAssertEqual($0 as? P.ParseError, .leftover(command: "C", count: 5)) }
        XCTAssertThrowsError(try P.parse("M0 0 Z 4")) { XCTAssertEqual($0 as? P.ParseError, .leftover(command: "Z", count: 1)) }
        XCTAssertThrowsError(try P.parse("M")) { XCTAssertEqual($0 as? P.ParseError, .leftover(command: "M", count: 0)) }
        XCTAssertThrowsError(try P.parse("4 5")) { XCTAssertEqual($0 as? P.ParseError, .noCommand) }
    }

    func testOtherCommandsAreRefused() {
        XCTAssertThrowsError(try P.parse("M0 0 A1 1 0 0 1 2 2")) { XCTAssertEqual($0 as? P.ParseError, .unknownCommand("A")) }
        XCTAssertThrowsError(try P.parse("M0 0 H4")) { XCTAssertEqual($0 as? P.ParseError, .unknownCommand("H")) }
    }

    func testEmptyPathIsEmpty() throws {
        XCTAssertEqual(try P.parse(""), [])
    }

    func testCGPathFollowsTheSegments() throws {
        let path = P.cgPath(try P.parse("M0 0 L240 0 L240 180 Z"))
        XCTAssertEqual(path.boundingBoxOfPath, CGRect(x: 0, y: 0, width: 240, height: 180))
    }

    /// Every layer of every illustration parses with nothing left over, and
    /// stays on the 240 x 180 canvas.
    func testEveryIllustrationParses() throws {
        XCTAssertEqual(AddressIllustrationData.all.count, 19)
        let canvas = CGRect(x: 0, y: 0, width: AddressIllustrationData.width, height: AddressIllustrationData.height).insetBy(dx: -1, dy: -1)
        for (name, layers) in AddressIllustrationData.all {
            XCTAssertFalse(layers.isEmpty, name)
            for (i, layer) in layers.enumerated() {
                let segments: [P.Segment]
                do { segments = try P.parse(layer.d) } catch {
                    XCTFail("\(name) layer \(i): \(error)")
                    continue
                }
                XCTAssertFalse(segments.isEmpty, "\(name) layer \(i)")
                guard case .move = segments.first else { return XCTFail("\(name) layer \(i) starts without M") }
                XCTAssertTrue(canvas.contains(P.cgPath(segments).boundingBoxOfPath), "\(name) layer \(i) leaves the canvas")
                XCTAssertTrue(layer.fill != nil || layer.stroke != nil, "\(name) layer \(i) paints nothing")
                if layer.stroke != nil { XCTAssertGreaterThan(layer.width, 0, "\(name) layer \(i)") }
            }
            XCTAssertEqual(P.layers(name).count, layers.count, name)
        }
    }

    func testLayersAreCached() {
        let a = P.layers("address")
        let b = P.layers("address")
        XCTAssertFalse(a.isEmpty)
        XCTAssertTrue(a.first?.path === b.first?.path)
        XCTAssertTrue(P.layers("no_such_art").isEmpty)
    }

    func testEveryNameIsInTheDataAndBack() {
        XCTAssertEqual(Set(AddressArt.allCases.map(\.rawValue)), Set(AddressIllustrationData.all.keys))
    }

    // MARK: Tones

    func testSoftToneOpacity() {
        XCTAssertEqual(AddressIllustrationPalette.softOpacity(dark: false), 0.14)
        XCTAssertEqual(AddressIllustrationPalette.softOpacity(dark: true), 0.20)
    }

    func testDarkFollowsTheAppearanceModeThenTheSystem() {
        XCTAssertTrue(AddressIllustrationPalette.isDark(mode: nil, scheme: .dark))
        XCTAssertFalse(AddressIllustrationPalette.isDark(mode: nil, scheme: .light))
        XCTAssertTrue(AddressIllustrationPalette.isDark(mode: .auto, scheme: .dark))
        XCTAssertFalse(AddressIllustrationPalette.isDark(mode: .light, scheme: .dark))
        XCTAssertTrue(AddressIllustrationPalette.isDark(mode: .dark, scheme: .light))
    }

    private func rgba(_ color: Color, dark: Bool) -> [CGFloat] {
        let ui = UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: dark ? .dark : .light))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        return [r, g, b, a].map { ($0 * 255).rounded() }
    }

    func testTonesComeFromTheResolvedAppearance() {
        FlowAppearanceResolver.set(FlowAppearance(colors: AppearanceColors(primary: "#1F7A4D")))
        defer { FlowAppearanceResolver.reset() }
        for dark in [false, true] {
            let palette = AddressIllustrationPalette.resolved(dark: dark)
            XCTAssertEqual(rgba(palette.color(.accent), dark: dark), [0x1F, 0x7A, 0x4D, 255])
            XCTAssertEqual(rgba(palette.color(.accent), dark: dark), rgba(USColors.primary, dark: dark))
            XCTAssertEqual(rgba(palette.color(.paper), dark: dark), rgba(USColors.background, dark: dark))
            XCTAssertEqual(rgba(palette.color(.ink), dark: dark), rgba(USColors.foreground, dark: dark))
            XCTAssertEqual(rgba(palette.color(.muted), dark: dark), rgba(USColors.mutedForeground, dark: dark))
        }
        XCTAssertNotEqual(rgba(USColors.background, dark: false), rgba(USColors.background, dark: true), "paper follows the mode")
    }

    // MARK: Layout

    func testHeightIsCappedAndScaledToTheRoom() {
        typealias L = AddressIllustrationLayout
        XCTAssertEqual(L.height(available: 700, dynamicType: .large), 150)
        XCTAssertEqual(L.height(available: 480, dynamicType: .large), 120)
        XCTAssertEqual(L.height(available: 700, dynamicType: .xxLarge), 110)
        XCTAssertEqual(L.height(available: 700, dynamicType: .large, cap: 80), 80)
        XCTAssertNil(L.height(available: 250, dynamicType: .large), "landscape or keyboard up: no art")
        XCTAssertNil(L.height(available: 900, dynamicType: .accessibility1), "accessibility sizes: no art")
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
            let large = CaptureExplanationView(title: "Allow location", message: "Large text check.", bullets: [], primaryTitle: "Continue",
                                               secondaryTitle: "Not now", brandColor: USColors.primary, branding: nil,
                                               illustration: .location, onPrimary: {}, onSecondary: {})
                .environment(\.dynamicTypeSize, .accessibility2)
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
