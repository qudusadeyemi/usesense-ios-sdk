//
//  DoorScanLimits.swift
//  UseSenseAR
//
//  DR-8 limits, read from the door action's `scan` block (Phase 2b contract
//  section 2). A missing or nonsensical number takes the spec's value.
//

import Foundation

public struct DoorScanLimits: Equatable {
    public var minPathM: Double = 5
    public var maxPathM: Double = 150
    public var minDurationS: Double = 15
    public var maxDurationS: Double = 120
    /// Scans the server will still accept for this claim (0...2).
    public var retriesLeft: Int = 0

    public init() {}

    public init(block: [String: Double]) {
        func value(_ key: String, _ fallback: Double) -> Double {
            guard let v = block[key], v.isFinite, v > 0 else { return fallback }
            return v
        }
        minPathM = value("min_path_m", 5)
        maxPathM = max(value("max_path_m", 150), minPathM)
        minDurationS = value("min_duration_s", 15)
        maxDurationS = max(value("max_duration_s", 120), minDurationS)
        retriesLeft = Int(min(max(block["retries_left"] ?? 0, 0), 2))
    }

    /// The block as the core hands it over (`DoorScanHost.scan`, JSON).
    public init(json: Data) {
        let raw = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] ?? [:]
        self.init(block: raw.compactMapValues { ($0 as? NSNumber)?.doubleValue })
    }

    /// The payload's `retry`: the scans already made for the claim, 0 to 2
    /// (DR-8). The server sends retries_left = min(2, 3 minus scans made),
    /// so 1 means two were made; 2 means none or one, and then the scans
    /// this phone sent for the step (`sentHere`) tell which.
    public func retryIndex(sentHere: Int) -> Int {
        retriesLeft >= 2 ? min(max(sentHere, 0), 1) : min(2, 3 - retriesLeft)
    }

    /// Whether a finished scan of this length and duration may be sent.
    /// Outside the limits it is discarded on the phone (DR-8).
    public func accepts(pathM: Double, durationMs: Int) -> Bool {
        let s = Double(durationMs) / 1000
        return pathM >= minPathM && pathM <= maxPathM && s >= minDurationS && s <= maxDurationS
    }

    /// Whether a scan still running has passed a maximum.
    public func exceeded(pathM: Double, durationMs: Int) -> Bool {
        pathM > maxPathM || Double(durationMs) / 1000 > maxDurationS
    }

    /// Whether the door may be marked yet (both minimums met).
    public func reachedMinimum(pathM: Double, durationMs: Int) -> Bool {
        pathM >= minPathM && Double(durationMs) / 1000 >= minDurationS
    }

    /// The progress bar: the lesser of the two minimums' shares, 0...1.
    public func progress(pathM: Double, durationMs: Int) -> Double {
        min(1, min(pathM / minPathM, Double(durationMs) / 1000 / minDurationS))
    }
}
