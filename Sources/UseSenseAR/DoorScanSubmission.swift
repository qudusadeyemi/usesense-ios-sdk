//
//  DoorScanSubmission.swift
//  UseSenseAR
//
//  Sending a scan (Phase 2b contract sections 4 to 6): the attestation
//  string S, the gate order on the shared App Attest key, the answer, and
//  what the client does with it.
//

import CryptoKit
import Foundation
@_spi(UseSenseAddress) import UseSenseSDK

/// A core that moves an upload item through its states as a keyframe sends
/// (UPLOAD-v1). Cores without it upload as before.
protocol DoorScanItemUploading {
    @MainActor func uploadKeyframe(_ jpeg: Data, item: UploadItem) async throws -> String
}

/// The calls a scan makes through the core and the server. Behind a
/// protocol so the flow can be tested without a phone or a network.
public protocol DoorScanCore: AnyObject {
    /// Records `address.door_capture` (answered 204) or throws.
    func recordConsent(textVersion: String, screenId: String) async throws
    /// Uploads one keyframe (`frontage`, `scan_keyframe`); its document id.
    func uploadKeyframe(_ jpeg: Data) async throws -> String
    /// The App Attest key's serial gate.
    func beginSend() async
    func endSend() async
    /// An assertion with the install's key over `clientDataHash`:
    /// `(key_id, base64 assertion)`, or nil within 10 seconds.
    func assertion(_ clientDataHash: Data) async -> (keyId: String, assertion: String)?
    /// Sends the door answer; returns the server's `door` object.
    func send(_ inputs: [String: Any]) async throws -> [String: Any]
}

public enum DoorScanSubmission {
    /// The consent our intro screen records (PR-3: its own text version).
    public static let consentTextVersion = "ios-door-scan-1"
    public static let consentScreenId = "ios/address/door-scan-intro"

    /// Contract section 5:
    /// S = "usesense-door-scan-v1|" + scan_id + "|" + hex(SHA-256(UTF-8 scan text)).
    public static func attestedString(scanId: String, text: String) -> String {
        "usesense-door-scan-v1|" + scanId + "|" + hex(Data(SHA256.hash(data: Data(text.utf8))))
    }

    /// The assertion's clientDataHash: SHA-256(UTF-8 S).
    public static func clientDataHash(scanId: String, text: String) -> Data {
        Data(SHA256.hash(data: Data(attestedString(scanId: scanId, text: text).utf8)))
    }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    /// The answer's inputs, exactly `{capability, scan, scan_attestation?}`.
    public static func inputs(capability: String, text: String, attestation: (keyId: String, assertion: String)?) -> [String: Any] {
        var out: [String: Any] = ["capability": capability, "scan": text]
        if let attestation {
            out["scan_attestation"] = ["kind": "app_attest", "key_id": attestation.keyId, "assertion": attestation.assertion]
        }
        return out
    }

    /// Sends the scan: the gate opens, the assertion over S is made, the
    /// request goes, the gate closes (always, even on a failure), so a batch
    /// or a check-in never sends a higher counter first. A lost response is
    /// sent once more with the same text and scan_id, which the server
    /// answers again without counting a retry.
    public static func send(_ core: DoorScanCore, scanId: String, capability: String, text: String) async throws -> DoorScanAnswer {
        let hash = clientDataHash(scanId: scanId, text: text)
        var attempt = 0
        while true {
            attempt += 1
            await core.beginSend()
            do {
                let attestation = await core.assertion(hash)
                let raw = try await core.send(inputs(capability: capability, text: text, attestation: attestation))
                await core.endSend()
                return DoorScanAnswer(raw)
            } catch let e as FlowError where e.code == .networkUnavailable && attempt < 2 {
                await core.endSend()
            } catch {
                await core.endSend()
                throw error
            }
        }
    }
}

/// One finished scan on its way to the server (contract sections 3 to 5).
/// The keyframes go up once, during or right after the scan; the payload
/// text, with its scan_id and capability, is made once, on the first send.
/// "Try again" after a lost response sends that same text again with a
/// fresh assertion inside the serial gate, and never uploads the keyframes
/// again. A new scan is a new outbox: a new scan_id and new keyframe ids.
@MainActor
public final class DoorScanOutbox {
    public enum Failure: Error, Equatable {
        /// The text is over 512 KiB: discarded on the phone.
        case tooLarge
    }

    /// Makes the payload text from the scan_id and the uploaded keyframes.
    public typealias Build = (_ scanId: String, _ keyframes: [DoorScanKeyframe]) -> String

    public static let roles = ["start", "mid", "door"]

    public let scanId: String
    public let capability: String
    /// The keyframes' document ids, in role order, once uploaded.
    public private(set) var documentIds: [String?]
    /// The payload text, once made.
    public private(set) var text: String?

    private let core: DoorScanCore
    private let times: [Int]
    /// The JPEGs still to upload; each is let go once it is up.
    private var jpegs: [Data?]
    private let build: Build
    private var uploading: Task<[String], Error>?
    /// The three keyframes as upload items (the review screen's tray).
    let group = UploadGroup()
    private(set) var items: [UploadItem] = []

    /// `keyframes`: start, mid and door, each `(t, jpeg)`.
    public init(core: DoorScanCore, capability: String, scanId: String = UUID().uuidString.lowercased(),
                keyframes: [(t: Int, jpeg: Data)], build: @escaping Build) {
        precondition(keyframes.count == Self.roles.count, "a scan has three keyframes")
        self.core = core
        self.capability = capability
        self.scanId = scanId
        self.times = keyframes.map(\.t)
        self.jpegs = keyframes.map(\.jpeg)
        self.documentIds = Array(repeating: nil, count: keyframes.count)
        self.build = build
        self.items = keyframes.map { kf in
            let item = UploadItem(kind: .doorKeyframe)
            item.totalBytes = Int64(kf.jpeg.count)
            return item
        }
        items.forEach(group.append)
    }

    /// Uploads the keyframes not yet up, in order; their ids. Calls made
    /// while an upload runs wait for it; after a failure the next call
    /// uploads only what is missing.
    @discardableResult
    public func upload() async throws -> [String] {
        if let uploading { return try await uploading.value }
        let task = Task { try await self.uploadMissing() }
        uploading = task
        defer { uploading = nil }
        return try await task.value
    }

    private func uploadMissing() async throws -> [String] {
        for i in documentIds.indices where documentIds[i] == nil {
            guard let jpeg = jpegs[i] else { continue }
            let item = items[i]
            if !item.state.isInFlight || item.state == .done { item.reset() }
            do {
                let id: String
                if let core = core as? DoorScanItemUploading {
                    id = try await core.uploadKeyframe(jpeg, item: item)
                } else {
                    id = try await core.uploadKeyframe(jpeg)
                }
                documentIds[i] = id
                jpegs[i] = nil
                item.markDone(resultId: id)
            } catch {
                if !(error is CancellationError) {
                    item.set(UploadItem.failureState(for: error, noun: item.noun) { DoorScanAnswer.failureMessage($0) })
                }
                throw error
            }
        }
        return documentIds.compactMap { $0 }
    }

    /// Sends the scan, the same text every time.
    public func send() async throws -> DoorScanAnswer {
        let ids = try await upload()
        let text: String
        if let made = self.text {
            text = made
        } else {
            let keyframes = zip(Self.roles, zip(times, ids)).map { DoorScanKeyframe(role: $0, t: $1.0, documentId: $1.1) }
            let made = build(scanId, keyframes)
            guard made.utf8.count <= DoorScanPayload.maxBytes else { throw Failure.tooLarge }
            self.text = made
            text = made
        }
        return try await DoorScanSubmission.send(core, scanId: scanId, capability: capability, text: text)
    }
}

/// The server's `door` object (contract section 4).
public struct DoorScanAnswer: Equatable {
    public enum Outcome: String {
        case accepted, rescan
        case replaySuspected = "replay_suspected"
        case photosOnly = "photos_only"
    }

    /// What the client does next.
    public enum Next: Equatable {
        /// The step is answered: close.
        case done
        /// Offer another scan, or photos.
        case offerRescan
        /// Photos only.
        case photos
    }

    public var outcome: Outcome?
    public var checks: [String: String]
    public var messageKey: String?
    public var rescanAllowed: Bool
    public var retriesLeft: Int

    public init(_ raw: [String: Any]) {
        outcome = (raw["outcome"] as? String).flatMap(Outcome.init(rawValue:))
        checks = raw["checks"] as? [String: String] ?? [:]
        messageKey = raw["message_key"] as? String
        retriesLeft = (raw["retries_left"] as? NSNumber)?.intValue ?? 0
        rescanAllowed = (raw["rescan_allowed"] as? Bool) ?? false
    }

    public var next: Next {
        switch outcome {
        case .accepted, .replaySuspected: return .done
        // Another scan only when the server allows one (rescan_allowed is
        // true only on a rescan with retries left).
        case .rescan: return rescanAllowed ? .offerRescan : .photos
        case .photosOnly: return .photos
        case nil:
            // No `door` object: the server took the answer without checks.
            return .done
        }
    }

    /// The words for the answer: the server's message_key (contract
    /// section 8), else the outcome's own words. Nothing here may accuse the
    /// person or say images are blurred: a suspected replay gets the same
    /// neutral "received" line.
    public var message: String {
        if let key = messageKey { return Self.wording(key) }
        switch outcome {
        case .accepted: return Self.wording("door.scan_accepted")
        case .rescan: return Self.wording("door.scan_retry")
        case .replaySuspected: return Self.wording("door.scan_received")
        case .photosOnly: return Self.wording("door.scan_photos_only")
        case nil: return Self.wording("door.scan_received")
        }
    }

    /// English wording for every key the server sends, and a generic line
    /// for any other.
    public static func wording(_ key: String) -> String {
        switch key {
        case "door.scan_accepted": return "Your door is saved. Thank you."
        case "door.scan_received": return "Thank you. We've received your scan."
        case "door.scan_photos_only": return "Please take photos of your door instead."
        case "door.photos_received": return "Thank you. We've received your photos."
        case "door.camera_unavailable": return "The camera isn't available, so no photos were taken."
        case "door.scan_retry.limits": return "That scan was too short or too long. Walk from the street or gate to your door, then try again."
        case "door.scan_retry.tracking_quality": return "The camera lost track while you walked. Try again, moving the phone slowly."
        case "door.scan_retry.ground_plane": return "Hold the phone at chest height, pointed ahead, while you walk. Then try again."
        case "door.scan_retry.scale", "door.scan_retry.heading":
            return "We couldn't match your walk to your location. Try again outside, with location on."
        case "door.scan_retry.depth_parallax": return "Point the camera at the real street and door as you walk, then try again."
        case "door.scan_retry.door_plane": return "We couldn't find a door or wall where you stopped. Face your door and try again."
        case "door.scan_retry.at_place": return "This scan doesn't seem to be at your address. Try again when you're there."
        case "door.scan_retry.frontage_vision": return "We couldn't see the front of the building. Try again with the door in view."
        default:
            if key.hasPrefix("door.scan_retry") { return "We couldn't use that scan. You can scan again or take photos of your door instead." }
            return "Thank you. Your door capture was received."
        }
    }

    /// Words for a send that failed. 409 scan_not_offered and any other
    /// failure end in photos (contract section 7).
    /// What a failed send offers besides photos: another scan for a refused
    /// keyframe, the same scan again for a network or vision outage.
    public enum Retry: Equatable { case none, sameScan, newScan }

    public static func retry(_ error: Error) -> Retry {
        let e = error as? FlowError
        switch e?.serverCode {
        case let c? where c.hasPrefix("not_checked:frontage_") || c == "interior_image": return .newScan
        case "vision_unavailable": return .sameScan
        default: return e?.code == .networkUnavailable ? .sameScan : .none
        }
    }

    public static func failureMessage(_ error: Error) -> String {
        let e = error as? FlowError
        switch e?.serverCode {
        case "scan_not_offered": return "Scanning isn't available for this address check. Please take photos of your door instead."
        case "window_ended": return "This address check has ended."
        case "consent_required": return "We couldn't save your consent. Please try again."
        // The address vision check refused a keyframe (422) or could not
        // run (503, never a failure: try again shortly).
        case let c? where c.hasPrefix("not_checked:frontage_"): return "We couldn't check the photos taken on the way. Please scan again, or take photos of your door instead."
        case "interior_image": return "The photos taken on the way look like they were taken inside. Scan again from the street or gate, or take photos of your door instead."
        case "vision_unavailable": return "We can't check photos right now. Please try again in a few minutes."
        default: break
        }
        if e?.code == .networkUnavailable { return "Your scan could not be sent. Check your connection. You can take photos of your door instead." }
        return "Your scan could not be sent. You can take photos of your door instead."
    }
}
