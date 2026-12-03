import Foundation
#if canImport(CoreMotion)
import CoreMotion
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Camera-free Device Trust.
///
/// The Flows runner declares `device_signals_v1` on every load and advance, so
/// a Device Trust step arrives as a `device` capture: the runner collects the
/// same channel integrity it sends with a face capture, minus anything that
/// needs the camera or microphone, and posts it with the step's nonce. Without
/// the capability the server settles the step from the network alone, which is
/// what older SDKs get. Server contract: docs/sdk/device-trust-protocol.md in
/// usesense-watchtower.
/// The phone, sent with the capabilities (`client.device` in run bodies,
/// `X-UseSense-Device` on the window's progress GET) so the server can apply
/// its per-model door scan switch (Phase 2b contract, DR-7).
enum ClientDevice {
    /// The utsname machine identifier, for example `iPhone15,2`.
    static let model: String = {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }()

    static var json: [String: String] { ["manufacturer": "Apple", "model": model] }
    static var header: String { header(model: model) }

    /// `X-UseSense-Device`: `Apple/<model>`, printable ASCII only, trimmed.
    static func header(model: String) -> String {
        let printable = String(String.UnicodeScalarView(model.unicodeScalars.filter { (0x20...0x7E).contains($0.value) }))
        return "Apple/" + printable.trimmingCharacters(in: .whitespaces)
    }
}

/// Everything the Flows runner declares to the SDK Runner endpoints, in
/// `?caps=` and in `client.capabilities`. The server decides what to send from
/// these strings, never from a version table.
enum FlowRunnerCapability {
    /// The frozen `location` capture kind (location-capture-contract.md in
    /// usesense-watchtower).
    static let locationV1 = "location_v1"
    /// The `address` capture kind (HaA spec 8.2, 7.1).
    static let addressCaptureV1 = "address_capture_v1"
    /// The `check_in` capture kind (8.9).
    static let checkInV1 = "check_in_v1"
    /// The `door` capture kind, photo route (9.6).
    static let doorPhotoV1 = "door_photo_v1"
    /// The door scan (Phase 2b): only with UseSenseAR registered on a phone
    /// that can scan.
    static let doorScanV1 = "door_scan_v1"
    /// The agent visit screens (Phase 3, AV-21). The same string the
    /// observation setup announces for visit monitoring, so it goes once.
    static let visitV1 = ObservationCapability.visit

    /// The Info.plist key iOS needs before it will show the when-in-use
    /// location prompt.
    static let locationPurposeStringKey = "NSLocationWhenInUseUsageDescription"
    /// The Info.plist key iOS needs before it will open the camera. Without
    /// it the app is terminated the moment the camera is asked for.
    static let cameraPurposeStringKey = "NSCameraUsageDescription"

    /// What this install can do, read once from the host app and the device.
    struct Host: Equatable {
        var hasLocationPurposeString: Bool
        var hasCameraPurposeString: Bool
        /// A front camera, for the check-in selfie.
        var hasFrontCamera: Bool
        /// A rear camera, for the door photo.
        var hasRearCamera: Bool
        /// Background observation can work: both location purpose strings
        /// and `UseSenseAddress.configure(launchOptions:)` called at launch.
        var canObserve: Bool = false
        /// Motion activity exists and the host has NSMotionUsageDescription.
        var hasMotion: Bool = false
        /// The host said it holds the Access Wi-Fi Information entitlement.
        var wifiEntitled: Bool = false
        /// UseSenseAR is registered and reports `scan` or `scan_depth`.
        var canScan: Bool = false
    }

    /// The kinds that existed before Human at Address: `location_v1` is
    /// declared only when the host app carries the purpose string. Without
    /// it iOS never shows the permission prompt, so this install cannot take
    /// a position and must not be sent a location capture.
    static func declared(hasLocationPurposeString: Bool) -> [String] {
        var all = DeviceSignalsCapability.all
        #if canImport(CoreLocation)
        if hasLocationPurposeString { all.append(locationV1) }
        #endif
        return all
    }

    /// Every capability string this install announces. A kind is declared
    /// only when it can actually work here, so a host that cannot gets the
    /// server's fallback instead of a screen that fails:
    /// - `address_capture_v1`: always. Typed entry needs no permission; the
    ///   "Are you there now?" burst is the separate `location` kind.
    /// - `check_in_v1`: a location purpose string, a camera purpose string
    ///   and a front camera. A check-in is a burst and a selfie (8.9).
    /// - `door_photo_v1`: a camera purpose string and a rear camera. The
    ///   location burst tied to each photo is taken when it can be, and a
    ///   photo without one is still sent.
    static func declared(host: Host) -> [String] {
        var all = declared(hasLocationPurposeString: host.hasLocationPurposeString)
        #if canImport(UIKit)
        all.append(addressCaptureV1)
        // The visit screens need no permission: always.
        all.append(visitV1)
        #if canImport(CoreLocation)
        if host.hasLocationPurposeString && host.hasCameraPurposeString && host.hasFrontCamera {
            all.append(checkInV1)
        }
        #endif
        if host.hasCameraPurposeString && host.hasRearCamera {
            all.append(doorPhotoV1)
            if host.canScan { all.append(doorScanV1) }
        }
        #if canImport(CoreLocation)
        // Phase 2: observation, visits, activity when Motion can work,
        // Wi-Fi only with the entitlement (contract section 3).
        if host.canObserve {
            all.append(contentsOf: ObservationCapability.announced(motionAvailable: host.hasMotion, wifiEntitled: host.wifiEntitled).filter { $0 != visitV1 })
        }
        #endif
        #endif
        return all
    }

    /// Whether `bundle` (the host app) has a non-blank location purpose string.
    static func hasLocationPurposeString(in bundle: Bundle = .main) -> Bool {
        hasPurposeString(locationPurposeStringKey, in: bundle)
    }

    /// Whether `bundle` (the host app) has a non-blank camera purpose string.
    static func hasCameraPurposeString(in bundle: Bundle = .main) -> Bool {
        hasPurposeString(cameraPurposeStringKey, in: bundle)
    }

    private static func hasPurposeString(_ key: String, in bundle: Bundle) -> Bool {
        let value = bundle.object(forInfoDictionaryKey: key) as? String
        return !(value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// This install, as the device and the host app's Info.plist report it.
    static var currentHost: Host {
        #if canImport(UIKit)
        let front = UIImagePickerController.isCameraDeviceAvailable(.front)
        let rear = UIImagePickerController.isCameraDeviceAvailable(.rear)
        #else
        let front = false
        let rear = false
        #endif
        var host = Host(
            hasLocationPurposeString: hasLocationPurposeString(),
            hasCameraPurposeString: hasCameraPurposeString(),
            hasFrontCamera: front,
            hasRearCamera: rear
        )
        host.canScan = UseSenseDoorScan.capability != "photo"
        #if canImport(UIKit) && canImport(CoreLocation) && canImport(UserNotifications)
        host.canObserve = ObservationRuntime.isConfigured && ObservationHost.hasPurposeStrings()
        #if canImport(CoreMotion)
        host.hasMotion = CMMotionActivityManager.isActivityAvailable() && ObservationHost.has("NSMotionUsageDescription")
        #endif
        host.wifiEntitled = ObservationRuntime.wifiEntitled
        #endif
        return host
    }

    /// The capabilities of this install.
    static var current: [String] {
        declared(host: currentHost)
    }
}

enum DeviceSignalsCapability {
    static let deviceSignalsV1 = "device_signals_v1"

    /// The Device Trust capabilities. The full list the Flows runner declares
    /// to the SDK Runner endpoints is `FlowRunnerCapability.current`.
    static let all: [String] = [deviceSignalsV1]

    /// Server codes after which the run should be re-read instead of failing:
    /// the nonce moved on, or the step was already settled (a retry).
    static func needsReload(serverCode: String?) -> Bool {
        serverCode == "nonce_mismatch" || serverCode == "device_step_not_pending"
    }

    /// What the runner does with a device step that arrived without a nonce.
    enum MissingNonce: Equatable { case reload, fail }

    /// The server mints the nonce when the client declares the capability, so a
    /// device step without one is re-read once to pick it up. If it is still
    /// missing the run fails with a clear error rather than spinning forever.
    /// Same rule as the Android SDK.
    static func onMissingNonce(alreadyReloaded: Bool) -> MissingNonce {
        alreadyReloaded ? .fail : .reload
    }

    /// Error message when a device step still has no nonce after one re-read.
    static let missingNonceMessage = "Device Trust step is missing its nonce"
}

/// The device binding a face init-session carries: the stable signals the
/// server hashes into the DeepSense device fingerprint, plus the App Attest key
/// id. The server reuses a Device Trust check from earlier in the run for the
/// face step only when these match it. Server contract:
/// docs/sdk/device-trust-protocol.md §5 in usesense-watchtower.
enum DeviceBinding {
    /// Must match DEVICE_FINGERPRINT_KEYS on the server, in this order.
    static let fingerprintKeys: [String] = [
        "canvas_hash", "webgl_renderer", "webgl_vendor", "webgl_extensions",
        "screen_resolution", "hardware_concurrency", "device_memory", "max_touch_points",
        "platform", "color_depth", "timezone", "audio_fingerprint",
    ]

    /// Collection never holds up the face step longer than this.
    static let timeoutSeconds: Double = 1.5

    /// The `device_binding` body for init-session, or nil when there is nothing
    /// to send (the server then matches on platform and device model).
    static func body(channelIntegrity: [String: Any], appAttestKeyId: String?) -> [String: Any]? {
        var components: [String: Any] = [:]
        for key in fingerprintKeys {
            if let value = channelIntegrity[key], !(value is NSNull) { components[key] = value }
        }
        var body: [String: Any] = [:]
        if !components.isEmpty { body["components"] = components }
        if let keyId = appAttestKeyId, !keyId.isEmpty { body["app_attest_key_id"] = keyId }
        return body.isEmpty ? nil : body
    }
}

#if canImport(UIKit)
extension DeviceBinding {
    /// Collect the binding from the same signal collector the Device Trust
    /// step used, with no App Attest network call: only an existing key id is
    /// read. Capped at `timeoutSeconds`; a slow collection sends none.
    static func collect() async -> [String: Any]? {
        // Deadline, not a task-group race: a group waits for every child, so
        // a collection that ignored cancellation used to hold the face step.
        let result = await Deadline.run(seconds: timeoutSeconds) { () -> [String: Any]? in
            let ci = await MainActor.run { () -> [String: Any] in
                let collector = DeviceSignalCollector()
                defer { collector.release() }
                return collector.collectChannelIntegrity()
            }
            var keyId: String?
            #if canImport(DeviceCheck) && canImport(CryptoKit)
            keyId = await AppAttestManager().existingKeyId()
            #endif
            return body(channelIntegrity: ci, appAttestKeyId: keyId)
        }
        return result ?? nil
    }
}

enum DeviceTrustSignals {
    /// App Attest is an Apple network call on first use; never let it hold up
    /// the step. The server treats a missing assertion as "unavailable", not a
    /// failure.
    static let attestTimeoutSeconds: Double = 5

    /// Motion samples arrive at ~2 Hz; a short window gives the scorer a few.
    static let sensorWindowSeconds: Double = 1.5

    /// Keys that describe the camera or microphone. Nothing was captured, and
    /// the server leaves the capture dimension out of the device-only score.
    static let captureOnlyKeys: Set<String> = [
        "camera_facing", "camera_resolution",
        "camera_permission_granted", "microphone_permission_granted",
    ]

    /// Collect channel integrity for a Device Trust step. App Attest signs over
    /// `nonce` (clientDataHash = SHA256(nonce)), exactly as a face session
    /// signs over its session nonce.
    static func collect(nonce: String) async -> [String: Any] {
        let collector = DeviceSignalCollector()
        collector.startSensorCollection()
        defer { collector.release() }

        async let attest = attestFields(nonce: nonce)
        try? await Task.sleep(nanoseconds: UInt64(sensorWindowSeconds * 1_000_000_000))
        let fields = await attest

        return build(
            collected: collector.collectChannelIntegrity(attestFields: fields),
            telemetry: collector.collectDeviceTelemetry()
        )
    }

    /// The channel_integrity a device-only check sends: the collector's
    /// signals with the capture-only keys removed, plus the device telemetry
    /// (cpu_abi, total_ram_mb) a face upload carries
    /// alongside as device_telemetry. Without it the server's Hardware
    /// Authenticity dimension scored those signals 0 on every iOS device
    /// check (Android has always sent them). Collector values win on a key
    /// clash, as on Android (DeviceTrustSignals.build).
    static func build(collected: [String: Any], telemetry: [String: Any]) -> [String: Any] {
        var ci = telemetry
        for (key, value) in collected where !captureOnlyKeys.contains(key) {
            ci[key] = value
        }
        return ci
    }

    private static func attestFields(nonce: String) async -> [String: Any] {
        #if canImport(DeviceCheck) && canImport(CryptoKit)
        let manager = AppAttestManager()
        // Deadline, not a task-group race: DCAppAttestService does not honour
        // task cancellation, and a group waits for every child to finish.
        return await Deadline.run(seconds: attestTimeoutSeconds) {
            await manager.getAttestFields(sessionNonce: nonce)
        } ?? ["app_attest_supported": true, "app_attest_timed_out": true]
        #else
        return [:]
        #endif
    }
}
#endif
