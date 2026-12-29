//
//  ObservationKeepAlive.swift
//  UseSenseAddress
//
//  Dec 2026 prod night test: iOS ended the suspended app at 20:31 to free
//  memory, and the silent wake pushes after that never relaunched it (a
//  push wakes a suspended app, not one iOS has ended). An app with a
//  background location session open is running, not suspended, and iOS
//  keeps it.
//
//  So while a check collects, the module holds a low-power session open:
//  a second location manager at 3 km accuracy with the largest distance
//  filter (cell and Wi-Fi only, no GPS; its fixes are dropped). It needs
//  the host to list `location` under `UIBackgroundModes`; without that
//  nothing changes and the relaunch monitors (region, visit, significant
//  change) still carry the night.
//
//  Dec 2026 phone test: the session outlived the process that opened it.
//  iOS keeps a background activity session (and its location indicator)
//  across the app being ended, and only the app can close it. A relaunch
//  with nothing left to collect never opened one of its own, so `stop()`
//  had nothing to close and the indicator stayed on for days after the
//  check ended. `releaseInherited()` closes such a session on launch.
//

#if canImport(CoreLocation) && canImport(UIKit)
import CoreLocation

protocol ObservationKeepAliving: AnyObject {
    /// The host lists `location` under `UIBackgroundModes`.
    var isAvailable: Bool { get }
    var isRunning: Bool { get }
    func start()
    func stop()
    /// Closes a session an earlier process of this app left open: iOS keeps
    /// it across the app being ended, and this process holds no handle to it.
    func releaseInherited()
}

final class SystemObservationKeepAlive: NSObject, ObservationKeepAliving, CLLocationManagerDelegate {
    let isAvailable: Bool
    private(set) var isRunning = false
    private var manager: CLLocationManager?
    private var session: AnyObject?

    init(bundle: Bundle = .main) {
        let modes = (bundle.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]) ?? []
        isAvailable = modes.contains("location")
        super.init()
    }

    func start() {
        // Setting allowsBackgroundLocationUpdates without the mode traps.
        guard isAvailable, !isRunning else { return }
        let m = manager ?? CLLocationManager()
        manager = m
        m.delegate = self
        m.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        m.distanceFilter = CLLocationDistanceMax
        m.pausesLocationUpdatesAutomatically = false
        m.allowsBackgroundLocationUpdates = true
        m.showsBackgroundLocationIndicator = false
        m.startUpdatingLocation()
        if #available(iOS 17.0, *) { session = CLBackgroundActivitySession() }
        isRunning = true
    }

    func stop() {
        guard isRunning, let m = manager else { return }
        m.stopUpdatingLocation()
        m.allowsBackgroundLocationUpdates = false
        if #available(iOS 17.0, *) { (session as? CLBackgroundActivitySession)?.invalidate() }
        session = nil
        isRunning = false
    }

    func releaseInherited() {
        guard isAvailable, !isRunning else { return }
        // A new manager turning background updates off, and a new session
        // invalidated at once: the documented way to end a session that a
        // relaunched app does not want to resume.
        let m = manager ?? CLLocationManager()
        manager = m
        m.stopUpdatingLocation()
        m.allowsBackgroundLocationUpdates = false
        if #available(iOS 17.0, *) { CLBackgroundActivitySession().invalidate() }
    }

    // Its fixes are not evidence: the bursts take their own, precise ones.
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {}
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
#endif
