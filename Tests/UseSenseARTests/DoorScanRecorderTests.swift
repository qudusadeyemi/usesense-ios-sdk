import XCTest
@testable import UseSenseAR

final class DoorScanRecorderTests: XCTestCase {
    let start = Date(timeIntervalSince1970: 1_796_317_924)

    private func walk(_ r: DoorScanRecorder, from: Double, seconds: Double, speed: Double, tracking: DoorScanTracking = .normal, x0: Double = 0) {
        var t = 0.0
        while t <= seconds {
            r.frame(boot: from + t, wallClock: start, p: [x0 + speed * t, 0, 0], q: [0, 0, 0, 1], tracking: tracking, features: 100)
            t += 1.0 / 60
        }
    }

    func testTimesAreMillisecondsFromTheFirstFrameNeverBootClock() {
        let r = DoorScanRecorder(limits: DoorScanLimits())
        r.frame(boot: 86_400.5, wallClock: start, p: [0, 0, 0], q: [0, 0, 0, 1], tracking: .normal, features: 1)
        r.frame(boot: 86_400.75, wallClock: start, p: [0, 0, 0], q: [0, 0, 0, 1], tracking: .normal, features: 1)
        XCTAssertEqual(r.poses.map(\.t), [0, 250])
        r.pressure(boot: 86_401.5, hpa: 1000)
        XCTAssertEqual(r.pressure.first?.t, 1000)
        r.fix(at: start.addingTimeInterval(2), lat: 1, lng: 1, accM: 5, mock: false)
        XCTAssertEqual(r.gps.first?.t, 2000)
        // Before the scan started: dropped.
        r.heading(at: start.addingTimeInterval(-1), deg: 10, accDeg: 5)
        XCTAssertTrue(r.heading.isEmpty)
        XCTAssertEqual(r.startedAt, start)
    }

    func testPosesAtTenHertz() {
        let r = DoorScanRecorder(limits: DoorScanLimits())
        walk(r, from: 10, seconds: 2, speed: 1)
        XCTAssertEqual(r.poses.count, 21)
        XCTAssertTrue(zip(r.poses, r.poses.dropFirst()).allSatisfy { $1.t - $0.t >= 100 })
    }

    func testSamplesAtOneHertzWithCaps() {
        let r = DoorScanRecorder(limits: DoorScanLimits())
        r.frame(boot: 0, wallClock: start, p: [0, 0, 0], q: [0, 0, 0, 1], tracking: .normal, features: 1)
        for i in 0..<400 {
            let at = start.addingTimeInterval(Double(i) * 0.5)
            r.fix(at: at, lat: 1, lng: 1, accM: 5, mock: false)
            r.heading(at: at, deg: 1, accDeg: 5)
            r.pressure(boot: Double(i) * 0.5, hpa: 1000)
        }
        XCTAssertEqual(r.gps.count, 150)
        XCTAssertEqual(r.heading.count, 150)
        XCTAssertEqual(r.pressure.count, 150)
        XCTAssertEqual(r.gps[1].t - r.gps[0].t, 1000)
    }

    func testInvalidReadingsDropped() {
        let r = DoorScanRecorder(limits: DoorScanLimits())
        r.frame(boot: 0, wallClock: start, p: [0, 0, 0], q: [0, 0, 0, 1], tracking: .normal, features: 1)
        r.fix(at: start, lat: 1, lng: 1, accM: -1, mock: false)
        r.heading(at: start, deg: 1, accDeg: -1)
        XCTAssertTrue(r.gps.isEmpty)
        XCTAssertTrue(r.heading.isEmpty)
        // A mocked fix is kept, without its position.
        r.fix(at: start, lat: 9, lng: 9, accM: -1, mock: true)
        XCTAssertEqual(r.gps, [DoorScanFix(t: 0, lat: 0, lng: 0, accM: 0, mock: true)])
    }

    func testPathCountsOnlyNormalTrackingAndHorizontal() {
        let r = DoorScanRecorder(limits: DoorScanLimits())
        r.frame(boot: 0, wallClock: start, p: [0, 0, 0], q: [0, 0, 0, 1], tracking: .normal, features: 1)
        r.frame(boot: 0.1, wallClock: start, p: [3, 5, 4], q: [0, 0, 0, 1], tracking: .normal, features: 1)
        XCTAssertEqual(r.pathLengthM, 5, accuracy: 1e-9)
        r.frame(boot: 0.2, wallClock: start, p: [30, 0, 4], q: [0, 0, 0, 1], tracking: .limited, features: 1)
        r.frame(boot: 0.3, wallClock: start, p: [60, 0, 4], q: [0, 0, 0, 1], tracking: .normal, features: 1)
        XCTAssertEqual(r.pathLengthM, 5, accuracy: 1e-9)
    }

    func testGuidance() {
        let slow = DoorScanRecorder(limits: DoorScanLimits())
        walk(slow, from: 0, seconds: 3, speed: 1.0)
        XCTAssertEqual(slow.frame(boot: 3.02, wallClock: start, p: [3.02, 0, 0], q: [0, 0, 0, 1], tracking: .normal, features: 1), .good)
        let fast = DoorScanRecorder(limits: DoorScanLimits())
        walk(fast, from: 0, seconds: 3, speed: 2.0)
        XCTAssertEqual(fast.frame(boot: 3.1, wallClock: start, p: [6.2, 0, 0], q: [0, 0, 0, 1], tracking: .normal, features: 1), .slowDown)
        XCTAssertEqual(fast.frame(boot: 3.2, wallClock: start, p: [6.2, 0, 0], q: [0, 0, 0, 1], tracking: .limited, features: 1), .moveSlowly)
    }

    func testLostTenSecondsOffersRestart() {
        let r = DoorScanRecorder(limits: DoorScanLimits())
        walk(r, from: 0, seconds: 1, speed: 1)
        XCTAssertEqual(r.frame(boot: 1.5, wallClock: start, p: [1, 0, 0], q: [0, 0, 0, 1], tracking: .lost, features: 0), .lost)
        XCTAssertEqual(r.frame(boot: 11.4, wallClock: start, p: [1, 0, 0], q: [0, 0, 0, 1], tracking: .lost, features: 0), .lost)
        XCTAssertEqual(r.frame(boot: 11.5, wallClock: start, p: [1, 0, 0], q: [0, 0, 0, 1], tracking: .lost, features: 0), .lostTooLong)
        // Tracking back resets the clock.
        r.frame(boot: 11.6, wallClock: start, p: [1, 0, 0], q: [0, 0, 0, 1], tracking: .normal, features: 1)
        XCTAssertEqual(r.frame(boot: 12.0, wallClock: start, p: [1, 0, 0], q: [0, 0, 0, 1], tracking: .lost, features: 0), .lost)
    }

    /// Limited tracking other than initializing counts toward the 10 s.
    func testLimitedTrackingCountsTowardTheLostTimerUnlessInitializing() {
        let r = DoorScanRecorder(limits: DoorScanLimits())
        walk(r, from: 0, seconds: 1, speed: 1)
        XCTAssertEqual(r.frame(boot: 1.5, wallClock: start, p: [1, 0, 0], q: [0, 0, 0, 1], tracking: .limited, features: 0), .moveSlowly)
        XCTAssertEqual(r.frame(boot: 6, wallClock: start, p: [1, 0, 0], q: [0, 0, 0, 1], tracking: .lost, features: 0), .lost)
        XCTAssertEqual(r.frame(boot: 11.5, wallClock: start, p: [1, 0, 0], q: [0, 0, 0, 1], tracking: .limited, features: 0), .lostTooLong)
        let initializing = DoorScanRecorder(limits: DoorScanLimits())
        walk(initializing, from: 0, seconds: 1, speed: 1)
        XCTAssertEqual(initializing.frame(boot: 1.5, wallClock: start, p: [1, 0, 0], q: [0, 0, 0, 1], tracking: .limited, initializing: true, features: 0), .moveSlowly)
        XCTAssertEqual(initializing.frame(boot: 12, wallClock: start, p: [1, 0, 0], q: [0, 0, 0, 1], tracking: .limited, initializing: true, features: 0), .moveSlowly)
    }

    /// The scan starts at keyframe 1: the first frame in normal tracking.
    /// started_at is that frame's wall clock and t 0 is that frame.
    func testScanStartsAtTheFirstNormalFrame() {
        let r = DoorScanRecorder(limits: DoorScanLimits())
        XCTAssertEqual(r.frame(boot: 5, wallClock: start, p: [0, 0, 0], q: [0, 0, 0, 1], tracking: .limited, initializing: true, features: 0), .starting)
        XCTAssertEqual(r.frame(boot: 30, wallClock: start.addingTimeInterval(25), p: [0, 0, 0], q: [0, 0, 0, 1], tracking: .lost, features: 0), .starting)
        XCTAssertFalse(r.started)
        XCTAssertNil(r.startedAt)
        XCTAssertTrue(r.poses.isEmpty)
        let begun = start.addingTimeInterval(26)
        XCTAssertEqual(r.frame(boot: 31, wallClock: begun, p: [0, 0, 0], q: [0, 0, 0, 1], tracking: .normal, features: 9), .good)
        XCTAssertTrue(r.started)
        XCTAssertEqual(r.startedAt, begun)
        XCTAssertEqual(r.poses.map(\.t), [0])
        XCTAssertEqual(r.durationMs, 0)
    }

    func testOverLimitsDiscards() {
        let r = DoorScanRecorder(limits: DoorScanLimits(block: ["max_duration_s": 20]))
        walk(r, from: 0, seconds: 20, speed: 1)
        XCTAssertEqual(r.frame(boot: 20.2, wallClock: start, p: [20.2, 0, 0], q: [0, 0, 0, 1], tracking: .normal, features: 1), .overLimit)
        let far = DoorScanRecorder(limits: DoorScanLimits(block: ["max_path_m": 10]))
        walk(far, from: 0, seconds: 10, speed: 1.2)
        XCTAssertEqual(far.frame(boot: 10.1, wallClock: start, p: [12.2, 0, 0], q: [0, 0, 0, 1], tracking: .normal, features: 1), .overLimit)
    }

    func testMidKeyframeNearestHalfThePath() {
        var mids = MidKeyframes<Int>()
        var path = 0.0
        while path <= 18.4 {
            if mids.due(path: path) { mids.add(path: path, Int(path * 10)) }
            path += 0.05
        }
        XCTAssertEqual(mids.pick(pathLength: 18.4).map { Double($0) / 10 } ?? 0, 9.2, accuracy: 0.6)
    }

    func testMidKeyframesStayBounded() {
        var mids = MidKeyframes<Int>(spacing: 1, maxKept: 8)
        var path = 0.0
        while path <= 150 {
            if mids.due(path: path) { mids.add(path: path, Int(path)) }
            path += 0.1
        }
        XCTAssertLessThanOrEqual(mids.kept.count, 8)
        XCTAssertGreaterThan(mids.spacing, 1)
        XCTAssertEqual(Double(mids.pick(pathLength: 150) ?? 0), 75, accuracy: mids.spacing)
    }
}

final class DoorScanLimitsTests: XCTestCase {
    func testDefaultsAndBlock() {
        let d = DoorScanLimits(block: [:])
        XCTAssertEqual([d.minPathM, d.maxPathM, d.minDurationS, d.maxDurationS], [5, 150, 15, 120])
        XCTAssertEqual(d.retriesLeft, 0)
        let json = try! JSONSerialization.data(withJSONObject: ["min_path_m": 6, "max_path_m": 100, "min_duration_s": 20, "max_duration_s": 90, "retries_left": 2, "attestation_nonce": "an_x"])
        let l = DoorScanLimits(json: json)
        XCTAssertEqual([l.minPathM, l.maxPathM, l.minDurationS, l.maxDurationS], [6, 100, 20, 90])
        XCTAssertEqual(l.retriesLeft, 2)
        XCTAssertEqual(DoorScanLimits(json: Data()).retriesLeft, 0)
        XCTAssertEqual(DoorScanLimits(block: ["retries_left": 9]).retriesLeft, 2)
    }

    func testAcceptsOnlyInsideTheLimits() {
        let l = DoorScanLimits()
        XCTAssertTrue(l.accepts(pathM: 5, durationMs: 15_000))
        XCTAssertTrue(l.accepts(pathM: 150, durationMs: 120_000))
        XCTAssertFalse(l.accepts(pathM: 4.99, durationMs: 30_000))
        XCTAssertFalse(l.accepts(pathM: 20, durationMs: 14_999))
        XCTAssertFalse(l.accepts(pathM: 150.1, durationMs: 30_000))
        XCTAssertFalse(l.accepts(pathM: 20, durationMs: 120_001))
        XCTAssertFalse(l.reachedMinimum(pathM: 5, durationMs: 10_000))
        XCTAssertEqual(l.progress(pathM: 2.5, durationMs: 15_000), 0.5)
    }

    /// retries_left = min(2, 3 minus scans made): 1 means two were made.
    func testRetryIndex() {
        XCTAssertEqual(DoorScanLimits(block: ["retries_left": 2]).retryIndex(sentHere: 0), 0)
        XCTAssertEqual(DoorScanLimits(block: ["retries_left": 2]).retryIndex(sentHere: 1), 1)
        XCTAssertEqual(DoorScanLimits(block: ["retries_left": 1]).retryIndex(sentHere: 0), 2)
        XCTAssertEqual(DoorScanLimits(block: ["retries_left": 1]).retryIndex(sentHere: 5), 2)
    }
}
