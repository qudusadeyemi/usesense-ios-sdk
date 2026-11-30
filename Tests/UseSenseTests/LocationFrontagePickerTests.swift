import XCTest
import UIKit
@testable import UseSenseSDK

/// The frontage photo picker on the location surface.
///
/// The old branch presented the picker from the runner, which was already
/// presenting the location form. UIKit drops a `present` from a controller
/// that is presenting something else, so tapping "Add a photo of the
/// building" did nothing. The picker now goes up from the top of the
/// presentation chain.
///
/// The package's test host has no window scene, so a real presentation never
/// completes there. These tests drive the chain walk with stub controllers.
@MainActor
final class LocationFrontagePickerTests: XCTestCase {

    /// A controller that reports a fixed presented controller.
    private final class Stub: UIViewController {
        var presented: UIViewController?
        var dismissing = false
        override var presentedViewController: UIViewController? { presented }
        override var isBeingDismissed: Bool { dismissing }
    }

    func test_withNothingPresented_theRunnerPresents() {
        let runner = Stub()
        XCTAssertTrue(FlowsRunnerViewController.topPresenter(from: runner) === runner)
    }

    func test_withTheFormUp_thePickerGoesUpFromTheForm_notFromTheRunner() {
        let runner = Stub()
        let form = Stub()
        runner.presented = form
        XCTAssertTrue(FlowsRunnerViewController.topPresenter(from: runner) === form)
    }

    func test_itWalksTheWholeChain() {
        let runner = Stub()
        let form = Stub()
        let sheet = Stub()
        runner.presented = form
        form.presented = sheet
        XCTAssertTrue(FlowsRunnerViewController.topPresenter(from: runner) === sheet)
    }

    func test_aControllerOnItsWayOutIsNotPresentedFrom() {
        // A picker that is being dismissed cannot host the next one.
        let runner = Stub()
        let form = Stub()
        let leaving = Stub()
        leaving.dismissing = true
        runner.presented = form
        form.presented = leaving
        XCTAssertTrue(FlowsRunnerViewController.topPresenter(from: runner) === form)
    }
}
