import SwiftUI
import UIKit
import UserNotifications
import UseSenseSDK
import UseSenseAddress

/// Background observation (Human at Address): the SDK must be configured in
/// didFinishLaunching, before it returns, so a background relaunch for a
/// location event finds its handlers. See docs/address-observation.
final class ExampleAppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // The address steps (UseSenseAddress) in Flow runs; configure below
        // registers them too.
        AddressCheck.register()
        AddressCheck.configure(launchOptions: launchOptions,
                               deepLinkScheme: "senseexample",
                               apiBaseURL: URL(string: kApiBase),
                               accessWiFiInformation: false)
        UNUserNotificationCenter.current().delegate = self
        // Push: a token is issued without asking; showing alerts needs the
        // notification permission, which the address check asks for.
        application.registerForRemoteNotifications()
        return true
    }

    // The address check's silent wake (hosted push), a few times a night.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completion: @escaping (UIBackgroundFetchResult) -> Void) {
        if !AddressCheck.handleBackgroundPush(userInfo: userInfo, completion: completion) { completion(.noData) }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        ExamplePush.deviceToken = deviceToken.map { String(format: "%02x", $0) }.joined()
        // Hosted push: Sense pushes with the APNs key the organisation added in Settings.
        AddressCheck.setPushToken(deviceToken)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        print("[UseSense example] no push token: \(error.localizedDescription)")
    }

    /// Address pushes show while the app is open too.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        let info = notification.request.content.userInfo
        done(AddressCheck.isAddressPush(userInfo: info) || ExamplePush.relayLink(info) != nil ? [.banner, .list, .sound] : [])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        // A push from the test relay carries the prompt's deep link, as a
        // customer's own push would: opened like any link on our scheme.
        let handled = ExamplePush.relayLink(info).map { AddressCheck.handle(url: $0) } ?? AddressCheck.handle(notificationResponse: response)
        if handled { ExamplePush.openAddressCheck() }
        done()
    }
}

/// Push for the example app. Two ways in, both optional:
/// - hosted push: Sense sends with the APNs key in the organisation's
///   Settings (`AddressCheck.setPushToken` above);
/// - the test relay (functions/address-test-relay), standing in for a
///   customer backend that receives `address.capture_prompt_due` and pushes
///   the prompt itself. Each run registers this phone under its ref.
enum ExamplePush {
    static let productionRelay = "https://tzfsrqsjgxcpsxypxjof.supabase.co/functions/v1/address-test-relay"
    static let stagingRelay = "https://emtkzbuqiiafxiacsert.supabase.co/functions/v1/address-test-relay"

    static var deviceToken: String? {
        get { UserDefaults.standard.string(forKey: "examplePushToken") }
        set { UserDefaults.standard.set(newValue, forKey: "examplePushToken") }
    }

    /// The run's subject ref: random, so no other phone can claim its prompts at the relay.
    static func newRunRef() -> String {
        "ios-demo-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(20)
    }

    /// Shows the address check for a prompt the SDK just accepted. A tap on a
    /// notification arrives while the app is still becoming active, when
    /// there may be no screen to present on yet: then it waits for the app
    /// to become active (once).
    static func openAddressCheck() {
        if let root = ContentView.topViewController() {
            AddressCheck.open(from: root)
            return
        }
        var token: NSObjectProtocol?
        token = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            if let token { NotificationCenter.default.removeObserver(token) }
            // One more turn of the run loop: SwiftUI attaches its root after activation.
            DispatchQueue.main.async {
                if let root = ContentView.topViewController() { AddressCheck.open(from: root) }
            }
        }
    }

    static func relayLink(_ info: [AnyHashable: Any]) -> URL? {
        ((info["relay"] as? [String: Any])?["deep_link"] as? String).flatMap(URL.init(string:))
    }

    /// Registers this phone with the test relay for the run's ref. Quiet on failure.
    static func registerWithRelay(ref: String, environment: String) {
        guard let token = deviceToken,
              let url = URL(string: (UserDefaults.standard.bool(forKey: "useStaging") ? stagingRelay : productionRelay) + "/devices") else { return }
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        #if DEBUG
        let apns = "sandbox"
        #else
        let apns = "production"
        #endif
        r.httpBody = try? JSONSerialization.data(withJSONObject: [
            "external_ref": ref, "platform": "ios", "token": token, "apns_environment": apns, "environment": environment,
        ])
        URLSession.shared.dataTask(with: r) { _, response, _ in
            print("[UseSense example] relay registration: HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }.resume()
    }
}

@main
struct UseSenseExampleApp: App {
    @UIApplicationDelegateAdaptor(ExampleAppDelegate.self) private var appDelegate

    init() {
        #if DEBUG
        UseSenseDebugBrand.applyFromLaunchArguments()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if let screen = CapturePreview.debugScreen {
                UseSenseDebugScreen(name: screen, backdrop: CapturePreview.backdrop)
            } else if CapturePreview.isEnabled {
                CapturePreview()
            } else {
                ContentView().onOpenURL { if AddressCheck.handle(url: $0) { ExamplePush.openAddressCheck() } }
            }
            #else
            ContentView().onOpenURL { if AddressCheck.handle(url: $0) { ExamplePush.openAddressCheck() } }
            #endif
        }
    }
}

#if DEBUG
/// Debug-only capture preview for design work and the capture test kit:
/// launch with `-USESENSE_CAPTURE_PREVIEW 1 -USESENSE_FAKE_CAMERA <video or
/// photo>` (plus optional `-FREEZE_AT 4.0 -FORCE_STATE scan -FORCE_PROGRESS 0.5`).
/// It opens the real capture screen on a stand-in session (no API key, no
/// network), fed by the file. An upload at the end fails, as expected.
struct CapturePreview: View {
    static var isEnabled: Bool {
        UserDefaults.standard.string(forKey: "USESENSE_CAPTURE_PREVIEW") == "1"
            || ProcessInfo.processInfo.environment["USESENSE_CAPTURE_PREVIEW"] == "1"
    }

    /// `-USESENSE_SCREEN <name>`: hold one extra-check screen (UseSenseDebugScreen.names),
    /// with `-USESENSE_FAKE_CAMERA <image>` as the camera.
    static var debugScreen: String? {
        UserDefaults.standard.string(forKey: "USESENSE_SCREEN") ?? ProcessInfo.processInfo.environment["USESENSE_SCREEN"]
    }

    static var backdrop: UIImage? {
        (UserDefaults.standard.string(forKey: "USESENSE_FAKE_CAMERA")).flatMap(UIImage.init(contentsOfFile:))
    }

    private static func arg(_ key: String) -> String? {
        UserDefaults.standard.string(forKey: key) ?? ProcessInfo.processInfo.environment[key]
    }

    /// A live session made outside the app (`-USESENSE_SESSION_JSON <file>` or
    /// `-USESENSE_SESSION_B64 <base64>`: a POST /v1/sessions response, with `-USESENSE_API_BASE` and
    /// `-USESENSE_ENV`). The app holds no API key: everything after create
    /// authenticates with the session token. Without it, a stand-in session.
    private let session: UseSenseSession = {
        // A file on the simulator, or the response inline as base64 (a device).
        let live = arg("USESENSE_SESSION_JSON").flatMap { FileManager.default.contents(atPath: $0) }
            ?? arg("USESENSE_SESSION_B64").flatMap { Data(base64Encoded: $0) }
        let environment: UseSenseSDK.Environment? = arg("USESENSE_ENV").flatMap(UseSenseSDK.Environment.init(rawValue:))
        let session = UseSenseSession(
            config: UseSenseConfig(apiEndpoint: live != nil ? (arg("USESENSE_API_BASE") ?? UseSenseConfig.defaultEndpoint)
                                                           : "http://127.0.0.1:9/v1",
                                   apiKey: "preview", environment: environment),
            sessionType: .enrollment
        )
        let json = live ?? Data("""
        {"session_id":"sess_preview","session_token":"preview","expires_at":"2099-01-01T00:00:00.000Z",
         "nonce":"preview","policy":{"requires_audio":false,"requires_stepup":false,"challenge_type":"passive"},
         "upload":{"max_frames":30,"target_fps":3,"capture_duration_ms":8000}}
        """.utf8)
        if let response = try? JSONDecoder().decode(CreateSessionResponse.self, from: json) {
            session.injectHostedSessionData(response)
        }
        _ = session.addEventListener { event in
            print("[UseSense e2e] \(event.type.rawValue) \(event.data ?? [:])")
        }
        return session
    }()

    /// Set when the capture hands its result back (an app would close the screen).
    @State private var finished: String?

    var body: some View {
        if let finished {
            VStack(spacing: 12) {
                Text("Run finished").font(.title2.bold())
                Text(finished).font(.body.monospaced()).multilineTextAlignment(.center)
            }
            .padding()
        } else {
            UseSenseView(session: session, onComplete: { result in
                switch result {
                case .success(let d):
                    print("[UseSense e2e] RESULT \(d.sessionId) \(d.decision)")
                    finished = d.decision
                case .failure(let e):
                    print("[UseSense e2e] ERROR \(e.code.rawValue) \(e.details ?? "")")
                    finished = e.code.rawValue
                }
            }, onCancel: { finished = "Cancelled" })
        }
    }
}
#endif
