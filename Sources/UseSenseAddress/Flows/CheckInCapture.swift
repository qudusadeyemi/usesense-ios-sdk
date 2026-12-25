//
//  CheckInCapture.swift
//  UseSenseAddress
//
//  The `check_in` capture kind (check_in_v1, 8.9, 10.7): one location burst
//  taken with the existing LocationFixer, then a selfie through the existing
//  face capture. The client never decides whether the check-in was at the
//  place (SDK-34): it sends the readings as the device reported them,
//  simulated ones marked `mock`, and the server answers.
//
//  Wire shapes follow haa-phase1-contract.md (the canonical contract for
//  the server and every SDK): the burst `{burst_id, readings: [{lat, lng,
//  accuracy_m, captured_at, mock?}]}`, the in-run advance `{burst,
//  session_id}` and the out-of-run routes under
//  /v1/address/windows/:id/check-ins.
//

import Foundation
@_spi(UseSenseAddress) import UseSenseSDK

/// Everything a `check_in` capture step asks for (haa-phase1-contract.md:
/// `{kind: "capture", capture: "check_in", toolId, window_id, checkInConfig?}`).
/// Every field is optional on the wire and decoding never throws.
public struct CheckInCaptureSpec: Sendable, Equatable {
    public let toolId: String?
    /// The residency window the check-in counts for.
    public let windowId: String?
    /// The check-in slot, when the server names one.
    public let slotOpensAt: Date?
    public let slotClosesAt: Date?
    /// An unannounced check-in (RE-24).
    public let unannounced: Bool
    /// When the prompt stops being valid.
    public let expiresAt: Date?
    /// The burst's wait budget: 20 seconds (8.4: a burst is at most 20 seconds).
    public let maxWaitMs: Int
    /// Whose address this is (contract: `subject_address`, `operator_name`
    /// on the action), for the explanation before the selfie. Short form
    /// only; nil when the server sent none.
    var subjectArea: String? = nil
    var subjectRegion: String? = nil
    var operatorName: String? = nil
    /// D1: the single-use nonce the check-in's App Attest assertion is made
    /// over (`checkInConfig.attestation_nonce`), and when it expires.
    var attestationNonce: String? = nil
    var attestationNonceExpiresAt: Date? = nil

    public init(
        toolId: String? = nil,
        windowId: String? = nil,
        slotOpensAt: Date? = nil,
        slotClosesAt: Date? = nil,
        unannounced: Bool = false,
        expiresAt: Date? = nil,
        maxWaitMs: Int = CheckInCapture.maxBurstMs
    ) {
        self.toolId = toolId
        self.windowId = windowId
        self.slotOpensAt = slotOpensAt
        self.slotClosesAt = slotClosesAt
        self.unannounced = unannounced
        self.expiresAt = expiresAt
        self.maxWaitMs = min(max(maxWaitMs, 1_000), CheckInCapture.maxBurstMs)
    }

    static func decode(_ raw: [String: Any]) -> CheckInCaptureSpec {
        let cfg = raw["checkInConfig"] as? [String: Any] ?? [:]
        let slot = cfg["slot"] as? [String: Any] ?? [:]
        let subject = raw["subject_address"] as? [String: Any] ?? [:]
        var spec = CheckInCaptureSpec(
            toolId: raw["toolId"] as? String,
            windowId: raw["window_id"] as? String,
            slotOpensAt: CheckInCapture.date(slot["opens_at"]),
            slotClosesAt: CheckInCapture.date(slot["closes_at"]),
            unannounced: (cfg["unannounced"] as? Bool) ?? false,
            expiresAt: CheckInCapture.date(cfg["expires_at"])
        )
        spec.subjectArea = CheckInCapture.text(subject["area"])
        spec.subjectRegion = CheckInCapture.text(subject["region"])
        spec.operatorName = CheckInCapture.text(raw["operator_name"])
        spec.attestationNonce = CheckInCapture.text(cfg["attestation_nonce"])
        spec.attestationNonceExpiresAt = CheckInCapture.date(cfg["attestation_nonce_expires_at"])
        return spec
    }
}

/// What the server answers a check-in with: `check_in` at the top level of
/// the advance response in a run, or the whole body of
/// `POST /v1/address/windows/:id/check-ins` out of a run.
struct CheckInResult: Equatable {
    let result: String
    let unitDate: String?
    let messageKey: String

    static func decode(_ raw: Any?) -> CheckInResult? {
        guard let r = raw as? [String: Any], let result = r["result"] as? String else { return nil }
        return CheckInResult(
            result: result,
            unitDate: r["unit_date"] as? String,
            messageKey: (r["message_key"] as? String) ?? "check_in.\(result)"
        )
    }

    /// The words for the server's message key. The client never decides
    /// whether the check-in was at the place (SDK-34): it says what the
    /// server said.
    var message: String {
        switch messageKey {
        case "check_in.counted": return "Check-in counted. Thank you."
        case "check_in.recorded": return "Check-in recorded. Thank you."
        case "check_in.already_counted": return "You've already checked in for this day. Thank you."
        case "check_in.pending": return "We've received your check-in and are still checking it."
        case "check_in.face_failed": return "We couldn't confirm it was you. You can try again."
        case "check_in.not_at_place": return "This check-in didn't look like it was at the address. You can try again when you're there."
        case "check_in.no_location": return "We couldn't get your location for this check-in. Turn on location and try again at the address."
        case "check_in.location_too_coarse": return "Your location wasn't precise enough. Turn on precise location and try again."
        case "check_in.outside_region": return "This check-in was outside the area of your address. You can try again when you're there."
        case "check_in.out_of_slot": return "This check-in was outside the check-in time, so it doesn't count for today."
        default: return "We've received your check-in."
        }
    }
}

/// The server's refusals of one check-in or door try (contract: nothing is
/// recorded and the client may try again). They never end the run.
enum CheckInRefusal {
    static let consentRequired = "consent_required"
    static let sessionInvalid = "session_invalid"
    static let sessionUsed = "session_used"
    static let windowEnded = "window_ended"

    /// The notice shown on the step after a refusal in a run, or nil when
    /// the error is not one of these refusals.
    static func notice(for e: FlowError) -> String? {
        switch e.serverCode {
        case consentRequired: return "We couldn't confirm your consent. Please try again."
        case sessionInvalid, sessionUsed: return "That selfie can't be used for this check-in. Please take it again."
        case windowEnded: return "This address check has ended, so the check-in wasn't counted."
        default: return nil
        }
    }

    /// Out of a run (the progress screen): the same refusals, plus the daily
    /// limit on check-in sessions.
    static func outOfRunMessage(for e: FlowError) -> String? {
        if e.serverCode == "rate_limited" { return "You've reached today's limit for check-ins. You can try again tomorrow." }
        return notice(for: e)
    }
}

public enum CheckInCapture {
    /// 8.4: a burst is up to 5 fixes over at most 20 seconds.
    public static let maxBurstMs = 20_000
    /// The contract: a reading captured more than 60 s before the burst
    /// ended is dropped.
    static let maxReadingAgeS: TimeInterval = 60
    /// The contract: a position within 0.0001 degrees of 0,0 is dropped.
    static let nullIslandTolerance = 0.0001
    /// The face init-session purpose for a check-in.
    static let purpose = "check_in"

    /// A non-empty string, trimmed; nil for null, absent or blank.
    @inline(never)
    static func text(_ v: Any?) -> String? {
        guard let s = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    /// The check-in explanation's points, led by whose address this is
    /// when the server said (contract: "Checking in for your address in
    /// <area>, <region>, for <operator>").
    static func explanationBullets(area: String?, region: String?, operatorName: String?) -> [String] {
        (AddressProgressCopy.checkingInFor(area: area, region: region, operatorName: operatorName).map { [$0] } ?? []) + [
            "We take a short location reading while you are at the address.",
            "Then a selfie, to confirm it is you.",
            "We tell you the result straight away.",
        ]
    }

    @inline(never)
    static func date(_ v: Any?) -> Date? {
        guard let s = v as? String else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    /// One reading in the contract's shape. `accuracy_m` is null when the
    /// accuracy is unknown or negative. `mock` is true when iOS says the
    /// reading was simulated, false when iOS says it was not, and absent when
    /// iOS gave no source information (unknown).
    ///
    /// `lat` and `lng` go rounded to 6 decimals and `accuracy_m` to 1
    /// (contract "Attestation"): the server formats the parsed values back
    /// into the attested readings text, which must come out the same.
    static func reading(_ r: LocationReading) -> [String: Any] {
        var out: [String: Any] = [
            "lat": rounded(r.latitude, places: 6),
            "lng": rounded(r.longitude, places: 6),
            "accuracy_m": (r.accuracyM.isFinite && r.accuracyM >= 0) ? rounded(r.accuracyM, places: 1) as Any : NSNull(),
            "captured_at": isoString(r.timestamp),
        ]
        if r.simulated {
            out["mock"] = true
        } else if r.simulationKnown {
            out["mock"] = false
        }
        return out
    }

    /// `value` rounded half away from zero to `places` decimals. A result of
    /// zero is plain 0 (never -0), so it formats as "0.000000" everywhere.
    static func rounded(_ value: Double, places: Int) -> Double {
        let scale = pow(10, Double(places))
        let r = (value * scale).rounded(.toNearestOrAwayFromZero) / scale
        return r == 0 ? 0 : r
    }

    @inline(never)
    static func isoString(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: date)
    }

    /// Whether a reading may be sent at all: finite, in range, not near 0,0,
    /// and not captured more than 60 s before the burst ended. An unknown
    /// accuracy alone never drops a reading.
    static func isSendable(_ r: LocationReading, burstEndedAt: Date) -> Bool {
        guard r.latitude.isFinite, r.longitude.isFinite,
              (-90...90).contains(r.latitude), (-180...180).contains(r.longitude) else { return false }
        if abs(r.latitude) < nullIslandTolerance && abs(r.longitude) < nullIslandTolerance { return false }
        return burstEndedAt.timeIntervalSince(r.timestamp) <= maxReadingAgeS
    }

    /// The contract's burst: `{burst_id, readings}`. With no usable reading
    /// it is `{burst_id, readings: []}`, never omitted. Simulated readings
    /// are kept and marked: the server decides what they mean (SDK-34).
    ///
    /// `endedAt` is when the burst itself ended (the collector's `endedAt`),
    /// never the time of the submit: a selfie or an upload can take longer
    /// than a minute, and the 60-second rule is about the burst.
    static func burst(id: String, readings: [LocationReading], endedAt: Date) -> [String: Any] {
        let kept = readings.filter { isSendable($0, burstEndedAt: endedAt) }
        return [
            "burst_id": id,
            "readings": kept.sorted { $0.timestamp < $1.timestamp }.map(reading),
        ]
    }

    /// The `inputs` of the check-in advance, exactly `{burst, session_id}`.
    /// Nothing about the result: the server decides it.
    static func buildInputs(sessionId: String, burstId: String, readings: [LocationReading], burstEndedAt: Date) -> [String: Any] {
        [
            "session_id": sessionId,
            "burst": burst(id: burstId, readings: readings, endedAt: burstEndedAt),
        ]
    }

    /// A fresh burst id: a UUID v4, as the contract asks.
    static func newBurstId() -> String { UUID().uuidString.lowercased() }

    /// Why a check-in cannot take a location reading at all. A check-in
    /// without one cannot count, so the selfie is not taken: the person is
    /// sent to Settings first.
    enum LocationBlock: Equatable {
        /// Location is refused for this app (or restricted).
        case denied
        /// Location Services are off on the phone: the burst ended before
        /// it ever sampled.
        case off

        var title: String { "Turn on location to check in" }

        var message: String {
            switch self {
            case .denied:
                return "Location is off for this app. A check-in needs a location reading at your address. Turn it on in Settings, then try again."
            case .off:
                return "Location Services are off on this phone. A check-in needs a location reading at your address. Turn them on in Settings, then try again."
            }
        }
    }

    /// Decided once the location prompt, if any, has been answered. A burst
    /// that sampled and simply found nothing yet is not blocked: the server
    /// decides what an empty burst means (SDK-34).
    static func locationBlock(state: LocationCaptureState?, sampled: Bool) -> LocationBlock? {
        switch state {
        case .denied: return .denied
        case .unavailable where !sampled: return .off
        default: return nil
        }
    }
}

#if canImport(CoreLocation)
/// Runs one LocationFixer burst and keeps every reading it held, for a
/// payload that carries readings rather than one reduced fix (the check-in,
/// the door photo). The fixer itself is unchanged. Used on the main queue
/// only, where the fixer reports.
final class LocationBurstCollector {
    /// What the burst holds now. Kept after `cancel`.
    var readings: [LocationReading] { fixer?.heldReadings ?? keptReadings }
    private var keptReadings: [LocationReading] = []
    /// Every reading with a valid position the fixer was handed, in arrival
    /// order, the held ones and the ones the burst passed over alike (at
    /// most `maxLogged`, the newest kept). Kept after `cancel`. The door
    /// photo takes its readings from here by time, not by accuracy.
    private(set) var log: [LocationReading] = []
    static let maxLogged = 120
    private(set) var lastUpdate: LocationFixer.Update?
    /// True once the fixer began sampling: location was allowed and on.
    private(set) var sampled = false
    private(set) var finished = false
    /// When the burst ended, whatever ended it (the budget, the target, a
    /// denial, `settle`'s bound or `cancel`). The contract's 60-second rule
    /// is measured from here, not from the submit.
    private(set) var endedAt: Date?
    private var fixer: LocationFixer?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private let now: () -> Date
    var onUpdate: ((LocationFixer.Update) -> Void)?

    init(fixer: LocationFixer = LocationFixer(), now: @escaping () -> Date = Date.init) {
        self.fixer = fixer
        self.now = now
    }

    func start(timeoutMs: Int, accuracyTargetM: Double?) {
        guard let fixer else { return }
        fixer.onReading = { [weak self] reading in
            // iOS: a negative accuracy means the position itself is invalid.
            guard let self, reading.accuracyM.isFinite, reading.accuracyM >= 0 else { return }
            self.log.append(reading)
            if self.log.count > Self.maxLogged { self.log.removeFirst(self.log.count - Self.maxLogged) }
        }
        fixer.start(timeoutMs: timeoutMs, accuracyTargetM: accuracyTargetM) { [weak self] update in
            guard let self else { return }
            self.lastUpdate = update
            if update.state == .acquiring || update.state == .ready { self.sampled = true }
            self.onUpdate?(update)
            if fixer.hasFinished { self.markFinished() }
        }
    }

    /// Waits for the burst to end, for at most `timeoutNs`, and returns what
    /// it holds. The burst is never allowed to block the submit for longer.
    func settle(timeoutNs: UInt64) async -> [LocationReading] {
        if !finished {
            let timer = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                guard !Task.isCancelled else { return }
                self?.markFinished()
            }
            await withCheckedContinuation { waiters.append($0) }
            timer.cancel()
        }
        return readings
    }

    func cancel() {
        if let fixer { keptReadings = fixer.heldReadings }
        fixer?.cancel()
        fixer = nil
        markFinished()
    }

    private func markFinished() {
        if endedAt == nil { endedAt = now() }
        finished = true
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}
#endif
