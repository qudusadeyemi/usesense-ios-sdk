//
//  DoorScanRecorder.swift
//  UseSenseAR
//
//  What the walking stage records (spec 9.3), free of ARKit so it can be
//  tested: the camera pose at 10 Hz with its tracking state and feature
//  count, GPS fixes at 1 Hz, heading and pressure, the path walked, and the
//  guidance to show.
//
//  The scan starts at keyframe 1: the first frame in normal tracking after
//  Start. Frames before it are not recorded.
//
//  Times: ARFrame.timestamp and CMAltitudeData.timestamp count seconds since
//  the phone booted. They never leave the phone: every `t` is milliseconds
//  from the scan's first frame. Core Location times are wall-clock Dates and
//  are taken relative to `startedAt`, the UTC wall-clock time of that frame.
//

import Foundation

public final class DoorScanRecorder {
    public enum Guidance: Equatable {
        /// Not started: waiting for normal tracking (keyframe 1).
        case starting
        case good
        /// Walking faster than 1.5 m/s.
        case slowDown
        /// Tracking is limited (other than initializing, this runs the
        /// 10 s lost clock too).
        case moveSlowly
        /// Tracking is lost; the progress bar pauses.
        case lost
        /// Lost for 10 seconds: offer restart or photos.
        case lostTooLong
        /// Past a maximum (path or duration): the scan is discarded.
        case overLimit
    }

    public static let poseIntervalMs = 100
    public static let sampleIntervalMs = 1000
    public static let maxPoses = 1500
    public static let maxFixes = 150
    public static let maxSamples = 150
    public static let maxWalkSpeed = 1.5
    public static let lostLimitMs = 10_000

    public let limits: DoorScanLimits
    public private(set) var startBoot: TimeInterval?
    public private(set) var startedAt: Date?
    public private(set) var poses: [DoorScanPose] = []
    public private(set) var gps: [DoorScanFix] = []
    public private(set) var heading: [DoorScanHeading] = []
    public private(set) var pressure: [DoorScanPressure] = []
    public private(set) var pathLengthM: Double = 0
    /// Milliseconds since the first frame, at the latest frame.
    public private(set) var durationMs: Int = 0
    public var planesHorizontal = 0
    public var planesVertical = 0
    public var groundY: Double?
    private var lostSinceMs: Int?

    public init(limits: DoorScanLimits) {
        self.limits = limits
    }

    /// Milliseconds from the first frame for a boot-relative time.
    public func ms(boot: TimeInterval) -> Int? {
        guard let startBoot else { return nil }
        return Int(((boot - startBoot) * 1000).rounded())
    }

    /// Milliseconds from the first frame for a wall-clock time.
    public func ms(date: Date) -> Int? {
        guard let startedAt else { return nil }
        return Int((date.timeIntervalSince(startedAt) * 1000).rounded())
    }

    /// Whether the scan has started (keyframe 1 taken).
    public var started: Bool { startBoot != nil }

    public var reachedMinimum: Bool { limits.reachedMinimum(pathM: pathLengthM, durationMs: durationMs) }
    public var progress: Double { limits.progress(pathM: pathLengthM, durationMs: durationMs) }

    /// One camera frame (`boot`: ARFrame.timestamp). Returns what to show.
    /// `initializing`: limited tracking because ARKit is still starting,
    /// which does not count toward the 10 s lost clock.
    @discardableResult
    public func frame(boot: TimeInterval, wallClock: Date, p: [Double], q: [Double], tracking: DoorScanTracking,
                      initializing: Bool = false, features: Int) -> Guidance {
        if startBoot == nil {
            guard tracking == .normal else { return .starting }
            startBoot = boot
            startedAt = wallClock
        }
        let t = ms(boot: boot) ?? 0
        durationMs = max(durationMs, t)
        let finite = p.count == 3 && q.count == 4 && (p + q).allSatisfy(\.isFinite)
        if finite, poses.count < Self.maxPoses, poses.last.map({ t - $0.t >= Self.poseIntervalMs }) ?? true {
            // The path counts only steps between two poses in normal tracking:
            // the jump when tracking comes back is not walking.
            if tracking == .normal, let last = poses.last, last.tracking == .normal {
                pathLengthM += Self.horizontal(last.p, p)
            }
            poses.append(DoorScanPose(t: t, p: p, q: q, tracking: tracking, features: max(0, features)))
        }
        if tracking == .lost || (tracking == .limited && !initializing) {
            let since = lostSinceMs ?? t
            lostSinceMs = since
            if limits.exceeded(pathM: pathLengthM, durationMs: durationMs) { return .overLimit }
            if t - since >= Self.lostLimitMs { return .lostTooLong }
            return tracking == .lost ? .lost : .moveSlowly
        }
        lostSinceMs = nil
        if limits.exceeded(pathM: pathLengthM, durationMs: durationMs) { return .overLimit }
        if tracking == .limited { return .moveSlowly }
        return speed(at: t) > Self.maxWalkSpeed ? .slowDown : .good
    }

    /// Walking speed over the last second of normal tracking, m/s.
    func speed(at t: Int) -> Double {
        guard let now = poses.last, now.tracking == .normal else { return 0 }
        var distance = 0.0
        var previous = now
        for pose in poses.dropLast().reversed() {
            guard pose.tracking == .normal else { break }
            distance += Self.horizontal(pose.p, previous.p)
            previous = pose
            if now.t - pose.t >= 1000 { break }
        }
        let dt = Double(now.t - previous.t) / 1000
        return dt >= 0.5 ? distance / dt : 0
    }

    static func horizontal(_ a: [Double], _ b: [Double]) -> Double {
        hypot(b[0] - a[0], b[2] - a[2])
    }

    /// A Core Location fix. Mocked fixes are kept but carry no position.
    public func fix(at date: Date, lat: Double, lng: Double, accM: Double, mock: Bool) {
        guard let t = ms(date: date), t >= 0, gps.count < Self.maxFixes,
              gps.last.map({ t - $0.t >= Self.sampleIntervalMs }) ?? true else { return }
        if !mock {
            guard lat.isFinite, lng.isFinite, accM.isFinite, accM >= 0,
                  (-90...90).contains(lat), (-180...180).contains(lng) else { return }
        }
        gps.append(DoorScanFix(t: t, lat: mock ? 0 : lat, lng: mock ? 0 : lng, accM: mock ? 0 : accM, mock: mock))
    }

    /// A compass reading. A negative accuracy means no valid heading.
    public func heading(at date: Date, deg: Double, accDeg: Double) {
        guard let t = ms(date: date), t >= 0, heading.count < Self.maxSamples, deg.isFinite, accDeg.isFinite, accDeg >= 0,
              heading.last.map({ t - $0.t >= Self.sampleIntervalMs }) ?? true else { return }
        heading.append(DoorScanHeading(t: t, deg: deg, accDeg: accDeg))
    }

    /// A barometer reading (`boot`: CMAltitudeData.timestamp), in hPa.
    public func pressure(boot: TimeInterval, hpa: Double) {
        guard let t = ms(boot: boot), t >= 0, pressure.count < Self.maxSamples, hpa.isFinite, hpa > 0,
              pressure.last.map({ t - $0.t >= Self.sampleIntervalMs }) ?? true else { return }
        pressure.append(DoorScanPressure(t: t, hpa: hpa))
    }

    /// The payload for a finished scan.
    public func payload(scanId: String, capability: String, worldAlignment: String, door: DoorScanDoor,
                        depth: DoorScanDepth, keyframes: [DoorScanKeyframe], retry: Int, device: DoorScanDevice) -> DoorScanPayload {
        DoorScanPayload(
            scanId: scanId, capability: capability, startedAt: startedAt ?? Date(timeIntervalSince1970: 0),
            durationMs: durationMs, worldAlignment: worldAlignment, poses: poses, gps: gps, heading: heading,
            pressure: pressure, planesHorizontal: planesHorizontal, planesVertical: planesVertical, groundY: groundY,
            door: door, depth: depth, keyframes: keyframes, pathLengthM: pathLengthM, retry: retry, device: device
        )
    }
}

/// Keyframe 2 sits at the midpoint of the path (contract section 3). The
/// midpoint is only known at the door, so candidates are taken on the way,
/// at every `spacing` metres once walking starts, and the one nearest half
/// the final path is used. At most `maxKept` are held: past that the
/// spacing doubles and every other one is let go.
public struct MidKeyframes<Payload> {
    public private(set) var spacing: Double
    public let maxKept: Int
    public private(set) var kept: [(grid: Int, path: Double, payload: Payload)] = []
    private let base: Double

    public init(spacing: Double = 1, maxKept: Int = 24) {
        self.spacing = spacing
        self.base = spacing
        self.maxKept = maxKept
    }

    /// The grid point the next candidate is due at.
    public var nextAt: Double {
        Double((kept.last?.grid ?? 0) + Int((spacing / base).rounded())) * base
    }

    /// Whether a candidate is due now.
    public func due(path: Double) -> Bool { path >= nextAt }

    /// Takes a candidate at `path` (call when `due`).
    public mutating func add(path: Double, _ payload: Payload) {
        let step = Int((spacing / base).rounded())
        let grid = Int((path / base).rounded(.down)) / step * step
        kept.append((grid, path, payload))
        while kept.count > maxKept {
            spacing *= 2
            let s = Int((spacing / base).rounded())
            kept.removeAll { $0.grid % s != 0 }
        }
    }

    /// The candidate nearest half of `pathLength`.
    public func pick(pathLength: Double) -> Payload? {
        let half = pathLength / 2
        return kept.min { abs($0.path - half) < abs($1.path - half) }?.payload
    }
}
