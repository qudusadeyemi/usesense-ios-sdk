//
//  LocationFixer.swift
//  UseSenseAddress
//
//  CoreLocation wrapper for the here-now burst. Everything decidable without
//  a device lives in LocationCapture.swift; this file is the IO.
//
//  Foreground only. `requestWhenInUseAuthorization` is the only authorization
//  this ever asks for, and nothing here requests `authorizedAlways` or
//  temporary full accuracy. Background observation is a separate, separately
//  consented module.
//

import Foundation
@_spi(UseSenseAddress) import UseSenseSDK
#if canImport(CoreLocation)
import CoreLocation

/// The part of `CLLocationManager` the fixer uses, so its state machine can be
/// tested with a fake.
protocol LocationManaging: AnyObject {
    var delegate: CLLocationManagerDelegate? { get set }
    var desiredAccuracy: CLLocationAccuracy { get set }
    var authorizationStatus: CLAuthorizationStatus { get }
    var accuracyAuthorization: CLAccuracyAuthorization { get }
    func requestWhenInUseAuthorization()
    func startUpdatingLocation()
    func stopUpdatingLocation()
}

extension CLLocationManager: LocationManaging {}

/// Takes one location burst, then stops.
///
/// Sampling runs until the accuracy target is reached or the wait budget runs
/// out. The best fix so far is reported as soon as there is one and again each
/// time it improves, so a person who submits early still sends a position.
///
/// Every failure path resolves rather than throwing, because the caller must
/// submit either way: a denied permission still advances the step with the
/// descriptors alone. There is no error case to propagate, only a state to
/// report.
///
/// One fixer serves one burst. A retry builds a fresh one.
final class LocationFixer: NSObject, CLLocationManagerDelegate {

    /// What the fixer reports, always on the main queue. `approximate` is
    /// true when the person granted approximate location only.
    struct Update: Equatable {
        let fix: LocationFix?
        let state: LocationCaptureState
        let approximate: Bool
    }

    /// The fixer's outside world, replaceable in tests.
    struct Environment {
        /// Reads `CLLocationManager.locationServicesEnabled()` and calls back
        /// on the main queue. The read can block, and iOS warns when it is
        /// made on the main thread, so the default makes it on a background
        /// queue.
        var servicesEnabled: (@escaping (Bool) -> Void) -> Void = { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let enabled = CLLocationManager.locationServicesEnabled()
                DispatchQueue.main.async { done(enabled) }
            }
        }
        /// Runs `work` on the main queue after `ms` milliseconds.
        var schedule: (_ ms: Int, _ work: DispatchWorkItem) -> Void = { ms, work in
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms), execute: work)
        }
        var now: () -> Date = { Date() }
    }

    private var onUpdate: ((Update) -> Void)?
    private let manager: LocationManaging
    private let environment: Environment
    private var timeoutWork: DispatchWorkItem?
    private var burst = LocationBurst()
    private var waitMs = 20_000
    private var started = false
    private var decided = false
    private var sampling = false
    private var finished = false

    init(manager: LocationManaging = CLLocationManager(), environment: Environment = Environment()) {
        self.manager = manager
        self.environment = environment
        super.init()
        // CoreLocation calls locationManagerDidChangeAuthorization as soon as
        // a delegate is set. `started` and `decided` keep that first call from
        // starting anything before `start` has run its own checks.
        manager.delegate = self
        // Ten metres is plenty. The dwelling-level question we are answering
        // sits well above the accuracy consumer hardware can deliver, and
        // asking for best-for-navigation only drains battery and time.
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
    }

    /// Starts the burst. Must be called on the main queue. A second call, or
    /// a call after `cancel`, does nothing.
    ///
    /// `timeoutMs` bounds the sampling (held to 1 to 60 seconds). The clock
    /// starts when sampling does, not while the permission prompt is up: a
    /// person who reads the prompt before answering still gets the full
    /// budget. If the prompt is never answered nothing more is reported; the
    /// state stays `.awaitingPermission` and the form stays submittable.
    func start(
        timeoutMs: Int,
        accuracyTargetM: Double? = nil,
        hasPurposeString: Bool = AddressCapability.hasLocationPurposeString(),
        onUpdate: @escaping (Update) -> Void
    ) {
        guard !started, !finished else { return }
        started = true
        self.onUpdate = onUpdate
        waitMs = LocationCapture.clampedWaitMs(timeoutMs)
        burst = LocationBurst(accuracyTargetM: accuracyTargetM)
        environment.servicesEnabled { [weak self] enabled in
            self?.begin(servicesEnabled: enabled, hasPurposeString: hasPurposeString)
        }
    }

    private func begin(servicesEnabled: Bool, hasPurposeString: Bool) {
        guard !finished, !decided else { return }
        decided = true
        let decision = LocationCapture.startDecision(
            servicesEnabled: servicesEnabled,
            status: manager.authorizationStatus,
            hasPurposeString: hasPurposeString
        )
        switch decision {
        case .finish(let state):
            if state == .unavailable, servicesEnabled, !hasPurposeString {
                USTrace.log("flows location: \(AddressCapability.locationPurposeStringKey) is missing from the host app's Info.plist; continuing without a position")
            }
            finish(state)
        case .requestThenSample:
            // The answer arrives in locationManagerDidChangeAuthorization.
            report(Update(fix: nil, state: .awaitingPermission, approximate: false))
            manager.requestWhenInUseAuthorization()
        case .sample:
            beginSampling()
        }
    }

    /// Every reading the burst holds (at most `LocationBurst.maxReadings`),
    /// simulated ones included and marked. For payloads that carry readings
    /// rather than the one reduced fix (the check-in, the door photo).
    var heldReadings: [LocationReading] { burst.readings }

    /// True once the burst has ended, whatever ended it.
    var hasFinished: Bool { finished }

    /// Every reading delivered while the burst samples, kept or not, in the
    /// order it arrived. Observation only: it changes nothing the burst does.
    /// The door photo uses it to find the readings taken after a shutter.
    var onReading: ((LocationReading) -> Void)?

    /// Stops the burst without reporting anything further.
    func cancel() {
        finished = true
        onUpdate = nil
        onReading = nil
        stop()
    }

    private func beginSampling() {
        guard !finished, !sampling else { return }
        sampling = true
        report(Update(fix: nil, state: .acquiring, approximate: false))
        let work = DispatchWorkItem { [weak self] in
            // Out of time. Whatever the burst holds is the answer.
            self?.finish(.unavailable)
        }
        timeoutWork = work
        environment.schedule(waitMs, work)
        manager.startUpdatingLocation()
    }

    private var isApproximate: Bool {
        manager.accuracyAuthorization == .reducedAccuracy
    }

    private func stop() {
        timeoutWork?.cancel()
        timeoutWork = nil
        manager.stopUpdatingLocation()
    }

    /// The burst as an update. A burst iOS marked as simulated reports no fix
    /// and `.unconfirmed`: the position is never handed to the caller.
    private func currentUpdate(emptyState: LocationCaptureState) -> Update {
        guard let fix = burst.reduced() else {
            return Update(fix: nil, state: burst.sawSimulated ? .unconfirmed : emptyState, approximate: false)
        }
        if fix.simulated {
            return Update(fix: nil, state: .unconfirmed, approximate: false)
        }
        return Update(fix: fix, state: .ready, approximate: isApproximate)
    }

    /// Ends the burst, exactly once. If it holds a fix the state is `.ready`
    /// whatever ended it; `emptyState` is reported only when there is none.
    private func finish(_ emptyState: LocationCaptureState) {
        guard !finished else { return }
        finished = true
        stop()
        report(currentUpdate(emptyState: emptyState))
        onUpdate = nil
    }

    private func report(_ update: Update) {
        let send = onUpdate
        if Thread.isMainThread {
            send?(update)
        } else {
            DispatchQueue.main.async { send?(update) }
        }
    }

    // MARK: - Events (called by the delegate methods, and by tests)

    func handleLocations(_ locations: [CLLocation]) {
        guard sampling, !finished else { return }
        let before = currentUpdate(emptyState: .acquiring)
        let approximate = isApproximate
        let now = environment.now()
        for location in locations {
            let reading = LocationCapture.reading(from: location)
            onReading?(reading)
            burst.add(
                reading,
                now: now,
                maxAgeS: LocationBurst.maxAge(approximate: approximate)
            )
        }
        // The target ends the burst early. So does the first usable reading
        // under an approximate grant: iOS delivers one coarse position and
        // then very little, so waiting out the clock gains nothing.
        // A simulated reading ends it too: the position will not be sent, so
        // there is nothing left to sample for.
        if burst.sawSimulated || burst.hasReachedTarget || (approximate && burst.best != nil) {
            finish(.unavailable)
            return
        }
        let after = currentUpdate(emptyState: .acquiring)
        if after != before { report(after) }
    }

    func handleFailure(_ error: Error) {
        guard !finished else { return }
        // Only a denial ends the burst. Everything else (no position yet, a
        // network blip, a heading fault) is CoreLocation saying "not now":
        // it keeps trying and the wait budget decides when to stop.
        if (error as? CLError)?.code == .denied {
            finish(.denied)
        }
    }

    func handleAuthorizationChange() {
        // Before `begin` has run its own checks (services on, purpose string
        // present) this is the automatic call on delegate assignment, or an
        // early echo of it. `begin` reads the status itself.
        guard started, decided, !finished else { return }
        switch manager.authorizationStatus {
        case .denied, .restricted:
            finish(.denied)
        case .authorizedWhenInUse, .authorizedAlways:
            beginSampling()
        default:
            break
        }
    }

    // MARK: - CLLocationManagerDelegate

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        handleLocations(locations)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        handleFailure(error)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        handleAuthorizationChange()
    }
}
#endif
