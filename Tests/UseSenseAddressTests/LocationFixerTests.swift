import XCTest
import CoreLocation
@_spi(UseSenseAddress) @testable import UseSenseSDK
@_spi(UseSenseAR) @testable import UseSenseAddress

/// The fixer's state machine, driven through a fake location manager, a fake
/// clock and a synchronous Location Services check.
final class LocationFixerTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private final class FakeManager: LocationManaging {
        weak var delegate: CLLocationManagerDelegate?
        var desiredAccuracy: CLLocationAccuracy = 0
        var authorizationStatus: CLAuthorizationStatus = .notDetermined
        var accuracyAuthorization: CLAccuracyAuthorization = .fullAccuracy
        var permissionRequests = 0
        var starts = 0
        var stops = 0
        func requestWhenInUseAuthorization() { permissionRequests += 1 }
        func startUpdatingLocation() { starts += 1 }
        func stopUpdatingLocation() { stops += 1 }
    }

    private var manager: FakeManager!
    private var servicesEnabled = true
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var scheduled: [(ms: Int, work: DispatchWorkItem)] = []
    private var updates: [LocationFixer.Update] = []

    override func setUp() {
        super.setUp()
        manager = FakeManager()
        servicesEnabled = true
        scheduled = []
        updates = []
    }

    private func makeFixer() -> LocationFixer {
        var environment = LocationFixer.Environment()
        environment.servicesEnabled = { [unowned self] done in done(self.servicesEnabled) }
        environment.schedule = { [unowned self] ms, work in self.scheduled.append((ms, work)) }
        environment.now = { [unowned self] in self.now }
        return LocationFixer(manager: manager, environment: environment)
    }

    private func start(
        _ fixer: LocationFixer, timeoutMs: Int = 20_000, target: Double? = nil, purposeString: Bool = true
    ) {
        fixer.start(timeoutMs: timeoutMs, accuracyTargetM: target, hasPurposeString: purposeString) { [unowned self] in
            self.updates.append($0)
        }
    }

    /// Fires the wait-budget timer, as the clock would.
    private func fireTimeout() {
        scheduled.forEach { $0.work.perform() }
    }

    private func location(_ accuracy: Double, age: TimeInterval = 1, lat: Double = 6.4281, simulated: Bool = false) -> CLLocation {
        let coordinate = CLLocationCoordinate2D(latitude: lat, longitude: 3.4219)
        let timestamp = now.addingTimeInterval(-age)
        if simulated {
            return CLLocation(
                coordinate: coordinate, altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 1,
                course: 0, courseAccuracy: 0, speed: 0, speedAccuracy: 0, timestamp: timestamp,
                sourceInfo: CLLocationSourceInformation(softwareSimulationState: true, andExternalAccessoryState: false)
            )
        }
        return CLLocation(
            coordinate: coordinate, altitude: 0, horizontalAccuracy: accuracy, verticalAccuracy: 1, timestamp: timestamp
        )
    }

    private var states: [LocationCaptureState] { updates.map(\.state) }

    // MARK: - Permission

    func test_notDetermined_thenGranted_asksOnceThenSamples() {
        let fixer = makeFixer()
        start(fixer)
        XCTAssertEqual(manager.permissionRequests, 1)
        XCTAssertEqual(manager.starts, 0, "no sampling before the answer")
        XCTAssertEqual(states, [.awaitingPermission])
        XCTAssertTrue(scheduled.isEmpty, "the wait budget does not run while the prompt is up")

        manager.authorizationStatus = .authorizedWhenInUse
        fixer.handleAuthorizationChange()
        XCTAssertEqual(manager.starts, 1)
        XCTAssertEqual(states, [.awaitingPermission, .acquiring])
        XCTAssertEqual(scheduled.map(\.ms), [20_000])

        fixer.handleLocations([location(18)])
        XCTAssertEqual(updates.last, LocationFixer.Update(
            fix: LocationFix(latitude: 6.4281, longitude: 3.4219, accuracyM: 18), state: .ready, approximate: false
        ))
        XCTAssertEqual(manager.permissionRequests, 1, "never asks twice")
    }

    func test_aPromptThatIsNeverAnswered_reportsNothingMore_andNeverSamples() {
        // The form stays submittable: the runner sends whatever fix it holds,
        // which is none. The status line says the prompt is waiting.
        let fixer = makeFixer()
        start(fixer)
        fixer.handleAuthorizationChange() // still not determined
        XCTAssertEqual(states, [.awaitingPermission])
        XCTAssertEqual(manager.starts, 0)
        XCTAssertTrue(scheduled.isEmpty)
        XCTAssertNotNil(LocationCapture.statusText(for: .awaitingPermission))
    }

    func test_notDetermined_thenDenied_finishesDenied() {
        let fixer = makeFixer()
        start(fixer)
        manager.authorizationStatus = .denied
        fixer.handleAuthorizationChange()
        XCTAssertEqual(updates.last, LocationFixer.Update(fix: nil, state: .denied, approximate: false))
        XCTAssertEqual(manager.starts, 0)
    }

    func test_alreadyDenied_doesNotAsk() {
        manager.authorizationStatus = .denied
        let fixer = makeFixer()
        start(fixer)
        XCTAssertEqual(manager.permissionRequests, 0)
        XCTAssertEqual(states, [.denied])
    }

    func test_restricted_doesNotAsk() {
        manager.authorizationStatus = .restricted
        let fixer = makeFixer()
        start(fixer)
        XCTAssertEqual(manager.permissionRequests, 0)
        XCTAssertEqual(states, [.denied])
        XCTAssertNil(updates.last?.fix)
    }

    func test_servicesOff_isUnavailable_andNeverTouchesTheManager() {
        servicesEnabled = false
        manager.authorizationStatus = .authorizedWhenInUse
        let fixer = makeFixer()
        start(fixer)
        XCTAssertEqual(states, [.unavailable])
        XCTAssertEqual(manager.permissionRequests, 0)
        XCTAssertEqual(manager.starts, 0)
    }

    func test_missingPurposeString_neverAsks() {
        // iOS would never show the prompt, so no answer would ever arrive.
        let fixer = makeFixer()
        start(fixer, purposeString: false)
        XCTAssertEqual(manager.permissionRequests, 0)
        XCTAssertEqual(states, [.unavailable])
    }

    func test_theAuthorisationCallbackOnDelegateAssignment_startsNothing() {
        // CoreLocation calls the delegate as soon as it is set, before start().
        manager.authorizationStatus = .authorizedWhenInUse
        let fixer = makeFixer()
        XCTAssertTrue(manager.delegate === fixer)
        fixer.handleAuthorizationChange()
        XCTAssertEqual(manager.starts, 0)
        XCTAssertTrue(updates.isEmpty)

        // start() then samples once, however many echoes follow.
        start(fixer)
        fixer.handleAuthorizationChange()
        fixer.handleAuthorizationChange()
        XCTAssertEqual(manager.starts, 1)
        XCTAssertEqual(scheduled.count, 1)
        XCTAssertEqual(states, [.acquiring])
    }

    func test_theCallbackBeforeTheServicesCheckReturns_doesNotJumpAhead() {
        // With Location Services off the status can still read as authorised.
        // The early callback must not start sampling before that check.
        var finishCheck: ((Bool) -> Void)?
        var environment = LocationFixer.Environment()
        environment.servicesEnabled = { finishCheck = $0 }
        environment.schedule = { [unowned self] ms, work in self.scheduled.append((ms, work)) }
        manager.authorizationStatus = .authorizedWhenInUse
        let fixer = LocationFixer(manager: manager, environment: environment)
        start(fixer)
        fixer.handleAuthorizationChange()
        XCTAssertEqual(manager.starts, 0)
        finishCheck?(false)
        XCTAssertEqual(states, [.unavailable])
        XCTAssertEqual(manager.starts, 0)
    }

    // MARK: - Sampling

    func test_approximateGrant_sendsTheCoarseFix_andEndsOnTheFirstReading() {
        manager.authorizationStatus = .authorizedWhenInUse
        manager.accuracyAuthorization = .reducedAccuracy
        let fixer = makeFixer()
        start(fixer)
        // Minutes old, as approximate readings are. Not "stale".
        fixer.handleLocations([location(3500, age: 9 * 60)])
        XCTAssertEqual(updates.last?.state, .ready)
        XCTAssertEqual(updates.last?.approximate, true)
        XCTAssertEqual(updates.last?.fix?.accuracyM, 3500)
        XCTAssertEqual(manager.stops, 1, "one coarse reading is all iOS will give")
        fireTimeout()
        XCTAssertEqual(states, [.acquiring, .ready], "finished exactly once")
    }

    func test_preciseGrant_dropsACachedReading() {
        manager.authorizationStatus = .authorizedWhenInUse
        let fixer = makeFixer()
        start(fixer, target: 150)
        fixer.handleLocations([location(10, age: 120)])
        XCTAssertEqual(states, [.acquiring], "a two minute old position is not here-now and must not end the burst")
        XCTAssertEqual(manager.stops, 0)
    }

    func test_timeout_withNoReading_isUnavailable() {
        manager.authorizationStatus = .authorizedWhenInUse
        let fixer = makeFixer()
        start(fixer)
        fireTimeout()
        XCTAssertEqual(updates.last, LocationFixer.Update(fix: nil, state: .unavailable, approximate: false))
        XCTAssertEqual(manager.stops, 1)
    }

    func test_timeout_withReadings_reportsTheBest() {
        manager.authorizationStatus = .authorizedWhenInUse
        let fixer = makeFixer()
        start(fixer)
        fixer.handleLocations([location(80, lat: 6.1)])
        fixer.handleLocations([location(25, lat: 6.2)])
        fixer.handleLocations([location(60, lat: 6.3)])
        fireTimeout()
        XCTAssertEqual(updates.last?.state, .ready)
        XCTAssertEqual(updates.last?.fix?.latitude, 6.2)
        XCTAssertEqual(updates.last?.fix?.accuracyM, 25)
    }

    func test_fiveReadingsDoNotEndTheBurst_onlyTheTargetOrTheClock() {
        manager.authorizationStatus = .authorizedWhenInUse
        let fixer = makeFixer()
        start(fixer, target: 20)
        for accuracy in [90.0, 80, 70, 60, 50, 40, 30] {
            fixer.handleLocations([location(accuracy)])
        }
        XCTAssertEqual(manager.stops, 0, "seven readings short of the target: still sampling")
        fixer.handleLocations([location(15)])
        XCTAssertEqual(manager.stops, 1, "the target ends it")
        XCTAssertEqual(updates.last?.fix?.accuracyM, 15)
    }

    func test_reachingTheTarget_finishesEarly_andExactlyOnce() {
        manager.authorizationStatus = .authorizedWhenInUse
        let fixer = makeFixer()
        start(fixer, target: 150)
        fixer.handleLocations([location(400)])
        XCTAssertEqual(manager.stops, 0)
        fixer.handleLocations([location(90)])
        XCTAssertEqual(manager.stops, 1)
        let count = updates.count

        // Nothing after the end changes anything.
        fixer.handleLocations([location(5)])
        fixer.handleFailure(CLError(.denied))
        fixer.handleAuthorizationChange()
        fireTimeout()
        XCTAssertEqual(updates.count, count)
        XCTAssertEqual(updates.last?.fix?.accuracyM, 90)
        XCTAssertEqual(manager.starts, 1)
    }

    func test_anUpdateIsSentOnlyWhenTheBestFixImproves() {
        manager.authorizationStatus = .authorizedWhenInUse
        let fixer = makeFixer()
        start(fixer)
        fixer.handleLocations([location(40)])
        fixer.handleLocations([location(70)])
        fixer.handleLocations([location(-1)])
        XCTAssertEqual(states, [.acquiring, .ready])
        fixer.handleLocations([location(12)])
        XCTAssertEqual(updates.last?.fix?.accuracyM, 12)
        XCTAssertEqual(updates.count, 3)
    }

    func test_theWaitBudgetIsClamped() {
        manager.authorizationStatus = .authorizedWhenInUse
        let zero = makeFixer()
        start(zero, timeoutMs: 0)
        XCTAssertEqual(scheduled.last?.ms, 1_000, "zero would have ended the burst before it began")
        XCTAssertEqual(states, [.acquiring])
        let huge = makeFixer()
        start(huge, timeoutMs: 600_000)
        XCTAssertEqual(scheduled.last?.ms, 60_000)
    }

    // MARK: - Errors

    func test_aTransientErrorKeepsSampling() {
        manager.authorizationStatus = .authorizedWhenInUse
        let fixer = makeFixer()
        start(fixer)
        fixer.handleFailure(CLError(.locationUnknown))
        fixer.handleFailure(CLError(.network))
        fixer.handleFailure(NSError(domain: "other", code: 1))
        XCTAssertEqual(manager.stops, 0)
        XCTAssertEqual(states, [.acquiring])
        fixer.handleLocations([location(30)])
        XCTAssertEqual(updates.last?.state, .ready)
    }

    func test_aDeniedErrorEndsTheBurst() {
        manager.authorizationStatus = .authorizedWhenInUse
        let fixer = makeFixer()
        start(fixer)
        fixer.handleFailure(CLError(.denied))
        XCTAssertEqual(updates.last?.state, .denied)
        XCTAssertEqual(manager.stops, 1)
    }

    // MARK: - Simulated location

    func test_aSimulatedReading_endsTheBurstUnconfirmed_andNoFixIsHandedOver() {
        manager.authorizationStatus = .authorizedWhenInUse
        let fixer = makeFixer()
        start(fixer)
        fixer.handleLocations([location(20)])
        XCTAssertNotNil(updates.last?.fix)
        fixer.handleLocations([location(5, simulated: true)])
        XCTAssertEqual(updates.last, LocationFixer.Update(fix: nil, state: .unconfirmed, approximate: false))
        XCTAssertEqual(manager.stops, 1)
    }

    // MARK: - Cancel and retry

    func test_cancel_stopsAndReportsNothingMore() {
        manager.authorizationStatus = .authorizedWhenInUse
        let fixer = makeFixer()
        start(fixer)
        fixer.cancel()
        XCTAssertEqual(manager.stops, 1)
        let count = updates.count
        fixer.handleLocations([location(10)])
        fireTimeout()
        XCTAssertEqual(updates.count, count)
        XCTAssertTrue(scheduled.allSatisfy { $0.work.isCancelled })
    }

    func test_aFinishedFixerDoesNotRestart_aRetryUsesAFreshOne() {
        manager.authorizationStatus = .authorizedWhenInUse
        let first = makeFixer()
        start(first)
        fireTimeout()
        XCTAssertEqual(states, [.acquiring, .unavailable])

        start(first)
        XCTAssertEqual(manager.starts, 1, "a spent fixer stays spent")

        updates = []
        scheduled = []
        let second = makeFixer()
        XCTAssertTrue(manager.delegate === second)
        start(second)
        second.handleLocations([location(22)])
        XCTAssertEqual(manager.starts, 2)
        XCTAssertEqual(states, [.acquiring, .ready])

        // The first fixer is deaf to what the second one hears.
        first.handleLocations([location(1)])
        XCTAssertEqual(updates.last?.fix?.accuracyM, 22)
    }

    func test_cancelBeforeStart_meansStartDoesNothing() {
        let fixer = makeFixer()
        fixer.cancel()
        start(fixer)
        XCTAssertEqual(manager.permissionRequests, 0)
        XCTAssertTrue(updates.isEmpty)
    }
}
