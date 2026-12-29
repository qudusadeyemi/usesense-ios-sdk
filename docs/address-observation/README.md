# Address checks over a few nights (iOS integration kit)

Human at Address can confirm that a person lives (or trades) at an address with no action from them: over a few
nights their phone notes, now and then and in the background, whether it is at the address. When background
location is not allowed, the check falls back to short check-ins (a location reading and a selfie).

This page is what your iOS app needs for that: the Info.plist keys, the launch call, the App Store privacy answers
and the review notes. Until your app has passed App Review with these, mark its bundle id as not yet
`background_ready` in Sense (Developers, SDK and attestation); Sense then only offers check-ins to it.

## 1. Info.plist

| Key | Value |
| --- | --- |
| `NSLocationWhenInUseUsageDescription` | For example: "We use your location to confirm your address." |
| `NSLocationAlwaysAndWhenInUseUsageDescription` | For example: "To confirm your address over a few nights, we check now and then, in the background, whether your phone is at home. This stops when the check ends." |
| `NSMotionUsageDescription` | Optional. For example: "Whether your phone was still or moving helps confirm your address sooner." Without it, motion is never used. |
| `BGTaskSchedulerPermittedIdentifiers` | Both `ai.usesense.address.refresh` and `ai.usesense.address.upload` (keep any of your own). |
| `UIBackgroundModes` | `fetch`, `processing`, `remote-notification` and `location`. With `location`, the SDK keeps a low-power location session open (3 km accuracy, no GPS) while a check collects, so iOS keeps the app running overnight instead of ending it. It takes a short precise reading at most every 2 hours inside the night. With Always permission there is no blue status bar. Without `location` the check still works, but iOS may end the app in the background and nights can be missed. In App Store review, explain that the app checks the person's home address over a few nights. |

Optional: the **Access Wi-Fi Information** entitlement (`com.apple.developer.networking.wifi-info`). With it, the
SDK hashes the BSSID of the Wi-Fi network the phone is connected to (never its name) on the phone; tell the SDK
with `accessWiFiInformation: true` below. Without it, no Wi-Fi data is read.

The SDK announces background observation to Sense only when both location keys are present and `configure` was
called at launch; otherwise Sense uses check-ins.

## 2. The launch call

Human at Address is the optional `UseSenseAddress` module: add the `UseSenseAddress` product (Swift Package
Manager), `UseSenseAddress.xcframework`, or the `UseSenseAddress` pod from this repository (see the SDK README), and
`import UseSenseAddress`. `AddressCheck.configure` registers the module's Flow steps; without the module the SDK
announces none of them and Sense uses its fallbacks.

Call it in `application(_:didFinishLaunchingWithOptions:)`, on the main thread, **before returning**. iOS relaunches
your app in the background for location events and background tasks, and the SDK must register its handlers before
launch finishes.

```swift
func application(_ application: UIApplication,
                 didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
    AddressCheck.configure(launchOptions: launchOptions,
                           deepLinkScheme: "acmebank",        // your scheme for address prompts
                           accessWiFiInformation: false)       // true only with the entitlement
    return true
}

// Notifications the SDK shows (reminders, check-in slots, results):
func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                            withCompletionHandler done: @escaping () -> Void) {
    if AddressCheck.handle(notificationResponse: response) { AddressCheck.open(from: rootViewController) }
    done()
}
```

Other calls: `AddressCheck.status()` (the window, its route, whether this phone is collecting, and why not),
`AddressCheck.open(from:completion:)` (the progress screen, check-ins, "What's collected and how to stop"),
`AddressCheck.stop()` (stops the check on the server and every monitor and task on the phone) and
`AddressCheck.clear()` (sign-out: forgets everything on the phone). The Phase 1
`configure(deepLinkScheme:apiBaseURL:)` still works; it does not enable background observation.

A Flow run that reaches the observation step shows the setup screens, then returns to your app with
`FlowRunResult.state == .pending` and `awaitingObservation == true`. The check carries on over the next nights.

## 3. What the SDK does on the phone

- Before every system prompt, its own screen explains what follows and records the person's consent
  (`address.background_location`, and `address.physical_activity` for motion), and waits for Sense to answer
  before the prompt (tried twice, then a "Try again" screen). Nothing is collected without them.
- Wakes come only from region monitoring on the address (150 m), visit monitoring, significant-location-change
  monitoring and the two background tasks. Each wake takes a few location readings (at most 5, over at most
  20 seconds). Readings from a simulated location carry no position.
- Readings wait in an encrypted file (AES-GCM with a key in the Keychain, file protection "complete until first
  user authentication", excluded from backups), capped at 5,000 readings or 7 days, and are uploaded compressed.
- A heartbeat goes on every launch or relaunch, never on a timer.
- Collection ends by itself when the check ends, when Sense says stop, or when the person taps Stop. Every monitor
  is then removed; what is already queued is still uploaded (the upload task stays until the queue is empty), unless
  the check has ended on the server. When Sense moves the check to check-ins, check-in reminders stay.

## 4. App Store privacy answers

The SDK's `PrivacyInfo.xcprivacy` declares what it collects; your app's privacy label must include it too.

| Data type | Collected | Linked to the user | Tracking | Purpose |
| --- | --- | --- | --- | --- |
| Precise Location | Yes | Yes | No | App Functionality (identity and address verification, fraud prevention) |
| Coarse Location | Yes | Yes | No | App Functionality |
| Fitness (motion activity: still, walking, in a vehicle) | Yes, only if the person allows Motion | Yes | No | App Functionality |
| Physical Address | Yes | Yes | No | App Functionality |
| Photos or Videos (selfie, door photos) | Yes | Yes | No | App Functionality |

The address module reads no boot time. The manifest's system boot time entry
(`NSPrivacyAccessedAPICategorySystemBootTime`) is there for the SDK's device signals.

## 5. Review notes (template)

> This app verifies customers' home or business addresses for [regulated purpose, for example account opening]
> using the UseSense SDK. With the customer's consent, shown on our own screen before the system prompt, the app
> checks over a few nights whether the phone is at the address the customer gave. It uses region monitoring,
> visit monitoring and significant location changes only; it does not use continuous background location or the
> location background mode. Collection stops by itself when the check ends (at most about a week), and the
> customer can stop it at any time from "What's collected and how to stop". If the customer does not allow
> location all the time, they are offered short check-ins instead and the app works as before.
>
> To reach the screen: [steps in your app to start address verification]. A test account: [details].
> The Wi-Fi entitlement, if requested, is used only to hash the connected network's BSSID on the device for the
> same address check; the network name is never read.

## 6. Readiness

After App Review approves the build with these declarations, mark the bundle id `background_ready` in Sense
(Developers, SDK and attestation). Before that, the server answers every setup with the check-in route.
