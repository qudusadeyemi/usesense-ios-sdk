#if canImport(UIKit) && canImport(SwiftUI) && canImport(UserNotifications)
import SwiftUI
import UIKit
import UserNotifications

/// The address module, first cut (HaA spec 8.3, 8.10, 8.11): the observation
/// token in the Keychain, the progress screen, local reminders for the window,
/// and the `usesense-address://prompt` deep link. No background location in
/// this release.
///
/// ```swift
/// // application(_:didFinishLaunchingWithOptions:)
/// UseSenseAddress.configure()
/// // scene(_:openURLContexts:) or application(_:open:options:)
/// if UseSenseAddress.handle(url: url) { UseSenseAddress.open(from: root) }
/// // userNotificationCenter(_:didReceive:withCompletionHandler:)
/// if UseSenseAddress.handle(notificationResponse: response) { UseSenseAddress.open(from: root) }
/// ```
public enum UseSenseAddress {
    /// Sets the API the module talks to. Call once at launch, before
    /// returning from `application(_:didFinishLaunchingWithOptions:)`.
    public static func configure(apiBaseURL: URL = URL(string: "https://api.usesense.ai")!) {
        onMain { AddressModule.shared.apiBaseURL = apiBaseURL }
    }

    /// The address check this device holds, read from the Keychain with no
    /// network call. Nil when there is none, or its token has expired.
    public static func status() -> ObservationStatus? {
        AddressModule.defaultStore.load().map {
            ObservationStatus(windowId: $0.windowId, claimId: $0.claimId, expiresAt: $0.expiresAt)
        }
    }

    /// Handles a `usesense-address://prompt` link. Returns false for any
    /// other URL. A link with an exchange code is swapped for a token in the
    /// background; call `open(from:)` to show the progress screen.
    @discardableResult
    public static func handle(url: URL) -> Bool {
        guard let prompt = AddressPrompt.parse(url) else { return false }
        onMain { AddressModule.shared.accept(prompt) }
        return true
    }

    /// Handles a tap on one of the module's local notifications. Returns
    /// false for anyone else's.
    @discardableResult
    public static func handle(notificationResponse: UNNotificationResponse) -> Bool {
        guard let url = AddressReminderPlanner.link(fromUserInfo: notificationResponse.notification.request.content.userInfo) else { return false }
        return handle(url: url)
    }

    /// Presents the progress screen: the units, health, the next action,
    /// reminders, and "What's collected and how to stop". `completion` runs
    /// when the screen is closed.
    public static func open(from presenter: UIViewController, completion: (() -> Void)? = nil) {
        onMain { AddressModule.shared.open(from: presenter, completion: completion) }
    }

    /// The customer or the host stops the check: the server is told, and
    /// the module's reminders are cancelled. The token is kept until the
    /// server revokes it (SDK-30).
    public static func stop(completion: ((Result<Void, FlowError>) -> Void)? = nil) {
        onMain {
            Task { @MainActor in
                let result = await AddressModule.shared.stop()
                completion?(result)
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

/// What `UseSenseAddress.status()` reports.
public struct ObservationStatus: Sendable, Equatable {
    public let windowId: String?
    public let claimId: String?
    public let expiresAt: Date?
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
    /// Whether this host can take a check-in (location and camera purpose
    /// strings, a front camera): the same test as `check_in_v1`.
    var canCheckIn: () -> Bool = {
        FlowRunnerCapability.declared(host: FlowRunnerCapability.currentHost).contains(FlowRunnerCapability.checkInV1)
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
        // observation token ignores the code.
        if let held = store.load(), held.isObservation, held.windowId != nil, held.windowId == prompt.windowId { return }
        let client = makeClient(apiBaseURL)
        let store = self.store
        let now = self.now()
        let binding = bindingId()
        exchange = Task { @MainActor in
            do {
                let token = try await client.exchange(code: code, binding: binding, prompt: prompt, now: now)
                return .success(store.save(token))
            } catch let e as FlowError {
                return .failure(e)
            } catch {
                return .failure(FlowError(code: .unknown, message: error.localizedDescription))
            }
        }
    }

    /// The token to use: a pending exchange first, else the one stored.
    func currentToken() async -> Result<AddressToken, FlowError> {
        if let exchange {
            let result = await exchange.value
            self.exchange = nil
            if case .success = result { return result }
            if let held = store.load() { return .success(held) }
            return result
        }
        if let held = store.load() { return .success(held) }
        return .failure(FlowError(code: .tokenInvalid, message: "No address check on this device"))
    }

    func open(from presenter: UIViewController, completion: (() -> Void)?) {
        let model = AddressProgressModel(module: self)
        let host = UIHostingController(rootView: AddressProgressScreen(model: model))
        host.modalPresentationStyle = .fullScreen
        model.close = { [weak host] in
            host?.dismiss(animated: true) { completion?() }
        }
        model.startCheckIn = { [weak self, weak host, weak model] in
            guard let self, let host, let model else { return }
            self.presentCheckIn(over: host, model: model)
        }
        FlowsRunnerViewController.topPresenter(from: presenter).present(host, animated: true)
        pendingPrompt = nil
        Task { await model.load() }
    }

    // MARK: Check-in out of a run (contract)

    private var checkInCollector: LocationBurstCollector?

    /// Our explanation (PR-3), the consent, the burst, the face session from
    /// the window's init-session route, the face capture, then the check-in.
    /// The result is the server's words (SDK-34).
    func presentCheckIn(over host: UIViewController, model: AddressProgressModel) {
        let explanation = UIHostingController(rootView: CaptureExplanationView(
            title: "Check in at your address",
            message: "This takes about 10 seconds: a quick location reading, then a selfie.",
            bullets: [
                "We take a short location reading while you are at the address.",
                "Then a selfie, to confirm it is you.",
                "We tell you the result straight away.",
            ],
            primaryTitle: "Start check-in",
            secondaryTitle: "Not now",
            brandColor: USColors.primary,
            branding: nil,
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
            guard case .success(let token) = await currentToken() else {
                model.checkInFinished(message: "We couldn't start the check-in. Open the latest message about your address check.")
                return
            }
            let client = self.client(for: token)
            Task { try? await client.grant(token: token, purpose: AddressConsent.checkIn) }
            let burstId = CheckInCapture.newBurstId()
            checkInCollector?.cancel()
            let collector = LocationBurstCollector()
            checkInCollector = collector
            collector.start(timeoutMs: CheckInCapture.maxBurstMs, accuracyTargetM: nil)
            model.setCheckInBusy(true)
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
            let started: (session: CreateSessionResponse, environment: String)
            do {
                started = try await client.checkInInitSession(token: token)
            } catch let e as FlowError where e.serverCode == AddressModuleClient.missingEnvironmentCode {
                collector.cancel()
                model.checkInFinished(message: "Please try again later.")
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
                        let readings = await collector.settle(timeoutNs: UInt64(CheckInCapture.maxBurstMs) * 1_000_000)
                        collector.cancel()
                        self.checkInCollector = nil
                        // Aged against the burst's end, not this submit.
                        let inputs = CheckInCapture.buildInputs(
                            sessionId: decision.sessionId, burstId: burstId, readings: readings,
                            burstEndedAt: collector.endedAt ?? Date()
                        )
                        do {
                            let answer = try await client.submitCheckIn(token: token, inputs: inputs)
                            model.checkInFinished(message: answer.message)
                            await model.load()
                        } catch {
                            model.checkInFinished(message: "Your check-in did not go through. Check your connection and try again.")
                        }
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
        let plan = AddressReminderPlanner.plan(progress: progress, firstSeenAt: token.firstSeenAt, now: now())
        let scheduler = AddressReminderScheduler(center: center)
        if progress.isEnded {
            await scheduler.cancelAll()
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
    /// The server's words for the last check-in from this screen.
    @Published private(set) var checkInMessage: String?
    @Published private(set) var checkInBusy = false
    var close: () -> Void = {}
    var startCheckIn: () -> Void = {}

    /// A check-in is offered when the server says one is open now and this
    /// host can take one.
    var offersCheckIn: Bool {
        // A claim prompt (address token) never opens a check-in.
        guard token?.isObservation == true else { return false }
        guard let p = progress, !p.isEnded, p.nextAction.kind == "check_in", p.nextAction.availableNow else { return false }
        return module.canCheckIn()
    }

    func setCheckInBusy(_ busy: Bool) { checkInBusy = busy }

    func checkInFinished(message: String) {
        checkInBusy = false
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
        switch await module.currentToken() {
        case .failure(let e):
            message = e.serverCode == "code_invalid" || e.code == .tokenInvalid || e.code == .tokenExpired
                ? "This link has expired or was already used. Open the latest message about your address check."
                : "We couldn't load your address check. Check your connection and try again."
            announce(message!)
            return
        case .success(let token):
            self.token = token
        }
        guard let token, token.windowId != nil else {
            message = "There is nothing to show here yet."
            return
        }
        do {
            let p = try await module.client(for: token).progress(token: token)
            progress = p
            announce(AddressProgressCopy.headline(p))
            await refreshReminders()
            await module.reschedule(for: p, token: token)
        } catch let e as FlowError where e.code == .tokenExpired || e.code == .tokenInvalid {
            module.store.clear()
            message = "This address check has ended on this phone."
            announce(message!)
        } catch {
            message = "We couldn't load your progress. Check your connection and try again."
            announce(message!)
        }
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

    func showCollected() { showsCollected = true }

    func withdraw(_ purpose: AddressConsent.Purpose) async {
        guard let token, token.windowId != nil else { return }
        do {
            try await module.client(for: token).withdraw(token: token, purpose: purpose.key, textVersion: purpose.textVersion)
            withdrawn.insert(purpose.key)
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
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Your address check")
                        .font(.usDisplay(24, .bold))
                        .foregroundColor(USColors.foreground)
                        .accessibilityAddTraits(.isHeader)
                    if model.loading {
                        HStack(spacing: 8) { ProgressView(); Text("Loading...").font(.usBody(14)) }
                            .accessibilityElement(children: .combine)
                    }
                    if let message = model.message {
                        Text(message).font(.usBody(15)).foregroundColor(USColors.foreground)
                        USButton("Try again", variant: .secondary, size: .small, fullWidth: false) { Task { await model.load() } }
                    }
                    if let p = model.progress { progress(p) }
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

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(USColors.card)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(USColors.border, lineWidth: 1))
            .cornerRadius(12)
    }

    @ViewBuilder private func progress(_ p: AddressProgress) -> some View {
        card {
            Text(AddressProgressCopy.headline(p)).font(.usBody(17, .semibold)).foregroundColor(USColors.foreground)
            ForEach(Array(p.days.enumerated()), id: \.offset) { _, day in
                Text(AddressProgressCopy.dayLine(day)).font(.usBody(14)).foregroundColor(USColors.mutedForeground)
            }
        }
        .accessibilityElement(children: .combine)
        if !p.isEnded {
            let health = AddressProgressCopy.health(p.healthState)
            card {
                Text(health.text).font(.usBody(15)).foregroundColor(USColors.foreground)
                if health.needsFix {
                    USButton("Fix settings", variant: .secondary, size: .small, fullWidth: false) { model.openSettings() }
                }
            }
            if let next = AddressProgressCopy.nextAction(p.nextAction, profile: p.profile) {
                card {
                    Text(next).font(.usBody(15)).foregroundColor(USColors.foreground)
                    if model.offersCheckIn {
                        USButton("Check in now", variant: .primary, size: .small, fullWidth: false, isLoading: model.checkInBusy) { model.startCheckIn() }
                    }
                }
            }
            if let message = model.checkInMessage {
                card { Text(message).font(.usBody(15)).foregroundColor(USColors.foreground) }
            }
        }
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
            ForEach(AddressProgressModel.collectedPurposes, id: \.key) { purpose in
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
                Text("On this phone: reminders only. Nothing is collected in the background.")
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
#endif
