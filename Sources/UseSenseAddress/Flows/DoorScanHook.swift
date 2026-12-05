//
//  DoorScanHook.swift
//  UseSenseAddress
//
//  The door scan's discovery hook (HaA Phase 2b contract section 1). The
//  scan ships in the optional UseSenseAR product, so the core never links
//  ARKit: `UseSenseAR.register()` sets the provider here, and without it the
//  core reports `photo` and takes frontage photos as in Phase 1. Kept to a
//  protocol and a registry (SDK-1): the scan does its own work through the
//  run's client, the window's routes and the shared App Attest key's gate
//  (`CheckInAttestor`, SPI).
//

import Foundation
@_spi(UseSenseAddress) import UseSenseSDK
#if canImport(UIKit)
import UIKit

/// Implemented by UseSenseAR. Host apps call `UseSenseAR.register()`.
public protocol DoorScanProvider: AnyObject {
    /// DR-5, read at prompt time: `scan_depth`, `scan` or `photo`.
    var capability: String { get }
    /// Contract section 2: whether to offer the scan for the action's `scan`
    /// block (JSON): only with retries_left above 0, on a phone that can scan.
    func offers(_ scan: Data) -> Bool
    /// Runs the scan over `presenter`. In a run `run` is the run's client;
    /// out of a run `window` is `[api base URL, observation token, window
    /// id]`. `done` runs on the main thread once the scan's screens are
    /// gone: true when the server took a scan as the door capture, false
    /// otherwise (declined, failed, refused or photos asked for): the core
    /// then takes frontage photos.
    func scan(from presenter: UIViewController, scan: Data, run: FlowsClient?, window: [String]?, done: @escaping (Bool) -> Void)
}
#endif

public enum UseSenseDoorScan {
    #if canImport(UIKit)
    /// Set by `UseSenseAR.register()`.
    public static var provider: DoorScanProvider?

    static var capability: String { provider?.capability ?? "photo" }

    static func offers(_ scan: Data?) -> Bool {
        guard let scan, let provider else { return false }
        return provider.offers(scan)
    }
    #else
    static var capability: String { "photo" }
    static func offers(_ scan: Data?) -> Bool { false }
    #endif

    /// A `scan` block, as JSON.
    @inline(never)
    static func block(_ raw: Any?) -> Data? {
        guard let raw = raw as? [String: Any] else { return nil }
        return try? JSONSerialization.data(withJSONObject: raw)
    }
}
