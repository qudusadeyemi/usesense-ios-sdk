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
//  filter (cell and Wi-Fi only, no GPS; its fixes are dropped). With Always
//  permission iOS shows no blue bar for it. It needs the host to list
//  `location` under `UIBackgroundModes`; without that nothing changes and
//  the relaunch monitors (region, visit, significant change) still carry
//  the night.
//

#if canImport(CoreLocation) && canImport(UIKit)
import CoreLocation

protocol ObservationKeepAliving: AnyObject {
    /// The host lists `location` under `UIBackgroundModes`.
    var isAvailable: Bool { get }
    var isRunning: Bool { get }
    func start()
    func stop()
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

    // Its fixes are not evidence: the bursts take their own, precise ones.
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {}
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}
#endif
