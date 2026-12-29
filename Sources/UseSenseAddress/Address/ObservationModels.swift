//
//  ObservationModels.swift
//  UseSenseAddress
//
//  Human at Address, Phase 2 (background observation): the wire shapes of
//  haa-phase2-contract.md sections 1 to 7, read and written as plain
//  dictionaries, as the rest of the Flows code does. Pure: no CoreLocation,
//  no UIKit, so every rule here is tested without a device.
//

import Foundation
@_spi(UseSenseAddress) import UseSenseSDK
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
/// A final class, not a struct, for size (SDK-1); immutable, so it is Sendable.
public final class ObservationActionSpec: Sendable, Equatable {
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
    /// The step's check-in slots in Place time (`check_in_slots`), when the
    /// config names them; the unannounced slot is picked inside them.
    let checkInSlots: [DailyPeriod]
    /// The Place's zone sent with the unannounced check-in, for the slot
    /// picker and its reminders before the window has its own.
    let unannouncedTimeZone: String?
    /// The Phase 1 checkInConfig, for when the route is or becomes check_in.
    let checkIn: CheckInCaptureSpec?

    init(stepId: String?, windowId: String?, toolId: String?, profile: String, routes: [String], backgroundReady: Bool,
         backgroundConsent: ConsentText, activityConsent: ConsentText, headlineKey: String?, bodyKey: String?, stopKey: String?,
         unannouncedSlotHours: Int?, checkInSlots: [DailyPeriod] = [], unannouncedTimeZone: String? = nil, checkIn: CheckInCaptureSpec?) {
        self.stepId = stepId
        self.windowId = windowId
        self.toolId = toolId
        self.profile = profile
        self.routes = routes
        self.backgroundReady = backgroundReady
        self.backgroundConsent = backgroundConsent
        self.activityConsent = activityConsent
        self.headlineKey = headlineKey
        self.bodyKey = bodyKey
        self.stopKey = stopKey
        self.unannouncedSlotHours = unannouncedSlotHours
        self.checkInSlots = checkInSlots
        self.unannouncedTimeZone = unannouncedTimeZone
        self.checkIn = checkIn
    }

    public static func == (a: ObservationActionSpec, b: ObservationActionSpec) -> Bool {
        a.stepId == b.stepId && a.windowId == b.windowId && a.toolId == b.toolId && a.profile == b.profile && a.routes == b.routes
            && a.backgroundReady == b.backgroundReady && a.backgroundConsent == b.backgroundConsent && a.activityConsent == b.activityConsent
            && a.headlineKey == b.headlineKey && a.bodyKey == b.bodyKey && a.stopKey == b.stopKey
            && a.unannouncedSlotHours == b.unannouncedSlotHours && a.checkInSlots == b.checkInSlots
            && a.unannouncedTimeZone == b.unannouncedTimeZone && a.checkIn == b.checkIn
    }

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
        // Contract section 1: `unannounced_check_in: false | {slot_hours,
        // check_in_slots, time_zone}`; a top-level check_in_slots is only a fallback.
        let u = config["unannounced_check_in"] as? [String: Any]
        let unannounced = u.flatMap { ($0["slot_hours"] as? NSNumber)?.intValue }
        let slots = (u?["check_in_slots"] as? [Any] ?? config["check_in_slots"] as? [Any] ?? []).compactMap(DailyPeriod.decode)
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
            checkInSlots: slots,
            unannouncedTimeZone: CheckInCapture.text(u?["time_zone"]).flatMap { TimeZone(identifier: $0) == nil ? nil : $0 },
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
struct ObservationPermissions {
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

    /// Shop opening hours per weekday (contract section 3, WP 27): keys
    /// `mon` to `sun`, each a list of periods (empty when closed). Keyed
    /// here by Calendar weekday, 1 Sunday to 7 Saturday.
    static let weekdayKeys = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]

    static func decodeWeek(_ raw: Any?) -> [Int: [DailyPeriod]]? {
        guard let r = raw as? [String: Any] else { return nil }
        var out: [Int: [DailyPeriod]] = [:]
        for (i, key) in weekdayKeys.enumerated() { out[i + 1] = (r[key] as? [Any] ?? []).compactMap(decode) }
        return out
    }

    /// Whether `date` is inside any of the week's periods widened by the
    /// margin, in `calendar`'s zone; a period that ends at or before its
    /// start runs past midnight into the next day.
    static func week(_ week: [Int: [DailyPeriod]], contains date: Date, marginMinutes: Int, calendar: Calendar) -> Bool {
        let today = calendar.startOfDay(for: date)
        for offset in [-1, 0, 1] {
            guard let day = calendar.date(byAdding: .day, value: offset, to: today) else { continue }
            for p in week[calendar.component(.weekday, from: day)] ?? [] {
                guard let s = minutes(p.start), let e = minutes(p.end) else { continue }
                let length = e > s ? e - s : e - s + 1440
                let from = day.addingTimeInterval(Double((s - marginMinutes) * 60))
                let to = day.addingTimeInterval(Double((s + length + marginMinutes) * 60))
                if date >= from && date <= to { return true }
            }
        }
        return false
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

    /// Bug 10: within this, two checks' centres are one place (the server's `SAME_PLACE_M`).
    static let samePlaceM = 200.0

    /// The two centres are one place: a newer check here replaces an older one, another person's included.
    func isSamePlace(as other: ObservationGeofence) -> Bool {
        let r = 6_371_000.0, toRad = Double.pi / 180
        let dLat = (other.lat - lat) * toRad, dLng = (other.lng - lng) * toRad
        let a = sin(dLat / 2) * sin(dLat / 2) + cos(lat * toRad) * cos(other.lat * toRad) * sin(dLng / 2) * sin(dLng / 2)
        return 2 * r * asin(min(1, sqrt(a))) <= Self.samePlaceM
    }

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
    /// A shop's opening hours per weekday; when present they decide, not
    /// `dailyPeriod`.
    var dailyPeriods: [Int: [DailyPeriod]]?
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
    /// 401: this token was refused. A 401 can be passing (a proxy or a
    /// deploy), so it is tried again after a backoff from `haltedAt`
    /// (ObservationBackoff.refusedDelay), once on every launch, and never
    /// after it expires; a new token or any 200 clears it.
    var haltedToken: String?
    var haltedAt: Date?
    /// 401s in a row for `haltedToken`.
    var refusals = 0
    var health: String?
    var lastFixAt: Date?
    var lastBackgroundWakeAt: Date?
    var lastHeartbeatAt: Date?
    var lastUploadAt: Date?
    var lastActivityQueryAt: Date?
    /// HS-9: the motion history has been sent up to here (a heartbeat the server took).
    var motionSentThrough: Date?
    var nextUploadAt: Date?
    var failures = 0
    /// 413: the next batch carries at most this many readings.
    var batchReadingLimit: Int?
    /// The Place's IANA zone (setup answer, retune). The daily period and
    /// the slots are read in it; the phone's zone only when absent.
    var timeZone: String?
    /// RE-24: the unannounced check-in slot the person picked ("HH:MM").
    var unannouncedSlotStart: String?
    var unannouncedSlotHours = 3
    /// SDK-35: the unannounced prompt opened, and when (the 20 minutes run
    /// from the first opening, so reopening never restarts them).
    var countdownId: String?
    var countdownStartedAt: Date?
    /// Bug 10 (Dec 2026 field test): a newer check of the same kind was set
    /// up on this phone; this one is told so (a heartbeat with
    /// `replaced_by`, under this window's own token) until the server has
    /// heard it, and the server ends it.
    var replacedBy: String?

    var isCollecting: Bool { !stopped && route == "passive" }

    /// RE-29 (Dec 2026 field test, bug 6): the phone keeps watching for this
    /// long past `collect_until`, so an extension the server decided while
    /// the phone was out of reach still finds it collecting. What it reads
    /// in that time stays on the phone (`isHeld`) until the server moves
    /// `collect_until` past it, and is deleted if it never does: nothing
    /// read after the end the person agreed to leaves the phone.
    static let graceSeconds: TimeInterval = 24 * 3600

    /// Past `collect_until` and still inside the grace.
    func isInGrace(_ now: Date) -> Bool {
        guard let collectUntil else { return false }
        return now >= collectUntil && now < collectUntil.addingTimeInterval(Self.graceSeconds)
    }

    /// SDK-19: whether a burst with `trigger` may be taken at `now`. Region
    /// and visit events are taken at any hour of the collection period;
    /// significant changes and periodic wakes only inside the daily period
    /// plus the margin either side.
    func allows(trigger: String, at now: Date, calendar: Calendar) -> Bool {
        guard isCollecting else { return false }
        if let collectFrom, now < collectFrom { return false }
        if let collectUntil, now >= collectUntil.addingTimeInterval(Self.graceSeconds) { return false }
        switch trigger {
        case "geofence_enter", "geofence_exit", "visit", "foreground", "setup_test":
            return true
        default:
            if let week = dailyPeriods { return DailyPeriod.week(week, contains: now, marginMinutes: periodMarginMinutes, calendar: calendar) }
            return dailyPeriod?.contains(now, marginMinutes: periodMarginMinutes, calendar: calendar) ?? true
        }
    }

    /// Section 9: collection ends at `collect_until` plus the grace,
    /// reachable or not.
    func isPastCollection(_ now: Date) -> Bool {
        collectUntil.map { now >= $0.addingTimeInterval(Self.graceSeconds) } ?? false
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
        w.dailyPeriods = DailyPeriod.decodeWeek(r["daily_periods"])
        w.timeZone = CheckInCapture.text(r["time_zone"]).flatMap { TimeZone(identifier: $0) == nil ? nil : $0 }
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
    let ack: String?
    let command: String
    let stopReason: String?
    /// The `retune` object as sent, read field by field in `apply`.
    let retune: [String: Any]?
    let prompts: [AddressLocalPrompt]
    let health: String?
    let route: String?

    init(_ r: [String: Any]) {
        ack = r["ack"] as? String
        command = (r["command"] as? String) ?? "continue"
        stopReason = r["stop_reason"] as? String
        retune = r["retune"] as? [String: Any]
        prompts = AddressLocalPrompt.decode(["prompts": r["prompts"] ?? []])
        health = r["health"] as? String
        route = r["route"] as? String
    }

    static func decode(_ json: Any?) -> ObservationEnvelope? {
        (json as? [String: Any]).map(ObservationEnvelope.init)
    }

    /// Applies every field present to `window` (section 7: the command
    /// names the most important instruction, but every field counts).
    /// Returns what the caller must do on the device.
    func apply(to window: inout ObservationWindow) -> (stop: Bool, regionChanged: Bool) {
        if let health { window.health = health }
        var regionChanged = false
        if let t = retune {
            let cadence = t["cadence"] as? [String: Any] ?? [:]
            if let v = (cadence["still_seconds"] as? NSNumber)?.intValue, v > 0 { window.stillSeconds = v }
            if let v = (cadence["period_margin_minutes"] as? NSNumber)?.intValue, v >= 0 { window.periodMarginMinutes = v }
            if let g = ObservationGeofence.decode(t["geofence"]), g != window.geofence { window.geofence = g; regionChanged = true }
            if let v = CheckInCapture.date(t["collect_until"]) { window.collectUntil = v }
            if let v = DailyPeriod.decode(t["daily_period"]) { window.dailyPeriod = v }
            if let v = (t["radio"] as? [String: Any])?["wifi"] as? Bool { window.radioWifi = v }
            if let v = CheckInCapture.text(t["time_zone"]), TimeZone(identifier: v) != nil { window.timeZone = v }
            // Present and null: the shop's weekly hours are gone and the one
            // daily_period decides again.
            if t["daily_periods"] is NSNull { window.dailyPeriods = nil } else if let v = DailyPeriod.decodeWeek(t["daily_periods"]) { window.dailyPeriods = v }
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

    /// The server drops a reading captured more than 5 minutes after it
    /// receives it, or more than 15 minutes before collect_from, so none is
    /// sent. The second cannot happen here: no wake collects before
    /// collect_from and a fix older than 60 seconds is discarded (SDK-13).
    /// The first is a fix stamped ahead of the phone's clock: taken out at
    /// capture and counted in `dropped` (upload comes after capture, so
    /// nothing kept can be ahead of the upload either).
    static let maxAheadS: TimeInterval = 5 * 60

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

/// HS-9 (Dec 2026 field test): the phone's own motion history for a time
/// the app was not running. CoreMotion records it whatever the app is doing
/// and keeps 7 days, so the next launch can send what happened while iOS
/// kept the app asleep. Spans of one activity, low confidence and unknown
/// left out (they only end the span before them), neighbours joined.
enum MotionHistory {
    static let maxSpans = 500
    /// A gap shorter than this is not worth sending.
    static let minGapSeconds: TimeInterval = 30 * 60
    /// CoreMotion keeps 7 days; a little less, so the query never asks past it.
    static let keptSeconds: TimeInterval = 7 * 24 * 3600 - 600

    /// The server's word for a CoreMotion activity, or nil when it is not sent.
    static func wireType(_ t: String) -> String? {
        switch t {
        case "still", "walking", "running", "in_vehicle": return t
        case "on_bicycle": return "cycling"
        default: return nil
        }
    }

    /// The spans from `from` to `to`: each sample lasts until the next one starts.
    static func spans(_ samples: [ActivitySample], from: Date, to: Date) -> [(start: Date, end: Date, type: String)] {
        let sorted = samples.sorted { $0.start < $1.start }
        var out: [(start: Date, end: Date, type: String)] = []
        for (i, s) in sorted.enumerated() {
            let start = max(s.start, from)
            let end = min(i + 1 < sorted.count ? sorted[i + 1].start : to, to)
            guard end > start, s.confidence >= 60, let type = wireType(s.type) else { continue }
            if let last = out.last, last.type == type, last.end >= start {
                out[out.count - 1].end = max(last.end, end)
            } else {
                out.append((start, end, type))
            }
        }
        return out.count > maxSpans ? Array(out.suffix(maxSpans)) : out
    }

    /// The heartbeat's `motion` block.
    static func json(_ samples: [ActivitySample], from: Date, to: Date) -> [String: Any] {
        let s = spans(samples, from: from, to: to)
        let start = s.count == maxSpans ? s[0].start : from
        return [
            "from": CheckInCapture.isoString(start),
            "to": CheckInCapture.isoString(to),
            "spans": s.map { ["start": CheckInCapture.isoString($0.start), "end": CheckInCapture.isoString($0.end), "type": $0.type] },
        ]
    }
}

struct ActivitySample {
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
        ["platform": "ios", "version": UseSense.version, "module": module]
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

    /// After `refusals` 401s in a row for one token: 15 minutes, 1 hour,
    /// 6 hours, then every 24 hours.
    static func refusedDelay(refusals: Int) -> TimeInterval {
        let steps: [TimeInterval] = [900, 3600, 21_600, 86_400]
        return steps[min(max(refusals, 1), steps.count) - 1]
    }
}

// MARK: - Storage (plain JSON objects: smaller than Codable in the binary)

extension ObservationWindow {
    var stored: [String: Any] {
        var d: [String: Any] = [
            "w": windowId, "p": profile, "r": route, "pm": periodMarginMinutes, "ss": stillSeconds, "pv": pepperVersion,
            "rw": radioWifi, "ac": activityConsented, "mr": maxReadings, "mc": maxCompressedBytes, "mi": minIntervalSeconds,
            "st": stopped, "f": failures, "rf": refusals,
        ]
        let dates: [(String, Date?)] = [("cf", collectFrom), ("cu", collectUntil), ("ea", endsAt), ("lf", lastFixAt),
                                        ("lw", lastBackgroundWakeAt), ("lh", lastHeartbeatAt), ("lu", lastUploadAt),
                                        ("la", lastActivityQueryAt), ("nu", nextUploadAt), ("hat", haltedAt),
                                        ("mt", motionSentThrough)]
        for (k, v) in dates { if let v { d[k] = v.timeIntervalSince1970 } }
        let texts: [(String, String?)] = [("pe", pepper), ("sr", stopReason), ("ht", haltedToken), ("h", health),
                                          ("ds", dailyPeriod?.start), ("de", dailyPeriod?.end), ("tz", timeZone),
                                          ("us", unannouncedSlotStart), ("ci", countdownId), ("rb", replacedBy)]
        if let c = countdownStartedAt { d["cs"] = c.timeIntervalSince1970 }
        d["uh"] = unannouncedSlotHours
        for (k, v) in texts { if let v { d[k] = v } }
        if let g = geofence { d["g"] = [g.lat, g.lng, g.radiusM, g.outerRadiusM ?? -1] }
        if let l = batchReadingLimit { d["bl"] = l }
        if let week = dailyPeriods {
            d["dp"] = Dictionary(uniqueKeysWithValues: week.map { (String($0.key), $0.value.map { [$0.start, $0.end] }) })
        }
        return d
    }

    convenience init?(stored d: [String: Any]) {
        guard let id = d["w"] as? String, let route = d["r"] as? String else { return nil }
        self.init(windowId: id, profile: (d["p"] as? String) ?? "home", route: route)
        func date(_ k: String) -> Date? { (d[k] as? Double).map(Date.init(timeIntervalSince1970:)) }
        func int(_ k: String, _ v: Int) -> Int { (d[k] as? Int) ?? v }
        collectFrom = date("cf"); collectUntil = date("cu"); endsAt = date("ea"); lastFixAt = date("lf")
        lastBackgroundWakeAt = date("lw"); lastHeartbeatAt = date("lh"); lastUploadAt = date("lu")
        lastActivityQueryAt = date("la"); nextUploadAt = date("nu"); haltedAt = date("hat")
        motionSentThrough = date("mt")
        periodMarginMinutes = int("pm", 60); stillSeconds = int("ss", 900); pepperVersion = int("pv", 1)
        maxReadings = int("mr", 200); maxCompressedBytes = int("mc", 65_536); minIntervalSeconds = int("mi", 10)
        failures = int("f", 0); refusals = int("rf", 0); batchReadingLimit = d["bl"] as? Int
        radioWifi = (d["rw"] as? Bool) ?? false; activityConsented = (d["ac"] as? Bool) ?? false; stopped = (d["st"] as? Bool) ?? false
        pepper = d["pe"] as? String; stopReason = d["sr"] as? String; haltedToken = d["ht"] as? String; health = d["h"] as? String
        timeZone = d["tz"] as? String; unannouncedSlotStart = d["us"] as? String; countdownId = d["ci"] as? String
        replacedBy = d["rb"] as? String
        countdownStartedAt = date("cs"); unannouncedSlotHours = int("uh", 3)
        if let s = d["ds"] as? String, let e = d["de"] as? String { dailyPeriod = DailyPeriod(start: s, end: e) }
        if let week = d["dp"] as? [String: [[String]]] {
            var out: [Int: [DailyPeriod]] = [:]
            for (k, v) in week { if let day = Int(k) { out[day] = v.compactMap { $0.count == 2 ? DailyPeriod(start: $0[0], end: $0[1]) : nil } } }
            dailyPeriods = out
        }
        if let g = d["g"] as? [Double], g.count == 4 {
            geofence = ObservationGeofence(lat: g[0], lng: g[1], radiusM: g[2], outerRadiusM: g[3] < 0 ? nil : g[3])
        }
    }
}

// MARK: - The unannounced check-in (RE-24, SDK-35)

enum UnannouncedCheckIn {
    /// SDK-35: 20 minutes from the moment the prompt is opened.
    static let countdownSeconds: TimeInterval = 20 * 60
    static let template = "NT-UNANNOUNCED"
    /// Home's check-in slots (10.1) when the config names none.
    static let homeSlots = [DailyPeriod(start: "18:00", end: "23:00"), DailyPeriod(start: "05:00", end: "08:00")]

    /// Slot starts on the hour whose whole `hours` fit inside one of
    /// `slots` (which may cross midnight).
    static func starts(in slots: [DailyPeriod], hours: Int) -> [String] {
        var out: [String] = []
        for slot in slots {
            guard let s = DailyPeriod.minutes(slot.start), let e = DailyPeriod.minutes(slot.end) else { continue }
            // An end at or before its start runs past midnight.
            let length = e > s ? e - s : e - s + 1440
            var offset = (60 - s % 60) % 60
            while offset + hours * 60 <= length {
                let m = (s + offset) % 1440
                let text = String(format: "%02d:%02d", m / 60, m % 60)
                if !out.contains(text) { out.append(text) }
                offset += 60
            }
        }
        return out
    }

    /// The slot picker's choices: inside the step's slots, else home's,
    /// else every 3 hours of the day.
    static func choices(spec: ObservationActionSpec, hours: Int) -> [String] {
        let slots = spec.checkInSlots.isEmpty && spec.profile == "home" ? homeSlots : spec.checkInSlots
        let inside = starts(in: slots, hours: hours)
        return inside.isEmpty ? ["06:00", "09:00", "12:00", "15:00", "18:00"] : inside
    }

    /// When submitting stops: 20 minutes after opening, never past the
    /// prompt's own expiry (the 2 hours the server allows).
    static func deadline(openedAt: Date, expiresAt: Date?) -> Date {
        let end = openedAt.addingTimeInterval(countdownSeconds)
        return expiresAt.map { min($0, end) } ?? end
    }

    /// The slot-start reminders: one at the slot's start, Place time, on each
    /// day from `now` until `endsAt` (RE-24: every remaining day, so the
    /// day is not revealed).
    static func reminderDates(slotStart: String, now: Date, endsAt: Date, calendar: Calendar) -> [Date] {
        guard let m = DailyPeriod.minutes(slotStart) else { return [] }
        var out: [Date] = []
        var day = calendar.startOfDay(for: now)
        while day < endsAt, out.count < 31 {
            if let at = calendar.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: day), at > now, at < endsAt { out.append(at) }
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return out
    }
}
