//
//  DoorScanPayload.swift
//  UseSenseAR
//
//  The scan payload text (Phase 2b contract section 4). Written by hand, in
//  the contract's key order with fixed number formats, so the same scan
//  always gives the same text: the attestation hashes this exact text.
//
//  Number formats: coordinates (pose p and q, door p, plane_normal,
//  ground_y, lat, lng) 6 decimals; accuracies (acc_m, acc_deg) 1 decimal;
//  heading deg 1 decimal; hpa 2 decimals; path_length_m, door_distance_m and
//  range_m 3 decimals; planarity 3 decimals. Trailing zeros are dropped
//  ("1.5", not "1.500000"). Times are integer milliseconds from started_at.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

public enum DoorScanTracking: String {
    case normal, limited, lost
}

public struct DoorScanPose: Equatable {
    public var t: Int
    public var p: [Double]
    public var q: [Double]
    public var tracking: DoorScanTracking
    public var features: Int
}

public struct DoorScanFix: Equatable {
    public var t: Int
    public var lat: Double
    public var lng: Double
    public var accM: Double
    /// `isSimulatedBySoftware`: such a fix is sent with no position.
    public var mock: Bool
}

public struct DoorScanHeading: Equatable {
    public var t: Int
    public var deg: Double
    public var accDeg: Double
}

public struct DoorScanPressure: Equatable {
    public var t: Int
    public var hpa: Double
}

public struct DoorScanDoor: Equatable {
    public var p: [Double]
    public var planeNormal: [Double]?
    /// `hit_test` or `fallback`.
    public var source: String
}

public struct DoorScanDepth: Equatable {
    /// `lidar` (iOS sceneDepth) or `none`.
    public var mode: String
    public var doorDistanceM: Double?
    public var rangeM: Double?
    public var planarity: Double?

    public static let none = DoorScanDepth(mode: "none", doorDistanceM: nil, rangeM: nil, planarity: nil)
}

public struct DoorScanKeyframe: Equatable {
    /// `start`, `mid` or `door`.
    public var role: String
    public var t: Int
    public var documentId: String
}

/// `device` (contract section 4), for the per-model switch (DR-7).
public struct DoorScanDevice: Equatable {
    public var platform = "ios"
    public var manufacturer = "Apple"
    /// The utsname machine identifier, for example `iPhone15,2`.
    public var model: String
    /// The iOS version, for example `17.5`.
    public var os: String

    public init(model: String, os: String) {
        self.model = model
        self.os = os
    }

    #if canImport(UIKit)
    /// This phone.
    public static var current: DoorScanDevice {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return DoorScanDevice(model: machine, os: UIDevice.current.systemVersion)
    }
    #endif
}

public struct DoorScanPayload: Equatable {
    public var scanId: String
    public var capability: String
    public var startedAt: Date
    public var durationMs: Int
    /// `gravity_and_heading` or `gravity`.
    public var worldAlignment: String
    public var poses: [DoorScanPose]
    public var gps: [DoorScanFix]
    public var heading: [DoorScanHeading]
    public var pressure: [DoorScanPressure]
    public var planesHorizontal: Int
    public var planesVertical: Int
    public var groundY: Double?
    public var door: DoorScanDoor
    public var depth: DoorScanDepth
    public var keyframes: [DoorScanKeyframe]
    public var pathLengthM: Double
    public var retry: Int
    public var device: DoorScanDevice

    /// Contract: the text is at most 512 KiB.
    public static let maxBytes = 512 * 1024

    /// The payload as the contract's JSON text.
    public func text() -> String {
        var o = "{\"kind\":\"door_scan\",\"version\":1"
        o += ",\"scan_id\":" + Self.string(scanId)
        o += ",\"capability\":" + Self.string(capability)
        o += ",\"started_at\":" + Self.string(Self.iso(startedAt))
        o += ",\"duration_ms\":\(durationMs)"
        o += ",\"world_alignment\":" + Self.string(worldAlignment)
        o += ",\"poses\":[" + poses.map { p in
            "{\"t\":\(p.t),\"p\":\(Self.vector(p.p, 6)),\"q\":\(Self.vector(p.q, 6)),\"tracking\":\"\(p.tracking.rawValue)\",\"features\":\(p.features)}"
        }.joined(separator: ",") + "]"
        o += ",\"gps\":[" + gps.map { f in
            f.mock
                ? "{\"t\":\(f.t),\"provider\":\"core_location\",\"mock\":true}"
                : "{\"t\":\(f.t),\"lat\":\(Self.number(f.lat, 6)),\"lng\":\(Self.number(f.lng, 6)),\"acc_m\":\(Self.number(f.accM, 1)),\"provider\":\"core_location\",\"mock\":false}"
        }.joined(separator: ",") + "]"
        o += ",\"heading\":[" + heading.map { h in
            "{\"t\":\(h.t),\"deg\":\(Self.number(h.deg, 1)),\"acc_deg\":\(Self.number(h.accDeg, 1))}"
        }.joined(separator: ",") + "]"
        o += ",\"pressure\":[" + pressure.map { "{\"t\":\($0.t),\"hpa\":\(Self.number($0.hpa, 2))}" }.joined(separator: ",") + "]"
        o += ",\"planes\":{\"horizontal\":\(planesHorizontal),\"vertical\":\(planesVertical),\"ground_y\":\(Self.optional(groundY, 6))}"
        let normal: String = door.planeNormal.map { Self.vector($0, 6) } ?? "null"
        o += ",\"door\":{\"p\":" + Self.vector(door.p, 6)
        o += ",\"plane_normal\":" + normal + ",\"source\":" + Self.string(door.source) + "}"
        o += ",\"depth\":{\"mode\":" + Self.string(depth.mode)
        o += ",\"door_distance_m\":\(Self.optional(depth.doorDistanceM, 3)),\"range_m\":\(Self.optional(depth.rangeM, 3)),\"planarity\":\(Self.optional(depth.planarity, 3))}"
        let frames: [String] = keyframes.map { k in
            let role: String = Self.string(k.role)
            let id: String = Self.string(k.documentId)
            return "{\"role\":\(role),\"t\":\(k.t),\"document_id\":\(id)}"
        }
        o += ",\"keyframes\":[" + frames.joined(separator: ",") + "]"
        o += ",\"path_length_m\":\(Self.number(pathLengthM, 3))"
        o += ",\"retry\":\(retry)"
        let platform: String = Self.string(device.platform), maker: String = Self.string(device.manufacturer)
        let model: String = Self.string(device.model), os: String = Self.string(device.os)
        o += ",\"device\":{\"platform\":\(platform),\"manufacturer\":\(maker),\"model\":\(model),\"os\":\(os)}}"
        return o
    }

    // MARK: Formatting

    private static let posix = Locale(identifier: "en_US_POSIX")

    /// `value` rounded half away from zero to `places`, trailing zeros
    /// dropped, never "-0". Not finite: `null`.
    static func number(_ value: Double, _ places: Int) -> String {
        guard value.isFinite else { return "null" }
        let scale = pow(10, Double(places))
        let rounded = (value * scale).rounded(.toNearestOrAwayFromZero) / scale
        var s = String(format: "%.\(places)f", locale: posix, rounded == 0 ? 0 : rounded)
        if s.contains(".") {
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
        }
        return s == "-0" ? "0" : s
    }

    static func optional(_ value: Double?, _ places: Int) -> String {
        value.map { number($0, places) } ?? "null"
    }

    static func vector(_ values: [Double], _ places: Int) -> String {
        "[" + values.map { number($0, places) }.joined(separator: ",") + "]"
    }

    /// A JSON string literal.
    static func string(_ s: String) -> String {
        var out = "\""
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if u.value < 0x20 {
                    out += String(format: "\\u%04x", u.value)
                } else {
                    out.unicodeScalars.append(u)
                }
            }
        }
        return out + "\""
    }

    /// ISO 8601 in UTC with milliseconds.
    static func iso(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: date)
    }
}
