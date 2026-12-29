# Sense iOS SDK

Native iOS SDK for human presence verification. Verify real humans, detect deepfakes, and prevent identity fraud with three independent verification pillars.

## Requirements

- iOS 15.0+
- Xcode 15.0+
- Swift 5.9+
- Device with front-facing camera (required)
- Device with motion sensors (recommended, improves DeepSense accuracy)

### Info.plist keys

| Key | When it is needed |
|---|---|
| `NSCameraUsageDescription` | Always. Face and document capture, the optional photo of the building on a location step, check-ins and door photos. |
| `NSLocationWhenInUseUsageDescription` | With the optional `UseSenseAddress` module: location steps and check-ins in a Flow. See below before you leave it out. |
| A URL type with your app's own scheme (for example `acmebank`) | With `UseSenseAddress`: to open address check prompts from a message. The same scheme you pass to `AddressCheck.configure(deepLinkScheme:)`. |
| `NSMotionUsageDescription` | With the optional `UseSenseAR` door scan: the barometer reading taken while the person walks to the door. Without it the scan still runs and sends no pressure. |

See [Location steps](#location-steps) for what the location key does and what
to write in it.

## Installation

CocoaPods Trunk became read-only on 2 December 2026, so new versions are no
longer published there. Use Swift Package Manager (recommended), CocoaPods from
this repository, or the prebuilt XCFrameworks. All three give you on-device
face mesh with no extra setup.

### Swift Package Manager (recommended)

In Xcode: **File > Add Package Dependencies**, enter:

```
https://github.com/qudusadeyemi/usesense-ios-sdk.git
```

Select "Up to Next Major Version" from `4.15.0`, then add the `UseSenseSDK`
product (and `UseSenseAddress` or `UseSenseAR` only if you use them).

Or in your `Package.swift`:

```swift
.package(url: "https://github.com/qudusadeyemi/usesense-ios-sdk.git", from: "4.15.0")
```

The package builds the SDK from source and links Google's MediaPipe (face
mesh) as a prebuilt binary target, patched so its bundled glog, protobuf,
absl, OpenCV and TensorFlow Lite can never clash with your app's. You add
nothing for face mesh.

### CocoaPods

Point CocoaPods at this repository's tag (the pods are no longer on Trunk):

```ruby
target 'YourApp' do
  use_frameworks!

  pod 'UseSenseSDK', :git => 'https://github.com/qudusadeyemi/usesense-ios-sdk.git', :tag => 'v4.15.0'
  pod 'UseSenseMediaPipe', :podspec => 'https://raw.githubusercontent.com/qudusadeyemi/usesense-ios-sdk/v4.15.0/UseSenseMediaPipe.podspec'
end
```

`UseSenseMediaPipe` is the face-mesh runtime (MediaPipe, Apache-2.0, LICENSE
bundled) with Google's broken xcframework `Info.plist` patched; `UseSenseSDK`
is a `static_framework`, so it carries it under a normal `use_frameworks!`.
Both lines must name the same version. Add `UseSenseAddress` or `UseSenseAR`
the same way as `UseSenseSDK` if you use them.

### Prebuilt XCFrameworks

Each [GitHub Release](https://github.com/qudusadeyemi/usesense-ios-sdk/releases/latest)
carries `UseSenseSDK.xcframework.zip` (MediaPipe linked in, every resource
included), `UseSenseAddress.xcframework.zip` and `UseSenseAR.xcframework.zip`,
with their sha256 in `checksums.txt`. Drag the ones you use into your target
and set them to **Embed & Sign**. `UseSenseAddress` needs `UseSenseSDK`;
`UseSenseAR` needs both.

### Flutter and React Native

`usesense_flutter` and `react-native-usesense` ship these XCFrameworks inside
their packages, pinned by version and sha256, so their iOS installs need
nothing from CocoaPods Trunk either.

### Face mesh

Face capture buffers a camera frame only when the on-device face mesh detects
a face in it. Every channel above links it. A build without it (a source build
with no MediaPipe) compiles, but `FaceMeshManager` reports `isReady=false` and
the liveness step fails with **"No frames captured."**

## Quick Start

```swift
import UseSenseSDK

// 1. Configure the SDK
let config = UseSenseConfig(
    apiKey: "pk_prod_your_key_here"  // pk_prod_ = production, sk_sandbox_ = sandbox
)
let useSense = UseSense(config: config)

// 2. Create a verification session
let session = useSense.createSession(type: .enrollment)

// 3. Present the verification UI (SwiftUI)
UseSenseView(
    session: session,
    onComplete: { result in
        switch result {
        case .success(let decision):
            print("Decision: \(decision.decision)")  // APPROVE, REJECT, MANUAL_REVIEW
            print("Session ID: \(decision.sessionId)")
            if let identityId = decision.identityId {
                print("Identity ID: \(identityId)")
            }
        case .failure(let error):
            print("Error: \(error.code.rawValue) - \(error.message)")
        }
    },
    onCancel: {
        print("User cancelled verification")
    }
)

// The definitive verdict arrives at your backend via webhook.
// The SDK result is for UI feedback only.
```

### Server-Side Init (Reference Image Matching / KYC)

For 1:1 photo matching or zero-credential-exposure deployments, use the token exchange flow:

```swift
// Your backend calls POST /v1/sessions/create-token with reference_image
// and passes the client_token to the app
let session = useSense.createSessionWithToken(
    clientToken: "cli_tok_a1b2c3d4e5f6g7h8",
    sessionType: .authentication
)

// Present UI exactly the same way
UseSenseView(session: session, onComplete: { result in ... })
```

### UIKit Integration

```swift
import UseSenseSDK

let config = UseSenseConfig(apiKey: "pk_prod_your_key_here")
let useSense = UseSense(config: config)
let session = useSense.createSession(type: .enrollment)

let viewController = UseSenseViewController(session: session) { result in
    // Handle the result. A cancellation arrives as
    // .failure with code .userCancelled.
}
present(viewController, animated: true)
```

Presented like this, the controller dismisses itself when the capture ends.

### Embed in your own screen

Add the controller as a child to show capture inside your own layout. As a
child it never dismisses anything: closing your screen stays your decision.

```swift
let capture = UseSenseViewController(session: session) { [weak self] result in
    // Handle the result, then remove the child when you are ready.
}
addChild(capture)
container.addSubview(capture.view)
capture.view.frame = container.bounds
capture.didMove(toParent: self)

// Leaving before the capture finishes? Removing the child stops the camera
// and reports .userCancelled once. You can also stop it explicitly:
capture.cancel()
```

In SwiftUI, `UseSenseView` themes itself from your code-set branding over
the dashboard branding ("code wins"), exactly like the controller. Call
`session.cancel()` if you remove it before the capture finishes.

## Silent device check (Your KYC)

Keep your own KYC provider SDK (MetaMap, Smile ID, Sumsub or any other). Next
to it, the SDK sends Sense the device's signals headless: **no UI, no camera,
no permission prompt**. Sense scores the device with the camera-free DeepSense
engine and attaches the result to your provider's result when it reaches your
Your KYC connection. The device is only told that the signals arrived; it never
sees a score.

1. **Your server** calls `POST /v1/device-checks` with your API key and gets
   `{ deviceCheckId, token, nonce, expiresAt }`. Send `"platform": "ios"`.
   Never ship your API key to the app; the `dct_` token works only for this
   check and expires after 15 minutes.
2. **The app** calls `start()` before the provider's SDK opens. It collects the
   same camera-free signals as a Device Trust step: App Attest over the check's
   nonce (the key is generated and attested on first use), jailbreak, debugger
   and simulator checks, hardware and session context, and the App Attest key
   id as the per-install identity.
3. Pass `deviceCheckId` into the provider's metadata and map it to the Sense
   field **Device check id** in your Your KYC connection.
4. Optionally call `finish()` after the provider closes. It sends the camera
   list (names only, read with `AVCaptureDevice.DiscoverySession`; no capture
   session and no permission needed).

```swift
import UseSenseSDK

// From your server: POST /v1/device-checks
let created = try await myBackend.startKyc()  // { deviceCheckId, token, nonce }

let check = UseSense.deviceCheck(config: DeviceCheckConfig(
    deviceCheckId: created.deviceCheckId,
    token: created.token,
    nonce: created.nonce
    // baseURL: defaults to https://api.usesense.ai
))

// 1. Before the provider's SDK opens. Headless: nothing is shown.
switch await check.start() {
case .received:
    break
case .failed(let error):
    // Never blocks your KYC: log it and carry on. error.code is e.g.
    // .tokenExpired (create a new check), .nonceMismatch, .outOfOrder,
    // .unavailable (a 503 was already retried once), .networkUnavailable.
    print("Device check start: \(error.code.rawValue) \(error.message)")
}

// 2. Run your provider as usual, passing deviceCheckId in its metadata.
try await kycProvider.start(metadata: ["device_check_id": created.deviceCheckId])

// 3. After it closes (optional): the camera inventory.
_ = await check.finish()
```

Completion-handler variants are available too: `check.start { result in ... }`
and `check.finish { result in ... }` (called on the main queue). Each phase is
sent at most once: after a `202`, calling it again returns
`.failed(.outOfOrder)` without a request. A failed phase can be called again
within the token's 15 minutes.

| Server answer | `DeviceCheckError.Code` |
|---|---|
| `202` | `.received(phase)` (not an error) |
| `401 invalid_token` / `token_expired` | `.tokenInvalid` / `.tokenExpired` |
| `400 nonce_mismatch` | `.nonceMismatch` |
| `400 invalid_phase` / `invalid_input`, `413` | `.invalidInput` |
| `404 not_found` | `.notFound` |
| `409 already_started` / `not_started` / `already_finished` | `.outOfOrder` |
| `503` (retried once after 1 s), other `5xx` | `.unavailable` |
| No connection / request timeout (default 20 s) | `.networkUnavailable` / `.timeout` |

## Run a Flow

Flows are the main integration path: you build the steps (consent, forms, documents, face capture, registry checks, review) in the dashboard, and the SDK runs them. No API key ships in the app.

**1. Your server starts the run** with its secret key and returns `flowRun.id` and `sdkToken` to the app:

```bash
curl -X POST https://api.usesense.ai/v1/flow-runs \
  -H "x-api-key: sk_..." -H "Content-Type: application/json" \
  -d '{"flowId":"YOUR_FLOW_ID","subject":{"externalRef":"user_123"},"mint_sdk_token":true}'
# 201 { "flowRun": { "id": "...", "state": "pending", ... }, "stepRuns": [], "sdkToken": "...", "expiresAt": "..." }
```

The token is bound to that run and expires after 30 minutes (`sdk_token_ttl_seconds`, 60 s to 24 h).

**2. The app runs it:**

```swift
import UseSenseSDK

UseSenseFlows.run(
    flowRunId: flowRunId,
    sdkToken: sdkToken,
    from: self
) { (result: Result<FlowRunResult, FlowError>) in
    switch result {
    case .success(let run):
        // run.flowRunId, run.state, run.outcome (.approve, .reject, .manualReview or nil)
        if run.state == .awaitingReview { showUnderReview() } else { showDone() }
    case .failure(let error):
        print("Flow error \(error.code.rawValue): \(error.message)")
    }
}
```

`run` presents a full-screen modal and calls the completion once. Optional parameters: `apiBaseURL`, `appearance` and `copy` (see [White-labeling](#white-labeling-appearance--copy)).

**3. The result.** `FlowRunResult.state` is one of:

| `state` | Meaning |
|---------|---------|
| `.completed` | The run finished; `outcome` holds the Flow's outcome. Delivered when the person taps Continue on the result screen. |
| `.awaitingReview` | Held for a human reviewer. The person sees the "Under review" screen. The final decision arrives later by webhook (`flow_run.completed`). |
| `.cancelled` | The person left the run. |
| `.errored` | A step failed and the Flow ended in error. |
| `.abandoned` | The run timed out without the person finishing. |

The client result is for your UI only. Decide on your server, from the `flow_run.completed` webhook or `GET /v1/flow-runs/:id` with your API key.

**4. Errors.** `.failure` carries a `FlowError` with `code`, `message`, `serverCode` (when the server sent one) and `isRetryable`:

| `code` | What to do |
|--------|------------|
| `.tokenExpired`, `.tokenInvalid` | Start a new run on your server and call `run` again. |
| `.networkUnavailable` | Let the person retry when they are back online. |
| `.permissionDenied` | Camera access was refused; explain how to allow it. |
| `.providerUnavailable` | A verification provider is down; retry later. |
| `.captureTimeout`, `.uploadTimeout`, `.runTimeout` | The capture, its upload, or the run did not finish in time; retry. |
| `.unsupportedAction` | The Flow uses a step this SDK version cannot show; upgrade the SDK. |
| `.cancelled`, `.invalidInput`, `.unknown` | `.invalidInput` is shown inline by the runner; treat the rest as a failed attempt. |

### Human at Address (optional `UseSenseAddress`)

The address steps below (location, address, check-in, door photos, agent
visits and the background check over a few nights) ship as a separate
product, `UseSenseAddress`, so an app that does not verify addresses never
adds or links them (CoreLocation, MapKit, BackgroundTasks,
UserNotifications). Without it the SDK announces none of these steps, and the
server sends its fallback instead: a plain form for an address, so a typed
address still works.

- Swift Package Manager: add the `UseSenseAddress` product from this package
  as well as `UseSenseSDK`.
- XCFramework: add `UseSenseAddress.xcframework` from the same GitHub release
  as `UseSenseSDK.xcframework`, embedded next to it.
- CocoaPods: like `UseSenseAR`, `UseSenseAddress` is not on CocoaPods Trunk.
  Take its podspec from this repository at the release tag, or from a local
  checkout:

  ```ruby
  pod 'UseSenseAddress', :git => 'https://github.com/qudusadeyemi/usesense-ios-sdk.git', :tag => 'v4.15.0'
  # or
  pod 'UseSenseAddress', :path => '../usesense-ios-sdk'
  ```

Register it once at launch, before the first Flow run:

```swift
import UseSenseAddress

AddressCheck.register()
```

`AddressCheck.configure(...)` (the background check, below) registers it
too. The module carries its own privacy manifest (precise and coarse
location, fitness, photos and the physical address).

### Location steps

With `UseSenseAddress` registered, a Flow can ask where the person is right now (a location step). The SDK then
shows a short form, takes one location burst while the person fills it in, and
sends the best position it got with its real accuracy.

**What your app must add.** One Info.plist key:

```xml
<key>NSLocationWhenInUseUsageDescription</key>
<string>Confirms you are at the address you gave, so we can verify it.</string>
```

Write it for the person reading it, and name address verification. Nothing
else is needed: no background mode, no `NSLocationAlwaysAndWhenInUseUsageDescription`,
no `NSLocationTemporaryUsageDescriptionDictionary`, no extra dependency.

- **The key switches the feature on.** The SDK tells the server it can take a
  location (capability `location_v1`) only when the key is present. Without it
  the server does not send a location step to this app, and the SDK never asks
  iOS for location.
- **App Store review.** `UseSenseAddress` links CoreLocation. A build that
  references location APIs without the key may be flagged by App Store
  Connect (ITMS-90683), whether or not your Flows use a location step. Adding
  the key avoids that. The core `UseSenseSDK` does not link CoreLocation.
- **When in use only.** The SDK calls `requestWhenInUseAuthorization` and
  nothing else. It never asks for Always or background location, and it does
  not ask for temporary full accuracy.
- **The prompt appears on the location step**, the first time only. If you
  want your own explanation screen first, request when-in-use permission
  yourself before you start the Flow; the SDK does not prompt again.

**A location step never fails the Flow.** Whatever happens, the form is
submitted and the run moves on:

| Situation | What the SDK does |
|---|---|
| Permission granted | Samples for the time the server allows (20 seconds by default, held to 1 to 60), stops early once the accuracy the step asked for is reached, and sends the most accurate reading. |
| The permission prompt is not answered | Says it is waiting. The form can still be submitted, without a position. |
| Approximate location only | Sends the approximate position with its real (wide) accuracy. |
| Denied, or restricted by parental controls or a device policy | Does not ask again. Sends the typed details only. |
| Location Services off, no reading in time, or only unusable readings | Sends the typed details only. |
| iOS reports a simulated location | Does not send the position. Sends the typed details only and tells the person the location could not be confirmed. |

A position is always sent as not attested. Readings older than 15 seconds are
ignored, so a stale cached position is not sent as "here now" (20 minutes
under an approximate grant, where iOS refreshes the position only a few times
an hour).

**Photo of the building.** A step can ask for a photo of the building front.
The form then shows a photo button, and the first Continue without a photo
asks for it once. A second Continue goes on without it. The photo is taken
with the rear camera (or picked from the library when there is no camera), so
`NSCameraUsageDescription` applies.

**Privacy.** `UseSenseAddress`'s `PrivacyInfo.xcprivacy` declares precise and
coarse location and photos, linked to the user, not used for tracking, for app
functionality.

### Address, check-in and door photo steps

Three more Flow steps for confirming an address, from `UseSenseAddress`. Each
is announced to the server only when the module is registered and the step can
work in your app, so a Flow never sends this app a
step it cannot show; the server sends its fallback instead.

| Step | Capability | Announced when | What the person does |
|---|---|---|---|
| Address | `address_capture_v1` | Always | Picks the country, the kind of place, then each region from a list (for Nigeria, State then LGA), and types the address. Gentle hints under a field point out text that looks wrong; they never block. A shop adds its opening hours. "Are you at this address now?" (default no) hands over to a location step when the answer is yes. Map search is not available yet. |
| Check-in | `check_in_v1` | `NSLocationWhenInUseUsageDescription`, `NSCameraUsageDescription` and a front camera | Our explanation, a short location reading, then the usual selfie. The server decides the result. |
| Door photo | `door_photo_v1` | `NSCameraUsageDescription` and a rear camera | One to three photos of the building front, taken with the in-app camera (no gallery), with framing guidance and the location accuracy on screen. Photos are sent at 960 px with no EXIF; nothing is written to disk. |

Before any system prompt these steps can raise, the SDK shows its own
explanation screen and records the person's consent for that purpose.

### Door scan (optional `UseSenseAR`)

Phones with ARKit world tracking can scan the way from the street or gate to
the door instead of taking frontage photos. The scan ships as a separate
product so the core SDK does not grow and never links ARKit:

- Swift Package Manager (recommended): add the `UseSenseAR` product from this
  package as well as `UseSenseSDK` and `UseSenseAddress`.
- XCFramework: add `UseSenseAR.xcframework` from the same GitHub release as
  `UseSenseSDK.xcframework` and `UseSenseAddress.xcframework`, embedded next
  to them.
- CocoaPods: `UseSenseAR` is not on CocoaPods Trunk (Trunk is read-only from
  2 December 2026). Take its podspec from this repository at the release tag,
  or from a local checkout:

  ```ruby
  pod 'UseSenseAR', :git => 'https://github.com/qudusadeyemi/usesense-ios-sdk.git', :tag => 'v4.15.0'
  # or
  pod 'UseSenseAR', :path => '../usesense-ios-sdk'
  ```

  It depends on `UseSenseSDK` and `UseSenseAddress` of the same version;
  declare them from the same `:git`/`:tag` (or `:path`) if that version is not
  on Trunk.

Register it once at launch, next to `AddressCheck.configure` (it registers
the address steps too):

```swift
import UseSenseAddress
import UseSenseAR

AddressCheck.configure(launchOptions: launchOptions, deepLinkScheme: "acmebank")
UseSenseAR.register()
```

Without `register()`, or on a phone without world tracking, the SDK reports
`photo` and takes frontage photos exactly as before. With it, the SDK
announces `door_scan_v1` and offers the scan when the server sends a `scan`
block with retries left; any failure, a refusal, or the person's choice falls
back to photos. The scan uses `NSCameraUsageDescription`,
`NSLocationWhenInUseUsageDescription` (GPS while walking) and, if present,
`NSMotionUsageDescription` (pressure). It runs only in the foreground and stops
if the app is left. Three photos taken on the way (960 px, quality 80, no
EXIF) and the path are sent; no video leaves the phone. `UseSenseAR` carries
its own privacy manifest and reads no required-reason API.

Out of a run, the progress screen (`AddressCheck.open(from:)`) offers
"Show us your door" when the door capture is the next action: the scan when
`UseSenseAR` is registered and the server offers it, and frontage photos
(one to three from the in-app camera) otherwise, or when the scan is
declined or fails. Photos need no extra module.

### Address module (first cut)

`AddressCheck` (in `UseSenseAddress`) keeps the address check's token in the Keychain, shows the
progress screen, schedules reminders on the device, and opens prompts. It does
not collect location in the background in this release.

```swift
// application(_:didFinishLaunchingWithOptions:)
AddressCheck.configure(deepLinkScheme: "acmebank")   // your app's own scheme

// When a URL opens your app:
if AddressCheck.handle(url: url) { AddressCheck.open(from: rootViewController) }

// UNUserNotificationCenterDelegate, userNotificationCenter(_:didReceive:withCompletionHandler:):
if AddressCheck.handle(notificationResponse: response) { AddressCheck.open(from: rootViewController) }

AddressCheck.status()   // window id, claim id and expiry, from the Keychain
AddressCheck.stop()     // the person stops the check; reminders are cancelled

// When the person signs out of your app:
AddressCheck.clear()    // every token, the install's link binding, the SDK's reminders
```

- Call `clear()` on sign-out, so the next person on this phone cannot open
  the last one's address check. It only forgets what this device holds; call
  `stop()` first if the check itself should end.
- Each address check (window) keeps its own token. A link for a different
  check than the one on screen is kept beside it, and the progress screen
  asks before switching, naming both checks by area, region and the
  business that asked when the server says them.

- Your app's own scheme, not a shared one. Choose a scheme for your app (3 to
  64 characters, lowercase, starting with a letter; not `http`, `https`, a
  scheme the platforms reserve, or anything starting `usesense`). Set it as
  your organisation's deep link scheme in the Sense dashboard, register it
  in your Info.plist under `CFBundleURLTypes` > `CFBundleURLSchemes`, and
  pass the same value to `configure(deepLinkScheme:)`. Prompt links then
  arrive as `acmebank://prompt?...`, and `handle(url:)` accepts only those.
  There is no `usesense-address` scheme any more: a scheme every app shared
  let another app on the phone take your users' links.
- A link may carry a one-time code; the SDK swaps it for a token (sending the
  scheme the link came on, which the code is bound to) and never puts the
  token in a URL or a log.
- When a check-in is open, the progress screen offers it: our explanation, a
  short location reading and a selfie, then the server's answer.
- Every check-in, in a Flow or from the progress screen, carries an App Attest
  assertion over that check-in's location reading and selfie, so Sense can
  tell it came from your app on a real device. The SDK makes and registers
  its own App Attest key once; nothing for you to call. Give your app the App
  Attest capability (production environment for App Store and TestFlight
  builds). Where App Attest is not available (the simulator, older devices)
  the check-in is still sent, without it, and a person reviews it.
- Reminders are asked for on the progress screen, after our own explanation.
  The SDK schedules at most two a day and nothing between 9 pm and 7 am, and
  only ever replaces or cancels its own pending notifications.
- Set your app's `UNUserNotificationCenter` delegate as usual and pass the
  response to `handle(notificationResponse:)`; it returns false for anything
  that is not the SDK's.

**Privacy.** The manifest also declares the physical address the address step
collects (linked, not tracking, app functionality).
If your Flows use a location step, add location to your app's App Store
privacy answers.

**Wording.** The location screen reads `FlowCopy.location` (`title`,
`subtitle`, `frontageLabel`, `frontageHint`, `frontageDone`,
`frontageFailed`), the same keys as the web SDK.

## White-labeling (Appearance & Copy)

The verification flow UI is fully customizable through two optional inputs you pass
on a flow run: `appearance` (`FlowAppearance`) and `copy` (`FlowCopy`). Values are
merged **SDK-init > dashboard (org settings) > built-in default**. Every field is
optional; anything you omit keeps the Sense default.

You can set this two ways: in code (below), or no-code via the dashboard's
**Flows > Appearance** tab (saved on your org, delivered to every SDK and the hosted
pages, no redeploy).

Customizable surfaces: colors (plus dark-mode overrides), typography, shape and
button style, logo, background, icons/illustrations, the loader, and every
subject-facing string plus privacy copy.

```swift
let appearance = FlowAppearance(
    colors: .init(primary: "#E4002B"),
    shape: .init(buttonStyle: .outline)
)
let copy = FlowCopy(
    result: .init(successTitle: "You're verified")
)

UseSenseFlows.run(
    flowRunId: flowRunId,
    sdkToken: sdkToken,
    appearance: appearance,
    copy: copy,
    from: self,
    completion: { result in /* handle result */ }
)
```

Full reference: [`docs/WHITE_LABEL.md` in the web SDK](https://github.com/qudusadeyemi/usesense-web-sdk/blob/main/docs/WHITE_LABEL.md).

## Configuration

### UseSenseConfig

| Parameter | Type | Default | Description |
|-----------|------|---------|-------------|
| `apiKey` | `String` | Required | Your API key from the [Sense dashboard](https://watchtower.usesense.ai). `sk_prod_*`/`pk_prod_*` = production, `sk_sandbox_*`/`pk_sandbox_*` = sandbox. |
| `apiEndpoint` | `String` | `api.usesense.ai/v1` | API endpoint URL. Override only for on-premise deployments. |
| `environment` | `Environment?` | Auto-detected | `.sandbox`, `.production`, or `.auto`. Auto-detection uses the API key prefix. |
| `branding` | `BrandingConfig?` | `nil` | Customize the verification UI appearance. |
| `options` | `SDKOptions?` | `nil` | Advanced capture and behavior options. |

### BrandingConfig

| Parameter | Type | Default | Description |
|-----------|------|---------|-------------|
| `logoUrl` | `String?` | `nil` | URL to your organization's logo, displayed in the verification UI. |
| `primaryColor` | `String` | `"#4F7CFF"` | Primary accent color (hex). Used for buttons and highlights. |
| `buttonRadius` | `CGFloat` | `10` | Corner radius for buttons in the verification UI. |
| `fontFamily` | `String?` | `nil` | Custom font family name. Falls back to system font. |

### SDKOptions

| Parameter | Type | Default | Description |
|-----------|------|---------|-------------|
| `audioEnabled` | `AudioMode` | `.riskBased` | `.never`, `.riskBased`, or `.always`. Controls audio capture for voice deepfake detection. |
| `stepUpPolicy` | `StepUpPolicy` | `.riskBased` | `.never`, `.riskBased`, or `.always`. Controls challenge difficulty escalation. |
| `captureDurationMs` | `Int` | `8000` | Duration of the capture phase in milliseconds. Server may override. |
| `targetFps` | `Int` | `3` | Target frame capture rate (2-5). Server provides optimal value. |
| `maxFrames` | `Int` | `30` | Maximum number of frames to capture per session. Hard cap. |
| `maxUploadSizeMb` | `Int` | `10` | Maximum upload payload size in megabytes. |

## Session Types

### Enrollment

First-time face registration. The system captures the user's face, performs a 1:N duplicate scan across all enrolled identities in your organization, and creates an identity record if approved.

```swift
let config = UseSenseConfig(apiKey: "pk_prod_your_key_here")
let useSense = UseSense(config: config)

let session = useSense.createSession(type: .enrollment)

// Or use the VerificationRequest pattern:
let session = useSense.startVerification(
    request: VerificationRequest(
        sessionType: .enrollment,
        externalUserId: "user_123"  // Your internal user identifier
    )
)
```

### Authentication

Returning user claims an existing identity. The system performs 1:1 face verification against the enrolled template, plus a 1:N cross-identity scan to detect identity swapping. The `identityId` must reference a previously enrolled identity.

```swift
let session = useSense.createSession(
    type: .authentication,
    identityId: "idn_abc123"  // From a previous enrollment
)

// Or use the VerificationRequest pattern:
let session = useSense.startVerification(
    request: VerificationRequest(
        sessionType: .authentication,
        identityId: "idn_abc123"
    )
)
```

### Liveness only

Checks that a real person is in front of the camera, and nothing else. No identity is created, no face is enrolled and no 1:N duplicate search runs, so the same person can pass any number of times. A liveness session costs 1 credit. Do not pass an `identityId`: the session fails with `INVALID_CONFIG` (the server rejects it with a 400).

```swift
let session = useSense.createSession(type: .liveness)

// Or use the VerificationRequest pattern:
let session = useSense.startVerification(
    request: VerificationRequest(
        sessionType: .liveness,
        externalUserId: "user_123"  // Optional, for your own records
    )
)
```

## Handling Results

The SDK returns a `RedactedDecisionObject`. Scores are intentionally withheld from the client for security -- detailed pillar scores are delivered to your backend via webhook.

### RedactedDecisionObject

| Field | Type | Description |
|-------|------|-------------|
| `sessionId` | `String` | Unique session identifier. |
| `sessionType` | `String?` | `"enrollment"` or `"authentication"`. |
| `identityId` | `String?` | Identity ID. Present on successful enrollment or authentication. |
| `decision` | `String` | `"APPROVE"`, `"REJECT"`, or `"MANUAL_REVIEW"`. |
| `timestamp` | `String` | ISO 8601 timestamp of the decision. |
| `isApproved` | `Bool` | Convenience: `true` if decision is `APPROVE`. |
| `isRejected` | `Bool` | Convenience: `true` if decision is `REJECT`. |
| `isPendingReview` | `Bool` | Convenience: `true` if decision is `MANUAL_REVIEW`. |

### Handling Each Decision Type

```swift
UseSenseView(
    session: session,
    onComplete: { result in
        switch result {
        case .success(let decision):
            if decision.isApproved {
                // Proceed with onboarding/login
                // The webhook will confirm this on your backend
                navigateToSuccess(identityId: decision.identityId)
            } else if decision.isRejected {
                // Show rejection screen, optionally allow retry
                showRejectionScreen(sessionId: decision.sessionId)
            } else if decision.isPendingReview {
                // Show "verification in progress" screen
                // Wait for backend webhook to determine final outcome
                showPendingReviewScreen()
            }
        case .failure(let error):
            handleError(error)
        }
    },
    onCancel: {
        // User dismissed the verification UI
        handleCancellation()
    }
)
```

## Event Listening

Subscribe to real-time session lifecycle events:

```swift
let useSense = UseSense(config: config)

// Global listener (receives events from all sessions)
let removeListener = useSense.onEvent { event in
    switch event.type {
    case .sessionCreated:
        // Session created, camera UI about to appear
        let sessionId = event.data?["session_id"]
        print("Session created: \(sessionId ?? "")")

    case .permissionsRequested:
        print("Requesting camera/microphone permissions")

    case .permissionsGranted:
        print("Permissions granted")

    case .permissionsDenied:
        let type = event.data?["type"]  // "camera" or "microphone"
        print("Permission denied: \(type ?? "")")

    case .captureStarted:
        print("Frame capture started")

    case .frameCaptured:
        let count = event.data?["count"]
        print("Frame captured: \(count ?? "")")

    case .challengeStarted:
        let type = event.data?["type"]  // "follow_dot", "head_turn", "speak_phrase"
        print("Challenge presented: \(type ?? "")")

    case .challengeCompleted:
        print("Challenge completed, uploading signals")

    case .uploadStarted:
        print("Uploading signals to server")

    case .uploadCompleted:
        print("Upload complete")

    case .completeStarted:
        print("Server-side analysis in progress")

    case .decisionReceived:
        let decision = event.data?["decision"]
        print("Decision received: \(decision ?? "")")

    case .imageQualityCheck:
        let score = event.data?["score"]
        let acceptable = event.data?["acceptable"]
        print("Quality: \(score ?? "") acceptable: \(acceptable ?? "")")

    case .error:
        let code = event.data?["code"]
        let message = event.data?["message"]
        print("Error: \(code ?? "") - \(message ?? "")")

    default:
        break
    }
}

// Per-session listener
let session = useSense.createSession(type: .enrollment)
let removeSessionListener = session.addEventListener { event in
    // Same event types as above
}

// Remove listeners when done
removeListener()
removeSessionListener()

// Or clear all global listeners
useSense.reset()
```

## Error Handling

### Error Codes

| Code | Description | Recovery |
|------|-------------|----------|
| `CAMERA_UNAVAILABLE` | No suitable front-facing camera found | Inform user they need a device with a front camera. |
| `CAMERA_PERMISSION_DENIED` | Camera access not granted by user | Prompt user to enable in Settings. Show deep link to app settings. |
| `MIC_PERMISSION_DENIED` | Microphone access not granted (audio enabled) | Prompt user to enable in Settings or disable audio. |
| `NETWORK_ERROR` | Sense API is unreachable | Check device connectivity. Retry with exponential backoff. |
| `NETWORK_TIMEOUT` | Request timed out | Retry the session. Check if device is on a restricted network. |
| `SESSION_EXPIRED` | 15-minute server-side session expiry reached | Start a new session. This is a hard server limit. |
| `UNAUTHORIZED` | API key rejected by server | Verify the key in your Sense dashboard. Check environment (sandbox vs production). |
| `INVALID_TOKEN` | Session token is invalid | Start a new session. |
| `SESSION_NOT_FOUND` | Session does not exist on the server | Start a new session. |
| `IDENTITY_NOT_FOUND` | `identityId` does not exist (authentication session) | Verify the identity was previously enrolled successfully. |
| `INVALID_REQUEST` | Invalid request parameters | Check request parameters. |
| `INVALID_CONFIG` | Missing or invalid configuration | Check `apiKey` and required fields. |
| `QUOTA_EXCEEDED` | Rate limit or credit balance exhausted | Check rate limits. Purchase credits in the Sense dashboard. |
| `USER_CANCELLED` | Session cancelled by user | Handle gracefully -- show previous screen. |
| `CAPTURE_FAILED` | Frame capture pipeline error | Retry the session. Check camera hardware. |
| `ENCODING_FAILED` | JPEG frame encoding failed | Retry the session. |
| `UPLOAD_FAILED` | Signal upload failed after retries | Check network connectivity. Retry the session. |
| `FACE_NOT_DETECTED` | No face detected in captured frames | Ask user to position face in frame and retry. |
| `LOW_LIGHT` | Lighting conditions too poor | Ask user to move to a brighter area. |
| `TIMEOUT` | Session exceeded configured timeout | Retry with a new session. |
| `SERVER_ERROR` | Sense API returned a 5xx error | Retry after a short delay. Contact support if persistent. |
| `SERVICE_UNAVAILABLE` | Sense service is temporarily unavailable | Retry after a short delay. |
| `TOKEN_EXPIRED` | Server-init client token expired (10-min TTL) | Request a new `client_token` from your backend. |
| `TOKEN_ALREADY_USED` | Server-init client token already exchanged | Request a new `client_token`. Tokens are single-use. |
| `INSUFFICIENT_CREDITS` | Organization out of verification credits | Purchase credits in the Sense dashboard. |
| `NONCE_MISMATCH` | Session nonce doesn't match server | Start a new session. Do not reuse nonces. |
| `UNKNOWN_ERROR` | Unexpected error | Retry the session. Contact support with the session ID. |

### Error Handling Example

```swift
UseSenseView(
    session: session,
    onComplete: { result in
        switch result {
        case .success(let decision):
            handleDecision(decision)
        case .failure(let error):
            switch error.code {
            case .cameraPermissionDenied:
                showSettingsAlert(
                    title: "Camera Access Required",
                    message: error.message
                )
            case .networkError, .networkTimeout, .uploadFailed:
                if error.isRetryable {
                    showRetryAlert(message: error.message)
                }
            case .sessionExpired:
                showAlert(
                    title: "Session Expired",
                    message: "Please start a new verification."
                )
            case .unauthorized, .invalidToken:
                showAlert(
                    title: "Authentication Error",
                    message: "Please check your API key configuration."
                )
            case .identityNotFound:
                showAlert(
                    title: "Identity Not Found",
                    message: "The identity ID provided does not exist."
                )
            case .userCancelled:
                // User intentionally cancelled -- no alert needed
                break
            default:
                showAlert(
                    title: "Verification Failed",
                    message: error.message
                )
            }
        }
    },
    onCancel: {
        // User dismissed the UI
    }
)
```

## Permissions

### Required Info.plist Entries

```xml
<key>NSCameraUsageDescription</key>
<string>Sense needs camera access to verify your identity.</string>

<key>NSMicrophoneUsageDescription</key>
<string>Sense needs microphone access for voice verification.</string>

<key>NSMotionUsageDescription</key>
<string>Sense uses motion data to improve verification accuracy.</string>

<key>NSLocationWhenInUseUsageDescription</key>
<string>Confirms you are at the address you gave, so we can verify it.</string>
```

**Notes:**
- `NSCameraUsageDescription` is always required.
- `NSLocationWhenInUseUsageDescription` is needed for Flows with a location step. See [Location steps](#location-steps).
- `NSMicrophoneUsageDescription` is only required if `audioEnabled` is set to `.always` or `.riskBased` (default). If you set `audioEnabled: .never`, you can omit it.
- `NSMotionUsageDescription` is optional but recommended. Motion data improves DeepSense channel integrity scoring. The SDK functions without it.

The SDK requests permissions at runtime when the session starts. If you want to control the permission UX (e.g., show a pre-permission screen), request camera permission yourself before calling `createSession()`. If already granted, the SDK will not re-prompt.

## Server-Side Webhook Verification

**This is the most important section for secure integration.**

1. **NEVER** trust the SDK result for access-control decisions. The SDK runs on the user's device and can be tampered with.
2. The definitive verdict arrives via HMAC-SHA256 signed webhook to your backend.
3. Always verify the webhook signature before acting on it.

### Webhook Payload

```json
{
  "event": "session.completed",
  "session_id": "ses_abc123",
  "organization_id": "org_xyz",
  "timestamp": "2026-03-12T10:30:00Z",
  "data": {
    "decision": "approved",
    "channel_trust_score": 95,
    "liveness_score": 92,
    "matchsense_risk_score": 8,
    "presence_confidence": 94,
    "session_type": "enrollment",
    "identity_id": "idn_def456",
    "reasons": [],
    "rule_triggered": null,
    "session_signature": "sig_..."
  }
}
```

### Signature Verification (Node.js / Express)

```javascript
const crypto = require('crypto');

app.post('/webhooks/usesense', (req, res) => {
  const signature = req.headers['x-usesense-signature'];
  const timestamp = req.headers['x-usesense-timestamp'];
  const body = req.rawBody; // raw request body as string

  const expected = crypto
    .createHmac('sha256', process.env.USESENSE_WEBHOOK_SECRET)
    .update(timestamp + '.' + body)
    .digest('hex');

  if (!crypto.timingSafeEqual(Buffer.from(signature), Buffer.from(expected))) {
    return res.status(401).send('Invalid signature');
  }

  const event = JSON.parse(body);
  // Act on event.data.decision
  res.status(200).send('OK');
});
```

### Signature Verification (Python / Flask)

```python
import hmac
import hashlib
from flask import Flask, request, abort

app = Flask(__name__)

@app.route('/webhooks/usesense', methods=['POST'])
def usesense_webhook():
    signature = request.headers.get('X-UseSense-Signature')
    timestamp = request.headers.get('X-UseSense-Timestamp')
    body = request.get_data(as_text=True)

    expected = hmac.new(
        key=os.environ['USESENSE_WEBHOOK_SECRET'].encode(),
        msg=f'{timestamp}.{body}'.encode(),
        digestmod=hashlib.sha256
    ).hexdigest()

    if not hmac.compare_digest(signature, expected):
        abort(401)

    event = request.get_json()
    # Act on event['data']['decision']
    return 'OK', 200
```

### Signature Verification (Go)

```go
package main

import (
    "crypto/hmac"
    "crypto/sha256"
    "encoding/hex"
    "io"
    "net/http"
    "os"
)

func webhookHandler(w http.ResponseWriter, r *http.Request) {
    signature := r.Header.Get("X-UseSense-Signature")
    timestamp := r.Header.Get("X-UseSense-Timestamp")

    body, err := io.ReadAll(r.Body)
    if err != nil {
        http.Error(w, "Bad request", http.StatusBadRequest)
        return
    }

    mac := hmac.New(sha256.New, []byte(os.Getenv("USESENSE_WEBHOOK_SECRET")))
    mac.Write([]byte(timestamp + "." + string(body)))
    expected := hex.EncodeToString(mac.Sum(nil))

    if !hmac.Equal([]byte(signature), []byte(expected)) {
        http.Error(w, "Invalid signature", http.StatusUnauthorized)
        return
    }

    // Parse body and act on decision
    w.WriteHeader(http.StatusOK)
    w.Write([]byte("OK"))
}
```

## Sandbox vs Production

- **Sandbox is free and unlimited.** Use it for all development and testing.
- Sandbox and production use **separate API keys**. Generate both in the [Sense dashboard](https://watchtower.usesense.ai).
- Sandbox keys: `sk_sandbox_*` (secret) or `pk_sandbox_*` (publishable). Production keys: `sk_prod_*` (secret) or `pk_prod_*` (publishable).
- **Secret keys (`sk_*`)** are for server-to-server calls only. **Never embed them in client apps.**
- **Publishable keys (`pk_*`)** can be embedded in client apps for quick prototyping.
- Sandbox sessions are never billed. Production sessions consume one credit each.
- All features work identically in both environments.
- The environment is **auto-detected** from your API key prefix. You can also set it explicitly via the `environment` parameter in `UseSenseConfig`.
- Sandbox uses a shared face collection, so deduplication scores may be higher than expected during testing. This is normal.

## Troubleshooting

**SDK initialization fails silently**
Check your API key, check network connectivity, and ensure the `UseSense` instance is retained (not deallocated immediately after creation).

**Camera preview is black**
`NSCameraUsageDescription` is missing from `Info.plist`, camera is in use by another app, or the privacy permission was not granted. Check `AVCaptureDevice.authorizationStatus(for: .video)`.

**Session always times out**
Check network connectivity, increase the `captureDurationMs` value in `SDKOptions`, and check if the device is on a restricted network that blocks the Sense API.

**Deduplication always returns high risk on sandbox**
Sandbox uses a shared face collection across all sandbox integrators. This is expected behavior. Production uses isolated collections per organization.

**Build fails with duplicate symbols**
Check for conflicting pods that bundle the same dependencies. Use `pod deintegrate` and `pod install` to clean up.

**App crashes on launch with "no such module UseSenseSDK"**
Ensure `pod install` completed successfully, open `.xcworkspace` (not `.xcodeproj`), and clean the build folder (`Cmd+Shift+K`).

**Submission to App Store rejected for missing privacy manifest**
Ensure the SDK's `PrivacyInfo.xcprivacy` is included in your build. If using CocoaPods, update to the latest pod version. If using SPM, ensure you're on the latest tag.

## API Reference

Guides and the API reference are at [docs.usesense.ai](https://docs.usesense.ai) ([API reference](https://docs.usesense.ai/api)).

## Changelog

See [CHANGELOG.md](CHANGELOG.md) for release history.

## License

Proprietary. See [LICENSE](LICENSE) file.

## Support

- **Documentation**: [https://docs.usesense.ai](https://docs.usesense.ai)
- **Dashboard**: [https://watchtower.usesense.ai](https://watchtower.usesense.ai)
- **Email**: [support@usesense.ai](mailto:support@usesense.ai)
