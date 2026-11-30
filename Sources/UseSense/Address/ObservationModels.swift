//
//  ObservationModels.swift
//  UseSense
//
//  Human at Address, Phase 2 (background observation): the wire shapes of
//  haa-phase2-contract.md sections 1 to 7, read and written as plain
//  dictionaries, as the rest of the Flows code does. Pure: no CoreLocation,
//  no UIKit, so every rule here is tested without a device.
//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// The capability strings this module announces (contract section 3).
enum ObservationCapability {
    static let residency = "residency_observation_v1"
    static let visit = "visit_v1"
    static let activity = "activity_v1"
    /// Only with the host's Access Wi-Fi Information entitlement, and only the
    /// connected network. iOS never announces `radio_cell_v1` or `pressure_v1`.
    static let wifi = "radio_wifi_v1"

    /// The background task identifiers the host lists under
    /// `BGTaskSchedulerPermittedIdentifiers` (spec 8.12).
    static let refreshTaskId = "ai.usesense.address.refresh"
    static let uploadTaskId = "ai.usesense.address.upload"

    /// What setup announces: observation and visits always, activity when
    /// Motion can work here, Wi-Fi only with the entitlement.
    static func announced(motionAvailable: Bool, wifiEntitled: Bool) -> [String] {
        var caps = [residency, visit]
        if motionAvailable { caps.append(activity) }
        if wifiEntitled { caps.append(wifi) }
        return caps
    }
}

/// The `observation` action (contract section 1). Decoded leniently: an
/// absent field gets the safest default for the person.
public struct ObservationActionSpec: Sendable, Equatable {
    public struct ConsentText: Sendable, Equatable {
        public let textVersion: String
        public let screenId: String
    }

    let stepId: String?
    let windowId: String?
    let toolId: String?
    let profile: String
    let routes: [String]
    let backgroundReady: Bool
    let backgroundConsent: ConsentText
    let activityConsent: ConsentText
    let headlineKey: String?
    let bodyKey: String?
    let stopKey: String?
    /// `unannounced_check_in: {slot_hours}`; nil when false or absent.
    let unannouncedSlotHours: Int?
    /// The Phase 1 checkInConfig, for when the route is or becomes check_in.
    let checkIn: CheckInCaptureSpec?

    var allowsPassive: Bool { routes.contains("passive") && backgroundReady }

    static let defaultBackgroundConsent = ConsentText(textVersion: "ios-background-location-1", screenId: "ios/address/observation-explain")
    static let defaultActivityConsent = ConsentText(textVersion: "ios-physical-activity-1", screenId: "ios/address/observation-motion")

    static func decode(_ raw: [String: Any]) -> ObservationActionSpec {
        let config = raw["observationConfig"] as? [String: Any] ?? [:]
        let texts = config["consent_texts"] as? [String: Any] ?? [:]
        func consent(_ key: String, _ fallback: ConsentText) -> ConsentText {
            let t = texts[key] as? [String: Any] ?? [:]
            return ConsentText(
                textVersion: CheckInCapture.text(t["text_version"]) ?? fallback.textVersion,
                screenId: CheckInCapture.text(t["screen_id"]) ?? fallback.screenId
            )
        }
        let explain = config["explain"] as? [String: Any] ?? [:]
        let routes = (config["routes"] as? [String])?.filter { $0 == "passive" || $0 == "check_in" } ?? ["passive", "check_in"]
        let unannounced = (config["unannounced_check_in"] as? [String: Any]).flatMap { ($0["slot_hours"] as? NSNumber)?.intValue }
        var checkIn: CheckInCaptureSpec?
        if let fallback = raw["fallback"] as? [String: Any], (fallback["capture"] as? String) == "check_in" {
            // The Phase 1 check_in action the server nests in the action.
            checkIn = CheckInCaptureSpec.decode(fallback)
        }
        if let c = config["check_in"] as? [String: Any] {
            var r: [String: Any] = ["checkInConfig": c, "toolId": raw["toolId"] ?? "residency_digital"]
            r["window_id"] = c["window_id"] ?? raw["window_id"] ?? config["window_id"]
            checkIn = CheckInCaptureSpec.decode(r)
        }
        return ObservationActionSpec(
            stepId: CheckInCapture.text(raw["step_id"]) ?? CheckInCapture.text(raw["stepId"]),
            windowId: CheckInCapture.text(raw["window_id"]) ?? CheckInCapture.text(config["window_id"]),
            toolId: CheckInCapture.text(raw["toolId"]),
            profile: (config["profile"] as? String) == "shop" ? "shop" : "home",
            routes: routes.isEmpty ? ["check_in"] : routes,
            // Absent: not ready (the server then answers check_in anyway).
            backgroundReady: (config["background_ready"] as? Bool) ?? false,
            backgroundConsent: consent("background_location", defaultBackgroundConsent),
            activityConsent: consent("physical_activity", defaultActivityConsent),
            headlineKey: CheckInCapture.text(explain["headline_key"]),
            bodyKey: CheckInCapture.text(explain["body_key"]),
            stopKey: CheckInCapture.text(explain["stop_key"]),
            unannouncedSlotHours: unannounced.flatMap { $0 > 0 ? $0 : nil },
            checkIn: checkIn
        )
    }
}

/// SDK-21: one permission's state, as every heartbeat reports it.
enum PermissionState: String, Equatable {
    case granted
    case notAsked = "not_asked"
    case whileInUse = "while_in_use"
    case denied
    case permanentlyDenied = "permanently_denied"
    case restricted
    case unavailable
}

/// The contract's `Permissions` (section 7).
struct ObservationPermissions: Equatable {
    var location: PermissionState
    var precise: Bool
    var backgroundLocation: PermissionState
    var activity: PermissionState
    var notifications: PermissionState

    var json: [String: Any] {
        [
            "location": location.rawValue,
            "precision": precise ? "precise" : "approximate",
            "background_location": backgroundLocation.rawValue,
            "activity": activity.rawValue,
            "notifications": notifications.rawValue,
        ]
    }

    /// SDK-21: for observation, `while_in_use` and `approximate` both count
    /// as not working.
    var isWorking: Bool { backgroundLocation == .granted && precise }

    /// Why the background check cannot work, in the person's words, or nil.
    var notWorkingReason: String? {
        switch backgroundLocation {
        case .granted:
            return precise ? nil : "Precise location is off for this app. Turn it on so we can confirm your address."
        case .whileInUse:
            return "Location is set to While Using the App. Set it to Always so we can confirm your address in the background."
        default:
            return "Location is off for this app. Turn it on in Settings so we can confirm your address."
        }
    }
}

/// CoreLocation's authorization, as plain values (so mapping is testable
/// without CLLocationManager).
enum LocationAuthorization: Equatable {
    case notDetermined, restricted, denied, whenInUse, always
}

enum PermissionMapping {
    /// `location` and `background_location` from the location authorization.
    /// iOS cannot ask again after a refusal, so a refusal is `denied` (the fix
    /// is in Settings either way).
    static func location(_ auth: LocationAuthorization) -> (location: PermissionState, background: PermissionState) {
        switch auth {
        case .notDetermined: return (.notAsked, .notAsked)
        case .restricted: return (.restricted, .restricted)
        case .denied: return (.denied, .denied)
        case .whenInUse: return (.granted, .whileInUse)
        case .always: return (.granted, .granted)
        }
    }

    /// CMAuthorizationStatus raw values: 0 notDetermined, 1 restricted,
    /// 2 denied, 3 authorized.
    static func motion(rawStatus: Int, available: Bool) -> PermissionState {
        guard available else { return .unavailable }
        switch rawStatus {
        case 0: return .notAsked
        case 1: return .restricted
        case 2: return .denied
        case 3: return .granted
        default: return .unavailable
        }
    }

    /// UNAuthorizationStatus raw values: 0 notDetermined, 1 denied,
    /// 2 authorized, 3 provisional, 4 ephemeral.
    static func notifications(rawStatus: Int) -> PermissionState {
        switch rawStatus {
        case 0: return .notAsked
        case 1: return .denied
        case 2, 3, 4: return .granted
        default: return .unavailable
        }
    }
}

/// The contract's `Power`, iOS fields.
struct ObservationPower: Equatable {
    var batteryPct: Int?
    var charging: Bool?
    var lowPowerMode: Bool
    /// UIBackgroundRefreshStatus: available, denied or restricted.
    var backgroundRefresh: String

    var json: [String: Any] {
        [
            "battery_pct": batteryPct.map { $0 as Any } ?? NSNull(),
            "charging": charging.map { $0 as Any } ?? NSNull(),
            "power_save": lowPowerMode,
            "low_power_mode": lowPowerMode,
            "background_refresh": backgroundRefresh,
        ]
    }

    /// Step 6 of setup: something to explain before the night.
    var needsExplaining: Bool { lowPowerMode || backgroundRefresh != "available" }
}

/// The contract's `Monitoring` (iOS).
struct ObservationMonitoring: Equatable {
    var region = false
    var visit = false
    var significantChange = false

    var json: [String: Any] { ["region": region, "visit": visit, "significant_change": significantChange] }
    var isEmpty: Bool { !region && !visit && !significantChange }
}

/// A daily period `{start, end}` as "HH:MM" in the Place's time zone. It may
/// cross midnight (21:00 to 06:00).
struct DailyPeriod: Equatable {
    let start: String
    let end: String

    static func decode(_ raw: Any?) -> DailyPeriod? {
        guard let r = raw as? [String: Any], let s = r["start"] as? String, let e = r["end"] as? String,
              minutes(s) != nil, minutes(e) != nil else { return nil }
        return DailyPeriod(start: s, end: e)
    }

    static func minutes(_ hhmm: String) -> Int? {
        let parts = hhmm.split(separator: ":")
        guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]), (0...24).contains(h), (0..<60).contains(m) else { return nil }
        return h * 60 + m
    }

    /// Whether `date` is inside the period widened by `marginMinutes` on
    /// each side, read in `calendar`'s zone (SDK-19).
    func contains(_ date: Date, marginMinutes: Int, calendar: Calendar) -> Bool {
        guard let s = Self.minutes(start), let e = Self.minutes(end) else { return true }
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let now = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        let length = (e - s + 1440) % 1440
        if length + 2 * marginMinutes >= 1440 { return true }
        let from = (s - marginMinutes + 1440) % 1440
        let offset = (now - from + 1440) % 1440
        return offset <= length + 2 * marginMinutes
    }
}

/// The server's geofence (contract section 3).
struct ObservationGeofence: Equatable {
    let lat: Double
    let lng: Double
    let radiusM: Double
    let outerRadiusM: Double?

    static func decode(_ raw: Any?) -> ObservationGeofence? {
        guard let r = raw as? [String: Any], let c = r["centre"] as? [String: Any],
              let lat = (c["lat"] as? NSNumber)?.doubleValue, let lng = (c["lng"] as? NSNumber)?.doubleValue,
              lat.isFinite, lng.isFinite, (-90...90).contains(lat), (-180...180).contains(lng) else { return nil }
        let radius = (r["radius_m"] as? NSNumber)?.doubleValue ?? 150
        return ObservationGeofence(lat: lat, lng: lng, radiusM: radius > 0 ? radius : 150,
                                   outerRadiusM: (r["outer_radius_m"] as? NSNumber)?.doubleValue)
    }
}

/// Everything the module keeps about one window it observes. The token
/// itself stays in the Phase 1 token store; this holds no secret.
/// A class, not a struct: about 30 fields, and a reference keeps the value
/// witness code for copying them out of the binary (SDK-1).
final class ObservationWindow {
    var windowId: String
    var profile: String
    /// `passive` or `check_in` (the server's word).
    var route: String

    init(windowId: String, profile: String = "home", route: String) {
        self.windowId = windowId
        self.profile = profile
        self.route = route
    }
    var collectFrom: Date?
    var collectUntil: Date?
    var endsAt: Date?
    var dailyPeriod: DailyPeriod?
    var periodMarginMinutes: Int = 60
    var stillSeconds: Int = 900
    var geofence: ObservationGeofence?
    var pepper: String?
    var pepperVersion: Int = 1
    var radioWifi = false
    /// `address.physical_activity` was granted at setup: activity is sent.
    var activityConsented = false
    var maxReadings = 200
    var maxCompressedBytes = 65_536
    var minIntervalSeconds = 10
    /// Set once collection stopped for this window (section 9). The token,
    /// queue and pepper stay until the token stops working.
    var stopped = false
    var stopReason: String?
    /// 401: uploads for this window wait for a new token (this one failed).
    var haltedToken: String?
    var health: String?
    var lastFixAt: Date?
    var lastBackgroundWakeAt: Date?
    var lastHeartbeatAt: Date?
    var lastUploadAt: Date?
    var lastActivityQueryAt: Date?
    var nextUploadAt: Date?
    var failures = 0
    /// 413: the next batch carries at most this many readings.
    var batchReadingLimit: Int?

    var isCollecting: Bool { !stopped && route == "passive" }

    /// SDK-19: whether a burst with `trigger` may be taken at `now`. Region
    /// and visit events are taken at any hour of the collection period;
    /// significant changes and periodic wakes only inside the daily period
    /// plus the margin either side.
    func allows(trigger: String, at now: Date, calendar: Calendar) -> Bool {
        guard isCollecting else { return false }
        if let collectFrom, now < collectFrom { return false }
        if let collectUntil, now >= collectUntil { return false }
        switch trigger {
        case "geofence_enter", "geofence_exit", "visit", "foreground", "setup_test":
            return true
        default:
            return dailyPeriod?.contains(now, marginMinutes: periodMarginMinutes, calendar: calendar) ?? true
        }
    }

    /// Section 9: collection ends at `collect_until`, reachable or not.
    func isPastCollection(_ now: Date) -> Bool {
        collectUntil.map { now >= $0 } ?? false
    }

    /// The Wi-Fi block may be sent: the server asked for it and the pepper is known.
    var wantsWifi: Bool { radioWifi && pepper != nil }
}

/// The setup answer (contract section 3, 200). A class for size (SDK-1).
final class ObservationSetupAnswer {
    let token: String
    let tokenExpiresAt: Date?
    let window: ObservationWindow
    let state: String?
    let prompts: [AddressLocalPrompt]

    init(token: String, tokenExpiresAt: Date?, window: ObservationWindow, state: String?, prompts: [AddressLocalPrompt]) {
        self.token = token
        self.tokenExpiresAt = tokenExpiresAt
        self.window = window
        self.state = state
        self.prompts = prompts
    }

    static func decode(_ json: Any?, fallbackWindowId: String?, profile: String) -> ObservationSetupAnswer? {
        guard let r = json as? [String: Any], let token = CheckInCapture.text(r["observation_token"]),
              let windowId = CheckInCapture.text(r["window_id"]) ?? fallbackWindowId else { return nil }
        let cadence = r["cadence"] as? [String: Any] ?? [:]
        let radio = r["radio"] as? [String: Any] ?? [:]
        let upload = r["upload"] as? [String: Any] ?? [:]
        func int(_ d: [String: Any], _ k: String, _ fallback: Int) -> Int {
            guard let v = (d[k] as? NSNumber)?.intValue, v > 0 else { return fallback }
            return v
        }
        let w = ObservationWindow(windowId: windowId, profile: profile, route: (r["route"] as? String) == "passive" ? "passive" : "check_in")
        w.collectFrom = CheckInCapture.date(r["collect_from"])
        w.collectUntil = CheckInCapture.date(r["collect_until"])
        w.endsAt = CheckInCapture.date(r["ends_at"])
        w.dailyPeriod = DailyPeriod.decode(r["daily_period"])
        w.periodMarginMinutes = (cadence["period_margin_minutes"] as? NSNumber)?.intValue ?? 60
        w.stillSeconds = int(cadence, "still_seconds", 900)
        w.geofence = ObservationGeofence.decode(r["geofence"])
        w.pepper = CheckInCapture.text(r["pepper"])
        w.pepperVersion = (r["pepper_version"] as? NSNumber)?.intValue ?? 1
        w.radioWifi = (radio["wifi"] as? Bool) ?? false
        w.maxReadings = min(200, int(upload, "max_readings", 200))
        w.maxCompressedBytes = min(65_536, int(upload, "max_compressed_bytes", 65_536))
        w.minIntervalSeconds = max(10, int(upload, "min_interval_seconds", 10))
        return ObservationSetupAnswer(
            token: token,
            tokenExpiresAt: CheckInCapture.date(r["token_expires_at"]),
            window: w,
            state: r["state"] as? String,
            prompts: AddressLocalPrompt.decode(["prompts": r["notifications"] ?? []])
        )
    }
}

/// The command envelope (contract section 7). A class for size (SDK-1).
final class ObservationEnvelope {
    struct Retune {
        var stillSeconds: Int?
        var periodMarginMinutes: Int?
        var geofence: ObservationGeofence?
        var collectUntil: Date?
        var dailyPeriod: DailyPeriod?
        var radioWifi: Bool?
    }
    let ack: String?
    let command: String
    let stopReason: String?
    let retune: Retune?
    let prompts: [AddressLocalPrompt]
    let health: String?
    let route: String?

    init(ack: String?, command: String, stopReason: String?, retune: Retune?, prompts: [AddressLocalPrompt], health: String?, route: String?) {
        self.ack = ack
        self.command = command
        self.stopReason = stopReason
        self.retune = retune
        self.prompts = prompts
        self.health = health
        self.route = route
    }

    static func decode(_ json: Any?) -> ObservationEnvelope? {
        guard let r = json as? [String: Any] else { return nil }
        var retune: Retune?
        if let t = r["retune"] as? [String: Any] {
            let cadence = t["cadence"] as? [String: Any] ?? [:]
            retune = Retune(
                stillSeconds: (cadence["still_seconds"] as? NSNumber)?.intValue,
                periodMarginMinutes: (cadence["period_margin_minutes"] as? NSNumber)?.intValue,
                geofence: ObservationGeofence.decode(t["geofence"]),
                collectUntil: CheckInCapture.date(t["collect_until"]),
                dailyPeriod: DailyPeriod.decode(t["daily_period"]),
                radioWifi: (t["radio"] as? [String: Any])?["wifi"] as? Bool
            )
        }
        return ObservationEnvelope(
            ack: r["ack"] as? String,
            command: (r["command"] as? String) ?? "continue",
            stopReason: r["stop_reason"] as? String,
            retune: retune,
            prompts: AddressLocalPrompt.decode(["prompts": r["prompts"] ?? []]),
            health: r["health"] as? String,
            route: r["route"] as? String
        )
    }

    /// Applies every field present to `window` (section 7: the command
    /// names the most important instruction, but every field counts).
    /// Returns what the caller must do on the device.
    func apply(to window: inout ObservationWindow) -> (stop: Bool, regionChanged: Bool) {
        if let health { window.health = health }
        var regionChanged = false
        if let t = retune {
            if let v = t.stillSeconds, v > 0 { window.stillSeconds = v }
            if let v = t.periodMarginMinutes, v >= 0 { window.periodMarginMinutes = v }
            if let g = t.geofence, g != window.geofence { window.geofence = g; regionChanged = true }
            if let v = t.collectUntil { window.collectUntil = v }
            if let v = t.dailyPeriod { window.dailyPeriod = v }
            if let v = t.radioWifi { window.radioWifi = v }
        }
        var stop = command == "stop"
        if route == "check_in" {
            window.route = "check_in"
            stop = true
        }
        if stop {
            window.stopReason = stopReason ?? (route == "check_in" ? "route_check_in" : window.stopReason)
        }
        return (stop, regionChanged)
    }
}

// MARK: - Readings and bursts (contract section 4)

/// One fix as CoreLocation gave it, as plain values.
struct ObservationFix {
    var lat: Double
    var lng: Double
    /// Negative: CoreLocation marked the position invalid.
    var accuracyM: Double
    var capturedAt: Date
    var simulated: Bool
    var altitudeM: Double?
    var speedMps: Double?
}

/// A CLVisit, as plain values.
struct ObservationVisit {
    var arrival: Date?
    var departure: Date?
    var lat: Double
    var lng: Double
    var accuracyM: Double
}

enum ObservationWire {
    /// SDK-13: a fix older than this at capture is discarded on the device.
    static let maxFixAgeS: TimeInterval = 60
    /// A burst: up to 5 fixes over at most 20 seconds.
    static let maxReadingsPerBurst = 5
    static let maxBurstSeconds: TimeInterval = 20
    static let maxRequestsPerWake = 3
    static let maxWifiEntries = 20

    /// The contract's Reading, or nil when the fix must be discarded (too
    /// old at capture, an invalid position). A simulated fix carries no
    /// position: `{captured_at, accuracy_m: null, mock: true}` only.
    static func reading(_ f: ObservationFix, capturedAt now: Date) -> [String: Any]? {
        if now.timeIntervalSince(f.capturedAt) > maxFixAgeS { return nil }
        if f.simulated {
            return ["captured_at": CheckInCapture.isoString(f.capturedAt), "accuracy_m": NSNull(), "mock": true]
        }
        guard f.accuracyM >= 0, f.accuracyM.isFinite, f.lat.isFinite, f.lng.isFinite,
              (-90...90).contains(f.lat), (-180...180).contains(f.lng),
              !(abs(f.lat) < CheckInCapture.nullIslandTolerance && abs(f.lng) < CheckInCapture.nullIslandTolerance) else { return nil }
        var r: [String: Any] = [
            "lat": CheckInCapture.rounded(f.lat, places: 6),
            "lng": CheckInCapture.rounded(f.lng, places: 6),
            "accuracy_m": CheckInCapture.rounded(f.accuracyM, places: 1),
            "captured_at": CheckInCapture.isoString(f.capturedAt),
            "mock": false,
            "provider": "core_location",
        ]
        if let a = f.altitudeM, a.isFinite { r["alt_m"] = CheckInCapture.rounded(a, places: 1) }
        if let s = f.speedMps, s.isFinite, s >= 0 { r["speed_mps"] = CheckInCapture.rounded(s, places: 1) }
        return r
    }

    /// SDK-15: the visit block. A distant-past or distant-future time
    /// (CLVisit's "not known") is null.
    static func visit(_ v: ObservationVisit) -> [String: Any] {
        func time(_ d: Date?) -> Any {
            guard let d, d != .distantPast, d != .distantFuture, d.timeIntervalSince1970 > 0 else { return NSNull() }
            return CheckInCapture.isoString(d)
        }
        return [
            "arrival": time(v.arrival),
            "departure": time(v.departure),
            "lat": CheckInCapture.rounded(v.lat, places: 6),
            "lng": CheckInCapture.rounded(v.lng, places: 6),
            "accuracy_m": v.accuracyM >= 0 ? CheckInCapture.rounded(v.accuracyM, places: 1) as Any : NSNull(),
        ]
    }

    /// A burst, or nil when nothing is left to send: no reading, no visit,
    /// no radio and no activity (contract section 4).
    static func burst(id: String = UUID().uuidString.lowercased(), trigger: String, fixes: [ObservationFix], visit: ObservationVisit? = nil,
                      wifi: [[String: Any]] = [], capturedAt now: Date) -> [String: Any]? {
        let readings = fixes.sorted { $0.capturedAt < $1.capturedAt }.compactMap { reading($0, capturedAt: now) }.prefix(maxReadingsPerBurst)
        var b: [String: Any] = ["burst_id": id, "trigger": trigger, "readings": Array(readings)]
        if let visit { b["visit"] = self.visit(visit) }
        if !wifi.isEmpty { b["wifi"] = Array(wifi.prefix(maxWifiEntries)) }
        if readings.isEmpty && visit == nil && wifi.isEmpty { return nil }
        return b
    }

    static func readingCount(_ burst: [String: Any]) -> Int { (burst["readings"] as? [Any])?.count ?? 0 }

    /// The time a burst is about: its first reading, else its visit, else now.
    static func burstTime(_ burst: [String: Any]) -> Date? {
        if let first = (burst["readings"] as? [[String: Any]])?.first, let d = CheckInCapture.date(first["captured_at"]) { return d }
        if let v = burst["visit"] as? [String: Any] { return CheckInCapture.date(v["departure"]) ?? CheckInCapture.date(v["arrival"]) }
        return nil
    }
}

// MARK: - Radio hashes (contract section 4)

enum RadioHash {
    /// Lowercase hex of the first 16 bytes of HMAC-SHA256(key: UTF-8 pepper).
    static func h(_ message: String, pepper: String) -> String {
        #if canImport(CryptoKit)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: Data(pepper.utf8)))
        return Data(mac).prefix(16).map { String(format: "%02x", $0) }.joined()
        #else
        return ""
        #endif
    }

    /// The BSSID lowercase and colon separated, or nil when it is malformed
    /// or randomised / locally administered (second-least-significant bit of
    /// the first octet set), which is skipped.
    static func normalisedBSSID(_ raw: String) -> String? {
        let parts = raw.lowercased().split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6 else { return nil }
        var octets: [String] = []
        for p in parts {
            guard (1...2).contains(p.count), let v = UInt8(p, radix: 16) else { return nil }
            octets.append(String(format: "%02x", v))
        }
        guard let first = UInt8(octets[0], radix: 16), first & 0x02 == 0 else { return nil }
        return octets.joined(separator: ":")
    }

    static func wifi(bssid: String, pepper: String) -> String? {
        normalisedBSSID(bssid).map { h("wifi|" + $0, pepper: pepper) }
    }

    /// The cell message; iOS reads no cells, kept so the worked example is
    /// pinned on every platform.
    static func cell(rat: String, mcc: Int, mnc: Int, area: Int?, cid: Int, pepper: String) -> String {
        h("cell|\(rat)|\(mcc)|\(mnc)|\(area.map(String.init) ?? "")|\(cid)", pepper: pepper)
    }
}

// MARK: - Activity (CMMotionActivity at upload time)

struct ActivitySample: Equatable {
    let start: Date
    /// still, walking, running, on_bicycle, in_vehicle, unknown.
    let type: String
    let confidence: Int
}

enum ActivityMapping {
    /// CMMotionActivity flags to the contract's type, the most specific first.
    static func type(automotive: Bool, cycling: Bool, running: Bool, walking: Bool, stationary: Bool) -> String {
        if automotive { return "in_vehicle" }
        if cycling { return "on_bicycle" }
        if running { return "running" }
        if walking { return "walking" }
        if stationary { return "still" }
        return "unknown"
    }

    /// CMMotionActivityConfidence raw (0 low, 1 medium, 2 high) as 0..100.
    static func confidence(raw: Int) -> Int {
        switch raw {
        case 2: return 90
        case 1: return 60
        default: return 30
        }
    }

    /// The activity in force at `date`: the newest sample that began at or
    /// before it.
    static func at(_ date: Date, in samples: [ActivitySample]) -> ActivitySample? {
        samples.filter { $0.start <= date }.max { $0.start < $1.start }
    }

    /// `bursts` with `activity` set from `samples` where they have none.
    static func attach(_ samples: [ActivitySample], to bursts: [[String: Any]]) -> [[String: Any]] {
        guard !samples.isEmpty else { return bursts }
        return bursts.map { b in
            guard b["activity"] == nil, let t = ObservationWire.burstTime(b), let s = at(t, in: samples) else { return b }
            var out = b
            out["activity"] = ["type": s.type, "confidence": s.confidence]
            return out
        }
    }
}

// MARK: - Batches and their attestation (sections 4 and 6)

enum ObservationBatch {
    static let module = "address-1"
    static let maxUncompressedBytes = 1_048_576

    static func sdk() -> [String: Any] {
        ["platform": "ios", "version": UseSenseAPIClient.sdkVersion, "module": module]
    }

    /// The batch body before gzip. Serialised once: these exact bytes are
    /// hashed for the attestation and then compressed.
    static func body(batchId: String, windowId: String, seq: Int, pepperVersion: Int, bursts: [[String: Any]],
                     dropped: Int, droppedSince: Date?, heartbeat: [String: Any]) throws -> Data {
        let object: [String: Any] = [
            "batch_id": batchId,
            "window_id": windowId,
            "seq": seq,
            "sdk": sdk(),
            "pepper_version": pepperVersion,
            "bursts": bursts,
            "dropped": ["readings": dropped, "since": droppedSince.map { CheckInCapture.isoString($0) as Any } ?? NSNull()],
            "heartbeat": heartbeat,
        ]
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// B = "usesense-batch-v1|" + batch_id + "|" + window_id + "|" + seq + "|" + hex(SHA-256(body)).
    static func signedText(batchId: String, windowId: String, seq: Int, body: Data) -> String {
        "usesense-batch-v1|\(batchId)|\(windowId)|\(seq)|\(CheckInAttestation.hex(sha256(body)))"
    }

    /// clientDataHash = SHA-256(B).
    static func clientDataHash(batchId: String, windowId: String, seq: Int, body: Data) -> Data {
        sha256(Data(signedText(batchId: batchId, windowId: windowId, seq: seq, body: body).utf8))
    }

    static func sha256(_ data: Data) -> Data {
        #if canImport(CryptoKit)
        return Data(SHA256.hash(data: data))
        #else
        return Data()
        #endif
    }

    /// X-UseSense-Batch-Attestation: base64 of the JSON {kind, key_id, assertion}.
    static func attestationHeader(keyId: String, assertion: Data) -> String? {
        let object: [String: Any] = ["kind": "app_attest", "key_id": keyId, "assertion": assertion.base64EncodedString()]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]))?.base64EncodedString()
    }
}

/// Exponential backoff from 1 minute to 1 hour (section 10).
enum ObservationBackoff {
    static func delay(failures: Int) -> TimeInterval {
        guard failures > 0 else { return 0 }
        return min(3600, 60 * pow(2, Double(min(failures - 1, 10))))
    }
}

// MARK: - Storage (plain JSON objects: smaller than Codable in the binary)

extension ObservationWindow {
    var stored: [String: Any] {
        var d: [String: Any] = [
            "w": windowId, "p": profile, "r": route, "pm": periodMarginMinutes, "ss": stillSeconds, "pv": pepperVersion,
            "rw": radioWifi, "ac": activityConsented, "mr": maxReadings, "mc": maxCompressedBytes, "mi": minIntervalSeconds,
            "st": stopped, "f": failures,
        ]
        let dates: [(String, Date?)] = [("cf", collectFrom), ("cu", collectUntil), ("ea", endsAt), ("lf", lastFixAt),
                                        ("lw", lastBackgroundWakeAt), ("lh", lastHeartbeatAt), ("lu", lastUploadAt),
                                        ("la", lastActivityQueryAt), ("nu", nextUploadAt)]
        for (k, v) in dates { if let v { d[k] = v.timeIntervalSince1970 } }
        let texts: [(String, String?)] = [("pe", pepper), ("sr", stopReason), ("ht", haltedToken), ("h", health),
                                          ("ds", dailyPeriod?.start), ("de", dailyPeriod?.end)]
        for (k, v) in texts { if let v { d[k] = v } }
        if let g = geofence { d["g"] = [g.lat, g.lng, g.radiusM, g.outerRadiusM ?? -1] }
        if let l = batchReadingLimit { d["bl"] = l }
        return d
    }

    convenience init?(stored d: [String: Any]) {
        guard let id = d["w"] as? String, let route = d["r"] as? String else { return nil }
        self.init(windowId: id, profile: (d["p"] as? String) ?? "home", route: route)
        func date(_ k: String) -> Date? { (d[k] as? Double).map(Date.init(timeIntervalSince1970:)) }
        func int(_ k: String, _ v: Int) -> Int { (d[k] as? Int) ?? v }
        collectFrom = date("cf"); collectUntil = date("cu"); endsAt = date("ea"); lastFixAt = date("lf")
        lastBackgroundWakeAt = date("lw"); lastHeartbeatAt = date("lh"); lastUploadAt = date("lu")
        lastActivityQueryAt = date("la"); nextUploadAt = date("nu")
        periodMarginMinutes = int("pm", 60); stillSeconds = int("ss", 900); pepperVersion = int("pv", 1)
        maxReadings = int("mr", 200); maxCompressedBytes = int("mc", 65_536); minIntervalSeconds = int("mi", 10)
        failures = int("f", 0); batchReadingLimit = d["bl"] as? Int
        radioWifi = (d["rw"] as? Bool) ?? false; activityConsented = (d["ac"] as? Bool) ?? false; stopped = (d["st"] as? Bool) ?? false
        pepper = d["pe"] as? String; stopReason = d["sr"] as? String; haltedToken = d["ht"] as? String; health = d["h"] as? String
        if let s = d["ds"] as? String, let e = d["de"] as? String { dailyPeriod = DailyPeriod(start: s, end: e) }
        if let g = d["g"] as? [Double], g.count == 4 {
            geofence = ObservationGeofence(lat: g[0], lng: g[1], radiusM: g[2], outerRadiusM: g[3] < 0 ? nil : g[3])
        }
    }
}
