import Foundation
#if canImport(Network)
import Network
#endif

// MARK: - Transport, clock, network path and the engine (UPLOAD-v1)

/// Sends one request and reports body bytes as they go.
@_spi(UseSenseAddress) public protocol UploadHTTP: Sendable {
    func send(_ request: URLRequest, progress: @escaping @Sendable (_ sent: Int64, _ total: Int64) -> Void) async throws -> (Data, HTTPURLResponse)
}

/// URLSession with a per-task delegate: `didSendBodyData` gives real bytes
/// (over the JSON body of a Flow document as much as over multipart).
@_spi(UseSenseAddress) public struct URLSessionUploadHTTP: UploadHTTP {
    let session: URLSession

    public init(session: URLSession) { self.session = session }

    public func send(_ request: URLRequest, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> (Data, HTTPURLResponse) {
        var bare = request
        let body = bare.httpBody ?? Data()
        bare.httpBody = nil
        let delegate = ItemProgressDelegate(progress)
        let (data, response) = try await session.upload(for: bare, from: body, delegate: delegate)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    /// One upload's progress. A per-task delegate, so nothing is shared
    /// between items.
    final class ItemProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let progress: @Sendable (Int64, Int64) -> Void
        init(_ progress: @escaping @Sendable (Int64, Int64) -> Void) { self.progress = progress }

        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                        totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            guard totalBytesExpectedToSend > 0 else { return }
            progress(totalBytesSent, totalBytesExpectedToSend)
        }
    }

    /// The session uploads use: the idle limit is the engine's (it knows
    /// when bytes stop), so the session only bounds the whole transfer.
    public static let shared: URLSessionUploadHTTP = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = UploadLimits.standard.totalTimeout
        config.timeoutIntervalForResource = UploadLimits.standard.totalTimeout + 30
        config.waitsForConnectivity = false
        return URLSessionUploadHTTP(session: URLSession(configuration: config))
    }()

    /// The session a video uses: its budget grows with its size (at least
    /// 300 s, bytes at 16 KB/s), which the engine enforces, so the session
    /// only stops a transfer the engine has long given up on.
    public static let video: URLSessionUploadHTTP = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = UploadLimits.standard.videoIdleTimeout + 30
        config.timeoutIntervalForResource = 60 * 60
        config.waitsForConnectivity = false
        return URLSessionUploadHTTP(session: URLSession(configuration: config))
    }()
}

/// A plain fetcher (tests, or a client built with one): no byte progress,
/// so the bar jumps from 0 to sent when the answer arrives.
@_spi(UseSenseAddress) public struct FetcherUploadHTTP: UploadHTTP {
    public typealias Fetcher = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    let fetch: Fetcher

    public init(_ fetch: @escaping Fetcher) { self.fetch = fetch }

    public func send(_ request: URLRequest, progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await fetch(request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        let total = Int64(request.httpBody?.count ?? 0)
        if total > 0 { progress(total, total) }
        return (data, http)
    }
}

/// Time, injectable so the timeouts and backoff are tested without waiting.
@_spi(UseSenseAddress) public protocol UploadClock: Sendable {
    func now() -> TimeInterval
    func sleep(_ seconds: TimeInterval) async throws
}

@_spi(UseSenseAddress) public struct SystemUploadClock: UploadClock {
    public init() {}
    public func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
    public func sleep(_ seconds: TimeInterval) async throws {
        guard seconds > 0 else { await Task.yield(); return }
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

/// Whether the device is online, injectable for tests.
@_spi(UseSenseAddress) public protocol UploadPathMonitor: AnyObject, Sendable {
    var isOnline: Bool { get }
    /// Returns once online (at once when already).
    func waitUntilOnline() async
}

/// NWPathMonitor behind `UploadPathMonitor`. Online until the first update
/// says otherwise, so a slow first callback never holds an upload.
@_spi(UseSenseAddress) public final class NetworkUploadPathMonitor: UploadPathMonitor, @unchecked Sendable {
    public static let shared = NetworkUploadPathMonitor()

    private let lock = NSLock()
    private var online = true
    private var waiters: [CheckedContinuation<Void, Never>] = []
    #if canImport(Network)
    private let monitor = NWPathMonitor()
    #endif

    init() {
        #if canImport(Network)
        monitor.pathUpdateHandler = { [weak self] path in self?.update(path.status == .satisfied) }
        monitor.start(queue: DispatchQueue(label: "ai.usesense.upload.path", qos: .utility))
        #endif
    }

    public var isOnline: Bool { lock.lock(); defer { lock.unlock() }; return online }

    public func waitUntilOnline() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            lock.lock()
            if online { lock.unlock(); c.resume(); return }
            waiters.append(c)
            lock.unlock()
        }
    }

    func update(_ isOnline: Bool) {
        lock.lock()
        online = isOnline
        let ready = isOnline ? waiters : []
        if isOnline { waiters = [] }
        lock.unlock()
        ready.forEach { $0.resume() }
    }
}

/// At most `limit` items send at once; the rest wait in order (queued).
@MainActor
@_spi(UseSenseAddress) public final class UploadSlots {
    public static let shared = UploadSlots(limit: 2)

    public let limit: Int
    public private(set) var active = 0
    private var waiters: [(id: UUID, resume: CheckedContinuation<Void, Never>)] = []

    public init(limit: Int) { self.limit = max(1, limit) }

    public func acquire() async {
        if active < limit { active += 1; return }
        let id = UUID()
        await withCheckedContinuation { c in waiters.append((id, c)) }
    }

    public func release() {
        if waiters.isEmpty {
            active = max(0, active - 1)
        } else {
            // The slot passes straight to the next in line.
            waiters.removeFirst().resume.resume()
        }
    }

    public var waiting: Int { waiters.count }
}

/// Why an upload stopped without an answer to deliver.
@_spi(UseSenseAddress) public enum UploadTransportError: Error, Equatable {
    /// No response after every retry (network, idle timeout).
    case noResponse(String)
    /// The whole item took longer than the total limit.
    case timedOut
}

/// Moves an `UploadItem` through its states while one request is sent:
/// the queue (2 at once), offline pause and resume, real byte progress, the
/// checking stage, quiet retries, the idle and total timeouts, the slow
/// hints and an `Idempotency-Key` that is the same on every attempt.
@MainActor
@_spi(UseSenseAddress) public final class UploadEngine {
    public static let shared = UploadEngine(transport: URLSessionUploadHTTP.shared)

    let transport: UploadHTTP
    let clock: UploadClock
    let monitor: UploadPathMonitor
    let slots: UploadSlots
    let limits: UploadLimits

    public init(
        transport: UploadHTTP,
        clock: UploadClock = SystemUploadClock(),
        monitor: UploadPathMonitor = NetworkUploadPathMonitor.shared,
        slots: UploadSlots = .shared,
        limits: UploadLimits = .standard
    ) {
        self.transport = transport
        self.clock = clock
        self.monitor = monitor
        self.slots = slots
        self.limits = limits
    }

    /// An engine with this transport and the shared queue and network.
    public static func with(_ transport: UploadHTTP) -> UploadEngine {
        UploadEngine(transport: transport)
    }

    private enum Attempt: @unchecked Sendable {
        case response(Data, HTTPURLResponse)
        case noResponse(String)
        case idle
        case offline
        case userRetry
        case totalTimeout
    }

    /// Sends `request` for `item`. Returns the answer to deliver (2xx or a
    /// status that does not retry, or the last 5xx/429 after the retries);
    /// throws `UploadTransportError` when nothing came back, or
    /// CancellationError when the item was cancelled. The caller classifies
    /// the answer and sets checking -> done / needsRetake / failed.
    public func send(_ item: UploadItem, request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        var request = request
        // One key per item (per set of bytes): the same on every automatic
        // retry and on the person's Try again; a retake is a new item.
        request.setValue(item.id, forHTTPHeaderField: "Idempotency-Key")
        if item.totalBytes == 0 { item.totalBytes = Int64(request.httpBody?.count ?? 0) }
        if !item.state.isInFlight || item.state == .preparing { item.set(.queued) }
        item.failureReason = nil

        await slots.acquire()
        defer { slots.release() }

        // The budget is per item; time paused offline is not counted.
        let limits = self.limits.forItem(kind: item.kind, bytes: item.totalBytes)
        var deadline = clock.now() + limits.totalTimeout
        var retries = 0
        var inProgressWaits = 0
        do {
            while true {
                try Task.checkCancellation()
                if !monitor.isOnline {
                    deadline += try await pauseUntilOnline(item, limits: limits)
                    continue
                }
                if clock.now() >= deadline { throw UploadTransportError.timedOut }
                item.attempts += 1
                item.userRetryRequested = false
                item.set(.sending(sent: 0, total: item.totalBytes))
                let outcome = await attempt(item, request: request, deadline: deadline, limits: limits)
                try Task.checkCancellation()
                switch outcome {
                case .response(let data, let http):
                    // Every byte is out: late progress callbacks cannot move the
                    // item back to sending.
                    if case .sending = item.state { item.set(.checking) }
                    if UploadInProgress.matches(status: http.statusCode, body: data) {
                        // The first request with this key is still running on
                        // the server: wait and send again with the same key.
                        let delay = limits.inProgressWait(retryAfter: http.value(forHTTPHeaderField: "Retry-After"), waitsSoFar: inProgressWaits)
                        inProgressWaits += 1
                        if clock.now() + delay >= deadline { throw UploadTransportError.timedOut }
                        USTrace.log("upload \(item.kind.rawValue) in progress on the server, again in \(delay) s")
                        try await clock.sleep(delay)
                        continue
                    }
                    let decision = UploadRetryPolicy.decide(status: http.statusCode, retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                                                            retriesSoFar: retries, limits: limits)
                    switch decision {
                    case .deliver, .giveUp:
                        USTrace.log("upload \(item.kind.rawValue) answered \(http.statusCode) after \(item.attempts) attempt(s)")
                        return (data, http)
                    case .retry(let delay):
                        retries += 1
                        try await wait(item, retries: retries, delay: delay)
                    }
                case .noResponse, .idle:
                    let reason: String = { if case .noResponse(let m) = outcome { return m }; return "idle timeout" }()
                    if !monitor.isOnline { deadline += try await pauseUntilOnline(item, limits: limits); continue }
                    switch UploadRetryPolicy.decide(status: nil, retryAfter: nil, retriesSoFar: retries, limits: limits) {
                    case .retry(let delay):
                        retries += 1
                        try await wait(item, retries: retries, delay: delay)
                    default:
                        USTrace.log("upload \(item.kind.rawValue) gave up: \(reason)")
                        throw UploadTransportError.noResponse(reason)
                    }
                case .offline:
                    deadline += try await pauseUntilOnline(item, limits: limits)
                case .userRetry:
                    continue
                case .totalTimeout:
                    throw UploadTransportError.timedOut
                }
            }
        } catch UploadTransportError.timedOut {
            item.failureReason = "timeout"
            throw UploadTransportError.timedOut
        } catch let e as UploadTransportError {
            item.failureReason = "network"
            throw e
        }
    }

    private func wait(_ item: UploadItem, retries: Int, delay: TimeInterval) async throws {
        item.set(.retrying(attempt: retries))
        try await clock.sleep(delay)
    }

    /// Paused until the device is back online (or the item is cancelled);
    /// the time paused.
    private func pauseUntilOnline(_ item: UploadItem, limits: UploadLimits) async throws -> TimeInterval {
        let started = clock.now()
        item.set(.paused)
        while !monitor.isOnline {
            try Task.checkCancellation()
            try await clock.sleep(limits.tick)
        }
        return clock.now() - started
    }

    /// One attempt, raced against the watchdog (idle, offline, slow hints,
    /// the very-slow Try again and the total limit).
    private func attempt(_ item: UploadItem, request: URLRequest, deadline: TimeInterval, limits: UploadLimits) async -> Attempt {
        let clock = self.clock
        let transport = self.transport
        let monitor = self.monitor
        let progress = ProgressBox(now: clock.now())

        return await withTaskGroup(of: Attempt.self) { group in
            group.addTask {
                do {
                    let (data, http) = try await transport.send(request) { sent, total in
                        progress.record(sent: sent, total: total, at: clock.now())
                        Task { @MainActor in
                            guard item.state.isInFlight, item.state != .checking else { return }
                            if sent >= total { item.set(.checking) } else { item.set(.sending(sent: sent, total: total)) }
                        }
                    }
                    return .response(data, http)
                } catch {
                    return .noResponse((error as NSError).localizedDescription)
                }
            }
            group.addTask { @MainActor in
                // The watchdog.
                while !Task.isCancelled {
                    do { try await clock.sleep(limits.tick) } catch { return .noResponse("cancelled") }
                    let now = clock.now()
                    let snapshot = progress.snapshot()
                    // Try again only drops a send whose body is not all out;
                    // once checking, nothing re-sends on its own (rule 2).
                    if item.userRetryRequested {
                        if snapshot.bodySent { item.userRetryRequested = false } else { return .userRetry }
                    }
                    if !monitor.isOnline { return .offline }
                    if now >= deadline { return .totalTimeout }
                    if snapshot.bodySent {
                        // Checking: the server is working. Hints and Keep
                        // waiting only; only the item's budget ends it.
                        if case .sending = item.state { item.set(.checking) }
                        let waited = now - snapshot.lastAt
                        Self.hint(item, waited: waited, slow: limits.checkingSlowAfter, verySlow: limits.checkingVerySlowAfter)
                    } else {
                        let idle = now - snapshot.lastAt
                        if idle >= limits.idleTimeout { return .idle }
                        Self.hint(item, waited: idle, slow: limits.slowAfter, verySlow: limits.verySlowAfter)
                    }
                }
                return .noResponse("cancelled")
            }
            let first = await group.next() ?? .noResponse("no result")
            group.cancelAll()
            return first
        }
    }

    private static func hint(_ item: UploadItem, waited: TimeInterval, slow: TimeInterval, verySlow: TimeInterval) {
        let next: UploadSlowHint? = waited >= verySlow ? .verySlow : waited >= slow ? .slow : nil
        // Keep waiting hides the hints until the item moves again.
        if item.keptWaiting { return }
        if next != item.slowHint, next != nil { item.slowHint = next }
    }
}

/// Byte progress shared between the transport's callback and the watchdog.
final class ProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lastAt: TimeInterval
    private var sent: Int64 = 0
    private var total: Int64 = 0

    init(now: TimeInterval) { lastAt = now }

    func record(sent: Int64, total: Int64, at now: TimeInterval) {
        lock.lock()
        if sent > self.sent || total != self.total { lastAt = now }
        self.sent = sent
        self.total = total
        lock.unlock()
    }

    func snapshot() -> (lastAt: TimeInterval, bodySent: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (lastAt, total > 0 && sent >= total)
    }
}
