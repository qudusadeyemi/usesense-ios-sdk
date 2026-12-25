import XCTest
@_spi(UseSenseAddress) @testable import UseSenseSDK

// UPLOAD-v1 section 9: the queue (2 at once), retry and backoff, 429, the
// idle timeout, offline pause and resume, needsRetake vs failed, the
// progress mapping, image prep and the copy.

/// The system clock for the watchdog's short ticks; every other sleep (the
/// backoff) is recorded and returns at once.
final class RecordingClock: UploadClock, @unchecked Sendable {
    let tick: TimeInterval
    private let lock = NSLock()
    private var _waits: [TimeInterval] = []
    init(tick: TimeInterval) { self.tick = tick }
    var waits: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return _waits }
    func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    func sleep(_ seconds: TimeInterval) async throws {
        if seconds == tick {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        } else {
            lock.lock(); _waits.append(seconds); lock.unlock()
            await Task.yield()
        }
    }
}

final class FakePathMonitor: UploadPathMonitor, @unchecked Sendable {
    private let lock = NSLock()
    private var online: Bool
    private var waiters: [CheckedContinuation<Void, Never>] = []
    init(online: Bool = true) { self.online = online }
    var isOnline: Bool { lock.lock(); defer { lock.unlock() }; return online }
    func waitUntilOnline() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if online { lock.unlock(); c.resume(); return }
            waiters.append(c)
            lock.unlock()
        }
    }
    func set(_ value: Bool) {
        lock.lock()
        online = value
        let ready = value ? waiters : []
        if value { waiters = [] }
        lock.unlock()
        ready.forEach { $0.resume() }
    }
}

/// A transport answering from a script, one entry per attempt.
final class ScriptedHTTP: UploadHTTP, @unchecked Sendable {
    enum Step {
        case status(Int, headers: [String: String] = [:], body: [String: Any] = [:])
        case noResponse
        /// Never answers; reports no bytes (until cancelled).
        case hang
        /// Sends the body in steps over `seconds`, then answers 200.
        case slow(seconds: TimeInterval)
        /// Sends the whole body, then never answers (the server checking).
        case sentThenHang
    }

    private let lock = NSLock()
    private var steps: [Step]
    private(set) var requests: [URLRequest] = []
    private var concurrent = 0
    private(set) var maxConcurrent = 0

    init(_ steps: [Step]) { self.steps = steps }

    var calls: Int { lock.lock(); defer { lock.unlock() }; return requests.count }
    var keys: [String?] { lock.lock(); defer { lock.unlock() }; return requests.map { $0.value(forHTTPHeaderField: "Idempotency-Key") } }

    func send(_ request: URLRequest, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> (Data, HTTPURLResponse) {
        lock.lock()
        requests.append(request)
        let step = steps.isEmpty ? .status(200) : steps.removeFirst()
        concurrent += 1
        maxConcurrent = max(maxConcurrent, concurrent)
        lock.unlock()
        defer { lock.lock(); concurrent -= 1; lock.unlock() }
        let total = Int64(request.httpBody?.count ?? 10)
        switch step {
        case .status(let code, let headers, let body):
            progress(total, total)
            let data = try JSONSerialization.data(withJSONObject: body)
            return (data, HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: headers)!)
        case .noResponse:
            throw URLError(.networkConnectionLost)
        case .sentThenHang:
            progress(total, total)
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
            throw URLError(.cancelled)
        case .hang:
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 5_000_000) }
            throw URLError(.cancelled)
        case .slow(let seconds):
            for i in 1...10 {
                try await Task.sleep(nanoseconds: UInt64(seconds / 10 * 1_000_000_000))
                progress(total * Int64(i) / 10, total)
            }
            return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }
}

@MainActor
final class UploadEngineTests: XCTestCase {
    private var limits: UploadLimits {
        var l = UploadLimits()
        l.tick = 0.01
        l.idleTimeout = 0.2
        l.totalTimeout = 30
        return l
    }

    private func request() -> URLRequest {
        var r = URLRequest(url: URL(string: "https://api.example.test/v1/upload")!)
        r.httpMethod = "POST"
        r.httpBody = Data(repeating: 7, count: 1000)
        return r
    }

    private func engine(_ http: UploadHTTP, clock: UploadClock? = nil, monitor: UploadPathMonitor = FakePathMonitor(), slots: UploadSlots? = nil, limits: UploadLimits? = nil) -> UploadEngine {
        let l = limits ?? self.limits
        return UploadEngine(transport: http, clock: clock ?? RecordingClock(tick: l.tick), monitor: monitor, slots: slots ?? UploadSlots(limit: 2), limits: l)
    }

    func test_atMostTwoSendAtOnce_theThirdWaitsQueued() async throws {
        let http = ScriptedHTTP([.slow(seconds: 0.2), .slow(seconds: 0.2), .slow(seconds: 0.2)])
        var l = limits
        l.idleTimeout = 5
        let e = engine(http, limits: l)
        let items = (0..<3).map { _ in UploadItem(kind: .doorPhoto) }
        let tasks = items.map { item in Task { @MainActor in try await e.send(item, request: request()) } }
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(items.filter { $0.state == .queued }.count, 1, "the third is queued")
        for t in tasks { _ = try await t.value }
        XCTAssertEqual(http.maxConcurrent, 2)
        XCTAssertEqual(http.calls, 3)
    }

    func test_networkErrorsRetryAfter1_2_4Seconds_thenGiveUp() async throws {
        let http = ScriptedHTTP([.noResponse, .noResponse, .noResponse, .noResponse])
        let clock = RecordingClock(tick: limits.tick)
        let item = UploadItem(kind: .document)
        do {
            _ = try await engine(http, clock: clock).send(item, request: request())
            XCTFail("expected no response")
        } catch let e as UploadTransportError {
            if case .noResponse = e {} else { XCTFail("\(e)") }
        }
        XCTAssertEqual(clock.waits, [1, 2, 4])
        XCTAssertEqual(http.calls, 4, "one try and three retries")
    }

    func test_5xxRetries_thenTheLastAnswerIsDelivered() async throws {
        let http = ScriptedHTTP([.status(503), .status(502), .status(500), .status(503)])
        let clock = RecordingClock(tick: limits.tick)
        let (_, response) = try await engine(http, clock: clock).send(UploadItem(kind: .document), request: request())
        XCTAssertEqual(response.statusCode, 503)
        XCTAssertEqual(clock.waits, [1, 2, 4])
    }

    func test_5xxThenSuccess() async throws {
        let http = ScriptedHTTP([.status(500), .status(201, body: ["document_id": "doc_1"])])
        let item = UploadItem(kind: .document)
        let (_, response) = try await engine(http).send(item, request: request())
        XCTAssertEqual(response.statusCode, 201)
        XCTAssertEqual(item.attempts, 2)
    }

    func test_429HonoursRetryAfter_clampedTo10Seconds() async throws {
        let clock = RecordingClock(tick: limits.tick)
        let http = ScriptedHTTP([.status(429, headers: ["Retry-After": "30"]), .status(429, headers: ["Retry-After": "3"]), .status(200)])
        _ = try await engine(http, clock: clock).send(UploadItem(kind: .doorPhoto), request: request())
        XCTAssertEqual(clock.waits, [10, 3])
    }

    func test_other4xxNeverRetry() async throws {
        let http = ScriptedHTTP([.status(422, body: ["code": "interior_image"]), .status(200)])
        let (_, response) = try await engine(http).send(UploadItem(kind: .doorPhoto), request: request())
        XCTAssertEqual(response.statusCode, 422)
        XCTAssertEqual(http.calls, 1)
    }

    func test_idleTimeoutEndsAnAttemptWithNoBytesMoving_andRetries() async throws {
        let clock = RecordingClock(tick: limits.tick)
        let http = ScriptedHTTP([.hang, .status(201)])
        let item = UploadItem(kind: .frontagePhoto)
        let started = Date()
        let (_, response) = try await engine(http, clock: clock).send(item, request: request())
        XCTAssertEqual(response.statusCode, 201)
        XCTAssertEqual(http.calls, 2)
        XCTAssertEqual(clock.waits, [1], "an idle attempt is retried like a lost connection")
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.2)
    }

    func test_theSameIdempotencyKeyOnEveryAttempt() async throws {
        let http = ScriptedHTTP([.noResponse, .status(500), .status(200)])
        let item = UploadItem(kind: .proofOfAddress)
        _ = try await engine(http).send(item, request: request())
        XCTAssertEqual(http.keys, [item.id, item.id, item.id])
    }

    func test_offlinePausesAndResumesByItself() async throws {
        let monitor = FakePathMonitor(online: false)
        let http = ScriptedHTTP([.status(201)])
        let item = UploadItem(kind: .doorPhoto)
        let e = engine(http, monitor: monitor)
        let task = Task { @MainActor in try await e.send(item, request: request()) }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(item.state, .paused)
        XCTAssertEqual(http.calls, 0, "nothing is sent offline")
        monitor.set(true)
        let (_, response) = try await task.value
        XCTAssertEqual(response.statusCode, 201)
        XCTAssertEqual(http.calls, 1)
    }

    func test_goingOfflineMidSendPauses_thenStartsAgainWithoutUsingARetry() async throws {
        let monitor = FakePathMonitor()
        let clock = RecordingClock(tick: limits.tick)
        var l = limits
        l.idleTimeout = 5
        let http = ScriptedHTTP([.hang, .status(201)])
        let item = UploadItem(kind: .doorPhoto)
        let e = engine(http, clock: clock, monitor: monitor, limits: l)
        let task = Task { @MainActor in try await e.send(item, request: request()) }
        try await Task.sleep(nanoseconds: 50_000_000)
        monitor.set(false)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(item.state, .paused)
        monitor.set(true)
        _ = try await task.value
        XCTAssertEqual(http.calls, 2)
        XCTAssertEqual(clock.waits, [], "no backoff: going offline is not a failed try")
    }

    func test_cancelStopsTheItem() async throws {
        let http = ScriptedHTTP([.hang])
        var l = limits
        l.idleTimeout = 5
        let e = engine(http, limits: l)
        let item = UploadItem(kind: .document)
        let task = Task { @MainActor in try await e.send(item, request: request()) }
        try await Task.sleep(nanoseconds: 30_000_000)
        task.cancel()
        do { _ = try await task.value; XCTFail("expected cancel") } catch is CancellationError {} catch {}
    }

    func test_slowHintsAfter8And30SecondsWithoutProgress() async throws {
        var l = limits
        l.idleTimeout = 1
        l.slowAfter = 0.05
        l.verySlowAfter = 0.15
        let http = ScriptedHTTP([.hang, .status(200)])
        let item = UploadItem(kind: .document)
        let e = engine(http, limits: l)
        let task = Task { @MainActor in try await e.send(item, request: request()) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(item.slowHint, .slow)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(item.slowHint, .verySlow)
        XCTAssertTrue(item.offersTryAgainNow, "bytes still going out: Try again is offered")
        item.retryNow()
        _ = try await task.value
        XCTAssertEqual(http.calls, 2, "Try again on the very-slow hint starts a new attempt")
    }

    // MARK: Review rules (idempotency contract)

    func test_tryAgainKeepsTheSameKey_andTheAttemptCount() async throws {
        let http = ScriptedHTTP([.noResponse, .noResponse, .noResponse, .noResponse, .status(200)])
        let e = engine(http)
        let item = UploadItem(kind: .document)
        do { _ = try await e.send(item, request: request()); XCTFail("expected give up") } catch {}
        XCTAssertEqual(item.failureReason, "network")
        item.set(.failed(message: "x", retryable: true))
        item.reset()
        XCTAssertNil(item.failureReason)
        _ = try await e.send(item, request: request())
        XCTAssertEqual(http.calls, 5)
        XCTAssertEqual(Set(http.keys.compactMap { $0 }), [item.id], "one key for the same bytes, across retries and Try again")
        XCTAssertEqual(item.attempts, 5, "the attempt count survives Try again (run-state recovery reads it)")
    }

    func test_checkingNeverOffersTryAgain_neverResends_andOnlyTheBudgetEndsIt() async throws {
        var l = limits
        l.idleTimeout = 0.05
        l.checkingSlowAfter = 0.03
        l.checkingVerySlowAfter = 0.06
        l.totalTimeout = 0.4
        let http = ScriptedHTTP([.sentThenHang, .status(200)])
        let item = UploadItem(kind: .document)
        let e = engine(http, limits: l)
        let task = Task { @MainActor in try await e.send(item, request: request()) }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(item.state, .checking)
        XCTAssertEqual(item.slowHint, .verySlow, "the hint shows while checking")
        XCTAssertFalse(item.offersTryAgainNow, "no Try again while checking")
        item.retryNow()
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(http.calls, 1, "nothing re-sends while checking, and idle does not apply")
        do { _ = try await task.value; XCTFail("expected the budget to end it") } catch UploadTransportError.timedOut {}
        XCTAssertEqual(http.calls, 1)
        XCTAssertEqual(item.failureReason, "timeout")
    }

    func test_409UploadInProgressWaitsRetryAfter_andResendsWithTheSameKey() async throws {
        let inProgress: [String: Any] = ["code": "upload_in_progress"]
        let http = ScriptedHTTP([
            .status(409, headers: ["Retry-After": "2"], body: inProgress),
            .status(409, body: inProgress),
            .status(409, body: inProgress),
            .status(200, headers: ["Idempotent-Replayed": "true"], body: ["document_id": "doc_1"]),
        ])
        let clock = RecordingClock(tick: limits.tick)
        let item = UploadItem(kind: .document)
        let (_, answer) = try await engine(http, clock: clock).send(item, request: request())
        XCTAssertEqual(answer.statusCode, 200)
        XCTAssertEqual(http.calls, 4)
        XCTAssertEqual(clock.waits, [2, 4, 8], "Retry-After first, then 4 s and 8 s; not counted as failures")
        XCTAssertEqual(Set(http.keys.compactMap { $0 }), [item.id])
        XCTAssertFalse(FlowsClient.isRunStateAnswer(status: 409, error: FlowError(code: .unknown, message: "busy", serverCode: "upload_in_progress")))
        XCTAssertTrue(FlowsClient.isRunStateAnswer(status: 409, error: FlowError(code: .unknown, message: "Run is not awaiting input")))
    }

    func test_videoBudgetGrowsWithSize_andIdleIs60Seconds() async throws {
        let small = UploadLimits.standard.forItem(kind: .video, bytes: 1_000_000)
        XCTAssertEqual(small.totalTimeout, 300)
        XCTAssertEqual(small.idleTimeout, 60)
        let big = UploadLimits.standard.forItem(kind: .video, bytes: 16 * 1024 * 600)
        XCTAssertEqual(big.totalTimeout, 600, accuracy: 0.001)
        XCTAssertEqual(UploadLimits.standard.forItem(kind: .document, bytes: 50_000_000).totalTimeout, 120)
        XCTAssertEqual(UploadLimits.standard.forItem(kind: .document, bytes: 1).idleTimeout, 20)

        // The engine uses the video limits: a stall shorter than the video
        // idle limit (but past the standard one) does not end the attempt.
        var l = limits
        l.idleTimeout = 0.05
        l.videoIdleTimeout = 2
        l.videoMinTotal = 5
        let http = ScriptedHTTP([.slow(seconds: 0.3)])
        let item = UploadItem(kind: .video)
        _ = try await engine(http, limits: l).send(item, request: request())
        XCTAssertEqual(http.calls, 1)
    }

    func test_cancelWhilePausedOfflineEndsTheItem() async throws {
        let monitor = FakePathMonitor(online: false)
        let http = ScriptedHTTP([.status(200)])
        let item = UploadItem(kind: .document)
        let e = engine(http, monitor: monitor)
        let task = Task { @MainActor in try await e.send(item, request: request()) }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(item.state, .paused)
        task.cancel()
        do { _ = try await task.value; XCTFail("expected cancel") } catch is CancellationError {}
        XCTAssertEqual(http.calls, 0)
    }
}

final class UploadPolicyTests: XCTestCase {
    func test_retryDecisions() {
        XCTAssertEqual(UploadRetryPolicy.decide(status: nil, retryAfter: nil, retriesSoFar: 0), .retry(after: 1))
        XCTAssertEqual(UploadRetryPolicy.decide(status: 503, retryAfter: nil, retriesSoFar: 1), .retry(after: 2))
        XCTAssertEqual(UploadRetryPolicy.decide(status: 500, retryAfter: nil, retriesSoFar: 2), .retry(after: 4))
        XCTAssertEqual(UploadRetryPolicy.decide(status: 500, retryAfter: nil, retriesSoFar: 3), .deliver)
        XCTAssertEqual(UploadRetryPolicy.decide(status: nil, retryAfter: nil, retriesSoFar: 3), .giveUp)
        XCTAssertEqual(UploadRetryPolicy.decide(status: 429, retryAfter: "120", retriesSoFar: 0), .retry(after: 10))
        XCTAssertEqual(UploadRetryPolicy.decide(status: 429, retryAfter: nil, retriesSoFar: 0), .retry(after: 1))
        for status in [200, 201, 400, 401, 403, 404, 409, 413, 422] {
            XCTAssertEqual(UploadRetryPolicy.decide(status: status, retryAfter: nil, retriesSoFar: 0), .deliver, "\(status)")
        }
    }

    private func words(_ reason: String, _ message: String?) -> String { message ?? "words for \(reason)" }

    func test_needsRetakeVersusFailed() {
        XCTAssertEqual(UploadOutcome.classify(status: 201, body: ["document_id": "d", "status": "stored"], words: words), .done)
        XCTAssertEqual(UploadOutcome.classify(status: 200, body: ["status": "failed", "reason": "unreadable"], words: words),
                       .needsRetake(reason: "unreadable", message: "words for unreadable"))
        XCTAssertEqual(UploadOutcome.classify(status: 200, body: ["status": "failed", "reason": "incomplete", "message": "Send it again."], words: words),
                       .needsRetake(reason: "incomplete", message: "Send it again."))
        XCTAssertEqual(UploadOutcome.classify(status: 200, body: ["status": "failed", "reason": "provider"], words: words),
                       .failed(message: "words for provider", retryable: true), "an outage upstream is not the photo's fault")
        XCTAssertEqual(UploadOutcome.classify(status: 422, body: ["code": "interior_image", "error": "x"], words: { r, _ in r }),
                       .needsRetake(reason: "interior_image", message: "interior_image"))
        XCTAssertEqual(UploadOutcome.classify(status: 413, body: nil, words: { r, _ in r }), .needsRetake(reason: "too_large", message: "too_large"))
        XCTAssertEqual(UploadOutcome.classify(status: 503, body: ["code": "vision_unavailable"], words: { r, _ in r }),
                       .failed(message: "vision_unavailable", retryable: true))
        XCTAssertEqual(UploadOutcome.classify(status: 403, body: ["code": "forbidden"], words: { r, _ in r }),
                       .failed(message: "forbidden", retryable: false))
    }

    func test_faceSheetBarMapsBytesTo85_thenEasesTo97WhileChecking() {
        XCTAssertEqual(UploadProgressMapping.sending(sent: 0, total: 100), 0)
        XCTAssertEqual(UploadProgressMapping.sending(sent: 50, total: 100), 0.425, accuracy: 1e-9)
        XCTAssertEqual(UploadProgressMapping.sending(sent: 100, total: 100), 0.85, accuracy: 1e-9)
        XCTAssertEqual(UploadProgressMapping.checking(elapsed: 0), 0.85, accuracy: 1e-9)
        XCTAssertGreaterThan(UploadProgressMapping.checking(elapsed: 3), UploadProgressMapping.checking(elapsed: 1))
        XCTAssertLessThan(UploadProgressMapping.checking(elapsed: 600), 0.97 + 1e-9)
    }

    func test_byteBarKeepsTheTimeFallbackAndNeverGoesBack() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var bar = UploadBar.start(at: t0).withBytes(sent: 50, total: 100, at: t0)
        XCTAssertEqual(bar.value(at: t0), 0.425, accuracy: 1e-9)
        bar = bar.withBytes(sent: 20, total: 100, at: t0)
        XCTAssertEqual(bar.value(at: t0), 0.425, accuracy: 1e-9, "bytes never move the bar back")
        bar = bar.withBytes(sent: 100, total: 100, at: t0).advanced(to: .checking, at: t0)
        XCTAssertEqual(bar.value(at: t0), 0.85, accuracy: 1e-9)
        XCTAssertLessThan(bar.value(at: t0.addingTimeInterval(120)), UploadBar.checkingCap + 1e-9)
    }
}

@MainActor
final class UploadItemTests: XCTestCase {
    override func tearDown() {
        UploadItem.announce = UploadFeedback.announce
        UploadItem.successHaptic = UploadFeedback.successHaptic
        FlowCopyResolver.reset()
        super.tearDown()
    }

    func test_eventsForAnItem() {
        var events: [UseSenseEvent] = []
        let lock = NSLock()
        let remove = UseSenseUploads.addListener { e in lock.lock(); events.append(e); lock.unlock() }
        defer { remove() }
        let item = UploadItem(kind: .doorPhoto)
        item.totalBytes = 200
        item.set(.sending(sent: 0, total: 200))
        item.set(.sending(sent: 100, total: 200))
        item.set(.checking)
        item.markDone(resultId: "doc_1")
        let mine = events.filter { $0.data?["item_id"] == item.id }
        XCTAssertEqual(mine.map(\.type), [.uploadStarted, .uploadProgress, .uploadProgress, .uploadProgress, .uploadCompleted])
        XCTAssertEqual(mine[2].data?["percent"], "50")
        XCTAssertEqual(mine[2].data?["bytes_sent"], "100")
        XCTAssertEqual(mine[2].data?["bytes_total"], "200")
        XCTAssertEqual(mine.last?.data?["kind"], "door_photo")

        XCTAssertEqual(mine[2].payload?["percent"], .int(50), "numbers as numbers")
        XCTAssertEqual(mine[2].payload?["bytes_total"], .int(200))

        let failed = UploadItem(kind: .document)
        failed.set(.failed(message: "x", retryable: true))
        let f = events.first { $0.data?["item_id"] == failed.id }
        XCTAssertEqual(f?.type, .uploadFailed)
        XCTAssertEqual(f?.data?["retryable"], "true")
        XCTAssertEqual(f?.payload?["retryable"], .bool(true), "booleans as booleans")
        XCTAssertEqual(f?.payload?["reason"], .string("network"))
        XCTAssertNotNil(f?.payload?["bytes_total"])

        let refused = UploadItem(kind: .document)
        refused.failureReason = "document_too_large"
        refused.set(.failed(message: "x", retryable: false))
        let r = events.first { $0.data?["item_id"] == refused.id }
        XCTAssertEqual(r?.payload?["reason"], .string("document_too_large"), "the server's code when there is one")
        XCTAssertEqual(r?.payload?["retryable"], .bool(false))
        XCTAssertEqual(UseSenseEventType.uploadFailed.rawValue, "upload_failed")
    }

    func test_announcesStagesEveryQuarterAndDone_withAHaptic() {
        var said: [String] = []
        var haptics = 0
        UploadItem.announce = { said.append($0) }
        UploadItem.successHaptic = { haptics += 1 }
        let item = UploadItem(kind: .doorPhoto)
        item.index = 2
        item.set(.sending(sent: 0, total: 100))
        for sent in stride(from: 10, through: 90, by: 10) { item.set(.sending(sent: Int64(sent), total: 100)) }
        item.set(.checking)
        item.markDone()
        XCTAssertEqual(said, ["Sending your photo", "25%", "50%", "75%", "Checking your photo", "Photo 2 added"])
        XCTAssertEqual(haptics, 1)
    }

    func test_groupSummaryAndSettling() async {
        let group = UploadGroup()
        let a = UploadItem(kind: .doorPhoto), b = UploadItem(kind: .doorPhoto), c = UploadItem(kind: .doorPhoto)
        [a, b, c].forEach(group.append)
        XCTAssertEqual([a, b, c].map(\.index), [1, 2, 3])
        a.markDone()
        b.set(.sending(sent: 62, total: 100))
        XCTAssertEqual(group.summary, "1 added \u{00B7} 1 sending (62%) \u{00B7} 1 waiting")
        XCTAssertTrue(group.hasInFlight)
        let waited = Task { @MainActor in await group.waitUntilSettled(); return true }
        b.markDone()
        c.set(.needsRetake(reason: "interior_image", message: "x"))
        let settled = await waited.value
        XCTAssertTrue(settled)
        group.remove(a)
        XCTAssertEqual([b, c].map(\.index), [1, 2])
    }
}

@MainActor
final class UploadCopyTests: XCTestCase {
    override func tearDown() {
        FlowCopyResolver.reset()
        super.tearDown()
    }

    func test_defaults() {
        XCTAssertEqual(UploadCopyText.defaults.count, 22)
        XCTAssertEqual(UploadCopyText.preparing, "Getting your photo ready")
        XCTAssertEqual(UploadCopyText.sending("document"), "Sending your document")
        XCTAssertEqual(UploadCopyText.checking(.document), "Checking it can be read")
        XCTAssertEqual(UploadCopyText.checking(.doorPhoto), "Checking your photo")
        XCTAssertEqual(UploadCopyText.checkingHint(.document, isPDF: false), "Usually under 10 seconds")
        XCTAssertEqual(UploadCopyText.checkingHint(.proofOfAddress, isPDF: true), "This can take up to 20 seconds")
        XCTAssertEqual(UploadCopyText.added(kind: .doorPhoto, index: 3), "Photo 3 added")
        XCTAssertEqual(UploadCopyText.added(kind: .document, index: nil), "Document received")
        XCTAssertEqual(UploadCopyText.failed("photo"), "Couldn't send this photo. Your photo is saved.")
        XCTAssertEqual(UploadCopyText.retake(2), "Retake photo 2")
        XCTAssertEqual(UploadCopyText.retake(nil), "Retake photo")
        XCTAssertEqual(UploadCopyText.sendingSize(sent: 1_200_000, total: 3_400_000), "1.2 MB of 3.4 MB")
        XCTAssertEqual(UploadCopyText.waiting, "Finishing your uploads")
        for value in UploadCopyText.defaults.values {
            XCTAssertFalse(value.contains("\u{2014}"), "no em dashes")
            XCTAssertFalse(value.contains("..."), "the ellipsis character, never three dots")
        }
    }

    func test_overridesFromTheServerPayload_blankKeepsTheDefault() throws {
        let decoded = try XCTUnwrap(FlowCopy.decodeFromJSONObject(["upload": ["retry": "Send again", "itemPhoto": "picture", "waiting": "  "]]))
        FlowCopyResolver.set(decoded)
        XCTAssertEqual(UploadCopyText.retry, "Send again")
        XCTAssertEqual(UploadCopyText.sending(UploadCopyText.noun(.photo)), "Sending your picture")
        XCTAssertEqual(UploadCopyText.waiting, "Finishing your uploads")
    }

    func test_sdkOverridesWinOverTheServer() {
        let merged = FlowCopy.merge(high: FlowCopy(upload: .init(retry: "SDK")), low: FlowCopy(upload: .init(retry: "Server", cancel: "Stop")))
        XCTAssertEqual(merged?.upload?.retry, "SDK")
        XCTAssertEqual(merged?.upload?.cancel, "Stop")
    }
}

final class UploadImagePrepTests: XCTestCase {
    private func image(_ size: CGSize, orientation: UIImage.Orientation = .up) -> UIImage {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let drawn = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
        return UIImage(cgImage: drawn.cgImage!, scale: 1, orientation: orientation)
    }

    private func pixels(_ data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let w = props[kCGImagePropertyPixelWidth as String] as? Int,
              let h = props[kCGImagePropertyPixelHeight as String] as? Int else { return nil }
        return CGSize(width: w, height: h)
    }

    func test_sizesByKind() throws {
        let big = image(CGSize(width: 4032, height: 3024))
        XCTAssertEqual(pixels(try XCTUnwrap(UploadImagePrep.prepare(big, kind: .document)).data), CGSize(width: 2000, height: 1500))
        XCTAssertEqual(pixels(try XCTUnwrap(UploadImagePrep.prepare(big, kind: .proofOfAddress)).data), CGSize(width: 2000, height: 1500))
        XCTAssertEqual(pixels(try XCTUnwrap(UploadImagePrep.prepare(big, kind: .frontagePhoto)).data), CGSize(width: 1600, height: 1200))
        XCTAssertEqual(pixels(try XCTUnwrap(UploadImagePrep.prepare(big, kind: .doorPhoto)).data), CGSize(width: 960, height: 720))
        XCTAssertEqual(pixels(try XCTUnwrap(UploadImagePrep.prepare(big, kind: .doorKeyframe)).data), CGSize(width: 960, height: 720))
        let doc = try XCTUnwrap(UploadImagePrep.prepare(big, kind: .document))
        XCTAssertLessThanOrEqual(doc.data.count, 5 * 1024 * 1024)
        XCTAssertEqual(doc.mimeType, "image/jpeg")
    }

    func test_neverUpscales_andRotatesByOrientation() throws {
        XCTAssertEqual(pixels(try XCTUnwrap(UploadImagePrep.prepare(image(CGSize(width: 600, height: 800)), kind: .document)).data),
                       CGSize(width: 600, height: 800))
        // A landscape bitmap tagged "right" is a portrait photo: sent upright.
        let rotated = image(CGSize(width: 1200, height: 900), orientation: .right)
        XCTAssertEqual(pixels(try XCTUnwrap(UploadImagePrep.prepare(rotated, kind: .doorPhoto)).data), CGSize(width: 720, height: 960))
    }

    func test_noLocationOrCameraMetadata() throws {
        let data = try XCTUnwrap(UploadImagePrep.prepare(image(CGSize(width: 1000, height: 800)), kind: .frontagePhoto)).data
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
        XCTAssertNil(props[kCGImagePropertyGPSDictionary as String])
        XCTAssertEqual(props[kCGImagePropertyOrientation as String] as? Int ?? 1, 1)
    }

    func test_pdfsUnderTheCapAreSentAsTheyAre() {
        XCTAssertTrue(UploadImagePrep.acceptsPDF(Data("%PDF-1.7 test".utf8)))
        XCTAssertFalse(UploadImagePrep.acceptsPDF(Data("not a pdf".utf8)))
        XCTAssertFalse(UploadImagePrep.acceptsPDF(Data("%PDF".utf8) + Data(count: 12 * 1024 * 1024)))
    }
}
