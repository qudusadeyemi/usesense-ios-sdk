#if canImport(UIKit) && canImport(SwiftUI) && canImport(UserNotifications)
import SwiftUI
@_spi(UseSenseAddress) import UseSenseSDK
import UIKit
import UniformTypeIdentifiers
import UserNotifications

/// The address module (HaA spec 8.3, 8.5, 8.10, 8.11): the observation
/// token in the Keychain, background observation (region, visit and
/// significant-change monitoring and two background tasks; never the
/// `location` background mode), the progress screen, local reminders and
/// prompts, and the `<your scheme>://prompt` deep link.
///
/// The module is optional: add the UseSenseAddress product (Swift Package
/// Manager) or pod. `configure` registers its Flow steps with the core
/// runner; an app that runs address steps in a Flow but never configures
/// the background check calls `AddressCheck.register()` at launch instead.
///
/// ```swift
/// // application(_:didFinishLaunchingWithOptions:), before returning
/// AddressCheck.configure(launchOptions: launchOptions, deepLinkScheme: "acmebank")
/// // scene(_:openURLContexts:) or application(_:open:options:)
/// if AddressCheck.handle(url: url) { AddressCheck.open(from: root) }
/// // userNotificationCenter(_:didReceive:withCompletionHandler:)
/// if AddressCheck.handle(notificationResponse: response) { AddressCheck.open(from: root) }
/// ```
public enum AddressCheck {
    /// Registers the address steps with the Flow runner: from now on runs
    /// announce the address capabilities (`address_capture_v1`,
    /// `location_v1`, `check_in_v1`, `door_photo_v1`, `agent_visit_v1`,
    /// and the observation ones when `configure(launchOptions:)` was
    /// called) and render those steps. Safe to call more than once. Without
    /// it the core SDK announces none of them, and the server sends its
    /// fallbacks (a plain form for an address).
    public static func register() {
        FlowStepExtensions.register(AddressFlowSteps.shared)
    }

    /// True once `register()` (or `configure`) has run.
    public static var isRegistered: Bool {
        FlowStepExtensions.all.contains { $0 === AddressFlowSteps.shared }
    }

    /// Sets your app's deep-link scheme and the API the module talks to.
    /// Call once at launch, before returning from
    /// `application(_:didFinishLaunchingWithOptions:)`.
    ///
    /// `deepLinkScheme` is your app's own URL scheme for address prompts,
    /// the same value your organisation set as its deep link scheme in
    /// Sense, registered as a URL type in your Info.plist. There is no
    /// shared scheme: `handle(url:)` accepts only links on this one. A
    /// scheme the contract does not allow (for example `http`, `tel` or
    /// anything starting `usesense`) is refused, and then no link is
    /// accepted.
    ///
    /// `apiBaseURL`: nil (the default) keeps the base already set, so
    /// setting the scheme later never undoes a staging base set at launch;
    /// production when none was ever set.
    public static func configure(deepLinkScheme: String, apiBaseURL: URL? = nil) {
        register()
        let scheme = AddressDeepLinkScheme.normalised(deepLinkScheme)
        if scheme == nil {
            USTrace.log("address: deep link scheme \"\(deepLinkScheme)\" is not allowed; no prompt link will be accepted")
        }
        AddressDeepLinkScheme.configured = scheme
        if let apiBaseURL { onMain { AddressModule.shared.apiBaseURL = apiBaseURL } }
    }

    /// Phase 2: call in `application(_:didFinishLaunchingWithOptions:)`,
    /// on the main thread, before returning. Registers the background task
    /// handlers (`ai.usesense.address.refresh`, `ai.usesense.address.upload`;
    /// list both under `BGTaskSchedulerPermittedIdentifiers`), resumes
    /// monitoring after a relaunch (including one for a location event),
    /// and sends this launch's heartbeat. Without this call the SDK does
    /// not offer background observation and the server uses check-ins.
    ///
    /// `accessWiFiInformation`: true only when your app holds the Access
    /// Wi-Fi Information entitlement; then the connected network's BSSID is
    /// hashed on the phone and sent (never its name). `apiBaseURL`: nil
    /// keeps the base already set (production when none was).
    public static func configure(
        launchOptions: [UIApplication.LaunchOptionsKey: Any]?,
        deepLinkScheme: String? = nil,
        apiBaseURL: URL? = nil,
        accessWiFiInformation: Bool = false
    ) {
        register()
        if let deepLinkScheme {
            configure(deepLinkScheme: deepLinkScheme, apiBaseURL: apiBaseURL)
        } else if let apiBaseURL {
            onMain { AddressModule.shared.apiBaseURL = apiBaseURL }
        }
        ObservationRuntime.wifiEntitled = accessWiFiInformation
        let forLocation = launchOptions?[.location] != nil
        ObservationRuntime.isConfigured = true
        let start = { MainActor.assumeIsolated { ObservationRuntime.shared.configure(launchedForLocation: forLocation) } }
        if Thread.isMainThread { start() } else { DispatchQueue.main.sync(execute: start) }
    }

    /// The address check this device holds, read from the Keychain with no
    /// network call. Nil when there is none, or its token has expired.
    public static func status() -> ObservationStatus? {
        guard let token = AddressModule.defaultStore.load() else { return nil }
        var status = ObservationStatus(windowId: token.windowId, claimId: token.claimId, expiresAt: token.expiresAt)
        let read = {
            MainActor.assumeIsolated { () -> (String?, String?, Bool, String?) in
                ObservationRuntime.isConfigured ? ObservationRuntime.shared.status(windowId: token.windowId) : (nil, nil, false, nil)
            }
        }
        let s = Thread.isMainThread ? read() : DispatchQueue.main.sync(execute: read)
        status.route = s.0
        status.health = s.1
        status.isCollecting = s.2
        status.notWorkingReason = s.3
        return status
    }

    /// Handles a `<your scheme>://prompt` link, the scheme being the one
    /// given to `configure`. Returns false for any other URL. A link with an
    /// exchange code is swapped for a token in the background; call
    /// `open(from:)` to show the progress screen.
    @discardableResult
    public static func handle(url: URL) -> Bool {
        guard let prompt = AddressPrompt.parse(url, scheme: AddressDeepLinkScheme.configured) else { return false }
        onMain { AddressModule.shared.accept(prompt) }
        return true
    }

    /// Handles a tap on one of the module's local notifications. Returns
    /// false for anyone else's.
    /// Also handles a tap on a push Sense sent through your APNs key
    /// (hosted push): the server is told it was opened.
    @discardableResult
    public static func handle(notificationResponse: UNNotificationResponse) -> Bool {
        let info = notificationResponse.notification.request.content.userInfo
        if let prompt = AddressPushPayload.prompt(fromUserInfo: info) {
            onMain { AddressModule.shared.accept(prompt) }
            return true
        }
        guard let url = AddressReminderPlanner.link(fromUserInfo: info),
              let prompt = AddressPrompt.parseLocal(url) else { return false }
        onMain { AddressModule.shared.accept(prompt) }
        return true
    }

    /// True for a push Sense sent (hosted push). Use it in
    /// `userNotificationCenter(_:willPresent:)` to show it in the foreground.
    public static func isAddressPush(userInfo: [AnyHashable: Any]) -> Bool {
        AddressPushPayload.prompt(fromUserInfo: userInfo) != nil
    }

    /// Hosted push (optional; your organisation adds its APNs key in Sense,
    /// Settings, Data). Pass the token from
    /// `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    /// The SDK registers it for every address check on this phone, and for
    /// ones that start later. Without it Sense uses the other channels.
    ///
    /// `apnsEnvironment`: "sandbox" or "production"; nil reads it from the
    /// build's provisioning profile (Xcode debug builds are sandbox).
    public static func setPushToken(_ deviceToken: Data, apnsEnvironment: String? = nil) {
        let env = apnsEnvironment == "sandbox" || apnsEnvironment == "production" ? apnsEnvironment! : AddressPushDevice.detectEnvironment()
        let device = AddressPushDevice(token: AddressPushDevice.hex(deviceToken), apnsEnvironment: env)
        onMain {
            AddressPushTokenStore.save(device)
            Task { @MainActor in await AddressModule.shared.registerPush() }
        }
    }

    /// Hosted push: the silent wake Sense sends a few times a night while
    /// the check runs in the background. A phone that stays at home gives
    /// iOS no location event to wake the app for, so this push is what lets
    /// it take that night's readings. Call from
    /// `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`
    /// (list `remote-notification` under `UIBackgroundModes`). True when the
    /// push was Sense's: the SDK takes its readings, uploads them and calls
    /// `completion` within iOS's 30 seconds. False for anyone else's push,
    /// whose `completion` stays yours to call.
    @discardableResult
    public static func handleBackgroundPush(userInfo: [AnyHashable: Any], completion: @escaping (UIBackgroundFetchResult) -> Void) -> Bool {
        guard AddressPushPayload.isWake(userInfo) else { return false }
        onMain {
            guard let runtime = AddressModule.shared.observation else { completion(.noData); return }
            Task { @MainActor in completion(await runtime.pushWake() ? .newData : .noData) }
        }
        return true
    }

    /// Presents the progress screen: the units, health, the next action,
    /// reminders, and "What's collected and how to stop". `completion` runs
    /// when the screen is closed.
    public static func open(from presenter: UIViewController, completion: (() -> Void)? = nil) {
        onMain { AddressModule.shared.open(from: presenter, completion: completion) }
    }

    /// The customer or the host stops the check: the server is told; every
    /// region, visit and significant-change monitor and background task is
    /// unregistered and the module's notifications are cancelled; what is
    /// queued is uploaded. The token is kept until the server revokes it
    /// (SDK-30).
    public static func stop(completion: ((Result<Void, FlowError>) -> Void)? = nil) {
        onMain {
            Task { @MainActor in
                let result = await AddressModule.shared.stop()
                completion?(result)
            }
        }
    }

    /// Forgets everything the module holds on this device: every window's
    /// token, this install's exchange binding, and the module's reminders.
    /// Call it when the person signs out of the host app. Nothing is sent to
    /// the server: a check still running there carries on until it ends
    /// (to stop it, call `stop` first). `completion` runs on the main
    /// thread once everything is gone.
    public static func clear(completion: (() -> Void)? = nil) {
        onMain {
            Task { @MainActor in
                await AddressModule.shared.clear()
                completion?()
            }
        }
    }

    /// Every entry point may be called from any thread (a wrapper's bridge
    /// often is not on the main one). The work runs on the main actor, in
    /// the order the calls were made.
    private static func onMain(_ work: @escaping @MainActor () -> Void) {
        Task { @MainActor in work() }
    }
}

/// What `AddressCheck.status()` reports.
public struct ObservationStatus: Sendable, Equatable {
    public let windowId: String?
    public let claimId: String?
    public let expiresAt: Date?
    /// `passive` (background observation) or `check_in`; nil when this
    /// phone did not set the window up.
    public internal(set) var route: String? = nil
    /// The server's last word on the window's health: `working`,
    /// `degraded` or `not_working`.
    public internal(set) var health: String? = nil
    /// Background collection is running for the window on this phone.
    public internal(set) var isCollecting: Bool = false
    /// Why the background check cannot work on this phone (location set to
    /// While Using, Precise Location off, or the server refusing this
    /// phone's token for now), in the person's words.
    public internal(set) var notWorkingReason: String? = nil
}

// MARK: - The module

@MainActor
final class AddressModule {
    static let shared = AddressModule()

    /// The Keychain-backed store, readable from any thread.
    #if canImport(Security)
    nonisolated static let defaultStore = AddressTokenStore(storage: KeychainAddressSecretStorage())
    #else
    nonisolated static let defaultStore = AddressTokenStore(storage: InMemoryAddressSecretStorage())
    #endif

    var apiBaseURL = URL(string: "https://api.usesense.ai")!
    var store = AddressModule.defaultStore
    var center: AddressNotificationCenter = SystemAddressNotificationCenter()
    var makeClient: (URL) -> AddressModuleClient = { AddressModuleClient(baseURL: $0) }
    var now: () -> Date = Date.init
    /// The exchange's `binding` (contract): this install's id.
    #if canImport(Security)
    var bindingId: () -> String = { AddressBinding.id() }
    #else
    var bindingId: () -> String = { UUID().uuidString.lowercased() }
    #endif
    /// Forgets this install's exchange binding (`clear()`).
    #if canImport(Security)
    var resetBinding: () -> Void = { AddressBinding.reset() }
    #else
    var resetBinding: () -> Void = {}
    #endif
    /// Whether this host can take a check-in (location and camera purpose
    /// strings, a front camera): the same test as `check_in_v1`.
    /// D1: makes the check-in's App Attest assertion.
    var attestor: CheckInAttestor = .shared
    /// Background observation, when the host configured it at launch.
    var observationOverride: ObservationRuntime?
    var observation: ObservationRuntime? { observationOverride ?? (ObservationRuntime.isConfigured ? ObservationRuntime.shared : nil) }
    var canCheckIn: () -> Bool = {
        AddressCapability.declared(host: AddressCapability.currentHost).contains(AddressCapability.checkInV1)
    }

    /// The last prompt handled, and its exchange while it runs.
    private(set) var pendingPrompt: AddressPrompt?
    private(set) var exchange: Task<Result<AddressToken, FlowError>, Never>?

    func client(for token: AddressToken?) -> AddressModuleClient {
        makeClient(token.flatMap { URL(string: $0.apiBaseURL) } ?? apiBaseURL)
    }

    /// Takes a prompt. A code is exchanged once, at once, and the token
    /// stored; repeating the exchange is safe (API-20).
    func accept(_ prompt: AddressPrompt) {
        pendingPrompt = prompt
        guard let code = prompt.exchangeCode else { return }
        // The contract: a native SDK that already holds the window's
        // observation token ignores the code, whichever window is shown.
        if let windowId = prompt.windowId, let held = store.load(windowId: windowId), held.isObservation { return }
        let client = makeClient(apiBaseURL)
        let store = self.store
        let now = self.now()
        let binding = bindingId()
        exchange = Task { @MainActor in
            do {
                let token = try await client.exchange(code: code, binding: binding, prompt: prompt, now: now)
                let saved = store.save(token)
                if let id = saved.windowId { await self.registerPush(only: id) }
                return .success(saved)
            } catch let e as FlowError {
                return .failure(e)
            } catch {
                return .failure(FlowError(code: .unknown, message: error.localizedDescription))
            }
        }
    }

    /// The token shown now (the active one), once any exchange in flight
    /// has finished. A link for another window never changes it here: that
    /// takes the person's yes (`resolve`, `switchTo`).
    func currentToken() async -> Result<AddressToken, FlowError> {
        var failure: FlowError?
        if let exchange {
            if case .failure(let e) = await exchange.value { failure = e }
            self.exchange = nil
        }
        await pruneExpired()
        if let held = store.load() { return .success(held) }
        return .failure(failure ?? FlowError(code: .tokenInvalid, message: "No address check on this device"))
    }

    /// What the progress screen should show for `prompt`.
    enum TokenResolution {
        case ready(AddressToken)
        /// The link is for another window than the one shown: the person
        /// chooses. Nothing is replaced until then.
        case needsSwitch(current: AddressToken, incoming: AddressToken)
        case failure(FlowError)
    }

    func resolve(prompt: AddressPrompt?) async -> TokenResolution {
        var incoming: AddressToken?
        var failure: FlowError?
        if let exchange {
            switch await exchange.value {
            case .success(let token): incoming = token
            case .failure(let e): failure = e
            }
            self.exchange = nil
        }
        await pruneExpired()
        if let windowId = incoming?.windowId ?? prompt?.windowId { incoming = store.load(windowId: windowId) ?? incoming }
        let active = store.load()
        guard let incoming else {
            if let active { return .ready(active) }
            return .failure(failure ?? FlowError(code: .tokenInvalid, message: "No address check on this device"))
        }
        guard let active, active.key != incoming.key else {
            if let windowId = incoming.windowId { store.activate(windowId: windowId) }
            return .ready(incoming)
        }
        // A claim's link shows its claim (Phases 4 and 5: refresh, move
        // check, evidence, dispute), without taking over from the window's
        // token, which stays the one shown next time.
        if !incoming.isObservation { return .ready(incoming) }
        return .needsSwitch(current: active, incoming: incoming)
    }

    /// Reads the window's prompts: the Place's time zone is kept with the
    /// token, and the prompts come back to be shown on the screen at once
    /// (taking them marks them delivered on the server). Quiet on failure.
    func takePrompts(for token: AddressToken) async -> (prompts: [AddressLocalPrompt], token: AddressToken) {
        guard let windowId = token.windowId, let prompts = try? await client(for: token).prompts(token: token) else { return ([], token) }
        let now = self.now()
        let live = prompts.filter { $0.expiresAt.map { $0 > now } ?? true }
        if let zone = prompts.first(where: { $0.zone != nil })?.timeZone {
            store.annotate(windowId: windowId, placeTimeZone: zone)
        }
        return (live, store.load(windowId: windowId) ?? token)
    }

    /// NT-2: the person opened a relay prompt (not one of our own local
    /// reminders, whose ids start `local-`).
    func markOpened(_ prompt: AddressPrompt?, token: AddressToken) async {
        guard let id = prompt?.notificationId, !id.hasPrefix("local-"), prompt?.windowId == nil || prompt?.windowId == token.windowId else { return }
        try? await client(for: token).promptHandled(token: token, notificationId: id)
    }

    /// The person chose the link's window: it becomes the one shown.
    func switchTo(_ token: AddressToken) {
        guard let windowId = token.windowId else { return }
        store.activate(windowId: windowId)
    }

    /// Reads whose address a window is (R12) for a token not yet shown, so
    /// the person can tell the two checks apart. Quiet on any failure.
    func named(_ token: AddressToken) async -> AddressToken {
        guard let windowId = token.windowId, let p = try? await client(for: token).progress(token: token) else { return token }
        store.annotate(windowId: windowId, area: p.subjectArea, region: p.subjectRegion, operatorName: p.operatorName)
        return store.load(windowId: windowId) ?? token
    }

    /// The server refused `token` (or its window ended): it is removed, and
    /// its reminders with it, so none fires for a check this phone can no
    /// longer open.
    func forget(_ token: AddressToken) async {
        store.remove(token)
        if let windowId = token.windowId { await AddressReminderScheduler(center: center).cancel(windowId: windowId) }
    }

    /// Whether an error means the token itself is done: a 401, a token_*
    /// code, or the window has ended. A refusal of one try (403
    /// consent_required, session_invalid, session_used, rate_limited) or a
    /// bare 403 keeps the token. Server codes are matched first.
    nonisolated static func endsToken(_ e: FlowError) -> Bool {
        if let code = e.serverCode {
            if code.hasPrefix("token_") || code == "invalid_token" || code == CheckInRefusal.windowEnded { return true }
            if CheckInRefusal.outOfRunMessage(for: e) != nil { return false }
        }
        return e.code == .tokenExpired
    }

    /// Expired tokens go, and their reminders with them.
    func pruneExpired() async {
        let scheduler = AddressReminderScheduler(center: center)
        for token in store.removeExpired() {
            if let windowId = token.windowId { await scheduler.cancel(windowId: windowId) }
        }
    }

    /// `AddressCheck.clear()`: every token, the exchange binding and the
    /// module's reminders. Nothing is sent to the server.
    /// Hosted push: registers the stored push token for every observation
    /// window held (or one). Quiet on failure; the next launch tries again.
    var pushDevice: () -> AddressPushDevice? = { AddressPushTokenStore.load() }

    func registerPush(only windowId: String? = nil) async {
        guard let device = pushDevice() else { return }
        for token in store.all() where token.isObservation && (windowId == nil || token.windowId == windowId) {
            try? await client(for: token).registerPush(token: token, device: device)
        }
    }

    func clear() async {
        AddressPushTokenStore.save(nil)
        exchange?.cancel()
        exchange = nil
        pendingPrompt = nil
        checkInCollector?.cancel()
        checkInCollector = nil
        store.clear()
        resetBinding()
        observation?.clear()
        await AddressReminderScheduler(center: center).cancelAll()
    }

    func open(from presenter: UIViewController, completion: (() -> Void)?) {
        let model = AddressProgressModel(module: self)
        model.prompt = pendingPrompt
        let host = UIHostingController(rootView: AddressProgressScreen(model: model))
        host.modalPresentationStyle = .fullScreen
        model.close = { [weak host] in
            host?.dismiss(animated: true) { completion?() }
        }
        model.startCheckIn = { [weak self, weak host, weak model] in
            guard let self, let host, let model else { return }
            self.presentCheckIn(over: host, model: model)
        }
        model.startDoorCapture = { [weak self, weak host, weak model] in
            guard let self, let host, let model else { return }
            self.presentDoorCapture(over: host, model: model)
        }
        model.presenter = host
        presenter.usTopPresenter.present(host, animated: true)
        pendingPrompt = nil
        Task { await model.load() }
    }

    // MARK: Check-in out of a run (contract)

    private var checkInCollector: LocationBurstCollector?

    /// Our explanation (PR-3), the consent, the burst, the face session from
    /// the window's init-session route, the face capture, then the check-in.
    /// The result is the server's words (SDK-34).
    /// The check-in explanation's points, led by whose address this is
    /// (R12) when the progress has said.
    static func checkInBullets(_ progress: AddressProgress?) -> [String] {
        CheckInCapture.explanationBullets(area: progress?.subjectArea, region: progress?.subjectRegion, operatorName: progress?.operatorName)
    }

    func presentCheckIn(over host: UIViewController, model: AddressProgressModel) {
        let explanation = UIHostingController(rootView: CaptureExplanationView(
            title: "Check in at your address",
            message: "This takes about 10 seconds: a quick location reading, then a selfie.",
            bullets: Self.checkInBullets(model.progress),
            primaryTitle: "Start check-in",
            secondaryTitle: "Not now",
            brandColor: USColors.primary,
            branding: nil,
            illustration: CaptureExplanationView.checkInArt,
            onPrimary: { [weak self, weak host, weak model] in
                guard let self, let host, let model else { return }
                host.dismiss(animated: false) { self.runCheckIn(over: host, model: model) }
            },
            onSecondary: { [weak host] in host?.dismiss(animated: true) }
        ))
        explanation.modalPresentationStyle = .fullScreen
        host.present(explanation, animated: true)
    }

    private func runCheckIn(over host: UIViewController, model: AddressProgressModel) {
        Task { @MainActor in
            // The check shown on the screen, never another window's.
            guard let token = model.shownToken else {
                model.checkInFinished(message: "We couldn't start the check-in. Open the latest message about your address check.")
                return
            }
            guard model.insideCountdown else {
                model.checkInFinished(message: AddressProgressModel.countdownOverMessage)
                return
            }
            let client = self.client(for: token)
            // The grant is awaited (retried once) before the check-in is sent.
            let consent = ConsentGate { purpose in try await client.grant(token: token, purpose: purpose) }
            consent.start(AddressConsent.checkIn)
            let burstId = CheckInCapture.newBurstId()
            checkInCollector?.cancel()
            let collector = LocationBurstCollector()
            checkInCollector = collector
            collector.start(timeoutMs: CheckInCapture.maxBurstMs, accuracyTargetM: nil)
            model.setCheckInStage(CheckInStages.location)
            // The location prompt, if any, is answered before the camera opens.
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline, !collector.finished,
                  collector.lastUpdate == nil || collector.lastUpdate?.state == .awaitingPermission {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            // Location refused or off: no selfie for a check-in that cannot
            // count. Settings first; Back returns to the progress screen.
            if let block = CheckInCapture.locationBlock(state: collector.lastUpdate?.state, sampled: collector.sampled) {
                collector.cancel()
                if self.checkInCollector === collector { self.checkInCollector = nil }
                model.setCheckInBusy(false)
                AccessibilityAnnouncer.announce(block.message)
                let blocked = UIHostingController(rootView: CaptureExplanationView.checkInLocationBlocked(block, branding: nil) { [weak host] in
                    host?.dismiss(animated: true)
                })
                blocked.modalPresentationStyle = .fullScreen
                host.present(blocked, animated: true)
                return
            }
            // The session is refused without the check-in grant (R2), so
            // the grant is in before it is asked for: it used to race the
            // location reading, and a fast reading met a 403.
            model.setCheckInStage(CheckInStages.starting)
            guard await consent.ensure(AddressConsent.checkIn) else {
                collector.cancel()
                model.checkInFinished(message: "We couldn't save your consent. Check your connection and try again.")
                return
            }
            let started: AddressModuleClient.CheckInSessionStart
            do {
                started = try await client.checkInInitSession(token: token)
            } catch let e as FlowError where e.serverCode == AddressModuleClient.missingEnvironmentCode {
                collector.cancel()
                model.checkInFinished(message: "Please try again later.")
                return
            } catch let e as FlowError where Self.endsToken(e) {
                collector.cancel()
                await self.forget(token)
                model.checkInFinished(message: AddressProgressModel.endedMessage)
                return
            } catch let e as FlowError where CheckInRefusal.outOfRunMessage(for: e) != nil {
                collector.cancel()
                model.checkInFinished(message: CheckInRefusal.outOfRunMessage(for: e) ?? "")
                return
            } catch {
                collector.cancel()
                model.checkInFinished(message: "We couldn't start the check-in. Check your connection and try again.")
                return
            }
            let capture = Self.captureViewController(
                session: started.session, apiBaseURL: client.baseURL, environment: started.environment
            ) { [weak self] result in
                guard let self else { return }
                switch result {
                case .success(let decision):
                    Task { @MainActor in
                        model.setCheckInStage(CheckInStages.saving)
                        let readings = await collector.settle(timeoutNs: UInt64(CheckInCapture.maxBurstMs) * 1_000_000)
                        collector.cancel()
                        self.checkInCollector = nil
                        // Aged against the burst's end, not this submit.
                        var inputs = CheckInCapture.buildInputs(
                            sessionId: decision.sessionId, burstId: burstId, readings: readings,
                            burstEndedAt: collector.endedAt ?? Date()
                        )
                        // D1: an App Attest assertion over this burst and this
                        // selfie, with the nonce bound to this session. An
                        // expired nonce cannot be replaced (a new one would be
                        // bound to a new session): the check-in goes without.
                        let nonce = CheckInAttestation.usableNonce(started.attestationNonce, expiresAt: started.attestationNonceExpiresAt, now: Date())
                        // The assertion and the request it signs under the
                        // attestor's gate, so batches never overtake it (counter order).
                        await self.attestor.beginSend()
                        inputs = await self.attestor.attach(
                            to: inputs,
                            nonce: { nonce },
                            scope: "window:\(token.windowId ?? "")",
                            register: { keyId, attestation in try await client.registerAppAttestKey(token: token, keyId: keyId, attestation: attestation) }
                        )
                        // SDK-35: an unannounced check-in submits only inside its 20 minutes.
                        guard model.insideCountdown else {
                            model.checkInFinished(message: AddressProgressModel.countdownOverMessage)
                            await self.attestor.endSend()
                            return
                        }
                        guard await consent.ensure(AddressConsent.checkIn) else {
                            model.checkInFinished(message: "We couldn't save your consent. Check your connection and try again.")
                            await self.attestor.endSend()
                            return
                        }
                        do {
                            let answer = try await client.submitCheckIn(token: token, inputs: inputs)
                            model.checkInFinished(message: answer.message)
                            await model.load()
                        } catch let e as FlowError where Self.endsToken(e) {
                            await self.forget(token)
                            model.checkInFinished(message: AddressProgressModel.endedMessage)
                        } catch let e as FlowError where CheckInRefusal.outOfRunMessage(for: e) != nil {
                            // Refused for this try only (consent, the face
                            // session): the token stays, the person tries again.
                            model.checkInFinished(message: CheckInRefusal.outOfRunMessage(for: e) ?? "")
                        } catch {
                            model.checkInFinished(message: "Your check-in did not go through. Check your connection and try again.")
                        }
                        await self.attestor.endSend()
                    }
                case .failure:
                    collector.cancel()
                    self.checkInCollector = nil
                    model.checkInFinished(message: "The check-in was not finished. You can try again.")
                }
            }
            host.present(capture, animated: true)
        }
    }

    /// Phase 2b out of a run: the scan when UseSenseAR is registered and the
    /// server offers it (the scan calls the window's routes itself), else, or
    /// when the scan is declined or fails, frontage photos.
    func presentDoorCapture(over host: UIViewController, model: AddressProgressModel) {
        guard let token = model.shownToken, let id = token.windowId else { return }
        let client = self.client(for: token)
        let photos = { [weak host, weak model] in
            guard let host else { return }
            AddressDoorPhotos(client: client, token: token) { message in
                if let message { model?.checkInFinished(message: message) }
                Task { await model?.load() }
            }.present(over: host)
        }
        guard UseSenseDoorScan.offers(model.doorScan), let provider = UseSenseDoorScan.provider else { return photos() }
        let window = [client.baseURL.absoluteString, token.token, id]
        provider.scan(from: host, scan: model.doorScan ?? Data(), run: nil, window: window) { [weak model] sent in
            if sent {
                model?.checkInFinished(message: "Your door scan was sent.")
                Task { await model?.load() }
            } else {
                photos()
            }
        }
    }

    // MARK: Claim prompts outside a window (Phases 4 and 5, API-11)

    /// What a claim's link asks, from its action: NT-REFRESH (`check_in`)
    /// a refresh, NT-MOVE-CHECK's answers the move question, an evidence
    /// request (`requested_step`) a check-in, anything else (a result, a
    /// dispute's update) the chance to say it is wrong.
    nonisolated static func claimTask(_ action: String?) -> String {
        switch action {
        case "check_in": return "refresh"
        case "still_here", "moved", "only_away": return "move"
        case "requested_step": return "check_in"
        default: return "result"
        }
    }

    /// Opens the claim's window (the monitoring refresh on `windows`, else
    /// a check-in on `check-ins`, Phase 2 setup body without consents or
    /// permissions, so the check-in route) and holds its observation token:
    /// from then on it is an ordinary window, the one shown.
    func openClaimWindow(_ token: AddressToken, refresh: Bool) async throws -> AddressToken {
        let body: [String: Any] = ["device": ObservationSetupFlow.deviceInfo(), "capabilities": ObservationCapability.announced(motionAvailable: false, wifiEntitled: false)]
        return try adoptWindow(try await client(for: token).claimPost(token, refresh ? "/windows" : "/check-ins", body), claim: token)
    }

    /// A window opened on a claim (its observation setup answer): its token
    /// is held and it becomes the window shown.
    func adoptWindow(_ json: Any?, claim token: AddressToken) throws -> AddressToken {
        guard let answer = ObservationSetupAnswer.decode(json, fallbackWindowId: nil, profile: "home") else {
            throw FlowError(code: .unknown, message: "Malformed window")
        }
        let id = answer.window.windowId
        let window = AddressToken(token: answer.token, tokenType: "observation", windowId: id, claimId: token.claimId, expiresAt: answer.tokenExpiresAt,
                                  firstSeenAt: now(), apiBaseURL: token.apiBaseURL, subjectArea: token.subjectArea,
                                  subjectRegion: token.subjectRegion, operatorName: token.operatorName)
        store.save(window)
        store.activate(windowId: id)
        Task { @MainActor in await self.registerPush(only: id) }
        return store.load(windowId: id) ?? window
    }

    /// Re-entering the address (API-11) on the address capture screens,
    /// with the claim's own profile and region reads. The new claim's token
    /// is held; its window, when the Flow asks for one, is shown next.
    func presentRecapture(over host: UIViewController, model: AddressProgressModel) {
        guard let token = model.shownToken else { return }
        let client = self.client(for: token)
        weak var capture: UIViewController?
        weak var form: AddressCaptureModel?
        let m = AddressCaptureModel(
            spec: AddressCaptureSpec(entryModes: ["typed"], hereNow: .off),
            asksHereNow: false,
            sdkVersion: UseSense.version,
            dependencies: AddressCaptureModel.Dependencies(
                loadProfile: { country in
                    guard let p = AddressProfile.decode(try await client.claimGet(token, "/profiles/" + country.uppercased())) else { throw FlowError(code: .unknown, message: "Malformed profile") }
                    return p
                },
                loadRegions: { country, parent, query in
                    var q = [URLQueryItem(name: "country", value: country.uppercased())]
                    if let parent, !parent.isEmpty { q.append(URLQueryItem(name: "parent", value: parent)) }
                    if let query, !query.trimmingCharacters(in: .whitespaces).isEmpty { q.append(URLQueryItem(name: "q", value: String(query.prefix(100)))) }
                    guard let l = AddressRegionListing.decode(try await client.claimGet(token, "/regions", query: q)) else { throw FlowError(code: .unknown, message: "Malformed regions") }
                    return l
                },
                recordConsent: {},
                submit: { [weak self, weak model] inputs in
                    Task { @MainActor in
                        guard let self, let model else { return }
                        do {
                            let window = try await self.recapture(inputs, from: token)
                            capture?.dismiss(animated: true)
                            await model.recaptured(window: window)
                        } catch let e as FlowError where e.code == .invalidInput {
                            form?.applyServerErrors(e.details.isEmpty ? ["recapture": e.message] : e.details)
                        } catch {
                            form?.applyServerErrors(["recapture": AddressProgressModel.claimFailed(error)])
                        }
                    }
                },
                cancel: { capture?.dismiss(animated: true) }
            )
        )
        form = m
        let vc = UIHostingController(rootView: AddressCaptureScreen(model: m, brandColor: USColors.primary, branding: nil))
        vc.modalPresentationStyle = .fullScreen
        capture = vc
        host.present(vc, animated: true)
    }

    /// The recapture body (the capture step's answer, the `address.claim`
    /// grant for the intro the person just read, the setup extras) sent;
    /// the new claim's token held; its window, if any, adopted.
    func recapture(_ inputs: [String: Any], from token: AddressToken) async throws -> AddressToken? {
        var body = inputs
        body["consent"] = ["purpose": "address.claim", "text_version": AddressConsent.recapture.textVersion, "locale": AddressConsent.locale,
                           "screen_id": AddressConsent.recapture.screenId]
        body["setup"] = ["device": ObservationSetupFlow.deviceInfo(), "capabilities": ObservationCapability.announced(motionAvailable: false, wifiEntitled: false)]
        guard let answer = try await client(for: token).claimPost(token, "/recapture", body) as? [String: Any],
              let claimId = answer["claim_id"] as? String else { throw FlowError(code: .unknown, message: "Malformed recapture answer") }
        var held = token
        if let t = (answer["address_token"] as? [String: Any])?["token"] as? String {
            held = AddressToken(token: t, tokenType: "address", windowId: nil, claimId: claimId,
                                expiresAt: AddressProgress.date((answer["address_token"] as? [String: Any])?["expires_at"]),
                                firstSeenAt: now(), apiBaseURL: token.apiBaseURL, operatorName: token.operatorName, purpose: token.purpose)
            store.save(held)
        }
        let next = answer["next"] as? [String: Any]
        guard next?["kind"] as? String != "done", let setup = next?["setup"] else { return nil }
        return try adoptWindow(setup, claim: held)
    }

    /// AV-21 from a link (RV-5 `agent_visit`): the booking form (days from
    /// tomorrow, the band, the phone when we may not hold it, directions,
    /// what to expect and what booking shares), then `POST .../visits` with
    /// the consent block and one Idempotency-Key per answer.
    func presentVisitBooking(over host: UIViewController, model: AddressProgressModel) {
        guard let token = model.shownToken else { return }
        let client = self.client(for: token)
        let dismiss = { [weak host] in host?.dismiss(animated: true) ?? () }
        let sheet = VisitChangeSheet.make(canChange: nil, send: { try await client.claimPost(token, "/visits", $1, idempotencyKey: AddressModuleClient.answerKey($1)) },
                                          done: { [weak model] in model?.booked($0, $1, dismiss: dismiss) ?? false }, dismiss: dismiss)
        host.present(FormScreen.host(sheet.model, onContinue: sheet.onContinue), animated: true)
    }

    /// Proof of address outside a run (UPLOAD-v1): the camera, a photo, or a
    /// file (PDF or image) from Files; a photo is previewed and confirmed;
    /// then the inline card shows it sending and being checked, with Try
    /// again or Retake on the card. The same image prep as every upload.
    private static var documentPicker: FrontagePickerCoordinator?
    private static var filePicker: AddressDocumentFilePicker?

    func presentDocument(over host: UIViewController, model: AddressProgressModel) {
        guard model.shownToken != nil else { return }
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            sheet.addAction(UIAlertAction(title: "Take a photo", style: .default) { [weak self, weak host, weak model] _ in
                guard let self, let host, let model else { return }
                self.presentDocumentPhoto(.camera, over: host, model: model)
            })
        }
        sheet.addAction(UIAlertAction(title: "Choose a photo", style: .default) { [weak self, weak host, weak model] _ in
            guard let self, let host, let model else { return }
            self.presentDocumentPhoto(.photoLibrary, over: host, model: model)
        })
        sheet.addAction(UIAlertAction(title: "Choose a file (PDF or image)", style: .default) { [weak self, weak host, weak model] _ in
            guard let self, let host, let model else { return }
            self.presentDocumentFile(over: host, model: model)
        })
        sheet.addAction(UIAlertAction(title: FlowCopyResolver.text(\.buttons?.cancel, default: "Cancel"), style: .cancel))
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = host.view
            popover.sourceRect = CGRect(x: host.view.bounds.midX, y: host.view.bounds.maxY - 80, width: 1, height: 1)
        }
        host.usTopPresenter.present(sheet, animated: true)
    }

    private func presentDocumentPhoto(_ source: UIImagePickerController.SourceType, over host: UIViewController, model: AddressProgressModel) {
        let picker = UIImagePickerController()
        picker.sourceType = source
        let coordinator = FrontagePickerCoordinator()
        coordinator.onPick = { [weak self, weak host, weak model] image, method in
            guard let self, let host, let model else { return }
            self.confirmDocument(image, captureMethod: method, over: host, model: model)
        }
        coordinator.onEnd = { Self.documentPicker = nil }
        Self.documentPicker = coordinator
        picker.delegate = coordinator
        picker.presentationController?.delegate = coordinator
        host.usTopPresenter.present(picker, animated: true)
    }

    private func presentDocumentFile(over host: UIViewController, model: AddressProgressModel) {
        let picker = AddressDocumentFilePicker()
        picker.onPick = { [weak self, weak host, weak model] url in
            guard let self, let host, let model else { return }
            let isPDF = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)?.conforms(to: .pdf) ?? (url.pathExtension.lowercased() == "pdf")
            guard let data = try? Data(contentsOf: url) else { return }
            if isPDF {
                guard UploadImagePrep.acceptsPDF(data) else {
                    model.documentRefused(FlowCopyResolver.text(help: "address.document.too_large", "That file is too large. Please use one under 12 MB."))
                    return
                }
                let item = UploadItem(kind: .proofOfAddress, fileName: url.lastPathComponent)
                item.isPDF = true
                item.totalBytes = Int64(data.count)
                self.sendDocument(data, isPDF: true, captureMethod: "upload", item: item, over: host, model: model)
            } else if let image = UIImage(data: data) {
                self.confirmDocument(image, captureMethod: "upload", over: host, model: model)
            }
        }
        picker.onEnd = { Self.filePicker = nil }
        Self.filePicker = picker
        host.usTopPresenter.present(picker.controller(), animated: true)
    }

    /// The photo, with Use / Retake, before anything is sent.
    private func confirmDocument(_ image: UIImage, captureMethod: String, over host: UIViewController, model: AddressProgressModel) {
        let confirm = UIHostingController(rootView: DocumentConfirmView(
            image: image,
            onUse: { [weak self, weak host, weak model] in
                guard let self, let host, let model else { return }
                host.dismiss(animated: false) {
                    let item = UploadItem(kind: .proofOfAddress)
                    item.thumbnail = UploadImagePrep.thumbnail(image, maxEdge: 480)
                    item.set(.preparing)
                    guard let prepared = UploadImagePrep.prepare(image, kind: .proofOfAddress) else {
                        model.documentRefused(FlowCopyResolver.text(help: "address.document.failed", "We couldn't read that document. Please try again."))
                        return
                    }
                    item.totalBytes = Int64(prepared.data.count)
                    self.sendDocument(prepared.data, isPDF: false, captureMethod: captureMethod, item: item, over: host, model: model)
                }
            },
            onRetake: { [weak self, weak host, weak model] in
                guard let self, let host, let model else { return }
                host.dismiss(animated: true) { self.presentDocument(over: host, model: model) }
            }
        ))
        confirm.modalPresentationStyle = .fullScreen
        host.usTopPresenter.present(confirm, animated: true)
    }

    /// The inline card while the document sends and is checked.
    private func sendDocument(_ data: Data, isPDF: Bool, captureMethod: String, item: UploadItem, over host: UIViewController, model: AddressProgressModel) {
        guard let token = model.shownToken else { return }
        let client = self.client(for: token)
        let card = UIHostingController(rootView: UploadCardScreen(item: item))
        card.modalPresentationStyle = .fullScreen
        let close: (@escaping () -> Void) -> Void = { [weak card] then in
            guard let card, card.presentingViewController != nil else { return then() }
            card.dismiss(animated: true, completion: then)
        }
        item.onCancel = { [weak item] in item?.cancel(); close {} }
        item.onRetake = { [weak self, weak host, weak model] in
            close { if let self, let host, let model { self.presentDocument(over: host, model: model) } }
        }
        let send: () -> Void = { [weak item, weak model] in
            guard let item, let model else { return }
            item.task = Task { @MainActor in
                await model.documentSent {
                    do {
                        let answer = try await client.claimDocument(token, jpeg: data, captureMethod: captureMethod, isPDF: isPDF, item: item)
                        if answer["status"] as? String == "received" {
                            item.markDone(resultId: answer["document_id"] as? String)
                        } else {
                            item.set(.needsRetake(reason: answer["reason"] as? String ?? "unreadable",
                                                  message: answer["message"] as? String
                                                    ?? FlowCopyResolver.text(help: "address.document.failed", "We couldn't read that document. Please try again.")))
                        }
                        return answer
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        item.set(UploadItem.failureState(for: error, noun: item.noun) { AddressDoorWords.uploadWords($0) })
                        throw error
                    }
                }
                if item.state == .done {
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    close {}
                }
            }
        }
        item.onRetry = { [weak item] in item?.reset(); send() }
        host.usTopPresenter.present(card, animated: true)
        send()
    }

    /// "This is wrong" (15.5): the five explanations and an optional text
    /// of up to 500 characters on the shared form screen, as a sheet
    /// (swiping it away sends nothing). The answer is said on the screen;
    /// Continue then closes it.
    static func presentDispute(over presenter: UIViewController, operatorName: String?, send: @escaping ([String: Any]) async throws -> Any?) {
        let options = zip(AddressProgressCopy.disputeKeys, AddressProgressCopy.disputeWords).map { ["value": $0, "label": FlowCopyResolver.text(help: "address.dispute.option." + $0, $1)] }
        let model = FormModel(fields: [
            FormField.decode(["key": "explanation", "type": "select", "label": FlowCopyResolver.text(help: "address.dispute.title", "What's wrong?"), "options": options]),
            FormField.decode(["key": "statement", "label": FlowCopyResolver.text(help: "address.dispute.statement", "Tell us more (optional)"), "required": false]),
        ])
        model.title = FlowCopyResolver.text(help: "address.dispute.action", "This is wrong")
        let vc = FormScreen.host(model) { [weak model, weak presenter] in
            guard let model, !model.isBusy else { return }
            if model.statusLine != nil && model.statusIsGood { return presenter?.dismiss(animated: true) ?? () }
            guard let body = AddressProgressCopy.disputeBody(model.values) else {
                model.errors = ["explanation": FlowCopyResolver.text(help: "address.dispute.pick", "Choose what's wrong.")]
                return
            }
            model.errors = [:]
            model.isBusy = true
            Task { @MainActor in
                var answer: Any?
                var failure: Error?
                do { answer = try await send(body) } catch { failure = error }
                model.statusLine = AddressProgressCopy.disputeAnswer(answer, error: failure, operatorName: operatorName)
                model.statusIsGood = failure == nil || ["dispute_open", "dispute_limit_reached"].contains((failure as? FlowError)?.serverCode ?? "")
                model.isBusy = false
                AccessibilityAnnouncer.announce(model.statusLine ?? "")
            }
        }
        presenter.present(vc, animated: true)
    }

    /// The existing face capture against a session the caller minted, as
    /// the Flows runner builds it (no result screen of its own).
    static func captureViewController(
        session response: CreateSessionResponse,
        apiBaseURL: URL,
        environment: String,
        completion: @escaping (Result<RedactedDecisionObject, UseSenseError>) -> Void
    ) -> UIViewController {
        let config = UseSenseConfig(
            apiEndpoint: apiBaseURL.appendingPathComponent("v1").absoluteString,
            apiKey: "flow_runner",
            environment: environment == "sandbox" ? .sandbox : .production,
            options: SDKOptions(showsResultScreen: false)
        )
        let session = UseSenseSession(config: config, sessionType: .enrollment)
        session.injectHostedSessionData(response)
        let vc = UseSenseViewController(session: session, onComplete: completion)
        vc.dismissesBeforeCallback = true
        vc.modalPresentationStyle = .fullScreen
        return vc
    }

    func stop() async -> Result<Void, FlowError> {
        let scheduler = AddressReminderScheduler(center: center)
        await scheduler.cancelAll()
        // SDK-30: every monitor and task goes now, reachable or not.
        observation?.stopAll(reason: "customer")
        guard case .success(let token) = await currentToken() else { return .success(()) }
        do {
            try await client(for: token).stop(token: token)
            return .success(())
        } catch let e as FlowError {
            return .failure(e)
        } catch {
            return .failure(FlowError(code: .unknown, message: error.localizedDescription))
        }
    }

    /// Plans and schedules the window's reminders, if permission is there.
    func reschedule(for progress: AddressProgress, token: AddressToken) async {
        // Quiet hours and the first evening are the Place's (its prompts'
        // time_zone), not the phone's.
        let calendar = AddressReminderPlanner.calendar(placeTimeZone: token.placeTimeZone)
        let plan = AddressReminderPlanner.plan(progress: progress, firstSeenAt: token.firstSeenAt, now: now(), tokenExpiresAt: token.expiresAt, calendar: calendar)
        let scheduler = AddressReminderScheduler(center: center, calendar: calendar)
        if progress.isEnded {
            await scheduler.cancel(windowId: progress.windowId)
        } else {
            await scheduler.apply(plan, windowId: progress.windowId)
        }
    }
}

// MARK: - Progress screen (SDK-36)

@MainActor
final class AddressProgressModel: ObservableObject {
    enum Reminders: Equatable { case unknown, notAsked, explaining, on, off }

    @Published private(set) var progress: AddressProgress?
    @Published private(set) var loading = false
    @Published private(set) var message: String?
    @Published private(set) var reminders: Reminders = .unknown
    @Published var showsCollected = false
    @Published private(set) var stopped = false
    /// Prompts the server held for this phone, shown here as they arrive.
    @Published private(set) var prompts: [AddressLocalPrompt] = []
    /// The server's words for the last check-in from this screen.
    @Published private(set) var checkInMessage: String?
    @Published private(set) var checkInBusy = false
    /// What a running check-in is doing now, shown with a spinner on the
    /// progress screen so a slow step is never a silent one. Nil when idle.
    @Published private(set) var checkInStage: String?
    /// A link for another window than the one shown: the person chooses.
    @Published private(set) var switchRequest: SwitchRequest?
    /// SDK-35: an unannounced check-in was opened; submitting stops here.
    @Published private(set) var countdownDeadline: Date?
    var close: () -> Void = {}
    var startCheckIn: () -> Void = {}
    var startDoorCapture: () -> Void = {}
    /// The progress screen, for the dispute sheet.
    weak var presenter: UIViewController?
    /// Phases 4 and 5: what a claim's link asks (no window, or a move
    /// check): `refresh`, `check_in`, `move`, `result`, or `done` once
    /// answered.
    @Published private(set) var claimTask: String?
    /// Phase 2b: the door is the next action (photos always, the scan when
    /// offered), and its scan block, set with `progress`.
    private(set) var doorNext = false
    private(set) var doorScan: Data?
    /// The link or reminder that opened the screen, read once.
    var prompt: AddressPrompt?

    struct SwitchRequest: Equatable {
        let current: AddressToken
        let incoming: AddressToken
    }

    static let endedMessage = "This address check has ended on this phone."

    /// The words for a link or token that could not be used.
    static func failureMessage(_ e: FlowError) -> String {
        if e.serverCode == "scheme_mismatch" {
            // D2: the code was issued for another app's scheme.
            return "This link is for a different app. Open it from the message on the phone where you started your address check."
        }
        if e.serverCode == "code_invalid" || e.code == .tokenInvalid || e.code == .tokenExpired {
            return "This link has expired or was already used. Open the latest message about your address check."
        }
        return "We couldn't load your address check. Check your connection and try again."
    }

    /// The check the screen shows.
    var shownToken: AddressToken? { token }

    /// A check-in is offered when the server says one is open now and this
    /// host can take one.
    var offersCheckIn: Bool {
        // A claim prompt (address token) never opens a check-in.
        guard token?.isObservation == true else { return false }
        if let d = countdownDeadline, d > Date(), progress?.isEnded == false { return module.canCheckIn() }
        guard let p = progress, !p.isEnded, p.nextAction.kind == "check_in", p.nextAction.availableNow else { return false }
        return module.canCheckIn()
    }

    func setCheckInBusy(_ busy: Bool) {
        checkInBusy = busy
        if !busy { checkInStage = nil }
    }

    /// A check-in step starts: the stage line, said aloud once.
    func setCheckInStage(_ stage: String) {
        checkInBusy = true
        checkInMessage = nil
        guard stage != checkInStage else { return }
        checkInStage = stage
        announce(stage)
    }

    func checkInFinished(message: String) {
        checkInBusy = false
        checkInStage = nil
        checkInMessage = message
        announce(message)
    }

    private let module: AddressModule
    private var token: AddressToken?

    init(module: AddressModule) {
        self.module = module
    }

    private func announce(_ text: String) {
        AccessibilityAnnouncer.announce(text)
    }

    func load() async {
        loading = true
        message = nil
        defer { loading = false }
        let prompt = self.prompt
        self.prompt = nil
        let linkTask = prompt.map { AddressModule.claimTask($0.action) }
        // A claim's screen stays on its claim when read again.
        let resolution: AddressModule.TokenResolution
        if prompt == nil, let held = token, !held.isObservation {
            resolution = .ready(held)
        } else {
            resolution = await module.resolve(prompt: prompt)
        }
        switch resolution {
        case .failure(let e):
            message = Self.failureMessage(e)
            announce(message!)
            return
        case .needsSwitch(let current, let incoming):
            // Nothing replaced: the screen asks, naming both checks.
            // Both named from their progress now: a check saved before the
            // server named its place would otherwise read "An address check".
            async let namedIncoming = module.named(incoming)
            async let namedCurrent = module.named(current)
            switchRequest = SwitchRequest(current: await namedCurrent, incoming: await namedIncoming)
            announce("This link is for a different address check. Choose which one to show.")
            return
        case .ready(let token):
            if token.key != self.token?.key { resetForAnotherCheck() }
            self.token = token
            if let linkTask { claimTask = token.requested ?? (prompt?.visitId != nil ? "booked" : linkTask) }
            await module.markOpened(prompt, token: token)
        }
        guard let token, token.windowId != nil else {
            // A claim's link: what it asks (Phases 4 and 5).
            if let token, token.claimId != nil {
                if claimTask == nil { claimTask = "result" }
                // Only a dispute's token may say "This is wrong" on the claim.
                if claimTask == "result" && token.purpose != "dispute" { claimTask = "done" }
                if claimTask == "done" { message = FlowCopyResolver.text(help: "address.requested.done", "Nothing more is needed.") }
                announce(shownMessage ?? "")
            } else {
                message = "There is nothing to show here yet."
            }
            return
        }
        // A window's move question (RE-6) is answered on the claim.
        if claimTask != "move" || token.claimId == nil { claimTask = nil }
        do {
            let p = try await module.client(for: token).progress(token: token)
            doorNext = p.nextAction.kind == "door_capture" && !p.isEnded
            doorScan = doorNext ? p.nextAction.scan : nil
            progress = p
            if let windowId = token.windowId {
                module.store.annotate(windowId: windowId, area: p.subjectArea, region: p.subjectRegion, operatorName: p.operatorName)
            }
            announce(([AddressProgressCopy.headline(p)] + AddressProgressCopy.whose(p)).joined(separator: ". "))
            let taken = await module.takePrompts(for: token)
            self.token = taken.token
            prompts = taken.prompts
            startCountdown(opened: prompt, taken: taken.prompts, windowId: token.windowId)
            for prompt in taken.prompts { await module.markOpened(AddressPrompt(notificationId: prompt.notificationId, action: nil, windowId: token.windowId, claimId: nil, exchangeCode: nil), token: token) }
            await refreshReminders()
            await module.reschedule(for: p, token: taken.token)
        } catch let e as FlowError where AddressModule.endsToken(e) {
            // Refused: this token goes, and its reminders with it (I5).
            await module.forget(token)
            self.token = nil
            progress = nil
            message = Self.endedMessage
            announce(message!)
        } catch {
            message = "We couldn't load your progress. Check your connection and try again."
            announce(message!)
        }
    }

    /// SDK-35: opened from the unannounced prompt (our notification for it,
    /// or the prompt itself among the ones taken), the 20 minutes start.
    func startCountdown(opened: AddressPrompt?, taken: [AddressLocalPrompt], windowId: String?) {
        let held = taken.first { $0.template == UnannouncedCheckIn.template }
        guard let windowId, let id = held?.notificationId ?? (opened?.action == "unannounced" ? opened?.notificationId : nil) else { return }
        let deadline = module.observation?.openUnannounced(windowId: windowId, notificationId: id, expiresAt: held?.expiresAt)
            ?? countdownDeadline ?? UnannouncedCheckIn.deadline(openedAt: Date(), expiresAt: held?.expiresAt)
        countdownDeadline = deadline
        // Redrawn when the time is up, so the screen says so.
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSinceNow) + 1) { [weak self] in
            self?.objectWillChange.send()
        }
    }

    /// Submitting is allowed: no countdown, or inside it.
    var insideCountdown: Bool { countdownDeadline.map { Date() <= $0 } ?? true }

    static let countdownOverMessage = "The 20 minutes for this check-in have passed. We'll ask you again on another day."

    // MARK: Another window's link (one token per window)

    /// Show the link's check instead. The other stays held.
    func confirmSwitch() async {
        guard let request = switchRequest else { return }
        module.switchTo(request.incoming)
        switchRequest = nil
        await load()
    }

    /// Keep showing the current check. The link's token stays held too.
    func keepCurrent() async {
        switchRequest = nil
        await load()
    }

    // MARK: A claim's link (Phases 4 and 5)

    static func claimFailed(_ e: Error) -> String {
        switch (e as? FlowError)?.serverCode {
        case "conflict": return "This address is no longer in use."
        case "monitoring_not_active", "question_not_open", "address_not_enabled", "recapture_not_requested", "document_not_requested": return "There is nothing to do here now."
        case "recapture_limit_reached", "too_many_uploads": return "This has been tried too many times."
        default: return "That did not go through. Check your connection and try again."
        }
    }

    /// What the screen says above its buttons: a claim's question, then a
    /// failure or an answer's outcome.
    var shownMessage: String? {
        let line = claimTask == "done" ? nil : claimTask.flatMap { t in token.map { AddressProgressCopy.claimLine(t, token: $0) } }
        let all = [line, message].compactMap { $0 }
        return all.isEmpty ? nil : all.joined(separator: "\n\n")
    }

    /// The buttons under the message, (words, id): a claim's answers, Try
    /// again under a failure, nothing under an outcome.
    var messageActions: [(String, String)] {
        switch claimTask {
        case "refresh"?, "check_in"?: return [("Check in now", "check_in")]
        case "move"?:
            return [(FlowCopyResolver.text(help: "address.move.still_here", "Yes, still here"), "still_here"),
                    (FlowCopyResolver.text(help: "address.move.moved", "I've moved"), "moved"),
                    (FlowCopyResolver.text(help: "address.move.only_away", "I was only away"), "only_away")]
        case "bill"?:
            return [(FlowCopyResolver.text(help: "address.bill.live_at_bill_address", "I live at the bill's address"), "live_at_bill_address"),
                    (FlowCopyResolver.text(help: "address.bill.bill_for_another_place", "The bill is for another place"), "bill_for_another_place"),
                    (FlowCopyResolver.text(help: "address.bill.both_mine", "Both are mine"), "both_mine")]
        case "result"?: return [(FlowCopyResolver.text(help: "address.dispute.action", "This is wrong"), "dispute")]
        case "visit"?: return [(FlowCopyResolver.text(help: "address.visit.book_action", "Book a visit"), "visit")]
        case "booked"?: return [(FlowCopyResolver.text(help: "address.visit.change", "Change or cancel the visit"), "change")]
        case "reenter"?: return [(FlowCopyResolver.text(help: "address.recapture.action", "Enter my address"), "reenter")]
        case "document"?: return [(FlowCopyResolver.text(help: "address.document.action", "Add a document"), "document")]
        case "done"?, "elsewhere"?: return []
        default: return [("Try again", "retry")]
        }
    }

    /// A button under the message. "Check in now" opens the claim's window
    /// and starts the check-in at once when one is open; NT-MOVE-CHECK's
    /// answers go to the claim's answers route.
    func perform(_ id: String) async {
        guard let token, id != "retry" else { return await load() }
        if id == "dispute" {
            // The address-token route; a window's observation token works too.
            let client = module.client(for: token)
            if let presenter { AddressModule.presentDispute(over: presenter, operatorName: token.operatorName) { try await client.claimPost(token, "/disputes", $0) } }
            return
        }
        if id == "reenter" || id == "document" || id == "visit", let presenter {
            message = nil
            if id == "visit" { return module.presentVisitBooking(over: presenter, model: self) }
            return id == "reenter" ? module.presentRecapture(over: presenter, model: self) : module.presentDocument(over: presenter, model: self)
        }
        if id == "change" { return await openVisitChange(token) }
        message = nil
        checkInBusy = true
        defer { checkInBusy = false }
        do {
            if id == "check_in" {
                self.token = try await module.openClaimWindow(token, refresh: claimTask == "refresh")
                claimTask = nil
                await load()
                if offersCheckIn { startCheckIn() }
                return
            }
            let move = AddressModule.claimTask(id) == "move"
            _ = try await module.client(for: token).claimPost(token, "/answers", ["question": move ? "move_check" : "bill_home", "answer": id])
            // "I've moved" on a claim's own token: the new address, now.
            if id == "moved" && !token.isObservation {
                claimTask = "reenter"
                if let presenter { module.presentRecapture(over: presenter, model: self) }
                return
            }
            claimTask = "done"
            message = !move
                ? FlowCopyResolver.text(help: "address.bill.done", "Thanks. We'll use your answer.")
                : id == "only_away"
                ? FlowCopyResolver.text(help: "address.move.only_away_done", "Thanks. Nothing more is needed.")
                : id == "moved"
                ? FlowCopyResolver.text(help: "address.move.moved_done", "Thanks. We'll ask you for your new address.")
                : FlowCopyResolver.text(help: "address.move.still_here_done", "Thanks. We'll ask you to check in once to confirm.")
        } catch {
            message = Self.claimFailed(error)
        }
        announce(message ?? "")
    }

    /// The new address was taken: its window is shown, or nothing more is
    /// asked now.
    func recaptured(window: AddressToken?) async {
        claimTask = "done"
        if let window {
            token = window
            claimTask = nil
            await load()
        }
        message = FlowCopyResolver.text(help: "address.recapture.done", "Thanks. We have your new address.")
        announce(message!)
    }

    /// AV-21 Booked screen from a link: the claim's current visit, then
    /// "Change or cancel" on the claim's visit routes.
    func openVisitChange(_ token: AddressToken) async {
        let client = module.client(for: token)
        var current: [String: Any]?
        do { current = try await client.claimGet(token, "/visits/current") as? [String: Any] } catch {
            // 404 not_found: no visit to change.
            if (error as? FlowError)?.serverCode != "not_found" {
                message = Self.claimFailed(error)
                return announce(message!)
            }
        }
        guard let id = current?["visit_id"] as? String, let presenter else { return visitAnswered(nil) }
        let sheet = VisitChangeSheet.make(canChange: current?["can_change"] as? Bool ?? false,
                                          send: { try await client.claimPost(token, "/visits/\(id)/\($0)", $1) }, done: { _, _ in false },
                                          dismiss: { [weak presenter] in presenter?.dismiss(animated: true) })
        presenter.present(FormScreen.host(sheet.model, onContinue: sheet.onContinue), animated: true)
    }

    /// The booking route's answer: booked (or a visit already open, 409
    /// conflict), or nothing more needed (409 visit_not_requested); any
    /// other refusal is said on the form.
    func booked(_ answer: Any?, _ failure: Error?, dismiss: () -> Void) -> Bool {
        let code = (failure as? FlowError)?.serverCode
        guard failure == nil || code == "visit_not_requested" || code == "conflict" else { return false }
        dismiss()
        visitAnswered(code == "visit_not_requested" ? nil : (answer as? [String: Any])?["status"] as? String ?? "requested")
        return true
    }

    /// The booking's answer: booked, or nothing more needed (409
    /// visit_not_requested, no visit to change).
    func visitAnswered(_ status: String?) {
        claimTask = status == nil ? "done" : "booked"
        message = status == nil ? FlowCopyResolver.text(help: "address.requested.done", "Nothing more is needed.")
            : status == "awaiting_authorisation" ? FlowCopyResolver.text(help: "address.visit.awaiting", "Your visit is waiting for approval.") : nil
        announce(shownMessage ?? "")
    }

    /// A document refused before it was sent (too large, unreadable).
    func documentRefused(_ words: String) {
        message = words
        announce(words)
    }

    /// The document upload's answer: received is done; unreadable or
    /// incomplete can be tried again.
    func documentSent(_ send: () async throws -> [String: Any]) async {
        checkInBusy = true
        defer { checkInBusy = false }
        do {
            let answer = try await send()
            if answer["status"] as? String == "received" {
                claimTask = "done"
                message = FlowCopyResolver.text(help: "address.document.received", "Thanks. We've received your document.")
            } else {
                message = FlowCopyResolver.text(help: "address.document.failed", "We couldn't read that document. Please try again.")
            }
        } catch {
            message = Self.claimFailed(error)
        }
        announce(message ?? "")
    }

    private func resetForAnotherCheck() {
        claimTask = nil
        progress = nil
        prompts = []
        checkInMessage = nil
        withdrawn = []
        stopped = false
    }

    // MARK: Reminders (PR-3: our screen first)

    func refreshReminders() async {
        let status = await module.center.authorization()
        if status == .notDetermined {
            reminders = .notAsked
        } else {
            reminders = AddressReminderScheduler.canDeliver(status) ? .on : .off
        }
    }

    func explainReminders() { reminders = .explaining }

    /// The system prompt, only after the customer tapped Allow on ours.
    func allowReminders() async {
        let granted = await module.center.requestAuthorization()
        reminders = granted ? .on : .off
        announce(granted ? "Reminders are on." : "Reminders are off.")
        if granted, let progress, let token { await module.reschedule(for: progress, token: token) }
    }

    func notNow() { reminders = .notAsked }

    func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }

    // MARK: What's collected (PR-4)

    /// The contract has no "what's collected" read for a window yet, so this
    /// is the fixed list of what this SDK can collect for a window. Each
    /// purpose can be stopped on its own (PR-2) through the window's
    /// consents route.
    static let collectedPurposes: [AddressConsent.Purpose] = [AddressConsent.claim, AddressConsent.checkIn, AddressConsent.doorCapture]
    @Published private(set) var withdrawn: Set<String> = []

    /// Background observation on this phone for the shown window (Phase 2).
    var observing: (collecting: Bool, notWorking: String?, activity: Bool) {
        guard let id = token?.windowId, let runtime = module.observation, let w = runtime.window(id) else { return (false, nil, false) }
        let s = runtime.status(windowId: id)
        return (s.collecting, s.notWorking, w.activityConsented)
    }

    /// The purposes listed: background location (and activity, when it was
    /// allowed) only while this phone observes.
    var purposes: [AddressConsent.Purpose] {
        let o = observing
        guard o.collecting else { return Self.collectedPurposes }
        return [AddressConsent.claim, AddressConsent.backgroundLocation] + (o.activity ? [AddressConsent.physicalActivity] : [])
            + [AddressConsent.checkIn, AddressConsent.doorCapture]
    }

    func showCollected() { showsCollected = true }

    func withdraw(_ purpose: AddressConsent.Purpose) async {
        guard let token, token.windowId != nil else { return }
        do {
            try await module.client(for: token).withdraw(token: token, purpose: purpose.key, textVersion: purpose.textVersion)
            withdrawn.insert(purpose.key)
            // PR-6: background location withdrawn, collection stops here at
            // once (the server moves the route to check-ins, RE-22).
            if let id = token.windowId, let runtime = module.observation {
                if purpose == AddressConsent.backgroundLocation {
                    runtime.stopCollection(windowId: id, reason: "permission_withdrawn", upload: true)
                } else if purpose == AddressConsent.physicalActivity {
                    runtime.setActivityConsent(false, windowId: id)
                }
            }
            announce("\(AddressProgressCopy.purposeTitle(purpose.key)) stopped.")
        } catch {
            announce("That did not go through. Try again.")
        }
    }

    func stopReminders() async {
        await AddressReminderScheduler(center: module.center).cancelAll()
        reminders = .off
        announce("Reminders stopped.")
    }

    func stopCheck() async {
        switch await module.stop() {
        case .success:
            stopped = true
            announce("We've stopped your address check.")
        case .failure:
            announce("That did not go through. Try again.")
        }
    }
}

struct AddressProgressScreen: View {
    @ObservedObject var model: AddressProgressModel
    @State private var confirmStop = false

    var body: some View {
        USScreenScaffold {
            GeometryReader { room in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 16) {
                        AddressIllustrationHeader(name: Self.illustration(ended: model.stopped || model.progress?.isEnded == true),
                                                  available: room.size.height)
                        Text("Your address check")
                            .font(.usDisplay(24, .bold))
                            .foregroundColor(USColors.foreground)
                            .accessibilityAddTraits(.isHeader)
                        if model.loading {
                            HStack(spacing: 8) { ProgressView(); Text("Loading...").font(.usBody(14)) }
                                .accessibilityElement(children: .combine)
                        }
                        if let request = model.switchRequest { switchCard(request) }
                        // A failure with Try again, or what a claim's link asks
                        // with its answers (Phases 4 and 5).
                        if let message = model.shownMessage {
                            Text(message).font(.usBody(15)).foregroundColor(USColors.foreground).fixedSize(horizontal: false, vertical: true)
                            let actions = model.messageActions
                            ForEach(actions.indices, id: \.self) { i in
                                USButton(actions[i].0, variant: .secondary, size: .small, fullWidth: false, isLoading: model.checkInBusy) { Task { await model.perform(actions[i].1) } }
                            }
                        }
                        if let p = model.progress, model.switchRequest == nil { progress(p) }
                        if model.progress != nil { reminders }
                        if model.showsCollected { collected }
                        else if model.progress != nil {
                            USButton("What's collected and how to stop", variant: .ghost, size: .default) { model.showCollected() }
                        }
                    }
                    .padding(.top, 8)
                    .padding(.bottom, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } footer: {
            USButton("Close", variant: .primary, size: .large) { model.close() }
        }
        .alert("Stop your address check?", isPresented: $confirmStop) {
            Button("Stop", role: .destructive) { Task { await model.stopCheck() } }
            Button("Keep going", role: .cancel) {}
        } message: {
            Text("We'll stop the check. Anything already confirmed stays.")
        }
    }

    /// The nights art, or the ended art once the check is over.
    static func illustration(ended: Bool) -> AddressArt { ended ? .ended : .progress }
    /// The art on the reminders explanation card.
    static let remindersArt = AddressArt.reminders

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(USColors.card)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(USColors.border, lineWidth: 1))
            .cornerRadius(12)
    }

    @ViewBuilder private func switchCard(_ request: AddressProgressModel.SwitchRequest) -> some View {
        card {
            Text("Switch to another address check?").font(.usBody(17, .semibold)).foregroundColor(USColors.foreground)
                .accessibilityAddTraits(.isHeader)
            Text("This link is for a different address check from the one on this phone. Both are kept; choose which one to show.")
                .font(.usBody(14)).foregroundColor(USColors.mutedForeground).fixedSize(horizontal: false, vertical: true)
            let names = AddressProgressCopy.switchLabels(current: request.current, incoming: request.incoming)
            Text("Shown now: \(names.current)").font(.usBody(14)).foregroundColor(USColors.foreground)
            Text("This link: \(names.incoming)").font(.usBody(14)).foregroundColor(USColors.foreground)
            USButton("Switch to this link's check", variant: .primary, size: .small, fullWidth: false) { Task { await model.confirmSwitch() } }
            USButton("Keep the one shown now", variant: .ghost, size: .small, fullWidth: false) { Task { await model.keepCurrent() } }
        }
    }

    @ViewBuilder private func progress(_ p: AddressProgress) -> some View {
        card {
            ForEach(AddressProgressCopy.whose(p), id: \.self) { line in
                Text(line).font(.usBody(14)).foregroundColor(USColors.mutedForeground)
            }
            Text(AddressProgressCopy.headline(p)).font(.usBody(17, .semibold)).foregroundColor(USColors.foreground)
            ForEach(Array(p.days.enumerated()), id: \.offset) { _, day in
                Text(AddressProgressCopy.dayLine(day)).font(.usBody(14)).foregroundColor(USColors.mutedForeground)
            }
        }
        .accessibilityElement(children: .combine)
        if !p.isEnded {
            let health = AddressProgressCopy.health(p.healthState)
            let notWorking = model.observing.notWorking
            card {
                // SDK-21: while-in-use or approximate counts as not working.
                Text(notWorking ?? health.text).font(.usBody(15)).foregroundColor(USColors.foreground)
                // A refused token is not fixed in Settings.
                if health.needsFix || (notWorking != nil && notWorking != ObservationRuntime.tokenRefusedReason) {
                    USButton("Fix settings", variant: .secondary, size: .small, fullWidth: false) { model.openSettings() }
                }
            }
            // SDK-35: an unannounced check-in shows its countdown here.
            if let next = model.countdownDeadline.map({ Self.countdown($0, profile: p.profile, open: model.insideCountdown) })
                ?? AddressProgressCopy.nextAction(p.nextAction, profile: p.profile).map({ Text($0) }) {
                card {
                    next.font(.usBody(15)).foregroundColor(USColors.foreground)
                    if model.offersCheckIn || model.doorNext {
                        USButton(model.offersCheckIn ? "Check in now" : "Show us your door", variant: .primary, size: .small, fullWidth: false,
                                 isLoading: model.checkInBusy) { model.offersCheckIn ? model.startCheckIn() : model.startDoorCapture() }
                    }
                }
            }
            if let stage = model.checkInStage {
                card {
                    HStack(spacing: 10) {
                        ProgressView()
                        VStack(alignment: .leading, spacing: 2) {
                            Text(stage).font(.usBody(15, .semibold)).foregroundColor(USColors.foreground)
                            Text(CheckInStages.keepOpen).font(.usBody(13)).foregroundColor(USColors.mutedForeground)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
            } else if let message = model.checkInMessage {
                card { Text(message).font(.usBody(15)).foregroundColor(USColors.foreground) }
            }
            ForEach(model.prompts, id: \.notificationId) { prompt in
                card {
                    Text(prompt.title).font(.usBody(15, .semibold)).foregroundColor(USColors.foreground)
                    Text(prompt.body).font(.usBody(14)).foregroundColor(USColors.mutedForeground).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    /// A live countdown drawn by the system (Text's timer style), or the
    /// words for when it is over.
    static func countdown(_ deadline: Date, profile: String, open: Bool) -> Text {
        guard open else { return Text(AddressProgressModel.countdownOverMessage) }
        return Text("Please check in at \(profile == "shop" ? "your shop" : "home") now. Time left: ") + Text(deadline, style: .timer)
    }

    @ViewBuilder private var reminders: some View {
        switch model.reminders {
        case .unknown:
            EmptyView()
        case .notAsked:
            card {
                Text("Get reminders").font(.usBody(15, .semibold)).foregroundColor(USColors.foreground)
                Text("We can remind you on this phone when something needs doing.").font(.usBody(14)).foregroundColor(USColors.mutedForeground)
                USButton("Set up reminders", variant: .secondary, size: .small, fullWidth: false) { model.explainReminders() }
            }
        case .explaining:
            // PR-3: our explanation, then the system prompt.
            card {
                AddressIllustrationHeader(name: Self.remindersArt, available: 400, cap: 80)
                Text("Reminders on this phone").font(.usBody(15, .semibold)).foregroundColor(USColors.foreground)
                Text("We'll send at most two a day, never between 9 pm and 7 am: on your first evening, and when you can check in. Next, your phone will ask you to allow notifications.")
                    .font(.usBody(14)).foregroundColor(USColors.mutedForeground).fixedSize(horizontal: false, vertical: true)
                HStack {
                    USButton("Allow reminders", variant: .primary, size: .small, fullWidth: false) { Task { await model.allowReminders() } }
                    USButton("Not now", variant: .ghost, size: .small, fullWidth: false) { model.notNow() }
                }
            }
        case .on:
            card { Text("Reminders are on.").font(.usBody(14)).foregroundColor(USColors.mutedForeground) }
        case .off:
            card {
                Text("Reminders are off.").font(.usBody(14)).foregroundColor(USColors.mutedForeground)
                USButton("Turn on in Settings", variant: .ghost, size: .small, fullWidth: false) { model.openSettings() }
            }
        }
    }

    @ViewBuilder private var collected: some View {
        card {
            Text("What's collected and how to stop").font(.usBody(15, .semibold)).foregroundColor(USColors.foreground)
                .accessibilityAddTraits(.isHeader)
            ForEach(model.purposes, id: \.key) { purpose in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(AddressProgressCopy.purposeTitle(purpose.key)).font(.usBody(14)).foregroundColor(USColors.foreground)
                        if model.withdrawn.contains(purpose.key) {
                            Text("Stopped").font(.usBody(12)).foregroundColor(USColors.mutedForeground)
                        }
                    }
                    Spacer()
                    if !model.withdrawn.contains(purpose.key) {
                        Button("Stop") { Task { await model.withdraw(purpose) } }
                            .accessibilityLabel("Stop \(AddressProgressCopy.purposeTitle(purpose.key))")
                    }
                }
                .accessibilityElement(children: .contain)
            }
                Text(model.observing.collecting
                     ? "On this phone: your location now and then in the background, until the check ends, and reminders."
                     : "On this phone: reminders only. Nothing is collected in the background.")
                    .font(.usBody(13)).foregroundColor(USColors.mutedForeground)
                if model.reminders == .on {
                    USButton("Stop reminders", variant: .ghost, size: .small, fullWidth: false) { Task { await model.stopReminders() } }
                }
                if model.stopped {
                    Text("Your address check is stopped.").font(.usBody(14)).foregroundColor(USColors.foreground)
                } else {
                    USButton("Stop my address check", variant: .ghost, size: .small, fullWidth: false) { confirmStop = true }
                }
        }
    }
}
/// The check-in's stage lines (progress screen).
enum CheckInStages {
    static let location = "Taking a location reading"
    static let starting = "Starting your check-in"
    static let saving = "Saving your check-in"
    static let keepOpen = "This can take a few seconds. Keep this screen open."
}
/// Files (PDF or image) for a proof of address outside a run.
final class AddressDocumentFilePicker: NSObject, UIDocumentPickerDelegate {
    var onPick: ((URL) -> Void)?
    var onEnd: (() -> Void)?

    func controller() -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.pdf, .image], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = self
        return picker
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if let url = urls.first { onPick?(url) }
        onEnd?()
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onEnd?() }
}
#endif
