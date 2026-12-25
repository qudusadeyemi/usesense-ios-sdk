//
//  ObservationPlatform.swift
//  UseSenseAddress
//
//  The system services background observation uses, each behind a small
//  protocol so tests drive the module with fakes: CLLocationManager,
//  BGTaskScheduler, CMMotionActivityManager, the connected Wi-Fi network,
//  and the device's power and notification state.
//
//  SDK-18: monitoring APIs that relaunch the app (region, visit,
//  significant change) and background tasks. When the host lists the
//  `location` background mode, a low-power session also keeps the app
//  running while a check collects (ObservationKeepAlive); with Always
//  permission there is no blue bar.
//

#if canImport(CoreLocation) && canImport(UIKit)
import CoreLocation
@_spi(UseSenseAddress) import UseSenseSDK
import UIKit
#if canImport(BackgroundTasks)
import BackgroundTasks
#endif
#if canImport(CoreMotion)
import CoreMotion
#endif
#if canImport(NetworkExtension)
import NetworkExtension
#endif
#if canImport(UserNotifications)
import UserNotifications
#endif

// MARK: - Location

protocol ObservationLocationManaging: AnyObject {
    var delegate: CLLocationManagerDelegate? { get set }
    var authorization: LocationAuthorization { get }
    var isPrecise: Bool { get }
    var servicesEnabled: Bool { get }
    var regionMonitoringAvailable: Bool { get }
    /// The module's regions the system holds (they survive relaunch).
    var regionIdentifiers: Set<String> { get }
    func requestWhenInUseAuthorization()
    func requestAlwaysAuthorization()
    func startMonitoringRegion(id: String, lat: Double, lng: Double, radiusM: Double)
    func stopMonitoringRegion(id: String)
    func startMonitoringVisits()
    func stopMonitoringVisits()
    func startMonitoringSignificantLocationChanges()
    func stopMonitoringSignificantLocationChanges()
    func requestLocation()
}

extension CLLocationManager: ObservationLocationManaging {
    var authorization: LocationAuthorization {
        switch authorizationStatus {
        case .notDetermined: return .notDetermined
        case .restricted: return .restricted
        case .denied: return .denied
        case .authorizedAlways: return .always
        case .authorizedWhenInUse: return .whenInUse
        @unknown default: return .denied
        }
    }

    var isPrecise: Bool { accuracyAuthorization == .fullAccuracy }
    var servicesEnabled: Bool { CLLocationManager.locationServicesEnabled() }
    var regionMonitoringAvailable: Bool { CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) }

    var regionIdentifiers: Set<String> {
        Set(monitoredRegions.map(\.identifier).filter { $0.hasPrefix(ObservationRuntime.regionPrefix) })
    }

    func startMonitoringRegion(id: String, lat: Double, lng: Double, radiusM: Double) {
        let radius = min(max(radiusM, 100), maximumRegionMonitoringDistance)
        let region = CLCircularRegion(center: CLLocationCoordinate2D(latitude: lat, longitude: lng), radius: radius, identifier: id)
        region.notifyOnEntry = true
        region.notifyOnExit = true
        startMonitoring(for: region)
    }

    func stopMonitoringRegion(id: String) {
        for region in monitoredRegions where region.identifier == id { stopMonitoring(for: region) }
    }
}

extension ObservationFix {
    init(_ l: CLLocation) {
        var simulated = false
        if #available(iOS 15.0, *) { simulated = l.sourceInformation?.isSimulatedBySoftware ?? false }
        self.init(
            lat: l.coordinate.latitude, lng: l.coordinate.longitude, accuracyM: l.horizontalAccuracy, capturedAt: l.timestamp,
            simulated: simulated, altitudeM: l.verticalAccuracy >= 0 ? l.altitude : nil, speedMps: l.speed >= 0 ? l.speed : nil
        )
    }
}

extension ObservationVisit {
    init(_ v: CLVisit) {
        self.init(arrival: v.arrivalDate, departure: v.departureDate, lat: v.coordinate.latitude, lng: v.coordinate.longitude, accuracyM: v.horizontalAccuracy)
    }
}

// MARK: - Background tasks

protocol ObservationBackgroundTask: AnyObject {
    var expirationHandler: (() -> Void)? { get set }
    func setTaskCompleted(success: Bool)
}

protocol ObservationTaskScheduling: AnyObject {
    /// Registers a launch handler. Must run before launch finishes.
    func register(_ id: String, handler: @escaping (ObservationBackgroundTask) -> Void) -> Bool
    /// Asks for a refresh (`requiresNetwork` false) or processing task.
    @discardableResult func submit(_ id: String, earliest: Date?, requiresNetwork: Bool) -> Bool
    func cancel(_ id: String)
}

#if canImport(BackgroundTasks)
extension BGTask: ObservationBackgroundTask {}

/// BGTaskScheduler, used only for the identifiers the host listed under
/// `BGTaskSchedulerPermittedIdentifiers` (registering any other throws).
final class SystemObservationTaskScheduler: ObservationTaskScheduling {
    private let permitted: Set<String>

    init(bundle: Bundle = .main) {
        permitted = Set((bundle.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]) ?? [])
    }

    func register(_ id: String, handler: @escaping (ObservationBackgroundTask) -> Void) -> Bool {
        guard permitted.contains(id) else { return false }
        return BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: nil) { handler($0) }
    }

    func submit(_ id: String, earliest: Date?, requiresNetwork: Bool) -> Bool {
        guard permitted.contains(id) else { return false }
        let request: BGTaskRequest
        if id == ObservationCapability.uploadTaskId {
            let p = BGProcessingTaskRequest(identifier: id)
            p.requiresNetworkConnectivity = true
            p.requiresExternalPower = false
            request = p
        } else {
            request = BGAppRefreshTaskRequest(identifier: id)
        }
        request.earliestBeginDate = earliest
        return (try? BGTaskScheduler.shared.submit(request)) != nil
    }

    func cancel(_ id: String) {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: id)
    }
}
#endif

// MARK: - Motion

protocol ObservationMotion: AnyObject {
    /// Activity recognition exists here and the host carries NSMotionUsageDescription.
    var isAvailable: Bool { get }
    var authorization: PermissionState { get }
    /// Shows the Motion and Fitness prompt (a short query) and waits for it.
    func requestAccess() async
    func samples(from: Date, to: Date) async -> [ActivitySample]
}

#if canImport(CoreMotion)
final class SystemObservationMotion: ObservationMotion {
    private let manager = CMMotionActivityManager()

    var isAvailable: Bool {
        CMMotionActivityManager.isActivityAvailable() && ObservationHost.has("NSMotionUsageDescription")
    }

    var authorization: PermissionState {
        PermissionMapping.motion(rawStatus: CMMotionActivityManager.authorizationStatus().rawValue, available: isAvailable)
    }

    func requestAccess() async {
        guard isAvailable else { return }
        _ = await samples(from: Date().addingTimeInterval(-60), to: Date())
    }

    func samples(from: Date, to: Date) async -> [ActivitySample] {
        guard isAvailable, from < to else { return [] }
        return await withCheckedContinuation { (c: CheckedContinuation<[ActivitySample], Never>) in
            manager.queryActivityStarting(from: from, to: to, to: .main) { activities, _ in
                let out = (activities ?? []).map {
                    ActivitySample(
                        start: $0.startDate,
                        type: ActivityMapping.type(automotive: $0.automotive, cycling: $0.cycling, running: $0.running, walking: $0.walking, stationary: $0.stationary),
                        confidence: ActivityMapping.confidence(raw: $0.confidence.rawValue)
                    )
                }
                c.resume(returning: out)
            }
        }
    }
}
#endif

// MARK: - Wi-Fi (the connected network only)

protocol ObservationWifiReading: AnyObject {
    /// The connected network's BSSID, or nil. Never the SSID.
    func connectedBSSID() async -> String?
}

final class SystemObservationWifi: ObservationWifiReading {
    func connectedBSSID() async -> String? {
        #if canImport(NetworkExtension)
        if #available(iOS 14.0, *) {
            return await withCheckedContinuation { (c: CheckedContinuation<String?, Never>) in
                NEHotspotNetwork.fetchCurrent { c.resume(returning: $0?.bssid) }
            }
        }
        #endif
        return nil
    }
}

// MARK: - The device

protocol ObservationDevice: AnyObject {
    func power() -> ObservationPower
    func notifications() async -> PermissionState
    func requestNotifications() async
    var isActive: Bool { get }
    func beginBackgroundWork() -> UIBackgroundTaskIdentifier
    func endBackgroundWork(_ id: UIBackgroundTaskIdentifier)
}

final class SystemObservationDevice: ObservationDevice {
    func power() -> ObservationPower {
        let device = UIDevice.current
        let was = device.isBatteryMonitoringEnabled
        device.isBatteryMonitoringEnabled = true
        let level = device.batteryLevel
        let state = device.batteryState
        device.isBatteryMonitoringEnabled = was
        let refresh: String
        switch UIApplication.shared.backgroundRefreshStatus {
        case .available: refresh = "available"
        case .denied: refresh = "denied"
        case .restricted: refresh = "restricted"
        @unknown default: refresh = "denied"
        }
        return ObservationPower(
            batteryPct: level >= 0 ? Int((level * 100).rounded()) : nil,
            charging: state == .unknown ? nil : (state == .charging || state == .full),
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            backgroundRefresh: refresh
        )
    }

    func notifications() async -> PermissionState {
        #if canImport(UserNotifications)
        return PermissionMapping.notifications(rawStatus: await UNUserNotificationCenter.current().notificationSettings().authorizationStatus.rawValue)
        #else
        return .unavailable
        #endif
    }

    func requestNotifications() async {
        #if canImport(UserNotifications)
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        #endif
    }

    var isActive: Bool { UIApplication.shared.applicationState == .active }

    /// The system's background time for one wake. Ended when the work is
    /// done, or by the system's expiry (an unended task gets the app killed).
    func beginBackgroundWork() -> UIBackgroundTaskIdentifier {
        var id: UIBackgroundTaskIdentifier = .invalid
        id = UIApplication.shared.beginBackgroundTask(withName: "ai.usesense.address") {
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
        return id
    }

    func endBackgroundWork(_ id: UIBackgroundTaskIdentifier) {
        if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
    }
}

// MARK: - What the host app declares

enum ObservationHost {
    static func has(_ key: String, in bundle: Bundle = .main) -> Bool {
        !((bundle.object(forInfoDictionaryKey: key) as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Observation can work in this app: both location purpose strings (the
    /// Always prompt is never shown without the second).
    static func hasPurposeStrings(in bundle: Bundle = .main) -> Bool {
        has("NSLocationWhenInUseUsageDescription", in: bundle) && has("NSLocationAlwaysAndWhenInUseUsageDescription", in: bundle)
    }

    static var appId: String { Bundle.main.bundleIdentifier ?? "" }
}
#endif
