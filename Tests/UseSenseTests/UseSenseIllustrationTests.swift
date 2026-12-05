#if canImport(UIKit) && canImport(SwiftUI)
import SwiftUI
import XCTest
@_spi(UseSenseAddress) @testable import UseSenseSDK

@MainActor
final class UseSenseIllustrationTests: XCTestCase {
    typealias P = UseSenseIllustrationPath

    // MARK: Parser

    func testParsesMoveLineCurveClose() throws {
        XCTAssertEqual(try P.parse("M10 20 L30,40 C1 2 3 4 5 6 Z"), [
            .move(CGPoint(x: 10, y: 20)),
            .line(CGPoint(x: 30, y: 40)),
            .curve(CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4), CGPoint(x: 5, y: 6)),
            .close,
        ])
    }

    func testCommandsNextToNumbersAndSignsSplitNumbers() throws {
        XCTAssertEqual(try P.parse("M-1.5-2L.5.25z"), [
            .move(CGPoint(x: -1.5, y: -2)), .line(CGPoint(x: 0.5, y: 0.25)), .close,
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
        XCTAssertEqual(P.cgPath(try P.parse("M0 0 L240 0 L240 180 Z")).boundingBoxOfPath, CGRect(x: 0, y: 0, width: 240, height: 180))
    }

    func testProblemsAreReported() {
        let set = UseSenseIllustrationSet([
            "bad": [UseSenseIllustrationLayer(d: "M0 0 L1", fill: .ink, stroke: nil, width: 0)],
            "off": [UseSenseIllustrationLayer(d: "M0 0 L400 0", fill: nil, stroke: .ink, width: 2)],
            "none": [UseSenseIllustrationLayer(d: "M0 0 L1 1", fill: nil, stroke: nil, width: 0)],
        ])
        XCTAssertEqual(set.problems().count, 3)
        XCTAssertTrue(set.shapes("bad").isEmpty, "a layer that does not parse is left out")
    }

    // MARK: The core set

    /// Every layer of every core illustration parses with nothing left over,
    /// stays on the canvas and paints something.
    func testEveryCoreIllustrationParses() {
        XCTAssertEqual(UseSenseIllustrationData.all.count, 24)
        XCTAssertEqual(UseSenseIllustrationSet.core.problems(), [])
        for (name, layers) in UseSenseIllustrationData.all {
            XCTAssertEqual(UseSenseIllustrationSet.core.shapes(name).count, layers.count, name)
        }
    }

    func testEveryNameIsInTheDataAndBack() {
        XCTAssertEqual(Set(UseSenseArt.allCases.map(\.rawValue)), Set(UseSenseIllustrationData.all.keys))
    }

    func testShapesAreCached() {
        let a = UseSenseIllustrationSet.core.shapes("verified")
        let b = UseSenseIllustrationSet.core.shapes("verified")
        XCTAssertFalse(a.isEmpty)
        XCTAssertTrue(a.first?.path === b.first?.path)
        XCTAssertTrue(UseSenseIllustrationSet.core.shapes("no_such_art").isEmpty)
    }

    // MARK: Tones

    private func rgba(_ color: Color, dark: Bool) -> [CGFloat] {
        let ui = UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: dark ? .dark : .light))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        return [r, g, b, a].map { ($0 * 255).rounded() }
    }

    func testSoftToneOpacity() {
        XCTAssertEqual(UseSenseIllustrationPalette.softOpacity(dark: false), 0.14)
        XCTAssertEqual(UseSenseIllustrationPalette.softOpacity(dark: true), 0.20)
    }

    func testResolvedTonesFollowTheAppearanceAndTheMode() {
        FlowAppearanceResolver.set(FlowAppearance(colors: AppearanceColors(primary: "#1F7A4D")))
        defer { FlowAppearanceResolver.reset() }
        for dark in [false, true] {
            let palette = UseSenseIllustrationPalette.resolved
            XCTAssertEqual(rgba(palette.color(.accent), dark: dark), [0x1F, 0x7A, 0x4D, 255])
            XCTAssertEqual(rgba(palette.color(.soft), dark: dark), [0x1F, 0x7A, 0x4D, (255 * (dark ? 0.20 : 0.14)).rounded()])
            XCTAssertEqual(rgba(palette.color(.paper), dark: dark), rgba(USColors.background, dark: dark))
            XCTAssertEqual(rgba(palette.color(.ink), dark: dark), rgba(USColors.foreground, dark: dark))
            XCTAssertEqual(rgba(palette.color(.muted), dark: dark), rgba(USColors.mutedForeground, dark: dark))
        }
    }

    func testTheModeOverrideWinsForTheSoftTone() {
        FlowAppearanceResolver.set(FlowAppearance(mode: .dark))
        defer { FlowAppearanceResolver.reset() }
        XCTAssertEqual(rgba(UseSenseIllustrationPalette.resolved.soft, dark: false).last, (255 * 0.20).rounded())
    }

    func testCaptureThemeTones() {
        let dark = CaptureTheme.resolve(FlowAppearance(colors: AppearanceColors(primary: "#1F7A4D")), systemDark: true)
        let palette = UseSenseIllustrationPalette(theme: dark)
        XCTAssertEqual(rgba(palette.accent, dark: true), [0x1F, 0x7A, 0x4D, 255])
        XCTAssertEqual(rgba(palette.soft, dark: true).last, (255 * 0.20).rounded())
        XCTAssertEqual(rgba(palette.paper, dark: true), rgba(dark.background, dark: true))
        XCTAssertEqual(rgba(UseSenseIllustrationPalette(theme: dark, paper: dark.surface).paper, dark: true), rgba(dark.surface, dark: true))
        let light = CaptureTheme.resolve(FlowAppearance(mode: .light), systemDark: false)
        XCTAssertEqual(rgba(UseSenseIllustrationPalette(theme: light).soft, dark: false).last, (255 * 0.14).rounded())
    }

    // MARK: Sizing

    func testHeightIsCappedAndScaledToTheRoom() {
        typealias L = UseSenseIllustrationLayout
        XCTAssertEqual(L.height(available: 700, category: .large), 150)
        XCTAssertEqual(L.height(available: 480, category: .large), 120)
        XCTAssertEqual(L.height(available: 700, category: .extraExtraLarge), 110)
        XCTAssertEqual(L.height(available: 700, category: .large, cap: 80), 80)
        XCTAssertNil(L.height(available: 250, category: .large), "landscape or keyboard up: no art")
        XCTAssertNil(L.height(available: 900, category: .accessibilityMedium), "accessibility sizes: no art")
        XCTAssertEqual(L.limit(category: .large), 150)
        XCTAssertEqual(L.limit(cap: 96, category: .extraExtraExtraLarge), 96)
        XCTAssertNil(L.limit(category: .accessibilityExtraExtraExtraLarge))
    }

    func testTextSizeOverrideHidesTheArt() {
        UseSenseIllustrationLayout.categoryOverride = .accessibilityLarge
        defer { UseSenseIllustrationLayout.categoryOverride = nil }
        XCTAssertFalse(UseSenseIllustrationLayout.showsArt)
        UseSenseIllustrationLayout.categoryOverride = .large
        XCTAssertTrue(UseSenseIllustrationLayout.showsArt)
    }

    // MARK: Which page gets which

    func testGuidedPagesGetTheirArt() {
        let expected: [(GuidedScreen, UseSenseArt)] = [
            (.primerTwoSteps(digits: false), .whatToExpect),
            (.primerTwoSteps(digits: true), .whatToExpect),
            (.approved, .verified),
            (.review, .inReview),
            (.rejected(canRetry: true, onceMore: false), .notVerified),
            (.rejected(canRetry: false, onceMore: false), .notVerified),
            (.cameraDenied, .cameraAccess),
            (.cameraRequest, .cameraAccess),
            (.cameraStopped, .cameraStopped),
            (.offline, .offline),
            (.expired, .timedOut),
            (.error, .tryAgain),
            (.micNeeded, .microphone),
            (.uploadFailed, .tryAgain),
        ]
        for (screen, art) in expected {
            XCTAssertEqual(screen.content().art, art, "\(screen)")
        }
    }

    func testResultPagesKeepTheirOverrideSlot() {
        XCTAssertEqual(GuidedScreen.approved.content().iconSlot, "success")
        XCTAssertEqual(GuidedScreen.review.content().iconSlot, "review")
        XCTAssertEqual(GuidedScreen.rejected(canRetry: false, onceMore: false).content().iconSlot, "notVerified")
    }

    func testChallengeInstructionsArt() {
        XCTAssertEqual(UseSenseArt.challenge(.headTurn), .headTurn)
        XCTAssertEqual(UseSenseArt.challenge(.followDot), .followDot)
        XCTAssertEqual(UseSenseArt.challenge(.speakPhrase), .speakPhrase)
    }

    func testFlowPagesGetTheirArt() {
        XCTAssertEqual(FlowResultView(kind: .success).art, .verified)
        XCTAssertEqual(FlowResultView(kind: .review).art, .inReview)
        XCTAssertEqual(FlowResultView(kind: .notVerified).art, .notVerified)
        XCTAssertEqual(FlowErrorView(message: "x", retryTitle: "Try again", onRetry: {}).art, .tryAgain)
        XCTAssertEqual(FlowErrorView(message: "x").art, .notVerified)
        XCTAssertEqual(DocumentPrimerView(documentType: "Passport", onPrimary: {}).art, .docCapture)
        XCTAssertEqual(DocumentPrimerView(documentType: "Passport", allowCamera: false, onPrimary: {}).art, .upload)
    }

    func testFormArtGivesWayToFields() {
        XCTAssertEqual(FormScreen.artCap(fields: 1), 150)
        XCTAssertEqual(FormScreen.artCap(fields: 3), 150)
        XCTAssertEqual(FormScreen.artCap(fields: 5), 96)
        XCTAssertNil(FormScreen.artCap(fields: 7))
    }

    func testHostedResultArt() {
        func art(_ decision: String) -> UseSenseArt {
            HostedResultView(branding: EffectiveBranding(displayName: "X", logoUrl: nil, primaryColor: "#4F7CFF", redirectUrl: nil),
                             decision: decision, flowType: .verificationPlain, actionText: nil, successMessage: nil,
                             errorMessage: nil, reviewMessage: nil, orgName: nil, onClose: {}).art
        }
        XCTAssertEqual(art("APPROVE"), .verified)
        XCTAssertEqual(art("REJECT"), .notVerified)
        XCTAssertEqual(art("MANUAL_REVIEW"), .inReview)
    }
}

/// Renders illustrated core pages to PNGs for a look at layout, tint and
/// dark mode. Only when USESENSE_ILLUSTRATION_SNAPSHOTS names a folder (pass
/// it as TEST_RUNNER_USESENSE_ILLUSTRATION_SNAPSHOTS to xcodebuild);
/// otherwise it does nothing.
@MainActor
final class UseSenseIllustrationSnapshotTests: XCTestCase {
    func testRenderIllustratedPages() throws {
        guard let dir = ProcessInfo.processInfo.environment["USESENSE_ILLUSTRATION_SNAPSHOTS"], !dir.isEmpty else { return }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { FlowAppearanceResolver.reset() }
        let size = CGSize(width: 390, height: 844)
        for (mode, scheme) in [("light", ColorScheme.light), ("dark", .dark)] {
            // The guided capture pages read the capture theme: its mode.
            FlowAppearanceResolver.set(FlowAppearance(mode: scheme == .dark ? .dark : .light))
            try render(GuidedPageView(content: GuidedScreen.primerTwoSteps(digits: false).content(), onPrimary: {}, onClose: {}),
                       scheme: scheme, size: size, to: "\(dir)/guided-what_to_expect-\(mode).png")
            try render(GuidedPageView(content: GuidedScreen.approved.content(), onPrimary: {}),
                       scheme: scheme, size: size, to: "\(dir)/guided-verified-\(mode).png")
            try render(GuidedPageView(content: GuidedScreen.micNeeded.content(), onPrimary: {}, onSecondary: {}, onClose: {}),
                       scheme: scheme, size: CGSize(width: 375, height: 667), to: "\(dir)/guided-microphone-se-\(mode).png")
            try render(CaptureLoadingView(), scheme: scheme, size: size, to: "\(dir)/guided-getting_ready-\(mode).png")
            try render(GuidedSheetScreen(backdrop: nil, onBack: {}) {
                GuidedSheet(icon: "arrow.left.and.right", art: .headTurn, title: ExtraCheckCopy.sheetTitle,
                            message: "Turn your head slowly to the left, then back.", primary: "Continue")
            }, scheme: scheme, size: size, to: "\(dir)/guided-head_turn-sheet-\(mode).png")

            // The Flow pages read the resolved appearance (system mode).
            FlowAppearanceResolver.reset()
            try render(FacePrimerView(onStart: {}), scheme: scheme, size: size, to: "\(dir)/flow-face_intro-\(mode).png")
            try render(DocumentTypeSelectView(documentTypes: ["Passport", "Driver's licence", "National ID card"], onContinue: { _ in }),
                       scheme: scheme, size: size, to: "\(dir)/flow-doc_pick-\(mode).png")
            try render(IdNumberView(idTypes: [IdTypeOption(value: "nin", label: "NIN", field: "nin", maxLength: 11, numeric: true),
                                              IdTypeOption(value: "bvn", label: "BVN", field: "bvn", maxLength: 11, numeric: true)],
                                    onSubmit: { _, _, _ in }),
                       scheme: scheme, size: size, to: "\(dir)/flow-id_number-\(mode).png")
            try render(FlowResultView(kind: .review, continueTitle: "Done", onContinue: {}),
                       scheme: scheme, size: size, to: "\(dir)/flow-in_review-\(mode).png")
            try render(FlowErrorView(title: "Something went wrong", message: "Check your connection and try again.",
                                     retryTitle: "Try again", onRetry: {}, code: "network_error", secondaryTitle: "Close", onSecondary: {}),
                       scheme: scheme, size: CGSize(width: 375, height: 667), to: "\(dir)/flow-try_again-se-\(mode).png")
            try render(DocumentPrimerView(documentType: "Passport", issuingCountries: ["NG", "GH"], onPrimary: {}, onSecondary: {}),
                       scheme: scheme, size: size, to: "\(dir)/flow-doc_capture-\(mode).png")
            let form = FormModel(fields: [FormField.decode(["key": "first_name", "label": "First name"]),
                                          FormField.decode(["key": "last_name", "label": "Last name"])])
            try render(FormScreen(model: form, onContinue: {}), scheme: scheme, size: size, to: "\(dir)/flow-details-\(mode).png")
        }
        let green = FlowAppearance(colors: AppearanceColors(primary: "#1F7A4D"), mode: .light)
        FlowAppearanceResolver.set(green)
        try render(FlowResultView(kind: .success, continueTitle: "Done", onContinue: {}), scheme: .light, size: size, to: "\(dir)/flow-verified-green-light.png")
        try render(GuidedPageView(content: GuidedScreen.cameraDenied.content(), onPrimary: {}, onSecondary: {}, onClose: {}),
                   scheme: .light, size: size, to: "\(dir)/guided-camera_access-green-light.png")
        FlowAppearanceResolver.reset()
        UseSenseIllustrationLayout.categoryOverride = .accessibilityExtraLarge
        defer { UseSenseIllustrationLayout.categoryOverride = nil }
        try render(FacePrimerView(onStart: {}), scheme: .light, size: size, to: "\(dir)/flow-face_intro-ax-light.png")
    }

    private func render<V: View>(_ view: V, scheme: ColorScheme, size: CGSize, to path: String) throws {
        let host = UIHostingController(rootView: view.environment(\.colorScheme, scheme))
        host.overrideUserInterfaceStyle = scheme == .dark ? .dark : .light
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.overrideUserInterfaceStyle = host.overrideUserInterfaceStyle
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        let image = UIGraphicsImageRenderer(size: size).image { ctx in host.view.layer.render(in: ctx.cgContext) }
        try XCTUnwrap(image.pngData()).write(to: URL(fileURLWithPath: path))
        window.isHidden = true
    }
}
#endif
