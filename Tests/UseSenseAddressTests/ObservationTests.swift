//
//  ObservationTests.swift
//  UseSenseTests
//
//  Human at Address Phase 2 on iOS: haa-phase2-contract.md sections 1 to 10
//  and spec 8.4 to 8.8, 8.10 to 8.12, driven with fakes for
//  CLLocationManager, BGTaskScheduler, CMMotionActivityManager, the
//  connected Wi-Fi network, the notification centre and URLSession.
//

import XCTest
import Compression
import CoreLocation
import UserNotifications
import CryptoKit
@_spi(UseSenseAddress) @testable import UseSenseSDK
@_spi(UseSenseAR) @testable import UseSenseAddress

// MARK: - Fakes

final class FakeObsLocationManager: ObservationLocationManaging {
    weak var delegate: CLLocationManagerDelegate?
    var authorization: LocationAuthorization = .always
    var isPrecise = true
    var servicesEnabled = true
    var regionMonitoringAvailable = true
    var regions: [String: (lat: Double, lng: Double, radius: Double)] = [:]
    var visits = false
    var significantChange = false
    var locationRequests = 0
    var regionIdentifiers: Set<String> { Set(regions.keys) }
    func requestWhenInUseAuthorization() {}
    func requestAlwaysAuthorization() {}
    func startMonitoringRegion(id: String, lat: Double, lng: Double, radiusM: Double) { regions[id] = (lat, lng, radiusM) }
    func stopMonitoringRegion(id: String) { regions[id] = nil }
    func startMonitoringVisits() { visits = true }
    func stopMonitoringVisits() { visits = false }
    func startMonitoringSignificantLocationChanges() { significantChange = true }
    func stopMonitoringSignificantLocationChanges() { significantChange = false }
    func requestLocation() { locationRequests += 1 }
}

final class FakeObsScheduler: ObservationTaskScheduling {
    var handlers: [String: (ObservationBackgroundTask) -> Void] = [:]
    var pending: [String: Date?] = [:]
    func register(_ id: String, handler: @escaping (ObservationBackgroundTask) -> Void) -> Bool { handlers[id] = handler; return true }
    func submit(_ id: String, earliest: Date?, requiresNetwork: Bool) -> Bool { pending[id] = earliest; return true }
    func cancel(_ id: String) { pending[id] = nil }
}

final class FakeObsTask: ObservationBackgroundTask {
    var expirationHandler: (() -> Void)?
    var completed: Bool?
    func setTaskCompleted(success: Bool) { completed = success }
}

final class FakeObsMotion: ObservationMotion {
    var isAvailable = true
    var authorization: PermissionState = .granted
    var samplesToReturn: [ActivitySample] = []
    private let lock = NSLock()
    private var _queries = 0
    var queries: Int { lock.withLock { _queries } }
    func requestAccess() async {}
    func samples(from: Date, to: Date) async -> [ActivitySample] { lock.withLock { _queries += 1 }; return samplesToReturn }
}

final class FakeObsWifi: ObservationWifiReading {
    var bssid: String?
    func connectedBSSID() async -> String? { bssid }
}

final class FakeObsDevice: ObservationDevice {
    var powerValue = ObservationPower(batteryPct: 80, charging: false, lowPowerMode: false, backgroundRefresh: "available")
    var notificationState: PermissionState = .granted
    var isActive = false
    var begun = 0
    var ended = 0
    func power() -> ObservationPower { powerValue }
    func notifications() async -> PermissionState { notificationState }
    func requestNotifications() async { notificationState = .granted }
    func beginBackgroundWork() -> UIBackgroundTaskIdentifier { begun += 1; return UIBackgroundTaskIdentifier(rawValue: begun) }
    func endBackgroundWork(_ id: UIBackgroundTaskIdentifier) { ended += 1 }
}

/// Its async methods run on the global executor while `removePending`
/// runs on the main actor: `requests` is behind a lock (unguarded, the
/// dictionary raced and crashed the runtime tests now and then).
final class FakeObsCenter: AddressNotificationCenter {
    private let lock = NSLock()
    private var _requests: [String: UNNotificationRequest] = [:]
    var status: UNAuthorizationStatus = .authorized
    var requests: [String: UNNotificationRequest] {
        get { lock.withLock { _requests } }
        set { lock.withLock { _requests = newValue } }
    }
    func authorization() async -> UNAuthorizationStatus { status }
    func requestAuthorization() async -> Bool { true }
    func pendingIdentifiers() async -> [String] { lock.withLock { Array(_requests.keys) } }
    func add(_ request: UNNotificationRequest) async throws { lock.withLock { _requests[request.identifier] = request } }
    func removePending(_ identifiers: [String]) { lock.withLock { identifiers.forEach { _requests[$0] = nil } } }
}

final class FakeAttestService: AppAttestService {
    private let lock = NSLock()
    private var _assertionHashes: [Data] = []
    private var _attestHashes: [Data] = []
    var isSupported = true
    var assertionHashes: [Data] {
        get { lock.withLock { _assertionHashes } }
        set { lock.withLock { _assertionHashes = newValue } }
    }
    var attestHashes: [Data] {
        get { lock.withLock { _attestHashes } }
        set { lock.withLock { _attestHashes = newValue } }
    }
    func generateKey() async throws -> String { "a2V5LWlkLTAwMDE=" }
    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data {
        lock.withLock { _attestHashes.append(clientDataHash) }
        return Data("attestation".utf8)
    }
    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data {
        lock.withLock { _assertionHashes.append(clientDataHash) }
        return Data("assertion".utf8)
    }
}

/// URLSession in a box: records every request, answers from a script.
/// The runtime's sends run on the global executor, several at once (the
/// fetcher is not isolated), while the test reads and clears what was
/// sent on the main actor. Every access goes through `lock`: unguarded,
/// the arrays raced and corrupted memory, which crashed
/// test_adopt_replacesTheOlderCheck_andTellsTheServer now and then
/// ("freed pointer was not the last allocation").
final class FakeObsHTTP: @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [URLRequest] = []
    private var _answers: [(Int, [String: Any])] = []
    private var _fallback: (Int, [String: Any]) = (200, ["ack": NSNull(), "command": "continue", "health": "working", "route": "passive"])

    var requests: [URLRequest] {
        get { lock.withLock { _requests } }
        set { lock.withLock { _requests = newValue } }
    }
    var answers: [(Int, [String: Any])] {
        get { lock.withLock { _answers } }
        set { lock.withLock { _answers = newValue } }
    }
    var fallback: (Int, [String: Any]) {
        get { lock.withLock { _fallback } }
        set { lock.withLock { _fallback = newValue } }
    }

    /// Records the request and takes the next answer in one step.
    private func take(_ request: URLRequest) -> (Int, [String: Any]) {
        lock.withLock {
            _requests.append(request)
            return _answers.isEmpty ? _fallback : _answers.removeFirst()
        }
    }

    lazy var client = ObservationClient { request in
        let (status, body) = self.take(request)
        var answer = body
        if status == 200, request.url?.path.hasSuffix("/batches") == true, answer["ack"] == nil || answer["ack"] is NSNull,
           let batchId = request.value(forHTTPHeaderField: "Idempotency-Key") {
            answer["ack"] = batchId
        }
        let data = try JSONSerialization.data(withJSONObject: answer)
        return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    var batches: [URLRequest] { requests.filter { $0.url?.path == "/v1/address/ingest/batches" } }
    var heartbeats: [URLRequest] { requests.filter { $0.url?.path == "/v1/address/ingest/heartbeats" } }
}

enum ObsTestSupport {
    static func gunzip(_ data: Data) -> Data? {
        guard data.count > 18, data[0] == 0x1f, data[1] == 0x8b else { return nil }
        let deflated = data.subdata(in: 10..<(data.count - 8))
        let size = data.suffix(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        var out = Data(count: Int(UInt32(littleEndian: size)) + 16)
        let n = out.withUnsafeMutableBytes { dst in
            deflated.withUnsafeBytes { src in
                compression_decode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, dst.count,
                                          src.bindMemory(to: UInt8.self).baseAddress!, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        return n > 0 ? out.prefix(n) : nil
    }

    static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    static func json(_ data: Data?) -> [String: Any] {
        (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
    }

    static func tempQueue(now: @escaping () -> Date = Date.init) -> ObservationQueue {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("obs-\(UUID().uuidString)").appendingPathComponent("queue.sqlite")
        return ObservationQueue(url: url, sealer: ObservationSealer(keyStorage: InMemoryAddressSecretStorage()), now: now)!
    }

    static func fix(_ lat: Double = 6.601234, _ lng: Double = 3.351511, acc: Double = 12.5, at: Date, simulated: Bool = false) -> ObservationFix {
        ObservationFix(lat: lat, lng: lng, accuracyM: acc, capturedAt: at, simulated: simulated, altitudeM: 41.2, speedMps: 0)
    }
}

// MARK: - Wire shapes (contract sections 1 to 7)

final class ObservationWireTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private let utc: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "UTC")!; return c }()
    private func at(_ s: String) -> Date { CheckInCapture.date(s)! }

    /// Contract section 4's worked example, pinned. The server pins the same
    /// two values. The example's BSSID is itself locally administered (0xAA
    /// has the 0x02 bit set), so a phone never sends it: the hash is pinned
    /// on the message, and the BSSID rule on its own.
    func test_radioHash_workedExamplePinned() {
        XCTAssertEqual(RadioHash.h("wifi|aa:bb:cc:dd:ee:ff", pepper: "sense-pepper-v1"), "b5b889873f779a283fe1f421246b5d45")
        XCTAssertEqual(RadioHash.cell(rat: "lte", mcc: 621, mnc: 30, area: 12345, cid: 67890123, pepper: "sense-pepper-v1"),
                       "26cf73e4c1a5d3ae53cfddf4bd75c470")
        XCTAssertEqual(RadioHash.normalisedBSSID("0:1A:2B:3C:4D:5E"), "00:1a:2b:3c:4d:5e", "lowercase, colon separated, two digits")
        XCTAssertEqual(RadioHash.wifi(bssid: "00:1A:2B:3C:4D:5E", pepper: "sense-pepper-v1"), RadioHash.h("wifi|00:1a:2b:3c:4d:5e", pepper: "sense-pepper-v1"))
        XCTAssertNil(RadioHash.wifi(bssid: "AA:BB:CC:DD:EE:FF", pepper: "p"), "locally administered: skipped")
        XCTAssertNil(RadioHash.wifi(bssid: "02:00:00:00:00:00", pepper: "p"), "randomised: skipped")
        XCTAssertNil(RadioHash.wifi(bssid: "not-a-bssid", pepper: "p"))
    }

    /// SDK-21: every state, precision included; while-in-use and approximate
    /// both count as not working.
    func test_permissionMapping_approximateCountsAsNotWorking() {
        XCTAssertTrue(PermissionMapping.location(.notDetermined) == (.notAsked, .notAsked))
        XCTAssertTrue(PermissionMapping.location(.whenInUse) == (.granted, .whileInUse))
        XCTAssertTrue(PermissionMapping.location(.always) == (.granted, .granted))
        XCTAssertTrue(PermissionMapping.location(.denied) == (.denied, .denied))
        XCTAssertTrue(PermissionMapping.location(.restricted) == (.restricted, .restricted))
        XCTAssertEqual(PermissionMapping.motion(rawStatus: 3, available: true), .granted)
        XCTAssertEqual(PermissionMapping.motion(rawStatus: 3, available: false), .unavailable)
        XCTAssertEqual(PermissionMapping.notifications(rawStatus: 0), .notAsked)
        XCTAssertEqual(PermissionMapping.notifications(rawStatus: 3), .granted)
        let working = ObservationPermissions(location: .granted, precise: true, backgroundLocation: .granted, activity: .granted, notifications: .granted)
        XCTAssertTrue(working.isWorking)
        XCTAssertNil(working.notWorkingReason)
        var approximate = working
        approximate.precise = false
        XCTAssertFalse(approximate.isWorking, "approximate precision counts as not working")
        XCTAssertEqual(approximate.json["precision"] as? String, "approximate")
        XCTAssertNotNil(approximate.notWorkingReason)
        var inUse = working
        inUse.backgroundLocation = .whileInUse
        XCTAssertFalse(inUse.isWorking)
        XCTAssertEqual(inUse.json["background_location"] as? String, "while_in_use")
    }

    /// Contract section 4: a mocked reading carries no position; a fix older
    /// than 60 s at capture is discarded (SDK-13).
    func test_reading_mockWithoutPosition_and60sRule() throws {
        let now = at("2026-12-02T22:00:00Z")
        let mock = try XCTUnwrap(ObservationWire.reading(ObsTestSupport.fix(at: now.addingTimeInterval(-5), simulated: true), capturedAt: now))
        XCTAssertNil(mock["lat"])
        XCTAssertNil(mock["lng"])
        XCTAssertTrue(mock["accuracy_m"] is NSNull)
        XCTAssertEqual(mock["mock"] as? Bool, true)
        XCTAssertEqual(Set(mock.keys), ["captured_at", "accuracy_m", "mock"])
        XCTAssertNil(ObservationWire.reading(ObsTestSupport.fix(at: now.addingTimeInterval(-61)), capturedAt: now), "older than 60 s: discarded")
        XCTAssertNotNil(ObservationWire.reading(ObsTestSupport.fix(at: now.addingTimeInterval(-60)), capturedAt: now))
        XCTAssertNil(ObservationWire.reading(ObsTestSupport.fix(acc: -1, at: now), capturedAt: now), "an invalid position is dropped")
        let real = try XCTUnwrap(ObservationWire.reading(ObsTestSupport.fix(6.6012345, 3.3515114, acc: 12.46, at: now), capturedAt: now))
        XCTAssertEqual(real["lat"] as? Double, 6.601235)
        XCTAssertEqual(real["accuracy_m"] as? Double, 12.5)
        XCTAssertEqual(real["mock"] as? Bool, false)
        XCTAssertEqual(real["provider"] as? String, "core_location")
        XCTAssertEqual(real["captured_at"] as? String, "2026-12-02T22:00:00.000Z")
    }

    /// SDK-15: a CLVisit goes into the burst's `visit` field; a burst with
    /// nothing left is dropped, one with only a visit is kept.
    func test_visitIntoBurst_andEmptyBurstDropped() throws {
        let now = at("2026-12-02T22:00:00Z")
        let visit = ObservationVisit(arrival: at("2026-12-02T19:00:00Z"), departure: .distantFuture, lat: 6.6, lng: 3.35, accuracyM: 50)
        let b = try XCTUnwrap(ObservationWire.burst(trigger: "visit", fixes: [], visit: visit, capturedAt: now))
        let v = try XCTUnwrap(b["visit"] as? [String: Any])
        XCTAssertEqual(v["arrival"] as? String, "2026-12-02T19:00:00.000Z")
        XCTAssertTrue(v["departure"] is NSNull, "CLVisit's distant future means not departed yet")
        XCTAssertEqual(v["accuracy_m"] as? Double, 50)
        XCTAssertEqual(b["trigger"] as? String, "visit")
        XCTAssertNil(ObservationWire.burst(trigger: "periodic", fixes: [ObsTestSupport.fix(at: now.addingTimeInterval(-300))], capturedAt: now),
                     "no reading left, no visit, radio or activity: dropped")
        let many = (0..<8).map { ObsTestSupport.fix(at: now.addingTimeInterval(Double(-$0))) }
        XCTAssertEqual(ObservationWire.readingCount(ObservationWire.burst(trigger: "periodic", fixes: many, capturedAt: now)!), 5, "up to 5 per burst")
    }

    /// SDK-19: region and visit events at any hour inside the collection
    /// period; significant changes and periodic wakes only in the daily
    /// period plus the margin.
    func test_collectionGating() {
        func window() -> ObservationWindow {
            let w = ObservationWindow(windowId: "w1", route: "passive")
            w.collectFrom = at("2026-12-01T12:00:00Z")
            w.collectUntil = at("2026-12-05T12:00:00Z")
            w.dailyPeriod = DailyPeriod(start: "21:00", end: "06:00")
            w.periodMarginMinutes = 60
            return w
        }
        let w = window()
        XCTAssertFalse(w.allows(trigger: "significant_change", at: at("2026-12-02T14:00:00Z"), calendar: utc))
        XCTAssertTrue(w.allows(trigger: "significant_change", at: at("2026-12-02T20:15:00Z"), calendar: utc), "an hour before")
        XCTAssertTrue(w.allows(trigger: "periodic", at: at("2026-12-03T03:00:00Z"), calendar: utc))
        XCTAssertTrue(w.allows(trigger: "periodic", at: at("2026-12-03T06:59:00Z"), calendar: utc), "an hour after")
        XCTAssertFalse(w.allows(trigger: "periodic", at: at("2026-12-03T07:01:00Z"), calendar: utc))
        XCTAssertTrue(w.allows(trigger: "geofence_enter", at: at("2026-12-02T14:00:00Z"), calendar: utc), "arrival at any hour")
        XCTAssertTrue(w.allows(trigger: "visit", at: at("2026-12-02T14:00:00Z"), calendar: utc))
        XCTAssertFalse(w.allows(trigger: "geofence_enter", at: at("2026-12-01T11:00:00Z"), calendar: utc), "before collect_from")
        // Bug 6: the 24-hour grace past collect_until; the readings are held, not sent.
        XCTAssertTrue(w.allows(trigger: "geofence_enter", at: at("2026-12-05T12:00:00Z"), calendar: utc), "in the grace")
        XCTAssertTrue(w.isInGrace(at("2026-12-05T12:00:00Z")))
        XCTAssertFalse(w.isPastCollection(at("2026-12-06T11:59:00Z")))
        XCTAssertFalse(w.allows(trigger: "geofence_enter", at: at("2026-12-06T12:00:00Z"), calendar: utc), "from collect_until plus 24 hours")
        XCTAssertTrue(w.isPastCollection(at("2026-12-06T12:00:00Z")))
        let stopped = window()
        stopped.stopped = true
        XCTAssertFalse(stopped.allows(trigger: "geofence_enter", at: at("2026-12-02T22:00:00Z"), calendar: utc))
        let checkIn = window()
        checkIn.route = "check_in"
        XCTAssertFalse(checkIn.allows(trigger: "geofence_enter", at: at("2026-12-02T22:00:00Z"), calendar: utc))
    }

    /// Section 7: every field present is applied; stop, then route.
    func test_envelope_everyCommand() throws {
        func window() -> ObservationWindow {
            let w = ObservationWindow(windowId: "w1", route: "passive")
            w.geofence = ObservationGeofence(lat: 6.6, lng: 3.35, radiusM: 150, outerRadiusM: 500)
            return w
        }
        var w = window()
        let retune = try XCTUnwrap(ObservationEnvelope.decode([
            "ack": "b1", "command": "continue", "health": "degraded", "route": "passive",
            "retune": ["cadence": ["still_seconds": 1200], "geofence": ["centre": ["lat": 6.61, "lng": 3.36], "radius_m": 150],
                       "collect_until": "2026-12-09T12:00:00Z", "daily_period": ["start": "20:00", "end": "07:00"], "radio": ["wifi": true]],
            "prompts": [["notification_id": "n1", "template": "T", "title": "Hi", "body": "Body", "actions": [], "expires_at": "2026-12-09T12:00:00Z", "time_zone": "Africa/Lagos"]],
        ]))
        let r1 = retune.apply(to: &w)
        XCTAssertFalse(r1.stop)
        XCTAssertTrue(r1.regionChanged)
        XCTAssertEqual(w.geofence?.lat, 6.61)
        XCTAssertEqual(w.stillSeconds, 1200)
        XCTAssertEqual(w.collectUntil, at("2026-12-09T12:00:00Z"))
        XCTAssertEqual(w.dailyPeriod, DailyPeriod(start: "20:00", end: "07:00"))
        XCTAssertTrue(w.radioWifi)
        XCTAssertEqual(w.health, "degraded")
        XCTAssertEqual(retune.prompts.map(\.notificationId), ["n1"])

        let stop = try XCTUnwrap(ObservationEnvelope.decode(["ack": NSNull(), "command": "stop", "stop_reason": "customer", "health": "working", "route": "passive"]))
        var s = window()
        XCTAssertTrue(stop.apply(to: &s).stop)
        XCTAssertEqual(s.stopReason, "customer")

        let route = try XCTUnwrap(ObservationEnvelope.decode(["ack": "b2", "command": "continue", "health": "working", "route": "check_in"]))
        var c = window()
        XCTAssertTrue(route.apply(to: &c).stop, "route check_in stops background collection")
        XCTAssertEqual(c.route, "check_in")
        XCTAssertFalse(c.isCollecting)

        let prompt = try XCTUnwrap(ObservationEnvelope.decode(["command": "prompt", "prompts": [["notification_id": "n2", "title": "t", "body": "b"]], "route": "passive"]))
        var p = window()
        XCTAssertFalse(prompt.apply(to: &p).stop)
        XCTAssertEqual(prompt.prompts.count, 1)
    }

    /// Contract section 6: B and SHA-256(B) over the uncompressed body, and
    /// the body as sent is the gzip of exactly those bytes.
    func test_batchBody_gzip_andSignedText() throws {
        let body = try ObservationBatch.body(batchId: "11111111-2222-4333-8444-555555555555", windowId: "w1", seq: 41, pepperVersion: 1,
                                             bursts: [["burst_id": "b", "trigger": "periodic", "readings": []]], dropped: 3,
                                             droppedSince: at("2026-12-02T00:00:00Z"), heartbeat: ["at": "x"])
        let o = ObsTestSupport.json(body)
        XCTAssertEqual(o["seq"] as? Int, 41)
        XCTAssertEqual((o["sdk"] as? [String: Any])?["platform"] as? String, "ios")
        XCTAssertEqual((o["sdk"] as? [String: Any])?["module"] as? String, "address-1")
        XCTAssertEqual((o["dropped"] as? [String: Any])?["readings"] as? Int, 3)
        XCTAssertEqual(o["pepper_version"] as? Int, 1)
        let text = ObservationBatch.signedText(batchId: "11111111-2222-4333-8444-555555555555", windowId: "w1", seq: 41, body: body)
        XCTAssertEqual(text, "usesense-batch-v1|11111111-2222-4333-8444-555555555555|w1|41|" + ObsTestSupport.hex(Data(SHA256.hash(data: body))))
        XCTAssertEqual(ObservationBatch.clientDataHash(batchId: "11111111-2222-4333-8444-555555555555", windowId: "w1", seq: 41, body: body),
                       Data(SHA256.hash(data: Data(text.utf8))))
        let gz = try XCTUnwrap(Gzip.frame(body))
        XCTAssertEqual(ObsTestSupport.gunzip(gz), body, "the server hashes the gunzipped bytes: the same bytes")
        XCTAssertNotNil(Gzip.frame(Data("x".utf8)), "always gzip, even when it grows")
        let header = try XCTUnwrap(ObservationBatch.attestationHeader(keyId: "k", assertion: Data("a".utf8)))
        let decoded = ObsTestSupport.json(Data(base64Encoded: header))
        XCTAssertEqual(decoded["kind"] as? String, "app_attest")
        XCTAssertEqual(decoded["key_id"] as? String, "k")
        XCTAssertEqual(decoded["assertion"] as? String, Data("a".utf8).base64EncodedString())
    }

    /// The window survives a relaunch exactly (stored as a plain JSON object).
    func test_windowStorage_roundTrips() {
        let w = ObservationWindow(windowId: "w1", profile: "shop", route: "passive")
        w.collectFrom = at("2026-12-01T00:00:00Z"); w.collectUntil = at("2026-12-08T00:00:00Z"); w.lastUploadAt = at("2026-12-02T00:00:00Z")
        w.dailyPeriod = DailyPeriod(start: "21:00", end: "06:00"); w.geofence = ObservationGeofence(lat: 6.6, lng: 3.35, radiusM: 150, outerRadiusM: nil)
        w.pepper = "p"; w.radioWifi = true; w.activityConsented = true; w.haltedToken = "obs_x"; w.batchReadingLimit = 7; w.failures = 2
        w.haltedAt = Date(timeIntervalSince1970: 1_800_000_000); w.refusals = 3
        let store = ObservationStateStore(storage: InMemoryAddressSecretStorage())
        store.save(ObservationState(windows: [w], monitoring: ObservationMonitoring(region: true, visit: true, significantChange: false)))
        let loaded = store.load()
        XCTAssertEqual(loaded.monitoring, ObservationMonitoring(region: true, visit: true, significantChange: false))
        XCTAssertEqual(loaded.windows.count, 1)
        XCTAssertEqual(loaded.windows.first.map { NSDictionary(dictionary: $0.stored) }, NSDictionary(dictionary: w.stored))
    }

    func test_backoff_1MinuteTo1Hour() {
        XCTAssertEqual(ObservationBackoff.delay(failures: 1), 60)
        XCTAssertEqual(ObservationBackoff.delay(failures: 2), 120)
        XCTAssertEqual(ObservationBackoff.delay(failures: 6), 1920)
        XCTAssertEqual(ObservationBackoff.delay(failures: 7), 3600)
        XCTAssertEqual(ObservationBackoff.delay(failures: 40), 3600)
    }

    /// Contract section 1: the canonical shape `{kind: "capture", capture:
    /// "observation", fallback}`; the older `{kind: "observation"}` still decodes.
    func test_observationAction_decodes() throws {
        let config: [String: Any] = [
            "profile": "home", "routes": ["passive", "check_in"], "background_ready": true,
            "consent_texts": ["background_location": ["text_version": "address.background_location.v1", "screen_id": "address.setup.background_location"]],
            "unannounced_check_in": ["slot_hours": 3],
        ]
        let raw: [String: Any] = [
            "kind": "capture", "capture": "observation", "toolId": "residency_digital", "step_id": "s1", "window_id": "w1",
            "observationConfig": config,
            "fallback": ["kind": "capture", "capture": "check_in", "toolId": "residency_digital", "window_id": "w1"],
        ]
        guard let spec = try PendingAction.decode(raw).observationSpec else { return XCTFail("not observation") }
        XCTAssertEqual(spec.windowId, "w1")
        XCTAssertTrue(spec.allowsPassive)
        XCTAssertEqual(spec.backgroundConsent.textVersion, "address.background_location.v1", "the server's text version, never our own")
        XCTAssertEqual(spec.backgroundConsent.screenId, "address.setup.background_location")
        XCTAssertEqual(spec.activityConsent, ObservationActionSpec.defaultActivityConsent)
        XCTAssertEqual(spec.unannouncedSlotHours, 3)
        XCTAssertEqual(spec.checkIn?.windowId, "w1", "the nested Phase 1 check_in fallback")
        guard let bare = try PendingAction.decode(["kind": "capture", "capture": "observation", "toolId": "residency_digital"]).observationSpec else {
            return XCTFail("capture shape without config")
        }
        XCTAssertFalse(bare.allowsPassive, "background_ready absent: check-ins only")
        guard let older = try PendingAction.decode(["kind": "observation", "window_id": "w2", "observationConfig": config]).observationSpec else {
            return XCTFail("the older kind still decodes")
        }
        XCTAssertEqual(older.windowId, "w2")
    }

    /// SDK-5: observation is announced only when it can work here.
    func test_capabilities_announcedOnlyWhenObservationCanWork() {
        var host = AddressCapability.Host(hasLocationPurposeString: true, hasCameraPurposeString: true, hasFrontCamera: true, hasRearCamera: true)
        XCTAssertFalse(AddressCapability.declared(host: host).contains("residency_observation_v1"))
        host.canObserve = true
        XCTAssertEqual(AddressCapability.declared(host: host).filter { $0.hasSuffix("_v1") && ["residency_observation_v1", "visit_v1", "activity_v1", "radio_wifi_v1"].contains($0) },
                       ["residency_observation_v1", "visit_v1"])
        host.hasMotion = true
        host.wifiEntitled = true
        let caps = AddressCapability.declared(host: host)
        XCTAssertTrue(caps.contains("activity_v1"))
        XCTAssertTrue(caps.contains("radio_wifi_v1"))
        XCTAssertFalse(caps.contains("radio_cell_v1"), "iOS reads no cells")
        XCTAssertFalse(caps.contains("pressure_v1"), "pressure is foreground only")
    }

    func test_activity_attachedAtUploadTime() {
        let samples = [ActivitySample(start: at("2026-12-02T20:00:00Z"), type: "walking", confidence: 60),
                       ActivitySample(start: at("2026-12-02T21:00:00Z"), type: "still", confidence: 90)]
        let bursts: [[String: Any]] = [["burst_id": "a", "readings": [["captured_at": "2026-12-02T21:30:00.000Z"]]],
                                       ["burst_id": "b", "readings": [["captured_at": "2026-12-02T19:30:00.000Z"]]]]
        let out = ActivityMapping.attach(samples, to: bursts)
        XCTAssertEqual((out[0]["activity"] as? [String: Any])?["type"] as? String, "still")
        XCTAssertNil(out[1]["activity"], "nothing known before the first sample")
        XCTAssertEqual(ActivityMapping.type(automotive: true, cycling: false, running: false, walking: true, stationary: false), "in_vehicle")
        XCTAssertEqual(ActivityMapping.type(automotive: false, cycling: false, running: false, walking: false, stationary: true), "still")
    }
}

// MARK: - The queue (section 10)

final class ObservationQueueTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private func burst(_ n: Int, at: Date) -> [String: Any] {
        ["burst_id": UUID().uuidString.lowercased(), "trigger": "periodic",
         "readings": (0..<n).map { _ in ["lat": 6.601234, "lng": 3.351511, "accuracy_m": 10.0, "captured_at": CheckInCapture.isoString(at), "mock": false] }]
    }

    private func build(_ w: String) -> (String, Int, [[String: Any]], Int, Date?) throws -> Data {
        { id, seq, bursts, dropped, since in
            try ObservationBatch.body(batchId: id, windowId: w, seq: seq, pepperVersion: 1, bursts: bursts, dropped: dropped, droppedSince: since, heartbeat: [:])
        }
    }

    /// SDK-27: 5,000 readings, the oldest dropped first and counted.
    func test_readingCap_dropsOldestAndCounts() {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let q = ObsTestSupport.tempQueue(now: { now })
        for i in 0..<1001 {
            q.add(burst: burst(5, at: now.addingTimeInterval(Double(i))), windowId: "w1")
        }
        XCTAssertEqual(q.depth(windowId: "w1"), 5000)
        XCTAssertEqual(q.dropped(windowId: "w1").readings, 5, "one burst (5 readings) over the cap")
        let first = q.pendingBursts(windowId: "w1").first.map { ObservationWire.burstTime($0.burst) }
        XCTAssertEqual(first ?? nil, now.addingTimeInterval(1), "the oldest went")
        now = now.addingTimeInterval(8 * 24 * 3600)
        q.add(burst: burst(1, at: now), windowId: "w1")
        XCTAssertEqual(q.depth(windowId: "w1"), 1, "older than 7 days: dropped")
        XCTAssertEqual(q.dropped(windowId: "w1").readings, 5005)
    }

    /// Batches: seq from 1, +1 per new batch; a frozen batch is retried with
    /// the same id and bytes; ack deletes; 400 discards and counts.
    func test_batches_seqRetryAckAndDiscard() throws {
        let now = Date()
        let q = ObsTestSupport.tempQueue(now: { now })
        q.add(burst: burst(3, at: now), windowId: "w1")
        let b1 = try XCTUnwrap(q.freezeBatch(windowId: "w1", maxReadings: 200, build: build("w1"), fits: { _ in true }))
        XCTAssertEqual(b1.seq, 1)
        XCTAssertEqual(q.frozenBatch(windowId: "w1"), b1, "a retry reuses the batch: same id, seq and bytes")
        XCTAssertTrue(q.pendingBursts(windowId: "w1").isEmpty)
        q.acknowledge(batchId: b1.batchId)
        XCTAssertNil(q.frozenBatch(windowId: "w1"))
        q.add(burst: burst(2, at: now), windowId: "w1")
        let b2 = try XCTUnwrap(q.freezeBatch(windowId: "w1", maxReadings: 200, build: build("w1"), fits: { _ in true }))
        XCTAssertEqual(b2.seq, 2)
        q.discard(b2)
        XCTAssertEqual(q.dropped(windowId: "w1").readings, 2, "400: reported in the next batch's dropped")
        let b3 = try XCTUnwrap(q.freezeBatch(windowId: "w1", maxReadings: 200, build: build("w1"), fits: { _ in true }))
        XCTAssertEqual(((ObsTestSupport.json(b3.body)["dropped"]) as? [String: Any])?["readings"] as? Int, 2)
        XCTAssertEqual(q.dropped(windowId: "w1").readings, 0, "the batch carries the count now")
    }

    /// Limits: 200 readings per batch; too big compressed means fewer bursts;
    /// 413 gives the bursts back.
    func test_batches_limitsAndUnfreeze() throws {
        let now = Date()
        let q = ObsTestSupport.tempQueue(now: { now })
        for _ in 0..<50 { q.add(burst: burst(5, at: now), windowId: "w1") }
        let b = try XCTUnwrap(q.freezeBatch(windowId: "w1", maxReadings: 200, build: build("w1"), fits: { _ in true }))
        XCTAssertEqual(b.readings, 200)
        q.unfreeze(b)
        XCTAssertNil(q.frozenBatch(windowId: "w1"))
        XCTAssertEqual(q.depth(windowId: "w1"), 250, "413: every reading waits again")
        let small = try XCTUnwrap(q.freezeBatch(windowId: "w1", maxReadings: 200, build: build("w1"), fits: { $0.count < 4000 }))
        XCTAssertLessThan(small.body.count, 4000)
        XCTAssertGreaterThan(small.readings, 0)
    }

    /// Values are sealed: no coordinate is readable in the file.
    func test_valuesEncryptedAtRest() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("obs-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("queue.sqlite")
        let key = InMemoryAddressSecretStorage()
        var q: ObservationQueue? = ObservationQueue(url: url, sealer: ObservationSealer(keyStorage: key))
        q?.add(burst: burst(1, at: Date()), windowId: "w1")
        q = nil
        let raw = try Data(contentsOf: url)
        XCTAssertNil(raw.range(of: Data("6.601234".utf8)))
        XCTAssertNil(raw.range(of: Data("captured_at".utf8)))
        let reopened = ObservationQueue(url: url, sealer: ObservationSealer(keyStorage: key))
        XCTAssertEqual(reopened?.pendingBursts(windowId: "w1").count, 1, "the Keychain key opens it again")
        let otherKey = ObservationQueue(url: url, sealer: ObservationSealer(keyStorage: InMemoryAddressSecretStorage()))
        XCTAssertEqual(otherKey?.pendingBursts(windowId: "w1").count, 0, "without the key nothing is readable")
    }

    /// A frozen batch the key can no longer open is deleted and its readings
    /// counted in the next batch's `dropped`.
    func test_unreadableFrozenBatch_isCountedAsDropped() throws {
        let now = Date()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("obs-\(UUID().uuidString)").appendingPathComponent("queue.sqlite")
        var q: ObservationQueue? = ObservationQueue(url: url, sealer: ObservationSealer(keyStorage: InMemoryAddressSecretStorage()), now: { now })
        q?.add(burst: burst(3, at: now), windowId: "w1")
        _ = try XCTUnwrap(q?.freezeBatch(windowId: "w1", maxReadings: 200, build: build("w1"), fits: { _ in true }))
        q = nil
        let reopened = try XCTUnwrap(ObservationQueue(url: url, sealer: ObservationSealer(keyStorage: InMemoryAddressSecretStorage()), now: { now }))
        XCTAssertNil(reopened.frozenBatch(windowId: "w1"))
        XCTAssertEqual(reopened.depth(windowId: "w1"), 0, "deleted")
        XCTAssertEqual(reopened.dropped(windowId: "w1").readings, 3, "and counted")
        let next = try XCTUnwrap(reopened.freezeBatch(windowId: "w1", maxReadings: 200, build: build("w1"), fits: { _ in true }))
        XCTAssertEqual(((ObsTestSupport.json(next.body)["dropped"]) as? [String: Any])?["readings"] as? Int, 3)
    }

    func test_deleteWindow_removesOnlyThatWindow() {
        let q = ObsTestSupport.tempQueue()
        q.add(burst: burst(2, at: Date()), windowId: "w1")
        q.add(burst: burst(2, at: Date()), windowId: "w2")
        q.deleteWindow("w1")
        XCTAssertEqual(q.depth(windowId: "w1"), 0)
        XCTAssertEqual(q.depth(windowId: "w2"), 2)
    }
}

// MARK: - Setup (8.6, SDK-21, SDK-22)

@MainActor
final class FakePermissionSource: ObservationPermissionSource {
    var authorization: LocationAuthorization = .notDetermined
    var isPrecise = true
    var motionAvailable = true
    var motion: PermissionState = .notAsked
    var notificationsState: PermissionState = .notAsked
    var powerValue = ObservationPower(batteryPct: 50, charging: false, lowPowerMode: false, backgroundRefresh: "available")
    /// What the person answers to each system prompt.
    var grantsWhenInUse = true
    var grantsAlways = true
    var grantsPrecise = true
    var log: (String) -> Void = { _ in }
    func notifications() async -> PermissionState { notificationsState }
    func power() -> ObservationPower { powerValue }
    func requestWhenInUse() async { log("system:when_in_use"); if grantsWhenInUse { authorization = .whenInUse; isPrecise = grantsPrecise } else { authorization = .denied } }
    func requestAlways() async { log("system:always"); if grantsAlways { authorization = .always } }
    func requestMotion() async { log("system:motion"); motion = .granted }
    func requestNotifications() async { log("system:notifications"); notificationsState = .granted }
}

@MainActor
final class ObservationSetupTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private var events: [String] = []
    private var bodies: [[String: Any]] = []
    private var adopted: (ObservationSetupAnswer, Bool)?

    private func spec(ready: Bool = true, routes: [String] = ["passive", "check_in"], unannounced: Bool = false) -> ObservationActionSpec {
        var config: [String: Any] = ["profile": "home", "routes": routes, "background_ready": ready]
        if unannounced { config["unannounced_check_in"] = ["slot_hours": 3] }
        return ObservationActionSpec.decode(["kind": "observation", "window_id": "w1", "observationConfig": config])
    }

    private func answer(route: String) -> [String: Any] {
        ["window_id": "w1", "observation_token": "obs_abc", "token_expires_at": "2026-12-10T00:00:00Z", "route": route, "state": "observing",
         "collect_from": "2026-12-01T00:00:00Z", "collect_until": "2026-12-08T00:00:00Z", "ends_at": "2026-12-08T00:00:00Z",
         "daily_period": ["start": "21:00", "end": "06:00"], "geofence": ["centre": ["lat": 6.6, "lng": 3.35], "radius_m": 150, "outer_radius_m": 500],
         "cadence": ["moving_seconds": 300, "still_seconds": 900, "heartbeat_seconds": 21600, "period_margin_minutes": 60],
         "pepper": "sense-pepper-v1", "pepper_version": 1, "radio": ["wifi": false, "cell": false], "notifications": [],
         "upload": ["max_readings": 200, "max_compressed_bytes": 65536, "min_interval_seconds": 10]]
    }

    private func flow(_ source: FakePermissionSource, spec: ObservationActionSpec, consentOK: Bool = true,
                      choices: @escaping (ObservationSetupFlow.Screen) -> ObservationSetupFlow.Choice = { _ in .primary },
                      setup: @escaping ([String: Any]) throws -> Any?) -> ObservationSetupFlow {
        source.log = { [unowned self] in self.events.append($0) }
        return ObservationSetupFlow(
            spec: spec, source: source,
            present: { [unowned self] screen in self.events.append("show:\(ObservationSetupFlow.name(screen))"); return choices(screen) },
            recordConsent: { [unowned self] p in self.events.append("record:\(p.key)"); return consentOK },
            callSetup: { [unowned self] body in self.bodies.append(body); return try setup(body) },
            startMonitoring: { ObservationMonitoring(region: true, visit: true, significantChange: true) },
            adopt: { [unowned self] a, activity in self.adopted = (a, activity) },
            device: ["platform": "ios"], capabilities: ObservationCapability.announced(motionAvailable: true, wifiEntitled: false)
        )
    }

    /// Every stage in order, our screen before each system prompt (PR-3),
    /// each consent recorded before its prompt, then the setup call with
    /// what is registered (the iOS setup test).
    func test_theWorkingScreenShowsWhileSetupRuns_andIgnoresTaps() async {
        let source = FakePermissionSource()
        var shownWorking = 0
        var screenAtSetup: ObservationSetupFlow.Screen?
        let screens = ObservationSetupScreenModel(profile: "home", branding: nil)
        let f = flow(source, spec: spec()) { _ in
            screenAtSetup = screens.screen
            return self.answer(route: "passive")
        }
        f.showWorking = { shownWorking += 1; screens.showWorking() }
        _ = await f.run()
        XCTAssertGreaterThanOrEqual(shownWorking, 1)
        XCTAssertEqual(screenAtSetup, .working, "the working screen is up while the setup call runs")
        // A tap on the working screen does nothing.
        screens.showWorking()
        screens.answer(.primary)
        XCTAssertEqual(screens.screen, .working)
        XCTAssertNil(ObservationSetupCopy.page(.working, profile: "home").secondary)
    }

    func test_setupStages_inOrder_consentBeforeEachPrompt() async throws {
        let source = FakePermissionSource()
        let f = flow(source, spec: spec()) { _ in self.answer(route: "passive") }
        let outcome = await f.run()
        XCTAssertEqual(outcome, .awaitingObservation(route: "passive"))
        let order = f.log.filter { !$0.hasPrefix("monitoring") }
        XCTAssertEqual(order, [
            "screen:explain", "consent:address.background_location",
            "screen:when_in_use", "prompt:when_in_use",
            "screen:always", "prompt:always",
            "screen:motion", "consent:address.physical_activity", "prompt:motion",
            "screen:notifications", "prompt:notifications",
            "working", "setup", "screen:done",
        ])
        let body = try XCTUnwrap(bodies.first)
        XCTAssertEqual(body["window_id"] as? String, "w1")
        XCTAssertEqual((body["permissions"] as? [String: Any])?["background_location"] as? String, "granted")
        XCTAssertEqual((body["permissions"] as? [String: Any])?["precision"] as? String, "precise")
        XCTAssertEqual((body["monitoring"] as? [String: Any])?["visit"] as? Bool, true)
        XCTAssertNil(body["setup_test"], "iOS omits setup_test")
        XCTAssertEqual(body["capabilities"] as? [String], ["residency_observation_v1", "visit_v1", "activity_v1"])
        XCTAssertEqual((body["consents"] as? [Any])?.count, 0, "recorded through the consents route already: not sent twice")
        XCTAssertEqual(adopted?.0.window.route, "passive")
        XCTAssertEqual(adopted?.1, true, "activity allowed")
        XCTAssertEqual(adopted?.0.window.geofence?.radiusM, 150)
        XCTAssertLessThan(events.firstIndex(of: "record:address.background_location")!, events.firstIndex(of: "system:when_in_use")!)
        XCTAssertLessThan(events.firstIndex(of: "record:address.physical_activity")!, events.firstIndex(of: "system:motion")!)
    }

    /// SDK-22: Always refused, no loop: asked once, no motion screen, the
    /// setup call says while_in_use and the route becomes check_in.
    func test_alwaysRefused_noLoop_routeCheckIn() async throws {
        let source = FakePermissionSource()
        source.grantsAlways = false
        let f = flow(source, spec: spec()) { _ in self.answer(route: "check_in") }
        let outcome = await f.run()
        XCTAssertEqual(outcome, .awaitingObservation(route: "check_in"))
        XCTAssertEqual(f.log.filter { $0 == "screen:always" }.count, 1, "asked once")
        XCTAssertFalse(f.log.contains("screen:motion"), "motion only where it would be used")
        let body = try XCTUnwrap(bodies.first)
        XCTAssertEqual((body["permissions"] as? [String: Any])?["background_location"] as? String, "while_in_use")
        XCTAssertEqual((body["monitoring"] as? [String: Any])?["visit"] as? Bool, false, "nothing registered without Always")
        XCTAssertEqual(adopted?.0.window.route, "check_in")
        XCTAssertTrue(f.log.contains("screen:done"))
        XCTAssertEqual(ObservationSetupCopy.page(.done(route: "check_in"), profile: "home").message,
                       "We'll ask you to check in at home on three days instead. Each check-in takes about 10 seconds.")
    }

    /// SDK-21: approximate is explained, and reported as approximate.
    func test_approximate_isExplainedAndReported() async throws {
        let source = FakePermissionSource()
        source.grantsPrecise = false
        let f = flow(source, spec: spec()) { _ in self.answer(route: "check_in") }
        _ = await f.run()
        XCTAssertTrue(f.log.contains("screen:precision"))
        XCTAssertEqual((bodies.first?["permissions"] as? [String: Any])?["precision"] as? String, "approximate")
    }

    /// The person declines our explanation: no location prompt at all, and
    /// setup still completes (check-ins).
    func test_declinedExplanation_noPrompts() async throws {
        let source = FakePermissionSource()
        let f = flow(source, spec: spec(), choices: { $0 == .explain ? .secondary : .primary }) { _ in self.answer(route: "check_in") }
        _ = await f.run()
        XCTAssertFalse(events.contains("system:when_in_use"))
        XCTAssertFalse(events.contains("record:address.background_location"), "no consent recorded")
        XCTAssertEqual(f.log.first, "screen:explain")
    }

    /// PR-19: an app that is not background_ready is never asked for location.
    func test_notBackgroundReady_skipsLocation() async throws {
        let source = FakePermissionSource()
        let f = flow(source, spec: spec(ready: false)) { _ in self.answer(route: "check_in") }
        _ = await f.run()
        XCTAssertFalse(f.log.contains("screen:explain"))
        XCTAssertFalse(events.contains("system:when_in_use"))
    }

    /// The consent is recorded before its prompt, however long the route
    /// takes: never a system prompt before the recording is answered.
    func test_slowConsent_isAwaitedBeforeThePrompt() async throws {
        let source = FakePermissionSource()
        let f = flow(source, spec: spec()) { _ in self.answer(route: "passive") }
        f.recordConsent = { [unowned self] p in
            if p.key == "address.background_location" { try? await Task.sleep(nanoseconds: 3_500_000_000) }
            self.events.append("recorded:\(p.key)")
            return true
        }
        _ = await f.run()
        XCTAssertLessThan(try XCTUnwrap(events.firstIndex(of: "recorded:address.background_location")),
                          try XCTUnwrap(events.firstIndex(of: "system:when_in_use")))
        XCTAssertEqual((bodies.first?["consents"] as? [Any])?.count, 0, "recorded already: not sent again")
    }

    /// Like Android: a failed recording is tried once more, then an error
    /// screen; "Try again" records it, and only then the prompt.
    func test_failedConsent_retriedOnce_thenErrorScreen_thenTryAgain() async throws {
        let source = FakePermissionSource()
        var attempts = 0
        let f = flow(source, spec: spec()) { _ in self.answer(route: "passive") }
        f.recordConsent = { [unowned self] p in
            self.events.append("record:\(p.key)")
            if p.key == "address.background_location" { attempts += 1; return attempts >= 3 }
            return true
        }
        let outcome = await f.run()
        XCTAssertEqual(outcome, .awaitingObservation(route: "passive"))
        XCTAssertEqual(Array(events.prefix(5)), [
            "show:explain", "record:address.background_location", "record:address.background_location",
            "show:failed", "record:address.background_location",
        ])
        XCTAssertEqual(events.dropFirst(5).first, "show:when_in_use", "the prompt only after it was recorded")
    }

    /// "Close" on that error screen: no location prompt at all, and setup
    /// goes on with check-ins. Nothing unrecorded rides on the setup call.
    func test_failedConsent_closed_noPrompt() async throws {
        let source = FakePermissionSource()
        let f = flow(source, spec: spec(), consentOK: false, choices: { if case .failed = $0 { return .secondary }; return .primary }) { _ in
            self.answer(route: "check_in")
        }
        let outcome = await f.run()
        XCTAssertEqual(outcome, .awaitingObservation(route: "check_in"))
        XCTAssertFalse(events.contains("system:when_in_use"))
        XCTAssertFalse(events.contains("system:always"))
        XCTAssertEqual(events.filter { $0 == "record:address.background_location" }.count, 2, "tried twice")
        XCTAssertEqual((bodies.first?["consents"] as? [Any])?.count, 0)
        XCTAssertEqual((bodies.first?["permissions"] as? [String: Any])?["background_location"] as? String, "not_asked")
    }

    /// Section 2 (as revised): the install's App Attest key is registered
    /// under the run token before the setup call, so the run has an attested
    /// app; its failure does not stop setup.
    func test_runKeyRegisteredBeforeTheSetupCall() async throws {
        let source = FakePermissionSource()
        let f = flow(source, spec: spec()) { _ in self.events.append("call:setup"); return self.answer(route: "passive") }
        f.registerKey = { [unowned self] in self.events.append("register_key") }
        _ = await f.run()
        let register = try XCTUnwrap(events.firstIndex(of: "register_key"))
        XCTAssertLessThan(register, try XCTUnwrap(events.firstIndex(of: "call:setup")))
        XCTAssertEqual(events.filter { $0 == "register_key" }.count, 1)
    }

    /// Step 6 and SDK-24: Low Power Mode or Background App Refresh off is
    /// explained, and "I can't change this" goes on.
    func test_keepWorking_explainedAndSkippable() async throws {
        let source = FakePermissionSource()
        source.powerValue = ObservationPower(batteryPct: 20, charging: false, lowPowerMode: true, backgroundRefresh: "denied")
        let f = flow(source, spec: spec(), choices: { if case .keepWorking = $0 { return .secondary }; return .primary }) { _ in self.answer(route: "passive") }
        let outcome = await f.run()
        XCTAssertTrue(f.log.contains("screen:keep_working"))
        XCTAssertEqual(outcome, .awaitingObservation(route: "passive"))
        let page = ObservationSetupCopy.page(.keepWorking(source.powerValue), profile: "home")
        XCTAssertEqual(page.bullets.count, 2)
        XCTAssertEqual(page.secondary, "I can't change this")
    }

    func test_windowEnded_andUnannouncedSlot() async throws {
        let source = FakePermissionSource()
        let f = flow(source, spec: spec(unannounced: true), choices: { if case .slot = $0 { return .slot("18:00") }; return .primary }) { _ in
            throw FlowError(code: .tokenInvalid, message: "ended", serverCode: "window_ended")
        }
        let outcome = await f.run()
        XCTAssertEqual(outcome, .ended)
        XCTAssertEqual(bodies.first?["unannounced_slot_start"] as? String, "18:00")
    }
}

// MARK: - The runtime: collection, upload, stop, relaunch

@MainActor
final class ObservationRuntimeTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    var manager: FakeObsLocationManager!
    var scheduler: FakeObsScheduler!
    var motion: FakeObsMotion!
    var wifi: FakeObsWifi!
    var device: FakeObsDevice!
    var center: FakeObsCenter!
    var http: FakeObsHTTP!
    var stateStorage: InMemoryAddressSecretStorage!
    var tokens: AddressTokenStore!
    var queue: ObservationQueue!
    var service: FakeAttestService!
    var attestor: CheckInAttestor!
    var now = CheckInCapture.date("2026-12-02T22:00:00Z")!

    override func setUp() async throws {
        manager = FakeObsLocationManager()
        scheduler = FakeObsScheduler()
        motion = FakeObsMotion()
        wifi = FakeObsWifi()
        device = FakeObsDevice()
        center = FakeObsCenter()
        http = FakeObsHTTP()
        stateStorage = InMemoryAddressSecretStorage()
        // The test clock, not the real one: the fixture token expires 2026-12-10.
        tokens = AddressTokenStore(storage: InMemoryAddressSecretStorage(), now: { [weak self] in self?.now ?? Date() })
        queue = ObsTestSupport.tempQueue(now: { [weak self] in self?.now ?? Date() })
        service = FakeAttestService()
        attestor = CheckInAttestor(service: service, store: CheckInAttestationTests.memoryStore())
    }

    private func runtime() -> ObservationRuntime {
        let r = ObservationRuntime(
            manager: manager, scheduler: scheduler, motion: motion, wifi: wifi, device: device, center: center, client: http.client,
            stateStore: ObservationStateStore(storage: stateStorage), tokens: tokens, makeQueue: { [weak self] in self?.queue },
            attestor: attestor
        )
        r.now = { [weak self] in self?.now ?? Date() }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        r.calendar = { _ in utc }
        // Bursts end when a test ends them (or after a long time).
        r.burstTimer = { _ in try? await Task.sleep(nanoseconds: 30_000_000_000) }
        r.registerKey = { _, _, _ in }
        r.pause = { [weak self] s in if let self { self.now = self.now.addingTimeInterval(max(0, s)) } }
        return r
    }

    private func answer(route: String = "passive", wifi: Bool = false, windowId: String = "w1", token: String = "obs_abc", lat: Double = 6.6) -> ObservationSetupAnswer {
        ObservationSetupAnswer.decode([
            "window_id": windowId, "observation_token": token, "token_expires_at": "2026-12-10T00:00:00Z", "route": route,
            "collect_from": "2026-12-01T00:00:00Z", "collect_until": "2026-12-08T00:00:00Z",
            "daily_period": ["start": "21:00", "end": "06:00"], "geofence": ["centre": ["lat": lat, "lng": 3.35], "radius_m": 150],
            "cadence": ["still_seconds": 900, "period_margin_minutes": 60], "pepper": "sense-pepper-v1", "pepper_version": 1,
            "radio": ["wifi": wifi, "cell": false],
            "notifications": [["notification_id": "n1", "template": "NT-FIRST-EVENING", "title": "Address check", "body": "Tonight is night 1",
                               "actions": [], "expires_at": "2026-12-03T22:00:00Z", "time_zone": "UTC"]],
        ], fallbackWindowId: nil, profile: "home")!
    }

    private func settle() async {
        for _ in 0..<30 { await Task.yield(); try? await Task.sleep(nanoseconds: 2_000_000) }
    }

    private var regionId: String { ObservationRuntime.regionPrefix + "w1" }

    /// Runs one wake to the end: the burst's fixes, then its end.
    private func runWake(_ r: ObservationRuntime, trigger: String, windowId: String? = nil, visit: ObservationVisit? = nil, fixes: [ObservationFix]) async {
        let task = Task { await r.wake(trigger: trigger, windowId: windowId, visit: visit) }
        await settle()
        await r.locationsDelivered(fixes)
        await r.finishBurst()
        await task.value
        await settle()
    }

    private func queuedBursts() -> [[String: Any]] {
        http.batches.flatMap { req -> [[String: Any]] in
            (ObsTestSupport.json(ObsTestSupport.gunzip(req.httpBody ?? Data()))["bursts"] as? [[String: Any]]) ?? []
        } + queue.pendingBursts(windowId: "w1").map(\.burst)
    }

    /// 8.5: passive setup registers region (150 m, the server's centre),
    /// visits, significant changes and the refresh task; prompts are shown.
    /// A check set up on this phone is the one shown, even with an older
    /// check held; only a link from elsewhere asks before taking over.
    func test_adopt_makesTheNewCheckTheShownOne() async {
        tokens.save(AddressToken(token: "obs_old", tokenType: "observation", windowId: "w0", expiresAt: now.addingTimeInterval(30 * 86_400),
                                 firstSeenAt: now.addingTimeInterval(-9 * 86_400), apiBaseURL: "https://api.test"))
        XCTAssertEqual(tokens.load()?.windowId, "w0")
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        XCTAssertEqual(tokens.load()?.windowId, "w1", "the check just set up is shown")
        XCTAssertNotNil(tokens.load(windowId: "w0"), "the older check is kept")
    }

    /// Dec 2026 field test: setup takes the first readings at once (the
    /// person is at the place, often already inside the night), whatever
    /// the hour; a phone that then stays still gives iOS nothing to wake for.
    func test_adopt_takesTheSetupReading() async {
        now = ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z")!
        let r = runtime()
        manager.locationRequests = 0
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        XCTAssertEqual(manager.locationRequests, 1, "a reading is asked for at setup, outside the night too")
        await r.locationsDelivered([ObsTestSupport.fix(at: now)])
        await r.finishBurst()
        await settle()
        XCTAssertEqual(queuedBursts().first?["trigger"] as? String, "foreground")
    }

    /// The server's nightly silent push: Sense's payload only; inside the
    /// night a periodic burst is taken and sent with a heartbeat, outside it
    /// only the heartbeat.
    func test_pushWake_takesTheNightsReading() async {
        XCTAssertTrue(AddressPushPayload.isWake(["aps": ["content-available": 1], "usesense": ["kind": "observation_wake", "window_id": "w1"]]))
        XCTAssertFalse(AddressPushPayload.isWake(["usesense": ["notification_id": "n1"]]))
        XCTAssertFalse(AddressPushPayload.isWake(["aps": ["content-available": 1]]))
        now = ISO8601DateFormatter().date(from: "2026-12-01T12:00:00Z")!
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        await r.finishBurst()
        await settle()
        // Midday, outside 21:00 to 06:00 with its hour's margin: a heartbeat, no reading.
        now = now.addingTimeInterval(3600)
        manager.locationRequests = 0
        http.requests.removeAll()
        let sentNoon = await r.pushWake()
        XCTAssertTrue(sentNoon)
        XCTAssertEqual(manager.locationRequests, 0)
        XCTAssertEqual(http.heartbeats.count, 1)
        // 01:30: a periodic burst.
        now = ISO8601DateFormatter().date(from: "2026-12-02T01:30:00Z")!
        let task = Task { await r.pushWake() }
        await settle()
        XCTAssertEqual(manager.locationRequests, 1)
        await r.locationsDelivered([ObsTestSupport.fix(at: now)])
        await r.finishBurst()
        let sentNight = await task.value
        XCTAssertTrue(sentNight)
        XCTAssertTrue(queuedBursts().contains { $0["trigger"] as? String == "periodic" })
    }

    /// Bug 10: a newer check of the same kind set up on this phone replaces
    /// the older one: it stops, and the server hears it under the older
    /// check's own token, once.
    func test_adopt_replacesTheOlderCheck_andTellsTheServer() async throws {
        let r = runtime()
        r.adopt(answer(windowId: "w0", token: "obs_old"), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        http.requests.removeAll()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        XCTAssertEqual(r.window("w0")?.stopped, true)
        XCTAssertEqual(r.window("w0")?.stopReason, "replaced")
        XCTAssertEqual(r.window("w1")?.stopped, false)
        let told = http.heartbeats.filter { ($0.value(forHTTPHeaderField: "Authorization") ?? "").hasSuffix("obs_old") }
        XCTAssertEqual(told.count, 1)
        let body = ObsTestSupport.json(told[0].httpBody ?? Data())
        XCTAssertEqual(body["window_id"] as? String, "w0")
        XCTAssertEqual(body["replaced_by"] as? String, "w1")
        XCTAssertNil(r.window("w0")?.replacedBy, "heard: not sent again")
        // A later launch says nothing more about w0.
        http.requests.removeAll()
        await r.reportReplaced()
        XCTAssertTrue(http.heartbeats.isEmpty)
    }

    /// Bug 10: a newer check of another place (another person's home on an
    /// agent's phone) leaves the older one running.
    func test_adopt_atAnotherPlace_leavesTheOlderCheckRunning() async {
        let r = runtime()
        r.adopt(answer(windowId: "w0", token: "obs_old", lat: 6.7), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        http.requests.removeAll()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        XCTAssertEqual(r.window("w0")?.stopped, false)
        XCTAssertNil(r.window("w0")?.replacedBy)
        XCTAssertTrue(http.heartbeats.filter { ($0.value(forHTTPHeaderField: "Authorization") ?? "").hasSuffix("obs_old") && ObsTestSupport.json($0.httpBody ?? Data())["replaced_by"] != nil }.isEmpty)
    }

    /// Bug 6: readings in the grace past collect_until stay on the phone;
    /// they go up once an extension moves collect_until past them, and are
    /// deleted unsent when the grace ends without one.
    func test_grace_holdsReadingsUntilExtended_andDeletesThemOtherwise() async {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        now = CheckInCapture.date("2026-12-08T02:00:00Z")!
        await runWake(r, trigger: "geofence_enter", windowId: "w1", fixes: [ObsTestSupport.fix(at: now)])
        XCTAssertEqual(r.window("w1")?.stopped, false, "in the grace")
        XCTAssertGreaterThan(queue.depth(windowId: "w1"), 0, "taken and held")
        http.requests.removeAll()
        await r.uploadAll()
        XCTAssertTrue(http.batches.isEmpty, "held: nothing sent")
        // No extension came: at the grace's end the held readings are deleted, unsent.
        now = CheckInCapture.date("2026-12-09T00:00:01Z")!
        await r.wake(trigger: "geofence_enter", windowId: "w1")
        await settle()
        XCTAssertEqual(r.window("w1")?.stopped, true)
        XCTAssertEqual(queue.depth(windowId: "w1"), 0)
        XCTAssertTrue(http.batches.isEmpty)
    }

    func test_grace_extensionReleasesTheHeldReadings() async {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        now = CheckInCapture.date("2026-12-08T02:00:00Z")!
        await runWake(r, trigger: "geofence_enter", windowId: "w1", fixes: [ObsTestSupport.fix(at: now)])
        // The server extends (a retune moving collect_until 3 days on).
        r.window("w1")?.collectUntil = CheckInCapture.date("2026-12-11T00:00:00Z")
        http.requests.removeAll()
        await r.uploadAll()
        XCTAssertEqual(http.batches.count, 1, "the held readings go up")
    }

    func test_adoptPassive_registersEverything() async {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        XCTAssertEqual(manager.regions[regionId]?.radius, 150)
        XCTAssertEqual(manager.regions[regionId]?.lat, 6.6)
        XCTAssertTrue(manager.visits)
        XCTAssertTrue(manager.significantChange)
        XCTAssertNotNil(scheduler.pending[ObservationCapability.refreshTaskId] ?? nil)
        XCTAssertEqual(tokens.load(windowId: "w1")?.token, "obs_abc")
        XCTAssertNotNil(center.requests[ObservationRuntime.promptIdentifier(windowId: "w1", notificationId: "n1")], "setup's local prompts scheduled")
    }

    /// Contract section 3: region is "available" at setup and registered on
    /// the answer's geofence; the first heartbeat after reports it registered.
    func test_firstHeartbeatAfterSetup_reportsRegionRegistered() async throws {
        let r = runtime()
        XCTAssertEqual(r.startForSetup().region, true, "available at setup")
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        let w = try XCTUnwrap(r.window("w1"))
        let monitoring = try XCTUnwrap(r.heartbeat(for: w)["monitoring"] as? [String: Any])
        XCTAssertEqual(monitoring["region"] as? Bool, true)
        XCTAssertEqual(monitoring["visit"] as? Bool, true)
        XCTAssertEqual(monitoring["significant_change"] as? Bool, true)
        manager.regions = [:]
        XCTAssertEqual((r.heartbeat(for: w)["monitoring"] as? [String: Any])?["region"] as? Bool, false, "what is actually registered")
    }

    /// SDK-30 and section 9: no registration survives a stop.
    func test_stop_noRegistrationSurvives() async {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        center.requests["ai.usesense.address.NT-FIRST-EVENING.w1"] = UNNotificationRequest(identifier: "ai.usesense.address.NT-FIRST-EVENING.w1", content: UNNotificationContent(), trigger: nil)
        center.requests["host.app.own"] = UNNotificationRequest(identifier: "host.app.own", content: UNNotificationContent(), trigger: nil)
        r.stopAll(reason: "customer")
        await settle()
        XCTAssertTrue(manager.regions.isEmpty, "no region")
        XCTAssertFalse(manager.visits, "no visit monitoring")
        XCTAssertFalse(manager.significantChange, "no significant-change monitoring")
        XCTAssertTrue(scheduler.pending.isEmpty, "no background task")
        XCTAssertEqual(Array(center.requests.keys), ["host.app.own"], "only the host's own notifications are left")
        XCTAssertEqual(tokens.load(windowId: "w1")?.token, "obs_abc", "the token is kept")
        XCTAssertEqual(r.window("w1")?.stopped, true)
        XCTAssertEqual(r.state.monitoring, ObservationMonitoring())
    }

    /// The route check_in after setup: what setup started is stopped.
    func test_adoptCheckIn_stopsWhatSetupStarted() async {
        let r = runtime()
        _ = r.startForSetup()
        XCTAssertTrue(manager.visits)
        r.adopt(answer(route: "check_in"), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        XCTAssertFalse(manager.visits)
        XCTAssertFalse(manager.significantChange)
        XCTAssertTrue(manager.regions.isEmpty)
        XCTAssertEqual(r.status(windowId: "w1").route, "check_in")
        XCTAssertEqual(tokens.load(windowId: "w1")?.token, "obs_abc", "the token stays for check-ins")
    }

    /// A relaunch (here, for a location event) re-registers every monitor
    /// and the task handlers, and sends the launch heartbeat with the
    /// burst's fix; the burst goes up as a gzip batch.
    func test_relaunch_reregistersAndSendsLaunchHeartbeat() async throws {
        let first = runtime()
        first.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        // The process is gone; the system kept the region only.
        manager.visits = false
        manager.significantChange = false
        scheduler.pending = [:]
        let r = runtime()
        r.configure(launchedForLocation: true)
        XCTAssertEqual(Set(scheduler.handlers.keys), [ObservationCapability.refreshTaskId, ObservationCapability.uploadTaskId], "handlers registered at launch")
        XCTAssertTrue(manager.visits)
        XCTAssertTrue(manager.significantChange)
        XCTAssertNotNil(manager.regions[regionId])
        await runWake(r, trigger: "geofence_enter", windowId: "w1", fixes: [ObsTestSupport.fix(at: now.addingTimeInterval(-2))])
        let hb = try XCTUnwrap(http.heartbeats.first)
        let body = ObsTestSupport.json(hb.httpBody)
        XCTAssertEqual(body["window_id"] as? String, "w1")
        let heartbeat = try XCTUnwrap(body["heartbeat"] as? [String: Any])
        XCTAssertEqual((heartbeat["fix"] as? [String: Any])?["lat"] as? Double, 6.601234, "the launch heartbeat carries one fix")
        XCTAssertNil(heartbeat["boot_at"], "iOS sends no boot time, nor anything derived from it")
        XCTAssertEqual((heartbeat["monitoring"] as? [String: Any])?["region"] as? Bool, true)
        XCTAssertNotNil(heartbeat["power"] as? [String: Any])
        XCTAssertEqual(hb.value(forHTTPHeaderField: "Authorization"), "Bearer obs_abc")
        let batch = try XCTUnwrap(http.batches.first)
        XCTAssertEqual(batch.value(forHTTPHeaderField: "Content-Encoding"), "gzip")
        let bursts = queuedBursts()
        XCTAssertEqual(bursts.first?["trigger"] as? String, "geofence_enter")
        // Never a timed heartbeat: one per launch only, however long after.
        now = now.addingTimeInterval(3 * 3600)
        await runWake(r, trigger: "geofence_exit", windowId: "w1", fixes: [ObsTestSupport.fix(at: now)])
        XCTAssertEqual(http.heartbeats.count, 1)
    }

    /// SDK-15 in the runtime: a CLVisit becomes a `visit` burst.
    func test_visitBecomesBurst() async {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        http.fallback = (500, [:])
        let visit = ObservationVisit(arrival: now.addingTimeInterval(-3600), departure: nil, lat: 6.6, lng: 3.35, accuracyM: 40)
        await runWake(r, trigger: "visit", visit: visit, fixes: [])
        let b = queuedBursts().first
        XCTAssertEqual(b?["trigger"] as? String, "visit")
        XCTAssertEqual((b?["visit"] as? [String: Any])?["lat"] as? Double, 6.6)
    }

    /// A simulated fix travels with no position (contract section 4).
    func test_mockFix_queuedWithoutPosition() async {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        http.fallback = (500, [:])
        await runWake(r, trigger: "significant_change", fixes: [ObsTestSupport.fix(at: now, simulated: true)])
        let reading = (queuedBursts().first?["readings"] as? [[String: Any]])?.first
        XCTAssertEqual(reading?["mock"] as? Bool, true)
        XCTAssertNil(reading?["lat"])
        XCTAssertNil(reading?["lng"])
    }

    /// One requestLocation per wake, repeated up to 3 times, then the burst ends.
    func test_burst_upToThreeRequests() async {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        http.fallback = (500, [:])
        let task = Task { await r.wake(trigger: "periodic") }
        await settle()
        XCTAssertEqual(manager.locationRequests, 1)
        await r.locationsDelivered([ObsTestSupport.fix(at: now)])
        XCTAssertEqual(manager.locationRequests, 2)
        await r.locationFailed()
        XCTAssertEqual(manager.locationRequests, 3)
        await r.locationsDelivered([ObsTestSupport.fix(at: now)])
        await task.value
        XCTAssertEqual(manager.locationRequests, 3, "never more than 3")
        XCTAssertEqual(ObservationWire.readingCount(queuedBursts().first ?? [:]), 2)
        XCTAssertEqual(device.begun, device.ended, "background time handed back")
    }

    /// Dec 2026 prod night: late replies to a burst's own location requests
    /// started a new significant-change burst every 10 seconds. A fix soon
    /// after a burst, from the same spot, starts none; a real move or a fix
    /// after the quiet time does.
    func test_strayFixAfterBurst_startsNoBurst_unlessMovedOrQuietTimePassed() async {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        http.fallback = (500, [:])
        let task = Task { await r.wake(trigger: "periodic") }
        await settle()
        await r.locationsDelivered([ObsTestSupport.fix(at: now)])
        await r.finishBurst()
        await task.value
        manager.locationRequests = 0
        // 10 seconds later, same spot: the burst's own late reply.
        now = now.addingTimeInterval(10)
        await r.locationsDelivered([ObsTestSupport.fix(at: now)])
        XCTAssertEqual(manager.locationRequests, 0, "no burst for the tail of the last one")
        XCTAssertTrue(r.isTailOfLastBurst([ObsTestSupport.fix(at: now)]))
        // 2 km away within the quiet time: a real move.
        XCTAssertFalse(r.isTailOfLastBurst([ObsTestSupport.fix(6.62, 3.351511, at: now)]))
        // Same spot after the quiet time: a burst again.
        now = now.addingTimeInterval(ObservationRuntime.strayWakeQuietSeconds + 1)
        XCTAssertFalse(r.isTailOfLastBurst([ObsTestSupport.fix(at: now)]))
    }

    func test_metersBetween() {
        let a = ObsTestSupport.fix(6.601234, 3.351511, at: Date())
        let b = ObsTestSupport.fix(6.610234, 3.351511, at: Date())
        XCTAssertEqual(ObservationRuntime.metersBetween(a, b), 1000, accuracy: 15)
    }

    /// SDK-19 in the runtime: outside the daily period a significant change
    /// takes nothing; past collect_until the window stops on the next wake.
    func test_collectionGating_inRuntime() async {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        now = CheckInCapture.date("2026-12-02T14:00:00Z")!
        await r.wake(trigger: "significant_change", seed: [ObsTestSupport.fix(at: now)])
        XCTAssertEqual(queue.depth(windowId: "w1"), 0, "outside the daily period: nothing")
        XCTAssertEqual(manager.locationRequests, 0)
        now = CheckInCapture.date("2026-12-09T00:00:01Z")!
        await r.wake(trigger: "geofence_enter", windowId: "w1")
        await settle()
        XCTAssertEqual(r.window("w1")?.stopped, true, "collect_until plus the grace passed: stopped")
        XCTAssertFalse(manager.visits)
        XCTAssertTrue(manager.regions.isEmpty)
    }

    /// The batch's App Attest assertion is over SHA-256(B), B built from
    /// the gunzipped bytes the server receives.
    func test_batchAttestation_signsTheUncompressedBytesSent() async throws {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await runWake(r, trigger: "significant_change", fixes: [ObsTestSupport.fix(at: now)])
        let batch = try XCTUnwrap(http.batches.first)
        let body = try XCTUnwrap(ObsTestSupport.gunzip(try XCTUnwrap(batch.httpBody)))
        let o = ObsTestSupport.json(body)
        let header = ObsTestSupport.json(Data(base64Encoded: try XCTUnwrap(batch.value(forHTTPHeaderField: "X-UseSense-Batch-Attestation"))))
        XCTAssertEqual(header["kind"] as? String, "app_attest")
        let expected = ObservationBatch.clientDataHash(batchId: try XCTUnwrap(o["batch_id"] as? String), windowId: "w1", seq: try XCTUnwrap(o["seq"] as? Int), body: body)
        XCTAssertEqual(service.assertionHashes.last, expected)
        XCTAssertEqual(batch.value(forHTTPHeaderField: "Idempotency-Key"), o["batch_id"] as? String)
        XCTAssertEqual(o["seq"] as? Int, 1)
        XCTAssertNotNil(o["heartbeat"] as? [String: Any], "every batch carries a heartbeat")
        XCTAssertEqual(queue.depth(windowId: "w1"), 0, "acknowledged: deleted")
    }

    /// Activity is queried at upload time and attached, only with consent.
    func test_activity_onlyWithConsent() async throws {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        motion.samplesToReturn = [ActivitySample(start: now.addingTimeInterval(-600), type: "still", confidence: 90)]
        await runWake(r, trigger: "significant_change", fixes: [ObsTestSupport.fix(at: now)])
        XCTAssertEqual(motion.queries, 0, "no address.physical_activity: never queried")
        r.setActivityConsent(true, windowId: "w1")
        now = now.addingTimeInterval(60)
        await runWake(r, trigger: "significant_change", fixes: [ObsTestSupport.fix(at: now)])
        XCTAssertEqual(motion.queries, 1)
        let last = ObsTestSupport.json(ObsTestSupport.gunzip(try XCTUnwrap(http.batches.last?.httpBody)))
        let activity = ((last["bursts"] as? [[String: Any]])?.first?["activity"]) as? [String: Any]
        XCTAssertEqual(activity?["type"] as? String, "still")
    }

    /// HS-9: a launch after a silent night sends the motion history for
    /// the gap (from the last reading), once; the next launch starts where
    /// the last one the server took ended. Without consent, nothing.
    func test_launchHeartbeat_sendsMotionHistoryForTheGap() async throws {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        r.setActivityConsent(true, windowId: "w1")
        now = CheckInCapture.date("2026-12-02T23:35:00Z")!
        await runWake(r, trigger: "significant_change", fixes: [ObsTestSupport.fix(at: now)])
        let lastFix = try XCTUnwrap(r.window("w1")?.lastFixAt)
        now = CheckInCapture.date("2026-12-03T09:50:00Z")!
        motion.samplesToReturn = [
            ActivitySample(start: CheckInCapture.date("2026-12-02T23:00:00Z")!, type: "still", confidence: 90),
            ActivitySample(start: CheckInCapture.date("2026-12-03T02:00:00Z")!, type: "in_vehicle", confidence: 90),
            ActivitySample(start: CheckInCapture.date("2026-12-03T02:30:00Z")!, type: "still", confidence: 60),
        ]
        http.requests.removeAll()
        await r.sendLaunchHeartbeats(fix: nil)
        let hb = try XCTUnwrap(ObsTestSupport.json(try XCTUnwrap(http.heartbeats.last?.httpBody))["heartbeat"] as? [String: Any])
        let m = try XCTUnwrap(hb["motion"] as? [String: Any])
        XCTAssertEqual(m["from"] as? String, CheckInCapture.isoString(lastFix))
        XCTAssertEqual(m["to"] as? String, CheckInCapture.isoString(now))
        XCTAssertEqual((m["spans"] as? [[String: Any]])?.map { $0["type"] as? String }, ["still", "in_vehicle", "still"])
        XCTAssertEqual(r.window("w1")?.motionSentThrough, now)

        // Two hours on: only the new gap.
        let sent = now
        now = now.addingTimeInterval(2 * 3600)
        http.requests.removeAll()
        await r.sendLaunchHeartbeats(fix: nil)
        let next = try XCTUnwrap(ObsTestSupport.json(try XCTUnwrap(http.heartbeats.last?.httpBody))["heartbeat"] as? [String: Any])
        XCTAssertEqual((next["motion"] as? [String: Any])?["from"] as? String, CheckInCapture.isoString(sent))

        // Withdrawn: no motion block.
        r.setActivityConsent(false, windowId: "w1")
        now = now.addingTimeInterval(2 * 3600)
        http.requests.removeAll()
        await r.sendLaunchHeartbeats(fix: nil)
        let last = try XCTUnwrap(ObsTestSupport.json(try XCTUnwrap(http.heartbeats.last?.httpBody))["heartbeat"] as? [String: Any])
        XCTAssertNil(last["motion"])
    }

    /// HS-9: spans drop low confidence and unknown, join neighbours, map cycling, and stay inside from..to.
    func test_motionHistory_spans() {
        let t0 = CheckInCapture.date("2026-12-03T00:00:00Z")!
        func at(_ m: Double) -> Date { t0.addingTimeInterval(m * 60) }
        let s = MotionHistory.spans([
            ActivitySample(start: at(-30), type: "still", confidence: 90),
            ActivitySample(start: at(10), type: "still", confidence: 60),
            ActivitySample(start: at(20), type: "walking", confidence: 30),
            ActivitySample(start: at(25), type: "on_bicycle", confidence: 90),
            ActivitySample(start: at(40), type: "unknown", confidence: 90),
            ActivitySample(start: at(50), type: "in_vehicle", confidence: 90),
        ], from: t0, to: at(60))
        XCTAssertEqual(s.map { $0.type }, ["still", "cycling", "in_vehicle"])
        XCTAssertEqual(s.map { $0.start }, [t0, at(25), at(50)])
        XCTAssertEqual(s.map { $0.end }, [at(20), at(40), at(60)])
    }

    /// Wi-Fi: the connected network only, hashed, only when asked and entitled.
    func test_wifi_connectedOnlyWhenEntitled() async throws {
        let r = runtime()
        wifi.bssid = "00:1a:2b:3c:4d:5e"
        r.adopt(answer(wifi: true), apiBaseURL: URL(string: "https://api.test")!)
        http.fallback = (500, [:])
        ObservationRuntime.wifiEntitled = false
        await runWake(r, trigger: "significant_change", fixes: [ObsTestSupport.fix(at: now)])
        XCTAssertNil(queuedBursts().last?["wifi"], "not entitled: no Wi-Fi")
        ObservationRuntime.wifiEntitled = true
        defer { ObservationRuntime.wifiEntitled = false }
        now = now.addingTimeInterval(30)
        await runWake(r, trigger: "significant_change", fixes: [ObsTestSupport.fix(at: now)])
        let entry = (queuedBursts().last?["wifi"] as? [[String: Any]])?.first
        XCTAssertEqual(entry?["h"] as? String, RadioHash.h("wifi|00:1a:2b:3c:4d:5e", pepper: "sense-pepper-v1"))
        XCTAssertEqual(entry?["connected"] as? Bool, true)
        XCTAssertNil(entry?["ssid"])
    }

    // MARK: Answers (sections 4 and 7)

    private func queuedRuntime() async -> ObservationRuntime {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        queue.add(burst: ObservationWire.burst(trigger: "periodic", fixes: [ObsTestSupport.fix(at: now)], capturedAt: now)!, windowId: "w1")
        return r
    }

    func test_410_clearsQueueAndStops() async {
        let r = await queuedRuntime()
        http.answers = [(410, ["error": "ended", "code": "window_ended"])]
        await r.uploadAll()
        await settle()
        XCTAssertEqual(queue.depth(windowId: "w1"), 0, "the window's queue is deleted")
        XCTAssertEqual(r.window("w1")?.stopped, true)
        XCTAssertTrue(manager.regions.isEmpty)
        XCTAssertEqual(http.batches.count, 1, "nothing more is sent after 410")
    }

    func test_401_keepsQueue_untilNewToken() async {
        let r = await queuedRuntime()
        http.answers = [(401, ["error": "expired", "code": "token_expired"])]
        await r.uploadAll()
        XCTAssertEqual(queue.depth(windowId: "w1"), 1, "the queue is kept")
        await r.uploadAll()
        XCTAssertEqual(http.batches.count, 1, "no upload with the refused token")
        tokens.save(AddressToken(token: "obs_new", tokenType: "observation", windowId: "w1", expiresAt: nil, firstSeenAt: now, apiBaseURL: "https://api.test"))
        await r.uploadAll()
        XCTAssertEqual(http.batches.count, 2)
        XCTAssertEqual(http.batches.last?.value(forHTTPHeaderField: "Authorization"), "Bearer obs_new")
        XCTAssertEqual(queue.depth(windowId: "w1"), 0)
    }

    /// A 401 can pass (a proxy, a deploy): the same token is tried again
    /// after 15 minutes, the upload task is asked for then, the queue is
    /// kept throughout, the status says why nothing goes, and a 200 clears it.
    func test_401_retriedAfterBackoff_thenOkClears() async throws {
        let r = await queuedRuntime()
        http.answers = [(401, ["error": "unauthorized", "code": "token_invalid"])]
        await r.uploadAll()
        let halted = try XCTUnwrap(r.window("w1"))
        XCTAssertEqual(halted.haltedToken, "obs_abc")
        XCTAssertEqual(halted.haltedAt, now)
        XCTAssertEqual(halted.refusals, 1)
        XCTAssertEqual(scheduler.pending[ObservationCapability.uploadTaskId] ?? nil, now.addingTimeInterval(900), "the upload task wakes for the retry")
        XCTAssertEqual(r.status(windowId: "w1").notWorking, ObservationRuntime.tokenRefusedReason)
        XCTAssertEqual(queue.depth(windowId: "w1"), 1, "the queue is kept")

        now = now.addingTimeInterval(899)
        await r.uploadAll()
        XCTAssertEqual(http.batches.count, 1, "not before the backoff")

        now = now.addingTimeInterval(2)
        await r.uploadAll()
        XCTAssertEqual(http.batches.count, 2)
        XCTAssertEqual(http.batches.last?.value(forHTTPHeaderField: "Authorization"), "Bearer obs_abc", "the same token")
        XCTAssertEqual(queue.depth(windowId: "w1"), 0)
        let cleared = try XCTUnwrap(r.window("w1"))
        XCTAssertNil(cleared.haltedToken)
        XCTAssertNil(cleared.haltedAt)
        XCTAssertEqual(cleared.refusals, 0)
        XCTAssertNil(r.status(windowId: "w1").notWorking)
    }

    /// 401s in a row back off 15 minutes, 1 hour, 6 hours, then 24 hours.
    func test_401_backoffGrows() async throws {
        let r = await queuedRuntime()
        var expected: [TimeInterval] = []
        for delay: TimeInterval in [900, 3600, 21_600, 86_400, 86_400] {
            http.answers = [(401, ["code": "token_invalid"])]
            await r.uploadAll()
            XCTAssertEqual(scheduler.pending[ObservationCapability.uploadTaskId] ?? nil, now.addingTimeInterval(delay))
            expected.append(delay)
            now = now.addingTimeInterval(delay)
        }
        XCTAssertEqual(r.window("w1")?.refusals, expected.count)
        XCTAssertEqual(http.batches.count, expected.count, "one try per backoff")
        XCTAssertEqual(queue.depth(windowId: "w1"), 1)
        XCTAssertEqual(ObservationBackoff.refusedDelay(refusals: 0), 900)
    }

    /// Every launch or relaunch tries a refused token once, whatever its
    /// backoff; the halt survives the relaunch (it is stored).
    func test_401_launchRetriesAtOnce() async throws {
        let first = await queuedRuntime()
        http.answers = [(401, ["code": "token_invalid"])]
        await first.uploadAll()
        now = now.addingTimeInterval(60)

        let r = runtime()
        XCTAssertEqual(r.window("w1")?.haltedToken, "obs_abc", "stored")
        XCTAssertEqual(r.window("w1")?.refusals, 1)
        http.answers = [(401, ["code": "token_invalid"])]
        await r.sendLaunchHeartbeats(fix: nil)
        XCTAssertEqual(http.heartbeats.count, 1, "tried at launch inside the 15 minutes")
        XCTAssertEqual(r.window("w1")?.refusals, 2)
        XCTAssertEqual(scheduler.pending[ObservationCapability.uploadTaskId] ?? nil, now.addingTimeInterval(3600))

        now = now.addingTimeInterval(120)
        let relaunched = runtime()
        let recovered = await relaunched.sendLaunchHeartbeats(fix: nil)
        XCTAssertTrue(recovered)
        XCTAssertEqual(http.heartbeats.count, 2)
        XCTAssertNil(relaunched.window("w1")?.haltedToken)
        await relaunched.uploadAll()
        XCTAssertEqual(queue.depth(windowId: "w1"), 0, "the kept queue goes up")
    }

    /// A refused token that has expired is never tried again (nor
    /// scheduled); the queue stays.
    func test_401_expiredToken_stopsRetrying() async throws {
        tokens = AddressTokenStore(storage: InMemoryAddressSecretStorage(), now: { [weak self] in self?.now ?? Date() })
        let r = await queuedRuntime()
        tokens.save(AddressToken(token: "obs_abc", tokenType: "observation", windowId: "w1", expiresAt: now.addingTimeInterval(600),
                                 firstSeenAt: now, apiBaseURL: "https://api.test"))
        http.answers = [(401, ["code": "token_invalid"])]
        await r.uploadAll()
        XCTAssertNil(scheduler.pending[ObservationCapability.uploadTaskId] ?? nil, "no retry after the token expires")
        now = now.addingTimeInterval(3600)
        await r.uploadAll()
        await r.sendLaunchHeartbeats(fix: nil)
        XCTAssertEqual(http.batches.count, 1)
        XCTAssertTrue(http.heartbeats.isEmpty)
        XCTAssertEqual(queue.depth(windowId: "w1"), 1)
    }

    /// A refused token due a retry with nothing queued: a heartbeat asks.
    func test_401_retryWithEmptyQueue_probesWithAHeartbeat() async throws {
        let r = await queuedRuntime()
        http.answers = [(401, ["code": "token_invalid"])]
        await r.uploadAll()
        queue.deleteWindow("w1")
        now = now.addingTimeInterval(901)
        await r.uploadAll()
        XCTAssertEqual(http.heartbeats.count, 1)
        XCTAssertNil(r.window("w1")?.haltedToken)
    }

    func test_400_dropsBatch_andReportsIt() async throws {
        let r = await queuedRuntime()
        http.answers = [(400, ["error": "bad", "code": "invalid_request", "field": "bursts"])]
        await r.uploadAll()
        XCTAssertEqual(http.batches.count, 2, "the next batch goes at once")
        let second = ObsTestSupport.json(ObsTestSupport.gunzip(try XCTUnwrap(http.batches.last?.httpBody)))
        XCTAssertEqual((second["dropped"] as? [String: Any])?["readings"] as? Int, 1)
        XCTAssertEqual(second["seq"] as? Int, 2)
    }

    func test_413_resendsSmaller_and429_waits_andFailureBacksOff() async throws {
        let r = await queuedRuntime()
        queue.add(burst: ObservationWire.burst(trigger: "periodic", fixes: [ObsTestSupport.fix(at: now)], capturedAt: now)!, windowId: "w1")
        http.answers = [(413, ["code": "payload_too_large"])]
        await r.uploadAll()
        XCTAssertEqual(http.batches.count, 3, "413: the bursts go again in smaller batches")
        let retried = ObsTestSupport.json(ObsTestSupport.gunzip(try XCTUnwrap(http.batches[1].httpBody)))
        XCTAssertEqual((retried["bursts"] as? [Any])?.count, 1)

        queue.add(burst: ObservationWire.burst(trigger: "periodic", fixes: [ObsTestSupport.fix(at: now)], capturedAt: now)!, windowId: "w1")
        http.answers = [(429, ["code": "rate_limited", "retry_after": 120])]
        await r.uploadAll()
        XCTAssertEqual(r.window("w1")?.nextUploadAt, now.addingTimeInterval(120))
        XCTAssertEqual(scheduler.pending[ObservationCapability.uploadTaskId] ?? nil, now.addingTimeInterval(120))
        let before = http.batches.count
        await r.uploadAll()
        XCTAssertEqual(http.batches.count, before, "waits out retry_after")

        now = now.addingTimeInterval(121)
        http.answers = [(503, [:])]
        await r.uploadAll()
        XCTAssertEqual(r.window("w1")?.nextUploadAt, now.addingTimeInterval(60), "first failure: 1 minute")
        now = now.addingTimeInterval(61)
        http.answers = [(503, [:])]
        await r.uploadAll()
        XCTAssertEqual(r.window("w1")?.nextUploadAt, now.addingTimeInterval(120), "then 2")
        XCTAssertEqual(queue.depth(windowId: "w1"), 1, "nothing lost")
    }

    /// 409 idempotency_conflict (contract section 4, as revised): the batch
    /// is dropped, its readings reported in the next `dropped`.
    func test_409_dropsTheBatch_andReportsIt() async throws {
        let r = await queuedRuntime()
        http.answers = [(409, ["code": "idempotency_conflict"])]
        await r.uploadAll()
        XCTAssertEqual(http.batches.count, 2, "the drop count goes at once")
        let second = ObsTestSupport.json(ObsTestSupport.gunzip(try XCTUnwrap(http.batches[1].httpBody)))
        XCTAssertEqual((second["bursts"] as? [Any])?.count, 0, "the bursts are not sent again")
        XCTAssertEqual((second["dropped"] as? [String: Any])?["readings"] as? Int, 1)
        XCTAssertEqual(queue.depth(windowId: "w1"), 0)
    }

    /// 503 unavailable with retry_after: nothing stored; the same batch (same
    /// batch_id) goes again after retry_after, and collection goes on.
    func test_503_retriesTheSameBatchAfterRetryAfter() async throws {
        let r = await queuedRuntime()
        http.answers = [(503, ["error": "unavailable", "code": "unavailable", "retry_after": 30])]
        await r.uploadAll()
        XCTAssertEqual(r.window("w1")?.nextUploadAt, now.addingTimeInterval(30))
        XCTAssertEqual(scheduler.pending[ObservationCapability.uploadTaskId] ?? nil, now.addingTimeInterval(30))
        XCTAssertEqual(r.window("w1")?.isCollecting, true, "collection goes on")
        XCTAssertTrue(manager.visits)
        await r.uploadAll()
        XCTAssertEqual(http.batches.count, 1, "waits out retry_after")
        now = now.addingTimeInterval(31)
        await r.uploadAll()
        XCTAssertEqual(http.batches.count, 2)
        let ids = http.batches.map { ObsTestSupport.json(ObsTestSupport.gunzip($0.httpBody ?? Data()))["batch_id"] as? String }
        XCTAssertEqual(ids[0], ids[1], "the same batch_id")
        XCTAssertEqual(queue.depth(windowId: "w1"), 0)
    }

    /// A heartbeat's 429 never holds the batches back.
    func test_heartbeat429_doesNotDelayBatches() async {
        let r = await queuedRuntime()
        let token = tokens.load(windowId: "w1")!
        await r.handle(.rateLimited(600), windowId: "w1", token: token, batch: nil)
        await r.handle(.failed, windowId: "w1", token: token, batch: nil)
        XCTAssertNil(r.window("w1")?.nextUploadAt)
        await r.uploadAll()
        XCTAssertEqual(http.batches.count, 1)
    }

    func test_envelope_stop_retune_prompt_route() async throws {
        let r = await queuedRuntime()
        http.answers = [(200, ["command": "retune", "health": "working", "route": "passive",
                               "retune": ["geofence": ["centre": ["lat": 6.7, "lng": 3.4], "radius_m": 150]],
                               "prompts": [["notification_id": "n9", "title": "t", "body": "b", "time_zone": "UTC"]]])]
        await r.uploadAll()
        await settle()
        XCTAssertEqual(manager.regions[regionId]?.lat, 6.7, "the region moves to the new centre")
        XCTAssertNotNil(center.requests[ObservationRuntime.promptIdentifier(windowId: "w1", notificationId: "n9")])
        XCTAssertEqual(r.status(windowId: "w1").health, "working")

        queue.add(burst: ObservationWire.burst(trigger: "periodic", fixes: [ObsTestSupport.fix(at: now)], capturedAt: now)!, windowId: "w1")
        now = now.addingTimeInterval(11)
        http.answers = [(200, ["command": "continue", "health": "working", "route": "check_in"])]
        await r.uploadAll()
        await settle()
        XCTAssertFalse(manager.visits, "route check_in stops background collection")
        XCTAssertTrue(manager.regions.isEmpty)
        XCTAssertEqual(r.status(windowId: "w1").route, "check_in")
        XCTAssertNotNil(tokens.load(windowId: "w1"), "the token stays")
    }

    func test_envelopeStop_thenQueueStillUploads() async throws {
        let r = await queuedRuntime()
        queue.add(burst: ObservationWire.burst(trigger: "periodic", fixes: [ObsTestSupport.fix(at: now)], capturedAt: now)!, windowId: "w1")
        _ = queue.freezeBatch(windowId: "w1", maxReadings: 1, build: { id, seq, bursts, d, s in
            try ObservationBatch.body(batchId: id, windowId: "w1", seq: seq, pepperVersion: 1, bursts: bursts, dropped: d, droppedSince: s, heartbeat: [:])
        }, fits: { _ in true })
        http.answers = [(200, ["command": "stop", "stop_reason": "customer", "health": "working", "route": "passive"])]
        await r.uploadAll()
        await settle()
        XCTAssertEqual(r.window("w1")?.stopped, true)
        XCTAssertFalse(manager.significantChange)
        XCTAssertEqual(queue.depth(windowId: "w1"), 0, "what was queued is still uploaded and deleted on ack")
    }

    // MARK: After a stop (section 9: upload what is queued, except after 410)

    private func freezeOneByOne(_ n: Int) {
        for _ in 0..<n {
            queue.add(burst: ObservationWire.burst(trigger: "periodic", fixes: [ObsTestSupport.fix(at: now)], capturedAt: now)!, windowId: "w1")
            _ = queue.freezeBatch(windowId: "w1", maxReadings: 1, build: { id, seq, bursts, d, s in
                try ObservationBatch.body(batchId: id, windowId: "w1", seq: seq, pepperVersion: 1, bursts: bursts, dropped: d, droppedSince: s, heartbeat: [:])
            }, fits: { _ in true })
        }
    }

    /// More batches than one wake sends: the rest go from the upload task,
    /// which is asked for and not cancelled while the queue holds work.
    func test_stop_leftoverBatches_goFromTheUploadTask() async throws {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        freezeOneByOne(6)
        http.answers = [(200, ["command": "stop", "stop_reason": "customer", "health": "working", "route": "passive"])]
        await r.uploadAll()
        await settle()
        XCTAssertEqual(r.window("w1")?.stopped, true)
        XCTAssertGreaterThan(queue.depth(windowId: "w1"), 0, "more than one wake's worth")
        XCTAssertNotNil(scheduler.pending[ObservationCapability.uploadTaskId] ?? nil, "the upload task is asked for after the stop")
        XCTAssertNil(scheduler.pending[ObservationCapability.refreshTaskId] ?? nil, "collection itself is stopped")
        for _ in 0..<3 {
            now = now.addingTimeInterval(60)
            let task = FakeObsTask()
            await r.runUploadTask(task)
            XCTAssertEqual(task.completed, true)
            if queue.depth(windowId: "w1") == 0 { break }
        }
        XCTAssertEqual(queue.depth(windowId: "w1"), 0, "everything queued went up")
        XCTAssertEqual(http.batches.count, 6)
    }

    /// The person's Stop while offline: the upload backs off and is retried
    /// by the upload task, not dropped because nothing collects any more.
    func test_stop_thenFailure_schedulesTheUploadTask() async {
        let r = await queuedRuntime()
        http.fallback = (503, [:])
        r.stopAll(reason: "customer")
        await settle()
        XCTAssertEqual(http.batches.count, 1, "uploads what is queued at once")
        XCTAssertEqual(scheduler.pending[ObservationCapability.uploadTaskId] ?? nil, now.addingTimeInterval(60), "then backs off through the upload task")
        http.fallback = (200, ["command": "continue", "health": "working", "route": "passive"])
        now = now.addingTimeInterval(61)
        await r.runUploadTask(FakeObsTask())
        XCTAssertEqual(queue.depth(windowId: "w1"), 0)
    }

    /// A `stop` on a heartbeat alone still uploads what is queued.
    func test_heartbeatStop_uploadsTheQueue() async {
        let r = await queuedRuntime()
        http.answers = [(200, ["ack": NSNull(), "command": "stop", "stop_reason": "customer", "health": "working", "route": "passive"])]
        await r.sendLaunchHeartbeats(fix: nil)
        await settle()
        XCTAssertEqual(r.window("w1")?.stopped, true)
        XCTAssertEqual(http.batches.count, 1, "the queue goes up after the stop")
        XCTAssertEqual(queue.depth(windowId: "w1"), 0)
    }

    /// A retune that moves collect_until into the past stops the window and
    /// still uploads what is queued.
    /// Readings taken before the new end go up; any after it never leave
    /// the phone (bug 6).
    func test_collectUntilPassed_byRetune_uploadsTheQueue() async {
        let r = await queuedRuntime()
        let taken = now
        now = now.addingTimeInterval(600)
        http.answers = [(200, ["ack": NSNull(), "command": "retune", "health": "working", "route": "passive",
                               "retune": ["collect_until": CheckInCapture.isoString(taken.addingTimeInterval(60))]])]
        await r.sendLaunchHeartbeats(fix: nil)
        await settle()
        XCTAssertEqual(r.window("w1")?.stopped, true)
        XCTAssertEqual(r.window("w1")?.stopReason, "window_ended")
        XCTAssertEqual(http.batches.count, 1)
        XCTAssertEqual(queue.depth(windowId: "w1"), 0)
    }

    // MARK: Check-ins go on after route check_in (M5)

    private func pendingPrompt(_ id: String) -> UNNotificationRequest? {
        center.requests[ObservationRuntime.promptIdentifier(windowId: "w1", notificationId: id)]
    }

    /// Setup answers check_in: the check-in reminders and prompts it plans
    /// are kept, never deleted by the stop of what setup started.
    func test_adoptCheckIn_keepsItsPrompts() async {
        let r = runtime()
        _ = r.startForSetup()
        center.requests["ai.usesense.address.NT-CHECK-IN.w1"] = UNNotificationRequest(identifier: "ai.usesense.address.NT-CHECK-IN.w1", content: UNNotificationContent(), trigger: nil)
        r.adopt(answer(route: "check_in"), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        XCTAssertFalse(manager.visits)
        XCTAssertNotNil(pendingPrompt("n1"), "setup's prompt kept")
        XCTAssertNotNil(center.requests["ai.usesense.address.NT-CHECK-IN.w1"], "the Phase 1 check-in reminder kept")
    }

    /// The envelope moves the route to check_in: reminders and prompts stay,
    /// and the prompts in the same envelope are scheduled.
    func test_routeCheckIn_keepsRemindersAndPrompts() async {
        let r = await queuedRuntime()
        XCTAssertNotNil(pendingPrompt("n1"))
        center.requests["ai.usesense.address.NT-CHECK-IN.w1"] = UNNotificationRequest(identifier: "ai.usesense.address.NT-CHECK-IN.w1", content: UNNotificationContent(), trigger: nil)
        http.answers = [(200, ["command": "prompt", "health": "working", "route": "check_in",
                               "prompts": [["notification_id": "n9", "title": "t", "body": "b", "time_zone": "UTC"]]])]
        await r.uploadAll()
        await settle()
        XCTAssertEqual(r.status(windowId: "w1").route, "check_in")
        XCTAssertFalse(manager.visits)
        XCTAssertNotNil(pendingPrompt("n1"))
        XCTAssertNotNil(pendingPrompt("n9"))
        XCTAssertNotNil(center.requests["ai.usesense.address.NT-CHECK-IN.w1"])
    }

    /// Any other stop cancels first and schedules after: a prompt sent with
    /// the stop survives its own cancellation.
    func test_stopWithPrompt_cancelsThenSchedules() async {
        let r = await queuedRuntime()
        http.answers = [(200, ["command": "stop", "stop_reason": "customer", "health": "working", "route": "passive",
                               "prompts": [["notification_id": "n9", "title": "t", "body": "b", "time_zone": "UTC"]]])]
        await r.uploadAll()
        await settle()
        XCTAssertNil(pendingPrompt("n1"), "the window's earlier prompts are cancelled")
        XCTAssertNotNil(pendingPrompt("n9"), "the one sent with the stop is shown")
    }

    // MARK: App Attest counter order

    /// The assertion and the request it signs go under one gate: a batch
    /// makes no assertion while a check-in's request is still in flight.
    func test_batchAssertion_waitsForACheckInInFlight() async throws {
        let r = await queuedRuntime()
        var assertionsDuringCheckIn = -1
        let service = self.service!
        let checkIn = Task { () -> Void in
            await self.attestor.beginSend()
            _ = try? await service.generateAssertion("k", clientDataHash: Data([1]))
            try? await Task.sleep(nanoseconds: 300_000_000)
            assertionsDuringCheckIn = service.assertionHashes.count
            await self.attestor.endSend()
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        await r.uploadAll()
        await checkIn.value
        XCTAssertEqual(assertionsDuringCheckIn, 1, "no batch assertion while the check-in was in flight")
        XCTAssertEqual(service.assertionHashes.count, 2)
        XCTAssertEqual(http.batches.count, 1)
    }

    // MARK: Readings the server would drop (5 minutes after receipt, 15 before collect_from)

    /// A fix stamped more than 5 minutes ahead is not sent and counts in
    /// `dropped`; one within 5 minutes goes. Nothing is collected before
    /// collect_from, so nothing can be 15 minutes before it.
    func test_fixAheadOfTheClock_isDroppedAndCounted() async throws {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        await runWake(r, trigger: "significant_change",
                      fixes: [ObsTestSupport.fix(at: now), ObsTestSupport.fix(at: now.addingTimeInterval(4 * 60)), ObsTestSupport.fix(at: now.addingTimeInterval(6 * 60))])
        let body = ObsTestSupport.json(ObsTestSupport.gunzip(try XCTUnwrap(http.batches.first?.httpBody)))
        let bursts = try XCTUnwrap(body["bursts"] as? [[String: Any]])
        XCTAssertEqual(bursts.map(ObservationWire.readingCount), [2])
        XCTAssertEqual((body["dropped"] as? [String: Any])?["readings"] as? Int, 1)
        XCTAssertNotNil((body["dropped"] as? [String: Any])?["since"] as? String)
        // Before collect_from: no wake collects at all.
        now = CheckInCapture.date("2026-11-30T23:50:00Z")!
        let before = http.batches.count
        await r.wake(trigger: "significant_change", seed: [ObsTestSupport.fix(at: now)])
        XCTAssertEqual(queue.depth(windowId: "w1"), 0)
        XCTAssertEqual(http.batches.count, before)
    }

    /// A quiet-hours prompt waits for 07:00 Place time (NT-4); an expired one is not shown.
    func test_prompts_quietHoursAndExpiry() async throws {
        let r = runtime()
        now = CheckInCapture.date("2026-12-02T23:00:00Z")!
        await r.schedule(prompts: AddressLocalPrompt.decode(["prompts": [
            ["notification_id": "a", "title": "t", "body": "b", "time_zone": "UTC", "expires_at": "2026-12-03T12:00:00Z"],
            ["notification_id": "b", "title": "t", "body": "b", "time_zone": "UTC", "expires_at": "2026-12-03T06:00:00Z"],
        ]]), windowId: "w1")
        let a = try XCTUnwrap(center.requests[ObservationRuntime.promptIdentifier(windowId: "w1", notificationId: "a")])
        XCTAssertEqual((a.trigger as? UNCalendarNotificationTrigger)?.dateComponents.hour, 7)
        XCTAssertNil(center.requests[ObservationRuntime.promptIdentifier(windowId: "w1", notificationId: "b")], "expires before 07:00")
        let link = try XCTUnwrap(AddressReminderPlanner.link(fromUserInfo: a.content.userInfo))
        XCTAssertEqual(AddressPrompt.parseLocal(link)?.notificationId, "a", "a tap opens the progress screen")
    }

    /// The refresh task: a periodic wake, the next refresh asked, done.
    func test_refreshTask_wakesAndReschedules() async {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        scheduler.pending = [:]
        let task = FakeObsTask()
        let run = Task { await r.runRefreshTask(task) }
        await settle()
        await r.locationsDelivered([ObsTestSupport.fix(at: now)])
        await r.finishBurst()
        await run.value
        XCTAssertEqual(task.completed, true)
        XCTAssertNotNil(scheduler.pending[ObservationCapability.refreshTaskId] ?? nil)
    }
}

// MARK: - Place time zone, the unannounced slot and its countdown

@MainActor
final class ObservationPlaceTimeTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private func at(_ s: String) -> Date { CheckInCapture.date(s)! }
    private var now = CheckInCapture.date("2026-12-02T19:30:00Z")!
    private var manager = FakeObsLocationManager()
    private var center = FakeObsCenter()
    // The test clock, not the real one: the fixture token expires 2026-12-10.
    private lazy var tokens = AddressTokenStore(storage: InMemoryAddressSecretStorage(), now: { [unowned self] in self.now })
    private lazy var queue = ObsTestSupport.tempQueue(now: { [unowned self] in self.now })
    /// The zone each calendar was asked for.
    private var zonesAsked: [String?] = []

    private func runtime() -> ObservationRuntime {
        let http = FakeObsHTTP()
        http.fallback = (500, [:])
        let r = ObservationRuntime(manager: manager, scheduler: FakeObsScheduler(), motion: FakeObsMotion(), wifi: FakeObsWifi(), device: FakeObsDevice(),
                                   center: center, client: http.client, stateStore: ObservationStateStore(storage: InMemoryAddressSecretStorage()),
                                   tokens: tokens, makeQueue: { [weak self] in self?.queue },
                                   attestor: CheckInAttestor(service: nil, store: CheckInAttestationTests.memoryStore()))
        r.now = { [weak self] in self?.now ?? Date() }
        r.calendar = { [weak self] zone in
            self?.zonesAsked.append(zone)
            var c = Calendar(identifier: .gregorian)
            c.timeZone = zone.flatMap(TimeZone.init(identifier:)) ?? TimeZone(identifier: "UTC")!
            return c
        }
        r.burstTimer = { _ in try? await Task.sleep(nanoseconds: 30_000_000_000) }
        r.pause = { _ in }
        r.registerKey = { _, _, _ in }
        return r
    }

    private func answer(zone: String?, slot: String? = nil, endsAt: String = "2026-12-05T12:00:00Z") -> ObservationSetupAnswer {
        var raw: [String: Any] = [
            "window_id": "w1", "observation_token": "obs_abc", "route": "passive",
            "collect_from": "2026-12-01T00:00:00Z", "collect_until": endsAt, "ends_at": endsAt,
            "daily_period": ["start": "21:00", "end": "06:00"], "cadence": ["period_margin_minutes": 60],
            "geofence": ["centre": ["lat": 6.6, "lng": 3.35], "radius_m": 150], "pepper": "p",
        ]
        if let zone { raw["time_zone"] = zone }
        let a = ObservationSetupAnswer.decode(raw, fallbackWindowId: nil, profile: "home")!
        a.window.unannouncedSlotStart = slot
        return a
    }

    private func settle() async {
        for _ in 0..<30 { await Task.yield(); try? await Task.sleep(nanoseconds: 2_000_000) }
    }

    /// Contract section 3: time_zone in the answer and a retune; a zone iOS
    /// does not know is ignored.
    func test_timeZone_decodedAndRetuned() throws {
        XCTAssertEqual(answer(zone: "Africa/Lagos").window.timeZone, "Africa/Lagos")
        XCTAssertNil(answer(zone: "Not/AZone").window.timeZone)
        XCTAssertNil(answer(zone: nil).window.timeZone)
        var w = answer(zone: "Africa/Lagos").window
        let e = try XCTUnwrap(ObservationEnvelope.decode(["command": "retune", "retune": ["time_zone": "Europe/London"], "route": "passive"]))
        _ = e.apply(to: &w)
        XCTAssertEqual(w.timeZone, "Europe/London")
        let stored = try XCTUnwrap(ObservationWindow(stored: w.stored))
        XCTAssertEqual(stored.timeZone, "Europe/London")
    }

    /// The daily period is read in the Place's zone from the setup answer,
    /// not the phone's, and not a prompt's: 19:30Z is 20:30 in Lagos, inside
    /// 21:00 to 06:00 with the hour's margin; in UTC it is outside.
    func test_dailyPeriod_readInThePlacesZone() async {
        let r = runtime()
        tokens.save(AddressToken(token: "obs_abc", tokenType: "observation", windowId: "w1", expiresAt: nil, firstSeenAt: now,
                                 apiBaseURL: "https://api.test", placeTimeZone: "UTC"))
        r.adopt(answer(zone: "Africa/Lagos"), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        await r.finishBurst() // the setup reading's burst
        await settle()
        zonesAsked = []
        await r.wake(trigger: "significant_change", seed: (0..<5).map { _ in ObsTestSupport.fix(at: now) })
        XCTAssertEqual(zonesAsked.first ?? nil, "Africa/Lagos", "the window's zone first")
        XCTAssertEqual(queue.depth(windowId: "w1") + (queue.frozenBatch(windowId: "w1")?.readings ?? 0) > 0, true, "collected at 20:30 Place time")
        // Without a time_zone the prompt's zone (then the phone's) is the fallback.
        let w = ObservationWindow(windowId: "w1", route: "passive")
        zonesAsked = []
        _ = r.placeCalendar(w)
        XCTAssertEqual(zonesAsked, ["UTC"])
    }

    /// Shops (contract section 3, WP 27): daily_periods per weekday decide the
    /// gating in Place time, closed days collect only on region and visit
    /// events, and a period past midnight carries into the next day.
    func test_dailyPeriods_perWeekday() throws {
        var lagos = Calendar(identifier: .gregorian)
        lagos.timeZone = TimeZone(identifier: "Africa/Lagos")!
        let a = ObservationSetupAnswer.decode([
            "window_id": "w1", "observation_token": "obs", "route": "passive", "time_zone": "Africa/Lagos",
            "collect_from": "2026-11-01T00:00:00Z", "collect_until": "2026-12-31T00:00:00Z", "cadence": ["period_margin_minutes": 60],
            "daily_period": ["start": "09:00", "end": "17:00"],
            "daily_periods": ["mon": [["start": "09:00", "end": "17:00"]], "tue": [], "wed": [], "thu": [], "fri": [["start": "18:00", "end": "02:00"]],
                              "sat": [["start": "10:00", "end": "11:00"], ["start": "15:00", "end": "18:00"]], "sun": []],
        ], fallbackWindowId: nil, profile: "shop")!
        let w = a.window
        // 2026-11-30 is a Monday; times below are UTC, Lagos is UTC+1.
        XCTAssertTrue(w.allows(trigger: "periodic", at: at("2026-11-30T09:00:00Z"), calendar: lagos), "Monday 10:00")
        XCTAssertFalse(w.allows(trigger: "periodic", at: at("2026-12-01T09:00:00Z"), calendar: lagos), "Tuesday: closed, though daily_period would allow it")
        XCTAssertTrue(w.allows(trigger: "geofence_enter", at: at("2026-12-01T09:00:00Z"), calendar: lagos), "arrival still counts on a closed day")
        XCTAssertTrue(w.allows(trigger: "periodic", at: at("2026-12-05T00:30:00Z"), calendar: lagos), "Saturday 01:30: Friday's period past midnight")
        XCTAssertFalse(w.allows(trigger: "periodic", at: at("2026-12-05T03:30:00Z"), calendar: lagos), "Saturday 04:30: after it and its margin")
        XCTAssertFalse(w.allows(trigger: "periodic", at: at("2026-12-05T12:00:00Z"), calendar: lagos), "Saturday 13:00: after 11:00 + 1 h, before 15:00 - 1 h")
        XCTAssertTrue(w.allows(trigger: "periodic", at: at("2026-12-05T16:00:00Z"), calendar: lagos), "Saturday 17:00")
        let stored = try XCTUnwrap(ObservationWindow(stored: w.stored))
        XCTAssertEqual(stored.dailyPeriods?[7], [DailyPeriod(start: "10:00", end: "11:00"), DailyPeriod(start: "15:00", end: "18:00")])
        let e = try XCTUnwrap(ObservationEnvelope.decode(["command": "retune", "route": "passive", "retune": ["daily_periods": ["tue": [["start": "08:00", "end": "12:00"]]]]]))
        var r = w
        _ = e.apply(to: &r)
        XCTAssertTrue(r.allows(trigger: "periodic", at: at("2026-12-01T09:00:00Z"), calendar: lagos), "retuned: Tuesday open")
        // A retune that leaves daily_periods out keeps them; null clears them,
        // and the one daily_period decides again.
        _ = try XCTUnwrap(ObservationEnvelope.decode(["command": "retune", "route": "passive", "retune": ["cadence": ["still_seconds": 600]]])).apply(to: &r)
        XCTAssertNotNil(r.dailyPeriods, "absent: kept")
        _ = try XCTUnwrap(ObservationEnvelope.decode(["command": "retune", "route": "passive", "retune": ["daily_periods": NSNull()]])).apply(to: &r)
        XCTAssertNil(r.dailyPeriods, "null: cleared")
        XCTAssertNil(try XCTUnwrap(ObservationWindow(stored: r.stored)).dailyPeriods, "and stored cleared")
        XCTAssertTrue(r.allows(trigger: "periodic", at: at("2026-12-01T09:00:00Z"), calendar: lagos), "Tuesday 10:00 inside daily_period 09:00 to 17:00")
        XCTAssertFalse(r.allows(trigger: "periodic", at: at("2026-12-01T20:00:00Z"), calendar: lagos), "Tuesday 21:00: outside daily_period")
    }

    /// RE-24: the slot is picked inside the check-in slots, whole hours that fit.
    func test_slotChoices_insideTheCheckInSlots() {
        XCTAssertEqual(UnannouncedCheckIn.starts(in: UnannouncedCheckIn.homeSlots, hours: 3), ["18:00", "19:00", "20:00", "05:00"])
        XCTAssertEqual(UnannouncedCheckIn.starts(in: [DailyPeriod(start: "09:30", end: "17:00")], hours: 3), ["10:00", "11:00", "12:00", "13:00", "14:00"])
        XCTAssertEqual(UnannouncedCheckIn.starts(in: [DailyPeriod(start: "22:00", end: "02:00")], hours: 3), ["22:00", "23:00"], "across midnight")
        let spec = ObservationActionSpec.decode(["kind": "capture", "capture": "observation", "observationConfig": [
            "profile": "shop", "unannounced_check_in": ["slot_hours": 3], "check_in_slots": [["start": "08:00", "end": "12:00"]]]])
        XCTAssertEqual(UnannouncedCheckIn.choices(spec: spec, hours: 3), ["08:00", "09:00"])
    }

    /// Contract section 1 (final): the slots and the zone come inside
    /// `unannounced_check_in`, exactly as the server sends them.
    func test_unannouncedConfig_serverShape() async throws {
        func spec(_ profile: String, _ slots: [[String: String]]) -> ObservationActionSpec {
            ObservationActionSpec.decode(["kind": "capture", "capture": "observation", "toolId": "residency_digital", "window_id": "w1",
                                          "observationConfig": ["profile": profile, "background_ready": true, "routes": ["passive", "check_in"],
                                                                "check_in_slots": [["start": "01:00", "end": "02:00"]],
                                                                "unannounced_check_in": ["slot_hours": 3, "check_in_slots": slots, "time_zone": "Africa/Lagos"]],
                                          "fallback": ["kind": "capture", "capture": "check_in", "toolId": "residency_digital", "window_id": "w1"]])
        }
        let home = spec("home", [["start": "18:00", "end": "23:00"], ["start": "05:00", "end": "08:00"]])
        XCTAssertEqual(home.checkInSlots, [DailyPeriod(start: "18:00", end: "23:00"), DailyPeriod(start: "05:00", end: "08:00")], "the nested slots win")
        XCTAssertEqual(home.unannouncedTimeZone, "Africa/Lagos")
        XCTAssertEqual(UnannouncedCheckIn.choices(spec: home, hours: 3), ["18:00", "19:00", "20:00", "05:00"])
        let shop = spec("shop", [["start": "08:00", "end": "18:00"]])
        XCTAssertEqual(UnannouncedCheckIn.choices(spec: shop, hours: 3), ["08:00", "09:00", "10:00", "11:00", "12:00", "13:00", "14:00", "15:00"])
        XCTAssertEqual(UnannouncedCheckIn.starts(in: [DailyPeriod(start: "20:00", end: "20:00")], hours: 3).count, 22, "end at its start: a full day")
        XCTAssertEqual(UnannouncedCheckIn.starts(in: [DailyPeriod(start: "22:00", end: "06:00")], hours: 3), ["22:00", "23:00", "00:00", "01:00", "02:00", "03:00"])
        // The window takes the config's zone when the answer names none.
        var adopted: ObservationSetupAnswer?
        let flow = ObservationSetupFlow(spec: home, source: FakePermissionSource(),
                                        present: { if case .slot(_, let starts) = $0 { return .slot(starts[1]) }; return .primary },
                                        recordConsent: { _ in true },
                                        callSetup: { _ in ["window_id": "w1", "observation_token": "obs", "route": "passive"] },
                                        startMonitoring: { ObservationMonitoring() }, adopt: { a, _ in adopted = a }, device: [:], capabilities: [])
        _ = await flow.run()
        XCTAssertEqual(adopted?.window.timeZone, "Africa/Lagos")
        XCTAssertEqual(adopted?.window.unannouncedSlotStart, "19:00")
    }

    /// Setup shows the picker with those choices and sends the start.
    func test_setup_picksSlot_andSendsIt() async throws {
        let source = FakePermissionSource()
        var shown: ObservationSetupFlow.Screen?
        var body: [String: Any] = [:]
        var adopted: ObservationSetupAnswer?
        let spec = ObservationActionSpec.decode(["kind": "capture", "capture": "observation", "window_id": "w1",
                                                 "observationConfig": ["profile": "home", "background_ready": true, "unannounced_check_in": ["slot_hours": 3]]])
        let flow = ObservationSetupFlow(
            spec: spec, source: source,
            present: { screen in if case .slot = screen { shown = screen; return .slot("19:00") }; return .primary },
            recordConsent: { _ in true },
            callSetup: { b in body = b; return ["window_id": "w1", "observation_token": "obs", "route": "passive"] },
            startMonitoring: { ObservationMonitoring() },
            adopt: { a, _ in adopted = a }, device: [:], capabilities: [])
        _ = await flow.run()
        XCTAssertEqual(shown, .slot(hours: 3, starts: ["18:00", "19:00", "20:00", "05:00"]))
        XCTAssertEqual(body["unannounced_slot_start"] as? String, "19:00")
        XCTAssertEqual(adopted?.window.unannouncedSlotStart, "19:00")
    }

    /// RE-24: a reminder at the slot's start, Place time, each remaining day;
    /// kept on a route change to check-ins, gone on any other stop.
    func test_slotReminders_eachRemainingDay_inPlaceTime() async throws {
        let r = runtime()
        r.adopt(answer(zone: "Africa/Lagos", slot: "19:00"), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        let ids = center.requests.keys.filter { $0.hasPrefix(ObservationRuntime.slotPrefix) }.sorted()
        // Now is 20:30 Lagos on the 2nd: the 3rd and 4th remain (ends 13:00 Lagos on the 5th).
        XCTAssertEqual(ids, ["ai.usesense.address-slot.20261203.w1", "ai.usesense.address-slot.20261204.w1"])
        let trigger = try XCTUnwrap(center.requests[ids[0]]?.trigger as? UNCalendarNotificationTrigger)
        XCTAssertEqual(trigger.dateComponents.hour, 19)
        XCTAssertEqual(trigger.dateComponents.timeZone?.identifier, "Africa/Lagos")
        await r.stopCollection(windowId: "w1", reason: "route_check_in", upload: false).value
        await settle()
        XCTAssertEqual(center.requests.keys.filter { $0.hasPrefix(ObservationRuntime.slotPrefix) }.count, 2, "check-ins go on")
        r.stopAll(reason: "customer")
        await r.stopCollection(windowId: "w1", reason: "customer", upload: false).value
        await settle()
        XCTAssertTrue(center.requests.keys.filter { $0.hasPrefix(ObservationRuntime.slotPrefix) }.isEmpty)
    }

    /// SDK-35: 20 minutes from the first opening, never past the prompt's
    /// expiry; opening again never restarts them.
    func test_countdown_twentyMinutesFromFirstOpening() {
        let r = runtime()
        r.adopt(answer(zone: "Africa/Lagos"), apiBaseURL: URL(string: "https://api.test")!)
        let first = r.openUnannounced(windowId: "w1", notificationId: "n1", expiresAt: nil)
        XCTAssertEqual(first, now.addingTimeInterval(1200))
        now = now.addingTimeInterval(600)
        XCTAssertEqual(r.openUnannounced(windowId: "w1", notificationId: "n1", expiresAt: nil), first, "reopening does not restart")
        XCTAssertEqual(r.openUnannounced(windowId: "w1", notificationId: "n2", expiresAt: now.addingTimeInterval(300)), now.addingTimeInterval(300),
                       "inside the 2 hours the server allows")
    }

    /// NT-4: the unannounced prompt is exempt from quiet hours and opens the countdown.
    func test_unannouncedPrompt_notHeldForQuietHours() async throws {
        let r = runtime()
        now = at("2026-12-02T23:30:00Z")
        await r.schedule(prompts: AddressLocalPrompt.decode(["prompts": [
            ["notification_id": "u1", "template": "NT-UNANNOUNCED", "title": "Please check in now", "body": "b", "time_zone": "UTC"],
        ]]), windowId: "w1")
        let request = try XCTUnwrap(center.requests[ObservationRuntime.promptIdentifier(windowId: "w1", notificationId: "u1")])
        XCTAssertTrue(request.trigger is UNTimeIntervalNotificationTrigger, "shown now, not at 07:00")
        let link = try XCTUnwrap(AddressReminderPlanner.link(fromUserInfo: request.content.userInfo))
        XCTAssertEqual(AddressPrompt.parseLocal(link)?.action, "unannounced")
    }

    /// The progress screen starts the countdown when opened from that prompt
    /// and refuses to submit once it is over.
    func test_progressModel_countdownGatesTheSubmit() {
        let model = AddressProgressModel(module: AddressModule())
        XCTAssertTrue(model.insideCountdown, "no countdown: nothing to gate")
        let opened = AddressPrompt(notificationId: "u1", action: "unannounced", windowId: "w1", claimId: nil, exchangeCode: nil)
        model.startCountdown(opened: opened, taken: [], windowId: "w1")
        let deadline = try? XCTUnwrap(model.countdownDeadline)
        XCTAssertEqual(deadline.map { $0.timeIntervalSinceNow } ?? 0, 1200, accuracy: 5)
        XCTAssertTrue(model.insideCountdown)
        let model2 = AddressProgressModel(module: AddressModule())
        model2.startCountdown(opened: nil, taken: AddressLocalPrompt.decode(["prompts": [
            ["notification_id": "u2", "template": "NT-UNANNOUNCED", "title": "t", "body": "b", "expires_at": CheckInCapture.isoString(Date().addingTimeInterval(-1))],
        ]]), windowId: "w1")
        XCTAssertFalse(model2.insideCountdown, "past the prompt's own expiry: no submit")
        let plain = AddressProgressModel(module: AddressModule())
        plain.startCountdown(opened: AddressPrompt(notificationId: "x", action: "check_in", windowId: "w1", claimId: nil, exchangeCode: nil), taken: [], windowId: "w1")
        XCTAssertNil(plain.countdownDeadline, "an ordinary check-in has no countdown")
    }
}

// MARK: - The run's attested app (contract section 2)

final class RunAppAttestKeyTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    /// A face capture already attested the key: its stored original
    /// attestation goes to the run route as is, no new attestKey.
    func test_storedAttestation_isRegisteredUnderTheRun() async {
        let service = FakeAttestService()
        let store = CheckInAttestationTests.memoryStore()
        store.setKeyId("a2V5LWlkLTAwMDE=")
        store.setAttestation(Data("face-attestation".utf8))
        var sent: [(String, String)] = []
        await CheckInAttestor(service: service, store: store).registerForRun { sent.append(($0, $1)) }
        XCTAssertEqual(sent.map(\.0), ["a2V5LWlkLTAwMDE="])
        XCTAssertEqual(sent.first?.1, Data("face-attestation".utf8).base64EncodedString())
        XCTAssertTrue(service.attestHashes.isEmpty, "no second attestation of the key")
    }

    /// None stored: the key is attested now (and kept), then registered.
    func test_noStoredAttestation_attestsAndRegisters() async {
        let service = FakeAttestService()
        let store = CheckInAttestationTests.memoryStore()
        var sent: [(String, String)] = []
        await CheckInAttestor(service: service, store: store).registerForRun { sent.append(($0, $1)) }
        XCTAssertEqual(service.attestHashes.count, 1)
        XCTAssertEqual(sent.first?.1, Data("attestation".utf8).base64EncodedString())
        XCTAssertNotNil(store.attestation, "kept as the key's one attestation")
    }

    /// The route failing, or no App Attest: setup simply goes on.
    func test_failureOrUnsupported_returns() async {
        let service = FakeAttestService()
        await CheckInAttestor(service: service, store: CheckInAttestationTests.memoryStore()).registerForRun { _, _ in
            throw FlowError(code: .networkUnavailable, message: "offline")
        }
        service.isSupported = false
        var called = false
        await CheckInAttestor(service: service, store: CheckInAttestationTests.memoryStore()).registerForRun { _, _ in called = true }
        XCTAssertFalse(called)
    }
}

// MARK: - Keep-alive (Dec 2026 prod night: iOS ended the suspended app)

final class FakeObsKeepAlive: ObservationKeepAliving {
    var isAvailable = true
    var isRunning = false
    var starts = 0
    var stops = 0
    var releases = 0
    func start() { if !isRunning { starts += 1 }; isRunning = true }
    func stop() { if isRunning { stops += 1 }; isRunning = false }
    func releaseInherited() { if !isRunning { releases += 1 } }
}

@MainActor
final class ObservationKeepAliveTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private var now = CheckInCapture.date("2026-12-02T22:30:00Z")!
    private var manager = FakeObsLocationManager()
    private var keepAlive = FakeObsKeepAlive()
    private lazy var tokens = AddressTokenStore(storage: InMemoryAddressSecretStorage(), now: { [unowned self] in self.now })
    private lazy var queue = ObsTestSupport.tempQueue(now: { [unowned self] in self.now })

    private func runtime() -> ObservationRuntime {
        let http = FakeObsHTTP()
        http.fallback = (500, [:])
        let r = ObservationRuntime(manager: manager, scheduler: FakeObsScheduler(), motion: FakeObsMotion(), wifi: FakeObsWifi(), device: FakeObsDevice(),
                                   center: FakeObsCenter(), client: http.client, stateStore: ObservationStateStore(storage: InMemoryAddressSecretStorage()),
                                   tokens: tokens, makeQueue: { [weak self] in self?.queue },
                                   attestor: CheckInAttestor(service: nil, store: CheckInAttestationTests.memoryStore()),
                                   keepAlive: keepAlive)
        r.now = { [weak self] in self?.now ?? Date() }
        r.calendar = { _ in
            var c = Calendar(identifier: .gregorian)
            c.timeZone = TimeZone(identifier: "UTC")!
            return c
        }
        r.burstTimer = { _ in }
        r.pause = { _ in }
        r.registerKey = { _, _, _ in }
        return r
    }

    private func answer(route: String = "passive") -> ObservationSetupAnswer {
        let raw: [String: Any] = [
            "window_id": "w1", "observation_token": "obs_abc", "route": route,
            "collect_from": "2026-12-01T00:00:00Z", "collect_until": "2026-12-05T12:00:00Z", "ends_at": "2026-12-05T12:00:00Z",
            "daily_period": ["start": "21:00", "end": "06:00"], "cadence": ["period_margin_minutes": 60],
            "geofence": ["centre": ["lat": 6.6, "lng": 3.35], "radius_m": 150], "pepper": "p", "time_zone": "UTC",
        ]
        return ObservationSetupAnswer.decode(raw, fallbackWindowId: nil, profile: "home")!
    }

    private func settle() async {
        for _ in 0..<30 { await Task.yield(); try? await Task.sleep(nanoseconds: 2_000_000) }
    }

    func test_passiveWindow_opensSession_stopClosesIt() async {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        XCTAssertTrue(keepAlive.isRunning)
        r.stopCollection(windowId: "w1", reason: "user_stopped", upload: false)
        XCTAssertFalse(keepAlive.isRunning)
        await settle()
    }

    func test_noLocationMode_orNoAlways_noSession() async {
        keepAlive.isAvailable = false
        var r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        XCTAssertEqual(keepAlive.starts, 0)
        keepAlive = FakeObsKeepAlive()
        manager.authorization = .whenInUse
        r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        XCTAssertEqual(keepAlive.starts, 0)
        await settle()
    }

    func test_checkInRoute_noSession() async {
        let r = runtime()
        r.adopt(answer(route: "check_in"), apiBaseURL: URL(string: "https://api.test")!)
        XCTAssertFalse(keepAlive.isRunning)
        await settle()
    }

    func test_pastCollectUntil_tickClosesSession() async {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        now = CheckInCapture.date("2026-12-05T12:00:01Z")!
        await r.keepAliveTick()
        XCTAssertFalse(keepAlive.isRunning)
    }

    func test_tick_takesBurstOnlyInsideTheNight() async {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        now = CheckInCapture.date("2026-12-03T14:00:00Z")!
        let before = manager.locationRequests
        await r.keepAliveTick()
        XCTAssertEqual(manager.locationRequests, before, "no burst at 14:00")
        now = CheckInCapture.date("2026-12-04T01:30:00Z")!
        await r.keepAliveTick()
        XCTAssertGreaterThan(manager.locationRequests, before, "a burst at 01:30")
        XCTAssertTrue(keepAlive.isRunning)
    }

    /// Dec 2026 phone test: a session an earlier process left open kept the
    /// location indicator on for days after the check ended. A launch with
    /// nothing to collect closes it.
    func test_launch_withNothingToCollect_releasesInheritedSession() async {
        let r = runtime()
        r.configure(launchedForLocation: true)
        XCTAssertEqual(keepAlive.releases, 1)
        XCTAssertFalse(keepAlive.isRunning)
        await settle()
    }

    func test_launch_withNothingToCollect_endsLeftoverMonitors() async {
        manager.visits = true
        manager.significantChange = true
        manager.startMonitoringRegion(id: ObservationRuntime.regionPrefix + "old", lat: 6.6, lng: 3.35, radiusM: 150)
        manager.startMonitoringRegion(id: "host.region", lat: 6.6, lng: 3.35, radiusM: 150)
        let r = runtime()
        r.configure(launchedForLocation: true)
        XCTAssertFalse(manager.visits)
        XCTAssertFalse(manager.significantChange)
        XCTAssertEqual(manager.regionIdentifiers, ["host.region"])
        await settle()
    }

    func test_launch_afterTheServerEndedTheWindow_releasesInheritedSession() async {
        var r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        r.stopCollection(windowId: "w1", reason: "window_ended", upload: false)
        await settle()
        keepAlive = FakeObsKeepAlive()
        r = runtime()
        r.configure(launchedForLocation: true)
        XCTAssertEqual(keepAlive.releases, 1)
        XCTAssertEqual(keepAlive.starts, 0)
        await settle()
    }

    func test_launch_whileCollecting_keepsTheSession() async {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        r.configure(launchedForLocation: true)
        XCTAssertEqual(keepAlive.releases, 0)
        XCTAssertTrue(keepAlive.isRunning)
        await settle()
    }

    /// A window whose token is gone never sends, so it never hears the 410
    /// that ends it. It stops, and the session closes.
    func test_tokenGone_stopsTheWindowAndClosesTheSession() async {
        let r = runtime()
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        XCTAssertTrue(keepAlive.isRunning)
        tokens.clear()
        await r.keepAliveTick()
        XCTAssertFalse(keepAlive.isRunning)
        XCTAssertEqual(r.window("w1")?.stopped, true)
        XCTAssertEqual(r.window("w1")?.stopReason, "token_lost")
    }

    /// Dec 2026 prod night: a burst every 30 minutes drained the battery.
    /// A tick takes a burst only when the last reading is 2 hours old.
    func test_tick_takesBurstOnlyWhenLastReadingIsTwoHoursOld() async {
        let r = runtime()
        // Each burst gets one fix before its timer ends it.
        r.burstTimer = { [weak r, unowned self] _ in await r?.locationsDelivered([ObsTestSupport.fix(at: self.now)]) }
        r.adopt(answer(), apiBaseURL: URL(string: "https://api.test")!)
        await settle()
        let night = CheckInCapture.date("2026-12-04T00:00:00Z")!
        now = night
        await r.keepAliveTick()
        let afterFirst = manager.locationRequests
        XCTAssertGreaterThan(afterFirst, 0, "first tick of the night takes a burst")
        // 30 and 90 minutes later: the last reading is too recent.
        for minutes in [30.0, 90.0] {
            now = night.addingTimeInterval(minutes * 60)
            await r.keepAliveTick()
            XCTAssertEqual(manager.locationRequests, afterFirst, "no burst \(Int(minutes)) minutes after a reading")
        }
        // 2 hours after the reading: a burst again.
        now = night.addingTimeInterval(ObservationRuntime.keepAliveBurstSeconds)
        await r.keepAliveTick()
        XCTAssertGreaterThan(manager.locationRequests, afterFirst, "a burst 2 hours later")
    }
}
