//
//  UseSenseAR.swift
//  UseSenseAR
//
//  The optional door scan for Human at Address (Phase 2b contract section
//  1). Add the UseSenseAR product (Swift Package Manager) or pod, then call
//  `UseSenseAR.register()` once at launch, next to
//  `AddressCheck.configure`. Without it the address module
//  (UseSenseAddress) takes frontage photos only. ARKit is linked by this
//  module alone.
//

import Foundation
import UseSenseSDK
import UseSenseAddress
#if canImport(UIKit)
import UIKit
#endif
#if canImport(ARKit)
import ARKit
#endif

public enum UseSenseAR {
    /// Registers the door scan (and the address steps). Call once at launch, on
    /// the main thread:
    /// ```swift
    /// AddressCheck.configure(launchOptions: launchOptions, deepLinkScheme: "acmebank")
    /// UseSenseAR.register()
    /// ```
    public static func register() {
        // The door step is the address module's: register it too.
        AddressCheck.register()
        #if canImport(UIKit)
        UseSenseDoorScan.provider = ARDoorScanProvider.shared
        #endif
    }

    /// Whether `register()` has been called.
    public static var isRegistered: Bool {
        #if canImport(UIKit)
        return UseSenseDoorScan.provider === ARDoorScanProvider.shared
        #else
        return false
        #endif
    }
}

/// What the phone's AR can do (spec 9.2).
public struct ARSupport: Equatable {
    /// `ARWorldTrackingConfiguration.isSupported`.
    public var worldTracking: Bool
    /// `ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)`.
    public var sceneDepth: Bool

    public init(worldTracking: Bool, sceneDepth: Bool) {
        self.worldTracking = worldTracking
        self.sceneDepth = sceneDepth
    }

    /// This phone.
    public static var device: ARSupport {
        #if canImport(ARKit) && !targetEnvironment(simulator)
        let tracking = ARWorldTrackingConfiguration.isSupported
        return ARSupport(worldTracking: tracking, sceneDepth: tracking && ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth))
        #else
        return ARSupport(worldTracking: false, sceneDepth: false)
        #endif
    }
}

public enum DoorScanCapability {
    /// DR-5: `scan_depth` with a depth source, `scan` without, else `photo`.
    public static func decide(_ support: ARSupport) -> String {
        guard support.worldTracking else { return "photo" }
        return support.sceneDepth ? "scan_depth" : "scan"
    }

    /// Contract section 2: a scan only when the action carries a `scan`
    /// block with retries_left above 0, and the phone can scan.
    public static func offers(capability: String, scan: Data) -> Bool {
        capability != "photo" && !scan.isEmpty && DoorScanLimits(json: scan).retriesLeft > 0
    }
}

#if canImport(UIKit)
final class ARDoorScanProvider: DoorScanProvider {
    static let shared = ARDoorScanProvider()

    /// Read at prompt time; replaced in tests.
    var support: () -> ARSupport = { ARSupport.device }

    var capability: String { DoorScanCapability.decide(support()) }

    func offers(_ scan: Data) -> Bool {
        DoorScanCapability.offers(capability: capability, scan: scan)
    }

    func scan(from presenter: UIViewController, scan: Data, run: FlowsClient?, window: [String]?, done: @escaping (Bool) -> Void) {
        let capability = self.capability
        guard capability != "photo" else { return done(false) }
        #if canImport(ARKit)
        let controller = DoorScanViewController(
            core: DoorScanCoreAdapter(run: run, window: window),
            limits: DoorScanLimits(json: scan),
            capability: capability,
            done: done
        )
        controller.modalPresentationStyle = .fullScreen
        var top = presenter
        while let next = top.presentedViewController { top = next }
        top.present(controller, animated: true)
        #else
        done(false)
        #endif
    }
}
#endif
