//
//  CheckInCapture.swift
//  UseSense
//
//  The `check_in` capture kind (check_in_v1, 8.9, 10.7): one location burst
//  taken with the existing LocationFixer, then a selfie through the existing
//  face capture. The client never decides whether the check-in was at the
//  place (SDK-34): it sends the readings as the device reported them,
//  simulated ones marked `mock`, and the server answers.
//
//  The burst shape is the server's `CheckInBurst` (residency/types.ts):
//  `{burst_id, readings: [{lat, lng, accuracy_m, captured_at, mock}]}`. The
//  route that takes it in a foreground run does not exist on the server yet
//  (only the residency engine's `submitCheckIn`), so the step submits
//  through the run's own advance call. See the report for the gap.
//

import Foundation

/// Everything a `check_in` capture step asks for. Every field is optional on
/// the wire and decoding never throws.
public struct CheckInCaptureSpec: Sendable, Equatable {
    public let toolId: String?
    /// Advisory: the burst ends early once a reading is this good.
    public let accuracyTargetM: Double?
    /// The burst's wait budget, held to 1 to 20 seconds (8.4: a burst is at
    /// most 20 seconds).
    public let maxWaitMs: Int

    public init(toolId: String? = nil, accuracyTargetM: Double? = nil, maxWaitMs: Int = CheckInCapture.maxBurstMs) {
        self.toolId = toolId
        self.accuracyTargetM = accuracyTargetM
        self.maxWaitMs = min(max(maxWaitMs, 1_000), CheckInCapture.maxBurstMs)
    }

    static func decode(_ raw: [String: Any]) -> CheckInCaptureSpec {
        CheckInCaptureSpec(
            toolId: raw["toolId"] as? String,
            accuracyTargetM: (raw["locationAccuracyTargetM"] as? NSNumber)?.doubleValue,
            maxWaitMs: (raw["locationMaxWaitMs"] as? NSNumber)?.intValue ?? CheckInCapture.maxBurstMs
        )
    }
}

public enum CheckInCapture {
    /// 8.4: a burst is up to 5 fixes over at most 20 seconds.
    public static let maxBurstMs = 20_000
    /// SDK-13: fixes older than this at capture are discarded on the device.
    static let maxReadingAgeS: TimeInterval = 60

    /// One reading in the server's `BurstReading` shape.
    static func reading(_ r: LocationReading) -> [String: Any] {
        [
            "lat": r.latitude,
            "lng": r.longitude,
            "accuracy_m": r.accuracyM,
            "captured_at": isoString(r.timestamp),
            "mock": r.simulated,
        ]
    }

    static func isoString(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: date)
    }

    /// The burst as the server's `CheckInBurst`. Readings older than 60
    /// seconds, or not usable at all (null island, out of range, invalid
    /// accuracy), are dropped; simulated ones are kept and marked, because
    /// the server, not the client, decides what they mean (SDK-34).
    static func burst(id: String, readings: [LocationReading], now: Date = Date()) -> [String: Any] {
        let kept = readings.filter { r in
            r.accuracyM.isFinite && r.accuracyM >= 0
                && LocationCapture.isUsableFix(latitude: r.latitude, longitude: r.longitude)
                && now.timeIntervalSince(r.timestamp) <= maxReadingAgeS
        }
        return [
            "burst_id": id,
            "readings": kept.sorted { $0.timestamp < $1.timestamp }.map(reading),
        ]
    }

    /// The `inputs` of the check-in advance: the burst and the face session.
    /// Nothing about the result: the server decides it.
    static func buildInputs(sessionId: String, burstId: String, readings: [LocationReading], now: Date = Date()) -> [String: Any] {
        [
            "session_id": sessionId,
            "burst": burst(id: burstId, readings: readings, now: now),
        ]
    }

    /// A fresh burst id (the server holds it to 64 characters).
    static func newBurstId() -> String { UUID().uuidString.lowercased() }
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
    private(set) var lastUpdate: LocationFixer.Update?
    private(set) var finished = false
    private var fixer: LocationFixer?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    var onUpdate: ((LocationFixer.Update) -> Void)?

    init(fixer: LocationFixer = LocationFixer()) {
        self.fixer = fixer
    }

    func start(timeoutMs: Int, accuracyTargetM: Double?) {
        guard let fixer else { return }
        fixer.start(timeoutMs: timeoutMs, accuracyTargetM: accuracyTargetM) { [weak self] update in
            guard let self else { return }
            self.lastUpdate = update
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
        finished = true
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}
#endif
