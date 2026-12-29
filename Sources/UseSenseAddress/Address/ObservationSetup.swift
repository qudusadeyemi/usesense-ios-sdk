//
//  ObservationSetup.swift
//  UseSenseAddress
//
//  The `observation` action (contract section 1, spec 8.6 iOS column):
//  setup in stages, our own screen before every system prompt (PR-3), the
//  consent for each purpose recorded before its prompt, no looping when a
//  permission is refused (SDK-22), then the setup call. The runner then
//  hands back to the host with run state pending (SDK-39).
//
//    1 Explain             consent address.background_location
//    2 While in use        requestWhenInUseAuthorization
//    3 Always              requestAlwaysAuthorization, after 2 was granted
//      (Precise location   explained when only approximate was given)
//    4 Motion, optional    consent address.physical_activity, then the prompt
//    5 Notifications, optional
//    6 Keep it working     Background App Refresh on, Low Power Mode off
//    7 Test                the monitoring registered, reported in the setup call
//

#if canImport(CoreLocation) && canImport(UIKit) && canImport(SwiftUI) && canImport(UserNotifications)
import CoreLocation
@_spi(UseSenseAddress) import UseSenseSDK
import SwiftUI
import UIKit

/// What setup needs from the system, so the stages run against fakes.
@MainActor
protocol ObservationPermissionSource: AnyObject {
    var authorization: LocationAuthorization { get }
    var isPrecise: Bool { get }
    var motionAvailable: Bool { get }
    var motion: PermissionState { get }
    func notifications() async -> PermissionState
    func power() -> ObservationPower
    func requestWhenInUse() async
    func requestAlways() async
    func requestMotion() async
    func requestNotifications() async
}

@MainActor
final class ObservationSetupFlow {
    enum Screen: Equatable {
        case explain
        case whenInUse
        case always
        case precision
        case motion
        case notifications
        case keepWorking(ObservationPower)
        /// RE-24: a slot start in Place time, inside the check-in slots.
        case slot(hours: Int, starts: [String])
        case failed(String)
        /// The key registration and setup call are running: no button.
        case working
        case done(route: String)
        case ended
    }

    enum Choice: Equatable {
        case primary
        case secondary
        case slot(String)
    }

    enum Outcome: Equatable {
        /// Setup answered: the runner returns pending / awaiting_observation.
        case awaitingObservation(route: String)
        /// 410 window_ended: the runner reads the run again.
        case ended
        /// The person left setup after an error.
        case abandoned
    }

    let spec: ObservationActionSpec
    let source: ObservationPermissionSource
    /// The screen shown for a stage, answered by the person's tap.
    var present: (Screen) async -> Choice
    /// Records a grant through the run's consents route (Phase 1); true
    /// once the server answered.
    var recordConsent: (AddressConsent.Purpose) async -> Bool
    /// POST .../observation/setup; returns the decoded JSON or throws a FlowError.
    var callSetup: ([String: Any]) async throws -> Any?
    var startMonitoring: () -> ObservationMonitoring
    var adopt: (ObservationSetupAnswer, _ activityConsented: Bool) -> Void
    var device: [String: Any]
    var capabilities: [String]
    /// Registers the install's App Attest key under the run token (contract
    /// section 2), awaited before the setup call; never fails setup.
    var registerKey: () async -> Void = {}
    /// Shows the working screen while setup runs (taps are ignored there),
    /// so the last stage's button never looks dead and a tap meant for it
    /// never lands on the next screen.
    var showWorking: () -> Void = {}
    /// Every step, in order, for the tests (screens, consents, prompts, setup).
    private(set) var log: [String] = []

    init(spec: ObservationActionSpec, source: ObservationPermissionSource,
         present: @escaping (Screen) async -> Choice,
         recordConsent: @escaping (AddressConsent.Purpose) async -> Bool,
         callSetup: @escaping ([String: Any]) async throws -> Any?,
         startMonitoring: @escaping () -> ObservationMonitoring,
         adopt: @escaping (ObservationSetupAnswer, Bool) -> Void,
         device: [String: Any], capabilities: [String]) {
        self.spec = spec
        self.source = source
        self.present = present
        self.recordConsent = recordConsent
        self.callSetup = callSetup
        self.startMonitoring = startMonitoring
        self.adopt = adopt
        self.device = device
        self.capabilities = capabilities
    }

    var backgroundPurpose: AddressConsent.Purpose {
        AddressConsent.Purpose(key: "address.background_location", textVersion: spec.backgroundConsent.textVersion, screenId: spec.backgroundConsent.screenId)
    }

    var activityPurpose: AddressConsent.Purpose {
        AddressConsent.Purpose(key: "address.physical_activity", textVersion: spec.activityConsent.textVersion, screenId: spec.activityConsent.screenId)
    }

    private func show(_ screen: Screen) async -> Choice {
        log.append("screen:\(Self.name(screen))")
        return await present(screen)
    }

    static func name(_ s: Screen) -> String {
        switch s {
        case .explain: return "explain"
        case .whenInUse: return "when_in_use"
        case .always: return "always"
        case .precision: return "precision"
        case .motion: return "motion"
        case .notifications: return "notifications"
        case .keepWorking: return "keep_working"
        case .slot: return "slot"
        case .failed: return "failed"
        case .working: return "working"
        case .done: return "done"
        case .ended: return "ended"
        }
    }

    // The stages are split into small methods: one long async function
    // costs far more code than several short ones (SDK-1).

    /// Recorded before the system prompt that follows (PR-3), and awaited
    /// however long the route takes: tried twice, then an error screen
    /// whose "Try again" tries again. Nothing is prompted until the route
    /// answered; "Close" goes on without this purpose (no prompt for it).
    private func grant(_ p: AddressConsent.Purpose) async -> Bool {
        log.append("consent:\(p.key)")
        while true {
            for _ in 0..<2 { if await recordConsent(p) { return true } }
            guard await show(.failed(AddressRunHandler.consentNotSaved)) == .primary else { return false }
        }
    }

    /// Our screen, then the system prompt when the person goes on.
    private func ask(_ screen: Screen, _ name: String, _ prompt: () async -> Void) async {
        guard await show(screen) == .primary else { return }
        log.append("prompt:\(name)")
        await prompt()
    }

    /// Steps 1 to 3: true when location is allowed all the time.
    private func locationStages() async -> Bool {
        // 1. Explain. Declining is not a refusal of the check: it goes on
        // with check-ins (SDK-22).
        guard spec.allowsPassive, await show(.explain) == .primary, await grant(backgroundPurpose) else { return false }
        // 2. While in use.
        if source.authorization == .notDetermined { await ask(.whenInUse, "when_in_use") { await source.requestWhenInUse() } }
        // 3. Always, only after while-in-use was granted. Asked once.
        if source.authorization == .whenInUse { await ask(.always, "always") { await source.requestAlways() } }
        guard source.authorization == .always else { return false }
        // Approximate counts as not working (SDK-21): explained once.
        if !source.isPrecise { _ = await show(.precision) }
        return true
    }

    /// Step 4: motion, optional, only where it would be used. True when allowed.
    private func motionStage() async -> Bool {
        guard source.motionAvailable, source.motion != .denied, source.motion != .restricted, await show(.motion) == .primary,
              await grant(activityPurpose) else { return false }
        if source.motion == .notAsked {
            log.append("prompt:motion")
            await source.requestMotion()
        }
        return true
    }

    func run() async -> Outcome {
        let always = await locationStages()
        let activity = always ? await motionStage() : false
        // 5. Notifications, optional (reminders and check-ins use them too).
        if await source.notifications() == .notAsked { await ask(.notifications, "notifications") { await source.requestNotifications() } }
        // 6. Keep it working overnight. "I can't change this" goes on (SDK-24).
        let power = source.power()
        if always && power.needsExplaining { _ = await show(.keepWorking(power)) }
        // The unannounced check-in's slot, when the step asks for one.
        var slot: String?
        if let hours = spec.unannouncedSlotHours,
           case .slot(let start) = await show(.slot(hours: hours, starts: UnannouncedCheckIn.choices(spec: spec, hours: hours))) {
            slot = start
        }
        // 7. The test: what is registered now goes with the setup call.
        let monitoring = always ? startMonitoring() : ObservationMonitoring()
        log.append("monitoring:\(monitoring.visit)")
        return await submit(slot: slot, monitoring: monitoring, activity: activity)
    }

    private func submit(slot: String?, monitoring: ObservationMonitoring, activity: Bool) async -> Outcome {
        // Every grant was recorded through the consents route before its
        // prompt, so none goes again with the setup call.
        showWorking()
        log.append("working")
        await registerKey()
        while true {
            showWorking()
            let body = await setupBody(consents: [], slot: slot, monitoring: monitoring)
            log.append("setup")
            do {
                let json = try await callSetup(body)
                guard let answer = ObservationSetupAnswer.decode(json, fallbackWindowId: spec.windowId, profile: spec.profile) else {
                    throw FlowError(code: .unknown, message: "Malformed setup answer")
                }
                if let slot, let hours = spec.unannouncedSlotHours {
                    answer.window.unannouncedSlotStart = slot
                    answer.window.unannouncedSlotHours = hours
                }
                // The slot is in Place time: the unannounced config's zone
                // when the answer named none.
                if answer.window.timeZone == nil { answer.window.timeZone = spec.unannouncedTimeZone }
                adopt(answer, activity)
                _ = await show(.done(route: answer.window.route))
                return .awaitingObservation(route: answer.window.route)
            } catch let e as FlowError where e.serverCode == "window_ended" {
                _ = await show(.ended)
                return .ended
            } catch {
                if await show(.failed("We couldn't finish setting up. Check your connection and try again.")) != .primary {
                    return .abandoned
                }
            }
        }
    }

    func setupBody(consents: [AddressConsent.Purpose], slot: String?, monitoring: ObservationMonitoring) async -> [String: Any] {
        let (location, background) = PermissionMapping.location(source.authorization)
        let permissions = ObservationPermissions(
            location: location, precise: source.isPrecise, backgroundLocation: background,
            activity: source.motionAvailable ? source.motion : .unavailable, notifications: await source.notifications()
        )
        var body: [String: Any] = [
            "consents": consents.map { AddressConsent.body($0) },
            "device": device,
            "capabilities": capabilities,
            "permissions": permissions.json,
            "power": source.power().json,
            "monitoring": monitoring.json,
        ]
        if let id = spec.windowId { body["window_id"] = id }
        if let slot { body["unannounced_slot_start"] = slot }
        return body
    }

    /// The `device` block (contract section 3).
    static func deviceInfo() -> [String: Any] {
        [
            "platform": "ios",
            "model": ClientDevice.model,
            "manufacturer": "Apple",
            "os": "iOS",
            "os_version": UIDevice.current.systemVersion,
            "sdk_version": UseSense.version,
            "app_id": ObservationHost.appId,
        ]
    }
}

// MARK: - Words for each stage

enum ObservationSetupCopy {
    struct Page {
        let title: String
        let message: String
        let bullets: [String]
        let primary: String
        let secondary: String?
        /// The art above the title (AddressIllustrationData).
        var illustration: AddressArt? = nil
    }

    static func page(_ screen: ObservationSetupFlow.Screen, profile: String) -> Page {
        var page = words(screen, profile: profile)
        page.illustration = illustration(screen)
        return page
    }

    static func illustration(_ screen: ObservationSetupFlow.Screen) -> AddressArt {
        switch screen {
        case .explain: return .address
        case .whenInUse: return .location
        case .always: return .locationAlways
        case .precision: return .precise
        case .motion: return .motion
        case .notifications: return .reminders
        case .keepWorking: return .overnight
        case .slot: return .usualTimes
        case .failed: return .error
        case .working: return .settingUp
        case .done(let route): return route == "passive" ? .allSet : .checkInInstead
        case .ended: return .ended
        }
    }

    private static func words(_ screen: ObservationSetupFlow.Screen, profile: String) -> Page {
        let place = profile == "shop" ? "your shop" : "home"
        let nights = profile == "shop" ? "a few trading days" : "a few nights"
        switch screen {
        case .explain:
            return Page(
                title: "We'll confirm where you \(profile == "shop" ? "trade" : "live") over \(nights)",
                message: "Your phone checks, now and then in the background, whether it is at \(place). You don't need to do anything.",
                bullets: [
                    "What we collect: your phone's location at times, and the Wi-Fi network it is connected to when that is allowed. Never the network's name.",
                    "When it stops: by itself when the check ends, in about a week at most.",
                    "How to stop it: any time from \"What's collected and how to stop\" in the app, or in your phone's Settings.",
                ],
                primary: "Continue", secondary: "Check in instead")
        case .whenInUse:
            return Page(
                title: "Allow location",
                message: "Next, your phone will ask to share your location with this app. Choose Allow While Using App.",
                bullets: [], primary: "Continue", secondary: "Not now")
        case .always:
            return Page(
                title: "Allow location all the time",
                message: "To confirm \(place) while the app is closed, your phone will ask again. Choose Change to Always Allow.",
                bullets: ["You will see the location arrow at times. That is this check.", "It stops when the check ends."],
                primary: "Continue", secondary: "Not now")
        case .precision:
            return Page(
                title: "Turn on Precise Location",
                message: "Precise Location is off for this app, so we can't tell your home from the street next to it. Turn it on in Settings, under Location.",
                bullets: [], primary: "Open Settings", secondary: "Continue without it")
        case .motion:
            return Page(
                title: "Motion and fitness (optional)",
                message: "If you allow it, we also use whether your phone was still or moving, which helps confirm \(place) sooner. Nothing else from it is used.",
                bullets: [], primary: "Allow", secondary: "Skip")
        case .notifications:
            return Page(
                title: "Reminders (optional)",
                message: "We'll tell you when something needs doing, and the result. At most two a day, never between 9 pm and 7 am.",
                bullets: [], primary: "Allow reminders", secondary: "Not now")
        case .keepWorking(let power):
            var bullets: [String] = []
            if power.backgroundRefresh != "available" { bullets.append("Turn on Background App Refresh for this app in Settings.") }
            if power.lowPowerMode { bullets.append("Turn off Low Power Mode tonight, or charge your phone overnight.") }
            return Page(
                title: "Keep it working overnight",
                message: "Your phone has a setting that can stop the check working while the app is closed.",
                bullets: bullets, primary: "Open Settings", secondary: "I can't change this")
        case .slot(let hours, _):
            return Page(
                title: "When are you usually \(profile == "shop" ? "at your shop" : "at home")?",
                message: "Once, we may ask you to check in at a time you didn't plan. Pick a \(hours)-hour time when you are usually there.",
                bullets: [], primary: "Continue", secondary: nil)
        case .failed(let message):
            return Page(title: "Something went wrong", message: message, bullets: [], primary: "Try again", secondary: "Close")
        case .working:
            return Page(title: "Setting up the check", message: "This takes a few seconds. Keep this screen open.", bullets: [], primary: "Setting up", secondary: nil)
        case .done(let route):
            if route == "passive" {
                return Page(
                    title: "You're all set",
                    message: "Keep your phone on and with you at \(place). We'll tell you if it's working before tonight.",
                    bullets: [], primary: "Done", secondary: nil)
            }
            return Page(
                title: "We'll ask you to check in instead",
                message: "We'll ask you to check in at \(place) on three days instead. Each check-in takes about 10 seconds.",
                bullets: [], primary: "Done", secondary: nil)
        case .ended:
            return Page(title: "This address check has ended", message: "There is nothing more to do here.", bullets: [], primary: "Continue", secondary: nil)
        }
    }

}

// MARK: - The system side of setup

@MainActor
final class SystemObservationPermissions: NSObject, ObservationPermissionSource, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let motionSource: ObservationMotion?
    private let device: ObservationDevice
    private var changed = false

    init(motion: ObservationMotion?, device: ObservationDevice) {
        self.motionSource = motion
        self.device = device
        super.init()
        manager.delegate = self
    }

    var authorization: LocationAuthorization { manager.authorization }
    var isPrecise: Bool { manager.isPrecise }
    var motionAvailable: Bool { motionSource?.isAvailable ?? false }
    var motion: PermissionState { motionSource?.authorization ?? .unavailable }
    func notifications() async -> PermissionState { await device.notifications() }
    func power() -> ObservationPower { device.power() }

    func requestWhenInUse() async {
        await ask { $0.requestWhenInUseAuthorization() }
    }

    func requestAlways() async {
        await ask { $0.requestAlwaysAuthorization() }
    }

    func requestMotion() async { await motionSource?.requestAccess() }
    func requestNotifications() async { await device.requestNotifications() }

    /// Asks and waits for the answer: the authorization changing, or the
    /// app coming back after the alert, or (no alert shown) a short wait.
    private func ask(_ request: (CLLocationManager) -> Void) async {
        let before = manager.authorization
        changed = false
        var resigned = false
        let observer = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in resigned = true }
        defer { NotificationCenter.default.removeObserver(observer) }
        request(manager)
        let start = Date()
        while Date().timeIntervalSince(start) < 120 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if manager.authorization != before { return }
            if resigned && UIApplication.shared.applicationState == .active { return }
            if !resigned && Date().timeIntervalSince(start) > 2 { return }
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {}
}

// MARK: - The screens

struct ObservationSetupView: View {
    @ObservedObject var model: ObservationSetupScreenModel

    var body: some View {
        let page = ObservationSetupCopy.page(model.screen, profile: model.profile)
        CaptureExplanationView(
            title: page.title,
            message: page.message,
            bullets: page.bullets,
            primaryTitle: page.primary,
            secondaryTitle: page.secondary,
            brandColor: USColors.primary,
            branding: model.branding,
            illustration: page.illustration,
            note: model.slotNote,
            isBusy: model.screen == .working,
            onPrimary: { model.answer(.primary) },
            onSecondary: page.secondary == nil ? nil : { model.answer(.secondary) }
        )
        .overlay(alignment: .bottom) {
            if case .slot(_, let starts) = model.screen {
                Picker("Start time", selection: $model.slot) {
                    ForEach(starts, id: \.self) { Text("From \($0)").tag($0) }
                }
                .pickerStyle(.menu)
                .padding(.horizontal, 16)
                .padding(.bottom, 120)
            }
        }
    }
}

@MainActor
final class ObservationSetupScreenModel: ObservableObject {
    @Published var screen: ObservationSetupFlow.Screen = .explain
    @Published var slot = ""
    let profile: String
    let branding: USBrandingHeader?
    private var waiter: CheckedContinuation<ObservationSetupFlow.Choice, Never>?

    var slotNote: String? {
        if case .slot = screen { return "Chosen: from \(slot)" }
        return nil
    }

    init(profile: String, branding: USBrandingHeader?) {
        self.profile = profile
        self.branding = branding
    }

    func show(_ screen: ObservationSetupFlow.Screen) async -> ObservationSetupFlow.Choice {
        self.screen = screen
        if case .slot(_, let starts) = screen, !starts.contains(slot) { slot = starts.first ?? "" }
        let page = ObservationSetupCopy.page(screen, profile: profile)
        AccessibilityAnnouncer.announce("\(page.title). \(page.message)")
        return await withCheckedContinuation { waiter = $0 }
    }

    /// The working screen: nothing to answer, so no waiter.
    func showWorking() {
        guard screen != .working else { return }
        screen = .working
        let page = ObservationSetupCopy.page(.working, profile: profile)
        AccessibilityAnnouncer.announce("\(page.title). \(page.message)")
    }

    func answer(_ choice: ObservationSetupFlow.Choice) {
        guard screen != .working else { return }
        var choice = choice
        if case .slot = screen, choice == .primary { choice = .slot(slot) }
        // Settings for the screens whose fix is there; the stage goes on.
        if choice == .primary {
            switch screen {
            case .precision, .keepWorking:
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            default: break
            }
        }
        let w = waiter
        waiter = nil
        w?.resume(returning: choice)
    }
}
#endif
