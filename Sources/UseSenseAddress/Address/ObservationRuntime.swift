//
//  ObservationRuntime.swift
//  UseSenseAddress
//
//  Background observation on iOS (HaA spec 8.5, SDK-18, SDK-19, contract
//  sections 4 to 10). The app is woken by region monitoring on the
//  server's geofence, visit monitoring, significant-location-change
//  monitoring and the two background tasks; each wake takes one burst
//  (requestLocation, repeated up to 3 times inside the background time the
//  system gives), queues it, and uploads. A heartbeat goes on every launch
//  or relaunch, never on a timer.
//
//  Everything is on the main actor: CoreLocation reports there, and the
//  work per wake is small.
//

#if canImport(CoreLocation) && canImport(UIKit) && canImport(UserNotifications)
import CoreLocation
@_spi(UseSenseAddress) import UseSenseSDK
import UIKit
import UserNotifications

/// What the module keeps between launches (no secret: the token stays in
/// the Phase 1 token store).
struct ObservationState {
    var windows: [ObservationWindow] = []
    /// What the module asked the system to monitor (region monitoring is
    /// also read back from the system).
    var monitoring = ObservationMonitoring()
}

final class ObservationStateStore {
    private let storage: AddressSecretStorage
    init(storage: AddressSecretStorage) { self.storage = storage }

    func load() -> ObservationState {
        guard let data = storage.read(), let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return ObservationState() }
        let m = o["m"] as? [Bool] ?? []
        return ObservationState(
            windows: (o["w"] as? [[String: Any]] ?? []).compactMap(ObservationWindow.init(stored:)),
            monitoring: m.count == 3 ? ObservationMonitoring(region: m[0], visit: m[1], significantChange: m[2]) : ObservationMonitoring()
        )
    }

    func save(_ state: ObservationState) {
        if state.windows.isEmpty && state.monitoring.isEmpty { storage.delete(); return }
        let m = state.monitoring
        let o: [String: Any] = ["w": state.windows.map(\.stored), "m": [m.region, m.visit, m.significantChange]]
        if let data = try? JSONSerialization.data(withJSONObject: o) { storage.write(data) }
    }
}

@MainActor
final class ObservationRuntime: NSObject {
    nonisolated static let regionPrefix = "ai.usesense.address.region."
    nonisolated static let promptPrefix = "ai.usesense.address-prompt."
    nonisolated static let slotPrefix = "ai.usesense.address-slot."

    static let shared = ObservationRuntime()

    /// Set by `AddressCheck.configure(launchOptions:)`. Observation is
    /// announced only once the host wires it at launch (SDK-41).
    nonisolated static var isConfigured: Bool {
        get { configuredLock.lock(); defer { configuredLock.unlock() }; return configuredFlag }
        set { configuredLock.lock(); configuredFlag = newValue; configuredLock.unlock() }
    }
    private nonisolated(unsafe) static var configuredFlag = false
    private nonisolated static let configuredLock = NSLock()
    /// The host holds the Access Wi-Fi Information entitlement (it says so
    /// at configure; iOS has no public way to read an entitlement).
    nonisolated static var wifiEntitled: Bool {
        get { configuredLock.lock(); defer { configuredLock.unlock() }; return wifiFlag }
        set { configuredLock.lock(); wifiFlag = newValue; configuredLock.unlock() }
    }
    private nonisolated(unsafe) static var wifiFlag = false

    // Dependencies (fakes in tests).
    var manager: ObservationLocationManaging
    var scheduler: ObservationTaskScheduling?
    /// Holds the app running while a check collects (ObservationKeepAlive).
    var keepAlive: ObservationKeepAliving
    private var keepAliveTicker: Task<Void, Never>?
    /// While the app is kept running, it checks this often (a timer, no GPS)
    /// whether a periodic burst is due.
    static let keepAliveTickSeconds: TimeInterval = 1800
    /// A periodic burst is due, inside the daily period, when the window's
    /// last reading is at least this old. Any reading counts (a wake push, a
    /// significant change, a visit), so none is taken twice. The server
    /// credits the quiet time between two home readings in full (presence.ts
    /// HS-4) and sends 3 wake pushes a night (passive/wake.ts); a burst every
    /// 30 minutes took 35 readings in one Dec 2026 night and drained the
    /// battery from 60% to 20%.
    static let keepAliveBurstSeconds: TimeInterval = 7200
    /// A fix that arrives with no burst running starts a significant-change
    /// burst only this long after the last burst ended, or after a move of
    /// `strayWakeMoveMeters`. Dec 2026 prod night: the late replies to a
    /// burst's own location requests each started another 20 second burst,
    /// every 10 seconds, after every periodic burst, with the phone still.
    static let strayWakeQuietSeconds: TimeInterval = 600
    static let strayWakeMoveMeters: Double = 500
    var motion: ObservationMotion?
    var wifi: ObservationWifiReading
    var device: ObservationDevice
    var center: AddressNotificationCenter
    var client: ObservationClient
    var stateStore: ObservationStateStore
    var tokens: AddressTokenStore
    var makeQueue: () -> ObservationQueue?
    var attestor: CheckInAttestor
    var now: () -> Date = Date.init
    var calendar: (String?) -> Calendar = { AddressReminderPlanner.calendar(placeTimeZone: $0) }
    /// Waits out a burst's 20 seconds (tests finish bursts by hand).
    var burstTimer: (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    /// D1's one-time key registration with the window's organisation.
    var registerKey: @Sendable (AddressToken, String, String) async throws -> Void = { token, keyId, attestation in
        guard let base = URL(string: token.apiBaseURL) else { return }
        try await AddressModuleClient(baseURL: base).registerAppAttestKey(token: token, keyId: keyId, attestation: attestation)
    }
    /// Waits between two batches of one window (10 seconds apart).
    var pause: (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64(max(0, $0) * 1_000_000_000)) }

    private(set) var state: ObservationState
    private var queueCache: ObservationQueue?
    private var registeredTasks = false
    private var uploading = false
    private var notificationsState: PermissionState = .notAsked
    /// A launch or relaunch heartbeat is owed, with the next burst's fix.
    private var launchHeartbeatDue = false

    private struct ActiveBurst {
        var trigger: String
        var windowId: String?
        var fixes: [ObservationFix]
        var visit: ObservationVisit?
        var requests: Int
        var work: UIBackgroundTaskIdentifier
        var generation: Int
    }
    private var burst: ActiveBurst?
    /// When the last burst ended and its last valid fix (stray-fix guard).
    private var lastBurstEndedAt: Date?
    private var lastBurstFix: ObservationFix?
    private var burstGeneration = 0
    private var burstWaiters: [CheckedContinuation<Void, Never>] = []

    init(
        manager: ObservationLocationManaging? = nil,
        scheduler: ObservationTaskScheduling? = nil,
        motion: ObservationMotion? = nil,
        wifi: ObservationWifiReading = SystemObservationWifi(),
        device: ObservationDevice = SystemObservationDevice(),
        center: AddressNotificationCenter = SystemAddressNotificationCenter(),
        client: ObservationClient = ObservationClient(),
        stateStore: ObservationStateStore? = nil,
        tokens: AddressTokenStore = AddressModule.defaultStore,
        makeQueue: (() -> ObservationQueue?)? = nil,
        attestor: CheckInAttestor = .shared,
        keepAlive: ObservationKeepAliving? = nil
    ) {
        self.manager = manager ?? CLLocationManager()
        self.keepAlive = keepAlive ?? SystemObservationKeepAlive()
        #if canImport(BackgroundTasks)
        self.scheduler = scheduler ?? SystemObservationTaskScheduler()
        #else
        self.scheduler = scheduler
        #endif
        #if canImport(CoreMotion)
        self.motion = motion ?? SystemObservationMotion()
        #else
        self.motion = motion
        #endif
        self.wifi = wifi
        self.device = device
        self.center = center
        self.client = client
        #if canImport(Security)
        self.stateStore = stateStore ?? ObservationStateStore(storage: KeychainAddressSecretStorage(account: "observation-state"))
        self.makeQueue = makeQueue ?? ObservationRuntime.defaultQueue
        #else
        self.stateStore = stateStore ?? ObservationStateStore(storage: InMemoryAddressSecretStorage())
        self.makeQueue = makeQueue ?? { nil }
        #endif
        self.tokens = tokens
        self.attestor = attestor
        self.state = (stateStore ?? ObservationStateStore(storage: InMemoryAddressSecretStorage())).load()
        super.init()
        #if canImport(Security)
        if stateStore == nil { self.state = self.stateStore.load() }
        #endif
        self.manager.delegate = self
    }

    #if canImport(Security)
    nonisolated static func defaultQueue() -> ObservationQueue? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let url = dir.appendingPathComponent("UseSenseAddress", isDirectory: true).appendingPathComponent("queue.sqlite")
        return ObservationQueue(url: url, sealer: ObservationSealer(keyStorage: KeychainAddressSecretStorage(account: "observation-queue-key")))
    }
    #endif

    var queue: ObservationQueue? {
        if queueCache == nil { queueCache = makeQueue() }
        return queueCache
    }

    func window(_ id: String) -> ObservationWindow? { state.windows.first { $0.windowId == id } }

    private func update(_ id: String, _ change: (inout ObservationWindow) -> Void) {
        guard let i = state.windows.firstIndex(where: { $0.windowId == id }) else { return }
        change(&state.windows[i])
        stateStore.save(state)
    }

    private var collecting: [ObservationWindow] { state.windows.filter(\.isCollecting) }

    // MARK: Launch (spec 8.11)

    /// `AddressCheck.configure(launchOptions:)`: registers the background
    /// task handlers (before launch finishes), resumes monitoring, and owes
    /// a heartbeat for this launch or relaunch (SDK-18).
    func configure(launchedForLocation: Bool) {
        registerTasks()
        launchHeartbeatDue = true
        stopFinishedWindows()
        // Dec 2026 phone test: the location indicator stayed on for days
        // after the check ended. iOS keeps a background session and the
        // visit, significant-change and region monitors across relaunches;
        // a launch with nothing to collect ends whatever an earlier process
        // left behind.
        if !keepAliveWanted { keepAlive.releaseInherited() }
        guard !collecting.isEmpty else {
            releaseMonitors()
            return
        }
        reregister()
        Task { @MainActor in
            notificationsState = await device.notifications()
            // A location relaunch: the region, visit or significant-change
            // event arrives at the delegate and takes the burst. Otherwise
            // this launch takes one (it also gives the heartbeat its fix).
            if !launchedForLocation {
                await wake(trigger: device.isActive ? "foreground" : "periodic")
            } else {
                await burstTimer(ObservationWire.maxBurstSeconds)
                if launchHeartbeatDue, await sendLaunchHeartbeats(fix: nil) { await uploadAll() }
            }
        }
    }

    private func registerTasks() {
        guard !registeredTasks, let scheduler else { return }
        registeredTasks = true
        _ = scheduler.register(ObservationCapability.refreshTaskId) { [weak self] task in
            Task { @MainActor in await self?.runRefreshTask(task) }
        }
        _ = scheduler.register(ObservationCapability.uploadTaskId) { [weak self] task in
            Task { @MainActor in await self?.runUploadTask(task) }
        }
    }

    func runRefreshTask(_ task: ObservationBackgroundTask) async {
        task.expirationHandler = { task.setTaskCompleted(success: false) }
        await wake(trigger: "periodic")
        scheduleRefresh()
        task.setTaskCompleted(success: true)
    }

    func runUploadTask(_ task: ObservationBackgroundTask) async {
        task.expirationHandler = { task.setTaskCompleted(success: false) }
        await uploadAll()
        task.setTaskCompleted(success: true)
    }

    /// Re-registers every monitor a collecting window needs. Region,
    /// visit and significant-change monitoring persist across relaunch and
    /// reboot, but a relaunched app must start them again to receive events.
    func reregister() {
        let auth = manager.authorization
        guard auth == .always, !collecting.isEmpty else { return }
        for w in collecting {
            if let g = w.geofence, manager.regionMonitoringAvailable {
                manager.startMonitoringRegion(id: Self.regionPrefix + w.windowId, lat: g.lat, lng: g.lng, radiusM: g.radiusM)
            }
        }
        manager.startMonitoringVisits()
        manager.startMonitoringSignificantLocationChanges()
        state.monitoring = ObservationMonitoring(region: !manager.regionIdentifiers.isEmpty || collecting.contains { $0.geofence != nil && manager.regionMonitoringAvailable },
                                                 visit: true, significantChange: true)
        stateStore.save(state)
        scheduleRefresh()
        updateKeepAlive()
    }

    /// Opens the keep-alive session while any window collects with Always
    /// permission and has not reached `collect_until`; closes it otherwise.
    /// While open, a ticker takes a periodic burst every
    /// `keepAliveBurstSeconds`, so the night has readings without waiting
    /// for iOS to deliver a push.
    func updateKeepAlive() {
        if keepAliveWanted {
            keepAlive.start()
            guard keepAliveTicker == nil else { return }
            keepAliveTicker = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(Self.keepAliveTickSeconds * 1_000_000_000))
                    guard !Task.isCancelled, let self else { return }
                    await self.keepAliveTick()
                }
            }
        } else {
            keepAliveTicker?.cancel()
            keepAliveTicker = nil
            keepAlive.stop()
        }
    }

    /// A window collects with Always permission inside its collection
    /// dates and can still reach the server (a window that cannot would
    /// never hear that it ended).
    private var keepAliveWanted: Bool {
        let t = now()
        return keepAlive.isAvailable && manager.authorization == .always
            && collecting.contains { w in
                if let from = w.collectFrom, t < from.addingTimeInterval(-12 * 3600) { return false }
                if let until = w.collectUntil, t >= until { return false }
                return !tokenLostForGood(w)
            }
    }

    /// One tick: a periodic burst and a heartbeat when a window takes one
    /// now and its last reading is `keepAliveBurstSeconds` old, then the
    /// session is checked against `collect_until`.
    func keepAliveTick() async {
        let t = now()
        let due = collecting.contains { w in
            guard w.allows(trigger: "periodic", at: t, calendar: placeCalendar(w)) else { return false }
            guard let last = w.lastFixAt else { return true }
            return t.timeIntervalSince(last) >= Self.keepAliveBurstSeconds
        }
        if due { _ = await pushWake() }
        stopFinishedWindows()
        updateKeepAlive()
    }

    func scheduleRefresh() {
        guard let w = collecting.first else { return }
        scheduler?.submit(ObservationCapability.refreshTaskId, earliest: now().addingTimeInterval(TimeInterval(w.stillSeconds)), requiresNetwork: false)
    }

    /// Setup's monitoring report (contract section 3, iOS): visit and
    /// significant-change monitoring are started now; region monitoring is
    /// registered on the server's geofence as soon as setup answers, so it
    /// is reported as available.
    func startForSetup() -> ObservationMonitoring {
        guard manager.authorization == .always else { return ObservationMonitoring() }
        manager.startMonitoringVisits()
        manager.startMonitoringSignificantLocationChanges()
        return ObservationMonitoring(region: manager.regionMonitoringAvailable, visit: true, significantChange: true)
    }

    // MARK: Setup answered

    /// Keeps the setup answer: the token in the Phase 1 store, the window
    /// here; starts collection when the route is passive, else stops what
    /// setup started.
    func adopt(_ answer: ObservationSetupAnswer, apiBaseURL: URL) {
        let w = answer.window
        if let old = window(w.windowId) {
            w.lastFixAt = old.lastFixAt
            w.lastBackgroundWakeAt = old.lastBackgroundWakeAt
        }
        w.stopped = false
        w.haltedToken = nil
        w.haltedAt = nil
        w.refusals = 0
        tokens.save(AddressToken(token: answer.token, tokenType: "observation", windowId: w.windowId, expiresAt: answer.tokenExpiresAt,
                                 firstSeenAt: now(), apiBaseURL: apiBaseURL.absoluteString))
        // The person set this check up on this phone just now: it is the one
        // shown. Only a link from elsewhere asks before taking over.
        tokens.activate(windowId: w.windowId)
        // Hosted push: a token the app already handed over covers this window too.
        let windowId = w.windowId
        Task { @MainActor in await AddressModule.shared.registerPush(only: windowId) }
        state.windows.removeAll { $0.windowId == w.windowId }
        state.windows.append(w)
        stateStore.save(state)
        // Bug 10: the phone follows one check of each kind at a place. An
        // older one at the same place stops here and the server is told it
        // was replaced; a check of another place (another person's home on an
        // agent's phone) stands.
        let older = state.windows.filter { o in
            guard o.windowId != w.windowId, o.profile == w.profile, o.replacedBy == nil,
                  !(o.stopped && (o.stopReason == "window_ended" || o.stopReason == "replaced")),
                  let a = o.geofence, let b = w.geofence, a.isSamePlace(as: b) else { return false }
            return true
        }
        for o in older {
            update(o.windowId) { $0.replacedBy = w.windowId }
            if !o.stopped { stopCollection(windowId: o.windowId, reason: "replaced", upload: true) }
        }
        if !older.isEmpty { Task { await self.reportReplaced() } }
        var stop: Task<Void, Never>?
        if w.isCollecting && manager.authorization == .always {
            reregister()
            // Dec 2026: setup happens at the place, often already inside the
            // night. Its readings are the first evidence; without them a phone
            // that then stays still gives iOS nothing to wake the app for.
            let id = w.windowId
            Task { @MainActor in await self.wake(trigger: "foreground", windowId: id) }
        } else {
            stop = stopCollection(windowId: w.windowId, reason: w.route == "check_in" ? "route_check_in" : "permission_withdrawn", upload: true)
        }
        Task { @MainActor in
            // The stop's cancellations finish before this answer's prompts
            // are scheduled, so they never delete them.
            await stop?.value
            await schedule(prompts: answer.prompts, windowId: w.windowId)
            await scheduleSlotReminders(windowId: w.windowId)
        }
    }

    /// The activity consent at setup (address.physical_activity).
    func setActivityConsent(_ granted: Bool, windowId: String) {
        update(windowId) { $0.activityConsented = granted }
    }

    // MARK: Stopping (contract section 9, SDK-30)

    /// Unregisters this window's region; when no window still collects,
    /// visit and significant-change monitoring and the refresh task too
    /// (the upload task stays while anything is queued). Then, in the task
    /// returned, cancels the window's notifications (not on route_check_in:
    /// check-ins and their reminders go on) and uploads what is queued (not
    /// after 410), deleting each batch only when acknowledged. The token,
    /// queue and pepper stay. A caller that schedules anything after awaits
    /// the task, so the cancellations never undo it.
    @discardableResult
    func stopCollection(windowId: String, reason: String?, upload: Bool) -> Task<Void, Never> {
        // Bug 6: what was read in the grace past collect_until never goes up
        // unless an extension moved collect_until past it, which it has not
        // by the time collection stops.
        if let until = window(windowId)?.collectUntil { queue?.deleteBursts(windowId: windowId, from: until) }
        update(windowId) {
            $0.stopped = true
            if let reason { $0.stopReason = reason }
        }
        manager.stopMonitoringRegion(id: Self.regionPrefix + windowId)
        if collecting.isEmpty {
            manager.stopMonitoringVisits()
            manager.stopMonitoringSignificantLocationChanges()
            for id in manager.regionIdentifiers { manager.stopMonitoringRegion(id: id) }
            scheduler?.cancel(ObservationCapability.refreshTaskId)
            if !hasQueuedWork { scheduler?.cancel(ObservationCapability.uploadTaskId) }
            state.monitoring = ObservationMonitoring()
            stateStore.save(state)
        }
        updateKeepAlive()
        let center = self.center
        return Task { @MainActor in
            if reason != "route_check_in" {
                await AddressReminderScheduler(center: center).cancel(windowId: windowId)
                await self.cancelPrompts(windowId: windowId)
                await self.cancelSlotReminders(windowId: windowId)
            }
            if upload { await self.uploadAll() }
        }
    }

    /// Readings wait to go up for some window (section 9: the upload task
    /// runs after a stop while they do).
    private var hasQueuedWork: Bool {
        (queue?.depth() ?? 0) > 0
    }

    /// Stops every window (the host's or the person's Stop).
    func stopAll(reason: String) {
        for w in state.windows where !w.stopped { stopCollection(windowId: w.windowId, reason: reason, upload: true) }
    }

    /// `AddressCheck.clear()`: stops everything and forgets the queue
    /// and every window.
    func clear() {
        for w in state.windows { stopCollection(windowId: w.windowId, reason: "cleared", upload: false) }
        queue?.deleteAll()
        state = ObservationState()
        stateStore.save(state)
    }

    /// Section 9 and PR-5: collection ends at collect_until, reachable or not.
    private func stopFinishedWindows() {
        for w in state.windows where w.isCollecting && w.isPastCollection(now()) {
            stopCollection(windowId: w.windowId, reason: "window_ended", upload: true)
        }
        // A window whose token is gone or has expired never sends again, so
        // it never hears the 410 that ends it and would keep the phone
        // collecting until collect_until.
        for w in state.windows where w.isCollecting && tokenLostForGood(w) {
            stopCollection(windowId: w.windowId, reason: "token_lost", upload: false)
        }
    }

    /// Ends the visit and significant-change monitors and this module's
    /// regions (a host's own regions stay).
    private func releaseMonitors() {
        manager.stopMonitoringVisits()
        manager.stopMonitoringSignificantLocationChanges()
        for id in manager.regionIdentifiers where id.hasPrefix(Self.regionPrefix) { manager.stopMonitoringRegion(id: id) }
        if state.monitoring.visit || state.monitoring.significantChange || state.monitoring.region {
            state.monitoring = ObservationMonitoring()
            stateStore.save(state)
        }
    }

    /// The window can never send again: its token is gone or has expired
    /// (the store returns neither).
    private func tokenLostForGood(_ w: ObservationWindow) -> Bool {
        tokens.load(windowId: w.windowId) == nil
    }

    // MARK: Wakes and bursts (8.5, SDK-19)

    /// One wake: a burst for every window whose period allows `trigger`
    /// (the region's own window takes the region trigger, any other one
    /// reads it as a significant change). `seed` fixes came with the event.
    func wake(trigger: String, windowId: String? = nil, seed: [ObservationFix] = [], visit: ObservationVisit? = nil) async {
        stopFinishedWindows()
        let t = now()
        if !device.isActive {
            for w in collecting { update(w.windowId) { $0.lastBackgroundWakeAt = t } }
        }
        if burst != nil {
            if let visit { await finishVisitAlone(visit) }
            return
        }
        let wanted = collecting.contains { allows($0, trigger: trigger, windowId: windowId) }
        guard wanted || (launchHeartbeatDue && collecting.contains { !$0.isPastCollection(t) && ($0.collectFrom ?? t) <= t }) else {
            if launchHeartbeatDue, await sendLaunchHeartbeats(fix: nil) { await uploadAll() }
            return
        }
        guard manager.authorization == .always || manager.authorization == .whenInUse else {
            await finish(trigger: trigger, windowId: windowId, fixes: [], visit: visit)
            return
        }
        burstGeneration += 1
        let generation = burstGeneration
        burst = ActiveBurst(trigger: trigger, windowId: windowId, fixes: seed, visit: visit, requests: 0, work: device.beginBackgroundWork(), generation: generation)
        if seed.count >= ObservationWire.maxReadingsPerBurst {
            await finishBurst()
            return
        }
        requestFix()
        Task { @MainActor in
            await burstTimer(ObservationWire.maxBurstSeconds)
            // Only the burst this timer was started for.
            if self.burst?.generation == generation { await finishBurst() }
        }
        await withCheckedContinuation { burstWaiters.append($0) }
    }

    /// The server's silent wake push (passive/wake.ts on the server): a
    /// periodic burst, taken only inside the daily period, its upload, and a
    /// heartbeat, inside the 30 seconds iOS gives. True when anything was sent.
    func pushWake() async -> Bool {
        guard !collecting.isEmpty else { return false }
        await wake(trigger: "periodic")
        await sendLaunchHeartbeats(fix: nil)
        return true
    }

    private func allows(_ w: ObservationWindow, trigger: String, windowId: String?) -> Bool {
        let effective = (windowId == nil || windowId == w.windowId) ? trigger : "significant_change"
        return w.allows(trigger: effective, at: now(), calendar: placeCalendar(w))
    }

    /// The Place's calendar: the window's time_zone, else the zone a prompt
    /// named, else the phone's.
    func placeCalendar(_ w: ObservationWindow) -> Calendar {
        calendar(w.timeZone ?? tokens.load(windowId: w.windowId)?.placeTimeZone)
    }

    private func requestFix() {
        guard var b = burst, b.requests < ObservationWire.maxRequestsPerWake else { return }
        b.requests += 1
        burst = b
        manager.requestLocation()
    }

    /// Fixes from CoreLocation: into the burst running, else a significant
    /// change wake of their own.
    func locationsDelivered(_ fixes: [ObservationFix]) async {
        guard !fixes.isEmpty else { return }
        if var b = burst {
            b.fixes.append(contentsOf: fixes)
            burst = b
            if b.fixes.count >= ObservationWire.maxReadingsPerBurst || b.requests >= ObservationWire.maxRequestsPerWake {
                await finishBurst()
            } else {
                requestFix()
            }
        } else {
            if isTailOfLastBurst(fixes) { return }
            await wake(trigger: "significant_change", seed: fixes)
        }
    }

    /// A fix soon after a burst, from about where that burst was, is a late
    /// reply to the burst's own requests, not a move: no burst of its own.
    func isTailOfLastBurst(_ fixes: [ObservationFix]) -> Bool {
        guard let ended = lastBurstEndedAt, now().timeIntervalSince(ended) < Self.strayWakeQuietSeconds else { return false }
        guard let last = lastBurstFix, let f = fixes.last(where: { $0.accuracyM >= 0 }) else { return true }
        return Self.metersBetween(last, f) < Self.strayWakeMoveMeters
    }

    static func metersBetween(_ a: ObservationFix, _ b: ObservationFix) -> Double {
        let r = 6_371_000.0, rad = Double.pi / 180
        let dLat = (b.lat - a.lat) * rad, dLng = (b.lng - a.lng) * rad
        let h = sin(dLat / 2) * sin(dLat / 2) + cos(a.lat * rad) * cos(b.lat * rad) * sin(dLng / 2) * sin(dLng / 2)
        return 2 * r * asin(min(1, sqrt(h)))
    }

    func locationFailed() async {
        guard let b = burst else { return }
        if b.requests >= ObservationWire.maxRequestsPerWake { await finishBurst() } else { requestFix() }
    }

    func finishBurst() async {
        guard let b = burst else { return }
        burst = nil
        lastBurstEndedAt = now()
        if let f = b.fixes.last(where: { $0.accuracyM >= 0 }) { lastBurstFix = f }
        await finish(trigger: b.trigger, windowId: b.windowId, fixes: b.fixes, visit: b.visit)
        device.endBackgroundWork(b.work)
        let waiters = burstWaiters
        burstWaiters = []
        waiters.forEach { $0.resume() }
    }

    private func finishVisitAlone(_ visit: ObservationVisit) async {
        for w in collecting where allows(w, trigger: "visit", windowId: nil) {
            if let b = ObservationWire.burst(trigger: "visit", fixes: [], visit: visit, capturedAt: now()) {
                queue?.add(burst: b, windowId: w.windowId)
            }
        }
    }

    private func finish(trigger: String, windowId: String?, fixes all: [ObservationFix], visit: ObservationVisit?) async {
        let t = now()
        // A fix stamped more than 5 minutes ahead is never sent (the server
        // would drop it); it counts in `dropped`.
        let fixes = all.filter { $0.capturedAt.timeIntervalSince(t) <= ObservationWire.maxAheadS }
        let ahead = all.count - fixes.count
        let bssid = Self.wifiEntitled && collecting.contains(where: \.wantsWifi) ? await wifi.connectedBSSID() : nil
        for w in collecting where allows(w, trigger: trigger, windowId: windowId) {
            let label = (windowId == nil || windowId == w.windowId) ? trigger : "significant_change"
            var radio: [[String: Any]] = []
            if w.wantsWifi, let bssid, let pepper = w.pepper, let h = RadioHash.wifi(bssid: bssid, pepper: pepper) {
                // iOS gives no signal strength for the connected network.
                radio = [["h": h, "rssi": NSNull(), "connected": true]]
            }
            if ahead > 0 { queue?.countDropped(ahead, windowId: w.windowId) }
            if let b = ObservationWire.burst(trigger: label, fixes: fixes, visit: visit, wifi: radio, capturedAt: t) {
                queue?.add(burst: b, windowId: w.windowId)
                if ObservationWire.readingCount(b) > 0 { update(w.windowId) { $0.lastFixAt = t } }
            }
        }
        if launchHeartbeatDue {
            let usable = fixes.filter { t.timeIntervalSince($0.capturedAt) <= ObservationWire.maxFixAgeS }.max { $0.capturedAt < $1.capturedAt }
            await sendLaunchHeartbeats(fix: usable)
        }
        await uploadAll()
    }

    // MARK: Heartbeats (section 5)

    func permissions() -> ObservationPermissions {
        let (location, background) = PermissionMapping.location(manager.authorization)
        return ObservationPermissions(
            location: location, precise: manager.isPrecise, backgroundLocation: background,
            activity: motion?.authorization ?? .unavailable, notifications: notificationsState
        )
    }

    /// HS-9: the motion history since the server last heard from this
    /// window (its last reading or the motion it last took), for a launch
    /// heartbeat. Nil without the activity consent and permission, or when
    /// the gap is short.
    func motionGap(for w: ObservationWindow, to t: Date) async -> [String: Any]? {
        guard w.activityConsented, let motion, motion.authorization == .granted else { return nil }
        let heard = [w.motionSentThrough, w.lastFixAt].compactMap { $0 }.max() ?? w.collectFrom
        guard let heard else { return nil }
        let from = max(heard, t.addingTimeInterval(-MotionHistory.keptSeconds))
        guard t.timeIntervalSince(from) >= MotionHistory.minGapSeconds else { return nil }
        // An hour before, so the activity already in force at `from` is known.
        let samples = await motion.samples(from: from.addingTimeInterval(-3600), to: t)
        return MotionHistory.json(samples, from: from, to: t)
    }

    /// The heartbeat as it stands now. `fix` only on a launch heartbeat; `motion` (HS-9) likewise.
    func heartbeat(for w: ObservationWindow, fix: ObservationFix? = nil, motion gap: [String: Any]? = nil) -> [String: Any] {
        let t = now()
        func iso(_ d: Date?) -> Any { d.map { CheckInCapture.isoString($0) as Any } ?? NSNull() }
        var h: [String: Any] = [
            "at": CheckInCapture.isoString(t),
            "permissions": permissions().json,
            "power": device.power().json,
            "location_services_on": manager.servicesEnabled,
            "last_fix_at": iso(w.lastFixAt),
            "last_background_wake_at": iso(w.lastBackgroundWakeAt),
            "queue_depth": queue?.depth(windowId: w.windowId) ?? 0,
            "monitoring": ObservationMonitoring(
                region: manager.regionIdentifiers.contains(Self.regionPrefix + w.windowId),
                visit: w.isCollecting && state.monitoring.visit,
                significantChange: w.isCollecting && state.monitoring.significantChange
            ).json,
        ]
        if let fix, let r = ObservationWire.reading(fix, capturedAt: t) { h["fix"] = r }
        if let gap { h["motion"] = gap }
        return h
    }

    /// Bug 10: tells the server, under each replaced window's own token,
    /// which check replaced it, until it has heard (a 200 or the window
    /// already ended). Run on adopt and on every launch.
    func reportReplaced() async {
        for w in state.windows where w.replacedBy != nil {
            guard let newer = w.replacedBy, let token = tokens.load(windowId: w.windowId), let base = URL(string: token.apiBaseURL),
                  let request = ObservationClient.heartbeatRequest(base: base, token: token.token, windowId: w.windowId, heartbeat: heartbeat(for: w), replacedBy: newer)
            else { continue }
            switch await client.send(request) {
            case .ok, .windowEnded, .unauthorized, .invalid:
                // Heard, already over, or the token is gone: nothing more to tell.
                update(w.windowId) { $0.replacedBy = nil; $0.stopped = true; $0.stopReason = "replaced" }
            default:
                break // offline or rate limited: tried again on the next launch
            }
        }
    }

    /// Every launch or relaunch, once per window (the server takes one per
    /// window per minute). A refused token gets this one try whatever its
    /// backoff. True when a refused token was taken again (its queue may go).
    @discardableResult
    func sendLaunchHeartbeats(fix: ObservationFix?) async -> Bool {
        launchHeartbeatDue = false
        await reportReplaced()
        let t = now()
        var recovered = false
        for w in collecting {
            if let last = w.lastHeartbeatAt, t.timeIntervalSince(last) < 60 { continue }
            guard let token = usableToken(w, launch: true), let base = URL(string: token.apiBaseURL) else { continue }
            let gap = await motionGap(for: w, to: t)
            guard let request = ObservationClient.heartbeatRequest(base: base, token: token.token, windowId: w.windowId,
                                                                   heartbeat: heartbeat(for: w, fix: (w.collectFrom ?? t) <= t ? fix : nil, motion: gap)) else { continue }
            let wasHalted = w.haltedToken == token.token
            update(w.windowId) { $0.lastHeartbeatAt = t }
            let outcome = await client.send(request)
            // HS-9: sent once: the next launch starts from here.
            if gap != nil, case .ok = outcome { update(w.windowId) { $0.motionSentThrough = t } }
            await handle(outcome, windowId: w.windowId, token: token, batch: nil)
            if wasHalted && window(w.windowId)?.haltedToken == nil { recovered = true }
        }
        return recovered
    }

    /// The window's token, or nil while it may not be used: a refused token
    /// waits out its backoff (not on a launch) and is never tried again
    /// once it has expired.
    private func usableToken(_ w: ObservationWindow, launch: Bool = false) -> AddressToken? {
        guard let token = tokens.load(windowId: w.windowId) else { return nil }
        guard token.token == w.haltedToken else { return token }
        if let expires = token.expiresAt, expires <= now() { return nil }
        if launch { return token }
        return now() >= refusedRetryAt(w) ? token : nil
    }

    /// When a refused token is tried again. A halt stored before `haltedAt`
    /// existed is tried at once.
    private func refusedRetryAt(_ w: ObservationWindow) -> Date {
        guard let at = w.haltedAt else { return .distantPast }
        return at.addingTimeInterval(ObservationBackoff.refusedDelay(refusals: w.refusals))
    }

    /// The window's token was refused and nothing newer has come.
    private func isRefused(_ w: ObservationWindow) -> Bool {
        guard let halted = w.haltedToken else { return false }
        return tokens.load(windowId: w.windowId)?.token == halted
    }

    // MARK: Upload (sections 4, 6, 10)

    /// Uploads every window's queue: frozen batches first (retries reuse
    /// their id, seq and bytes), one request at a time, so a check-in's
    /// assertion and a batch's never race.
    func uploadAll() async {
        guard !uploading, let queue else { return }
        uploading = true
        defer { uploading = false }
        for id in state.windows.map(\.windowId) {
            var sent = 0
            while let w = window(id), let token = usableToken(w), let base = URL(string: token.apiBaseURL) {
                if let next = w.nextUploadAt, now() < next { break }
                let batch: QueuedBatch?
                if let frozen = queue.frozenBatch(windowId: id) {
                    batch = frozen
                } else {
                    batch = await freeze(w, queue: queue)
                }
                guard let batch else {
                    // A refused token due another try with nothing queued:
                    // a heartbeat asks whether it is taken again.
                    if w.haltedToken == token.token { await probe(w, token: token, base: base) }
                    break
                }
                // One batch per window per 10 seconds; a few per wake, the
                // rest from the upload task (the background time is short).
                if let last = w.lastUploadAt, now().timeIntervalSince(last) < TimeInterval(w.minIntervalSeconds) {
                    let at = last.addingTimeInterval(TimeInterval(w.minIntervalSeconds))
                    guard sent < Self.batchesPerWake else { scheduleUpload(at: at); break }
                    await pause(at.timeIntervalSince(now()))
                }
                sent += 1
                if await !send(batch, token: token, base: base) { break }
            }
        }
    }

    static let batchesPerWake = 3

    /// One heartbeat with a refused token whose backoff is over.
    private func probe(_ w: ObservationWindow, token: AddressToken, base: URL) async {
        let t = now()
        if let last = w.lastHeartbeatAt, t.timeIntervalSince(last) < 60 { return }
        guard let request = ObservationClient.heartbeatRequest(base: base, token: token.token, windowId: w.windowId, heartbeat: heartbeat(for: w)) else { return }
        update(w.windowId) { $0.lastHeartbeatAt = t }
        await handle(await client.send(request), windowId: w.windowId, token: token, batch: nil)
    }

    /// One batch: gzip of the exact body, its assertion, the answer applied.
    private func send(_ batch: QueuedBatch, token: AddressToken, base: URL) async -> Bool {
        update(batch.windowId) { $0.lastUploadAt = self.now() }
        guard let gz = Gzip.frame(batch.body) else { return false }
        // The assertion and its request under the attestor's gate (counter order).
        await attestor.beginSend()
        let header = await attest(batch, token: token)
        let outcome = await client.send(ObservationClient.batchRequest(base: base, token: token.token, batchId: batch.batchId, gzipped: gz, attestation: header))
        await attestor.endSend()
        return await handle(outcome, windowId: batch.windowId, token: token, batch: batch)
    }

    private func freeze(_ w: ObservationWindow, queue: ObservationQueue) async -> QueuedBatch? {
        let pending = queue.pendingBursts(windowId: w.windowId)
        var samples: [ActivitySample] = []
        // Activity only while address.physical_activity is granted.
        if w.activityConsented, let motion, motion.authorization == .granted,
           let first = pending.compactMap({ ObservationWire.burstTime($0.burst) }).min() {
            samples = await motion.samples(from: first.addingTimeInterval(-3600), to: now())
            update(w.windowId) { $0.lastActivityQueryAt = self.now() }
        }
        let heartbeat = heartbeat(for: w)
        let limit = min(w.maxReadings, w.batchReadingLimit ?? w.maxReadings)
        let maxCompressed = w.maxCompressedBytes
        return queue.freezeBatch(windowId: w.windowId, maxReadings: limit, heldFrom: w.collectUntil, build: { batchId, seq, bursts, dropped, since in
            try ObservationBatch.body(batchId: batchId, windowId: w.windowId, seq: seq, pepperVersion: w.pepperVersion,
                                      bursts: ActivityMapping.attach(samples, to: bursts), dropped: dropped, droppedSince: since, heartbeat: heartbeat)
        }, fits: { body in
            body.count <= ObservationBatch.maxUncompressedBytes && (Gzip.frame(body)?.count ?? Int.max) <= maxCompressed
        })
    }

    /// Section 6: an App Attest assertion with the install's key over
    /// SHA-256(B). Never holds the upload: none in 10 seconds, none sent.
    private func attest(_ batch: QueuedBatch, token: AddressToken) async -> String? {
        let hash = ObservationBatch.clientDataHash(batchId: batch.batchId, windowId: batch.windowId, seq: batch.seq, body: batch.body)
        let attestor = self.attestor
        let register = self.registerKey
        let made = await Deadline.run(seconds: CheckInAttestation.timeoutSeconds) {
            await attestor.assertion(clientDataHash: hash, scope: "window:\(batch.windowId)") { keyId, attestation in
                try await register(token, keyId, attestation)
            }
        }
        guard let (keyId, assertion) = made ?? nil else { return nil }
        return ObservationBatch.attestationHeader(keyId: keyId, assertion: assertion)
    }

    /// Applies one answer. True when the next batch may go now.
    @discardableResult
    func handle(_ outcome: IngestOutcome, windowId: String, token: AddressToken, batch: QueuedBatch?) async -> Bool {
        // A heartbeat alone: only its envelope, a dead token or an ended
        // window count; its 429 or failure never holds the batches back.
        if batch == nil {
            switch outcome {
            case .ok, .unauthorized, .windowEnded: break
            default: return false
            }
        }
        switch outcome {
        case .ok(let envelope):
            if let batch { queue?.acknowledge(batchId: batch.batchId) }
            update(windowId) {
                $0.failures = 0; $0.nextUploadAt = nil; $0.batchReadingLimit = nil
                $0.haltedToken = nil; $0.haltedAt = nil; $0.refusals = 0
            }
            if let envelope { await apply(envelope, windowId: windowId) }
            // After a stop the rest of the queue still goes (section 9).
            return true
        case .unauthorized:
            // Keep the queue. A 401 can pass (a proxy, a deploy): the token
            // is tried again after a backoff, on every launch, or replaced
            // by a new one (a check-in link, the host reopening the run).
            let t = now()
            var refusals = 0
            update(windowId) {
                if $0.haltedToken != token.token { $0.refusals = 0 }
                $0.haltedToken = token.token
                $0.haltedAt = t
                $0.refusals += 1
                refusals = $0.refusals
            }
            let at = t.addingTimeInterval(ObservationBackoff.refusedDelay(refusals: refusals))
            if token.expiresAt.map({ at < $0 }) ?? true { scheduleUpload(at: at) }
            return false
        case .windowEnded:
            queue?.deleteWindow(windowId)
            stopCollection(windowId: windowId, reason: "window_ended", upload: false)
            return false
        case .invalid:
            if let batch { queue?.discard(batch) }
            return true
        case .tooLarge:
            if let batch {
                queue?.unfreeze(batch)
                update(windowId) { $0.batchReadingLimit = max(1, batch.readings / 2) }
            }
            return batch != nil
        case .rateLimited(let seconds):
            let at = now().addingTimeInterval(seconds)
            update(windowId) { $0.nextUploadAt = at }
            scheduleUpload(at: at)
            return false
        case .failed:
            var failures = 0
            update(windowId) { $0.failures += 1; failures = $0.failures }
            let at = now().addingTimeInterval(ObservationBackoff.delay(failures: failures))
            update(windowId) { $0.nextUploadAt = at }
            scheduleUpload(at: at)
            return false
        }
    }

    /// Asked for while anything is queued, collecting or not (section 9).
    private func scheduleUpload(at: Date) {
        guard !collecting.isEmpty || hasQueuedWork else { return }
        scheduler?.submit(ObservationCapability.uploadTaskId, earliest: at, requiresNetwork: true)
    }

    // MARK: The envelope (section 7)

    func apply(_ envelope: ObservationEnvelope, windowId: String) async {
        guard var w = window(windowId) else { return }
        let wasStopped = w.stopped
        let zone = w.timeZone
        let result = envelope.apply(to: &w)
        if let i = state.windows.firstIndex(where: { $0.windowId == windowId }) { state.windows[i] = w }
        stateStore.save(state)
        // After a stop or collect_until, what is queued still goes (section
        // 9; inside an upload the running one sends it), and the stop's
        // cancellations finish before anything below is scheduled.
        var stop: Task<Void, Never>?
        if result.stop && !wasStopped {
            stop = stopCollection(windowId: windowId, reason: w.stopReason, upload: true)
        } else if result.regionChanged && w.isCollecting, let g = w.geofence {
            manager.stopMonitoringRegion(id: Self.regionPrefix + windowId)
            manager.startMonitoringRegion(id: Self.regionPrefix + windowId, lat: g.lat, lng: g.lng, radiusM: g.radiusM)
        }
        // The server answered: past collect_until it would have extended by
        // now if it meant to (it decides before the last night), so the
        // grace (bug 6) is over at once.
        if stop == nil && w.isCollecting && (w.isPastCollection(now()) || w.isInGrace(now())) {
            stop = stopCollection(windowId: windowId, reason: "window_ended", upload: true)
        }
        await stop?.value
        if !envelope.prompts.isEmpty { await schedule(prompts: envelope.prompts, windowId: windowId) }
        if w.timeZone != zone && w.unannouncedSlotStart != nil { await scheduleSlotReminders(windowId: windowId) }
    }

    // MARK: Prompts (Phase 1 local prompts, scheduled by id)

    static func promptIdentifier(windowId: String, notificationId: String) -> String {
        "\(promptPrefix)\(notificationId).\(windowId)"
    }

    /// Shows each prompt now (or at 07:00 Place time when it is quiet
    /// hours, NT-4), never after it expires. The same id replaces.
    func schedule(prompts: [AddressLocalPrompt], windowId: String) async {
        guard AddressReminderScheduler.canDeliver(await center.authorization()) else { return }
        for request in promptRequests(prompts, windowId: windowId) {
            center.removePending([request.identifier])
            try? await center.add(request)
        }
    }

    /// The prompts' notifications, built in one plain pass.
    private func promptRequests(_ prompts: [AddressLocalPrompt], windowId: String) -> [UNNotificationRequest] {
        let t = now()
        let zone = window(windowId)?.timeZone ?? tokens.load(windowId: windowId)?.placeTimeZone
        return prompts.compactMap { p in
            let cal = calendar(p.timeZone ?? zone)
            // NT-4: the unannounced check-in is exempt from quiet hours.
            let unannounced = p.template == UnannouncedCheckIn.template
            let at = unannounced ? t : AddressReminderPlanner.outsideQuietHours(t, calendar: cal)
            if let expires = p.expiresAt, at >= expires { return nil }
            return Self.request(id: Self.promptIdentifier(windowId: windowId, notificationId: p.notificationId),
                                title: p.title.isEmpty ? AddressReminderPlanner.title : p.title, body: p.body,
                                link: AddressPrompt.link(notificationId: p.notificationId, action: unannounced ? "unannounced" : "open_progress", windowId: windowId),
                                at: at.timeIntervalSince(t) < 1 ? nil : at, calendar: cal)
        }
    }

    /// One local notification: now (`at` nil) or at `at` in `calendar`'s zone.
    @inline(never)
    static func request(id: String, title: String, body: String, link: URL, at: Date?, calendar: Calendar) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.userInfo = [AddressReminderPlanner.userInfoLinkKey: link.absoluteString]
        let trigger: UNNotificationTrigger
        if let at {
            var parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: at)
            parts.timeZone = calendar.timeZone
            trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
        } else {
            trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        }
        return UNNotificationRequest(identifier: id, content: content, trigger: trigger)
    }

    /// RE-24: a reminder at the start of the picked slot, Place time, on
    /// each remaining day, so the day of the check-in is not revealed.
    func scheduleSlotReminders(windowId: String) async {
        await cancelSlotReminders(windowId: windowId)
        guard AddressReminderScheduler.canDeliver(await center.authorization()) else { return }
        for request in slotRequests(windowId: windowId) { try? await center.add(request) }
    }

    private func slotRequests(windowId: String) -> [UNNotificationRequest] {
        guard let w = window(windowId), let start = w.unannouncedSlotStart, let ends = w.endsAt ?? w.collectUntil else { return [] }
        let cal = placeCalendar(w)
        let body = "Your check-in time starts now. If we ask you to check in at \(w.profile == "shop" ? "your shop" : "home"), you'll have 20 minutes once you open the message."
        let link = AddressPrompt.link(notificationId: "local-slot", action: "open_progress", windowId: windowId)
        let day = DateFormatter()
        day.calendar = cal
        day.timeZone = cal.timeZone
        day.dateFormat = "yyyyMMdd"
        return UnannouncedCheckIn.reminderDates(slotStart: start, now: now(), endsAt: ends, calendar: cal).map {
            Self.request(id: "\(Self.slotPrefix)\(day.string(from: $0)).\(windowId)", title: AddressReminderPlanner.title, body: body, link: link, at: $0, calendar: cal)
        }
    }

    func cancelSlotReminders(windowId: String) async {
        let ids = await center.pendingIdentifiers().filter { $0.hasPrefix(Self.slotPrefix) && $0.hasSuffix(".\(windowId)") }
        if !ids.isEmpty { center.removePending(ids) }
    }

    /// SDK-35: the unannounced prompt was opened. The 20 minutes start at
    /// the first opening of this prompt and never restart. Returns when
    /// submitting stops.
    func openUnannounced(windowId: String, notificationId: String, expiresAt: Date?) -> Date {
        let t = now()
        var started = t
        update(windowId) {
            if $0.countdownId == notificationId, let s = $0.countdownStartedAt { started = s; return }
            $0.countdownId = notificationId
            $0.countdownStartedAt = t
        }
        return UnannouncedCheckIn.deadline(openedAt: started, expiresAt: expiresAt)
    }

    func cancelPrompts(windowId: String) async {
        let ids = await center.pendingIdentifiers().filter { $0.hasPrefix(Self.promptPrefix) && $0.hasSuffix(".\(windowId)") }
        if !ids.isEmpty { center.removePending(ids) }
    }

    // MARK: Status

    /// The not-working reason while the server refuses this phone's token
    /// (401): nothing goes up until it is taken again or replaced.
    nonisolated static let tokenRefusedReason = "This phone can't send your address check right now. We'll keep trying. If this stays, open the latest message about your address check."

    func status(windowId: String?) -> (route: String?, health: String?, collecting: Bool, notWorking: String?) {
        guard let id = windowId, let w = window(id) else { return (nil, nil, false, nil) }
        var reason = w.isCollecting ? permissions().notWorkingReason : nil
        if reason == nil && w.isCollecting && isRefused(w) { reason = Self.tokenRefusedReason }
        return (w.route, w.health, w.isCollecting, reason)
    }
}

// MARK: - CLLocationManagerDelegate

extension ObservationRuntime: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let fixes = locations.map(ObservationFix.init)
        Task { @MainActor in await self.locationsDelivered(fixes) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in await self.locationFailed() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        let v = ObservationVisit(visit)
        Task { @MainActor in await self.wake(trigger: "visit", visit: v) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
        handleRegion(region.identifier, trigger: "geofence_enter")
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        handleRegion(region.identifier, trigger: "geofence_exit")
    }

    nonisolated private func handleRegion(_ identifier: String, trigger: String) {
        guard identifier.hasPrefix(Self.regionPrefix) else { return }
        let windowId = String(identifier.dropFirst(Self.regionPrefix.count))
        Task { @MainActor in await self.wake(trigger: trigger, windowId: windowId) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: Error) {
        guard let id = region?.identifier, id.hasPrefix(Self.regionPrefix) else { return }
        Task { @MainActor in
            self.state.monitoring.region = false
            self.stateStore.save(self.state)
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            self.updateKeepAlive()
            // Always withdrawn in Settings: the next heartbeat says so and
            // the server moves the route (RE-22).
            if self.manager.authorization != .always && !self.collecting.isEmpty {
                self.launchHeartbeatDue = true
                await self.sendLaunchHeartbeats(fix: nil)
            }
        }
    }
}
#endif
