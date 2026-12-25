//
//  AddressCapabilities.swift
//  UseSenseAddress
//
//  The capability strings the module announces through the Flow runner.
//  The core announces none of them unless the module is registered, so an
//  app without it gets the server's fallbacks (a plain form for an address).
//

import Foundation
@_spi(UseSenseAddress) import UseSenseSDK
#if canImport(CoreMotion)
import CoreMotion
#endif
#if canImport(UIKit)
import UIKit
#endif

/// The address module's capabilities, added to what the Flows runner
/// declares (`FlowRunnerCapability.current`) once the module is registered.
enum AddressCapability {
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
    /// The agent visit screens (Phase 3, AV-21). Not `visit_v1`, which is
    /// the Phase 2 observation capability for visit monitoring.
    static let agentVisitV1 = "agent_visit_v1"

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
        /// and `AddressCheck.configure(launchOptions:)` called at launch.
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
        all.append(agentVisitV1)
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
            all.append(contentsOf: ObservationCapability.announced(motionAvailable: host.hasMotion, wifiEntitled: host.wifiEntitled))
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

    /// What the module adds for this install: `declared(host:)` less the
    /// core's own Device Trust capability.
    static var addressCapabilities: [String] {
        declared(host: currentHost).filter { !DeviceSignalsCapability.all.contains($0) }
    }
}

