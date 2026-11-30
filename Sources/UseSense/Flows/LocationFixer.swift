//
//  LocationFixer.swift
//  UseSense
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
#if canImport(CoreLocation)
import CoreLocation

/// Takes one location burst, then stops.
///
/// Sampling runs until the burst is complete (five usable readings, or the
/// accuracy target reached) or the wait budget runs out. The best fix so far
/// is reported as soon as there is one and again each time it improves, so a
/// person who submits early still sends a position.
///
/// Every failure path resolves rather than throwing, because the caller must
/// submit either way: a denied permission still advances the step with the
/// descriptors alone. There is no error case to propagate, only a state to
/// report.
final class LocationFixer: NSObject, CLLocationManagerDelegate {

    /// What the fixer reports, always on the main queue. `approximate` is
    /// true when the person granted approximate location only.
    struct Update: Equatable {
        let fix: LocationFix?
        let state: LocationCaptureState
        let approximate: Bool
    }

    private var onUpdate: ((Update) -> Void)?
    private let manager: CLLocationManager
    private var timeoutWork: DispatchWorkItem?
    private var burst = LocationBurst()
    private var waitMs = 20_000
    private var started = false
    private var sampling = false
    private var finished = false

    override init() {
        manager = CLLocationManager()
        super.init()
        manager.delegate = self
        // Ten metres is plenty. The dwelling-level question we are answering
        // sits well above the accuracy consumer hardware can deliver, and
        // asking for best-for-navigation only drains battery and time.
        manager.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
    }

    /// Starts the burst. Must be called on the main queue.
    ///
    /// `timeoutMs` bounds the sampling. The clock starts when sampling does,
    /// not while the permission prompt is up: a person who reads the prompt
    /// before answering still gets the full budget.
    func start(
        timeoutMs: Int,
        accuracyTargetM: Double? = nil,
        hasPurposeString: Bool = FlowRunnerCapability.hasLocationPurposeString(),
        onUpdate: @escaping (Update) -> Void
    ) {
        guard !started else { return }
        started = true
        self.onUpdate = onUpdate
        waitMs = max(0, timeoutMs)
        burst = LocationBurst(accuracyTargetM: accuracyTargetM)

        // `locationServicesEnabled()` can block, and iOS warns when it is
        // called on the main thread, so it is read on a background queue.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let enabled = CLLocationManager.locationServicesEnabled()
            DispatchQueue.main.async { self?.begin(servicesEnabled: enabled, hasPurposeString: hasPurposeString) }
        }
    }

    private func begin(servicesEnabled: Bool, hasPurposeString: Bool) {
        guard !finished else { return }
        let decision = LocationCapture.startDecision(
            servicesEnabled: servicesEnabled,
            status: manager.authorizationStatus,
            hasPurposeString: hasPurposeString
        )
        switch decision {
        case .finish(let state):
            if state == .unavailable, servicesEnabled, !hasPurposeString {
                USTrace.log("flows location: \(FlowRunnerCapability.locationPurposeStringKey) is missing from the host app's Info.plist; continuing without a position")
            }
            finish(state)
        case .requestThenSample:
            // The answer arrives in locationManagerDidChangeAuthorization.
            manager.requestWhenInUseAuthorization()
        case .sample:
            beginSampling()
        }
    }

    /// Stops the burst without reporting anything further.
    func cancel() {
        finished = true
        onUpdate = nil
        stop()
    }

    private func beginSampling() {
        guard !finished, !sampling else { return }
        sampling = true
        let work = DispatchWorkItem { [weak self] in
            // Out of time. Whatever the burst holds is the answer.
            self?.finish(.unavailable)
        }
        timeoutWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(waitMs), execute: work)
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

    /// Ends the burst. If it holds a fix the state is `.ready` whatever ended
    /// it; `emptyState` is reported only when there is no fix at all.
    private func finish(_ emptyState: LocationCaptureState) {
        guard !finished else { return }
        finished = true
        stop()
        let fix = burst.reduced()
        report(Update(fix: fix, state: fix == nil ? emptyState : .ready, approximate: fix != nil && isApproximate))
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

    // MARK: - CLLocationManagerDelegate

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard sampling, !finished else { return }
        let before = burst.best
        let now = Date()
        for location in locations {
            burst.add(LocationCapture.reading(from: location), now: now)
        }
        // With an approximate grant iOS delivers one coarse position and then
        // very little, so the first usable reading ends the burst.
        if burst.isComplete || (isApproximate && burst.best != nil) {
            finish(.unavailable)
            return
        }
        if burst.best != before {
            report(Update(fix: burst.reduced(), state: .ready, approximate: isApproximate))
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard !finished else { return }
        switch (error as? CLError)?.code {
        case .denied:
            finish(.denied)
        case .locationUnknown:
            // "No position yet", not a failure: CoreLocation keeps trying and
            // the wait budget decides when to stop.
            break
        default:
            finish(.unavailable)
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard started, !finished else { return }
        switch manager.authorizationStatus {
        case .denied, .restricted:
            finish(.denied)
        case .authorizedWhenInUse, .authorizedAlways:
            beginSampling()
        default:
            break
        }
    }
}
#endif
