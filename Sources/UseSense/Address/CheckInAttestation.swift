//
//  CheckInAttestation.swift
//  UseSense
//
//  D1: an App Attest assertion on every check-in, so the server can set the
//  check-in's attestation tier (haa-phase1-contract.md "Attestation"). The
//  client never sets the tier and never blocks on this: when no attestation
//  can be made (a simulator, an unsupported device, no nonce, Apple
//  unreachable, a slow call) the check-in goes without one and the server
//  gives it tier none.
//
//  The attested data is D = "<nonce>|<burst_id>|<session_id>" (UTF-8, the
//  strings exactly as sent), clientDataHash = SHA-256(D).
//
//  The key is the check-in's own App Attest key, made once per install and
//  registered once per organisation through the contract's registration
//  route with attestKey(keyId, SHA-256("usesense-address-key|" + keyId)).
//  The DeepSense key is not reused: Apple attests a key once, and that one
//  attestation was made over a capture session's nonce, which the
//  registration route cannot verify. The registration attestation is kept,
//  so another organisation's registration reuses it without Apple.
//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(DeviceCheck)
import DeviceCheck
#endif

enum CheckInAttestation {
    /// The nonce's shape: `an_` and 43 base64url characters.
    static func isNonce(_ s: String) -> Bool {
        guard s.hasPrefix("an_") else { return false }
        let rest = s.dropFirst(3)
        return rest.count == 43 && rest.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// A nonce still good for this check-in: well formed and not within
    /// `margin` of its expiry (the attestation and the request take time).
    static func usableNonce(_ nonce: String?, expiresAt: Date?, now: Date, margin: TimeInterval = 20) -> String? {
        guard let nonce, isNonce(nonce) else { return nil }
        if let expiresAt, expiresAt.timeIntervalSince(now) <= margin { return nil }
        return nonce
    }

    /// In a run: the action's nonce, or (expired: the person waited) the
    /// newest one from reading the run again. Never an old one.
    static func runNonce(_ spec: CheckInCaptureSpec, now: Date, reread: () async -> CheckInCaptureSpec?) async -> String? {
        if let nonce = usableNonce(spec.attestationNonce, expiresAt: spec.attestationNonceExpiresAt, now: now) { return nonce }
        guard let fresh = await reread() else { return nil }
        return usableNonce(fresh.attestationNonce, expiresAt: fresh.attestationNonceExpiresAt, now: now)
    }

    private static let posix = Locale(identifier: "en_US_POSIX")

    /// A number with exactly `places` decimals, "." and no grouping, the
    /// same in every locale.
    static func fixed(_ value: Double, places: Int) -> String {
        String(format: "%.\(places)f", locale: posix, value == 0 ? 0 : value)
    }

    /// R: one line per reading as sent, in the order sent, joined with "\n":
    /// "<lat 6dp>,<lng 6dp>,<accuracy_m 1dp or empty>,<captured_at as sent>,<mock 1|0|empty>".
    static func readingsText(_ readings: [[String: Any]]) -> String {
        readings.map { r in
            func number(_ key: String) -> Double? { (r[key] as? NSNumber)?.doubleValue }
            let lat = number("lat").map { fixed($0, places: 6) } ?? ""
            let lng = number("lng").map { fixed($0, places: 6) } ?? ""
            let accuracy = (r["accuracy_m"] is NSNull ? nil : number("accuracy_m")).map { fixed($0, places: 1) } ?? ""
            let at = (r["captured_at"] as? String) ?? ""
            let mock = (r["mock"] as? Bool).map { $0 ? "1" : "0" } ?? ""
            return "\(lat),\(lng),\(accuracy),\(at),\(mock)"
        }.joined(separator: "\n")
    }

    /// The readings a check-in's inputs send (`burst.readings`).
    static func readings(in inputs: [String: Any]) -> [[String: Any]] {
        ((inputs["burst"] as? [String: Any])?["readings"] as? [[String: Any]]) ?? []
    }

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    /// D, exactly as the contract writes it:
    /// "<nonce>|<burst_id>|<session_id>|<hex(SHA-256(R))>".
    static func attestedData(nonce: String, burstId: String, sessionId: String, readingsText: String) -> String {
        "\(nonce)|\(burstId)|\(sessionId)|\(hex(sha256(readingsText)))"
    }

    static func sha256(_ text: String) -> Data {
        #if canImport(CryptoKit)
        return Data(SHA256.hash(data: Data(text.utf8)))
        #else
        return Data()
        #endif
    }

    /// H = SHA-256(D), the assertion's clientDataHash.
    static func clientDataHash(nonce: String, burstId: String, sessionId: String, readingsText: String) -> Data {
        sha256(attestedData(nonce: nonce, burstId: burstId, sessionId: sessionId, readingsText: readingsText))
    }

    /// The registration's clientDataHash: SHA-256("usesense-address-key|" + key_id).
    static func registrationClientDataHash(keyId: String) -> Data {
        sha256("usesense-address-key|\(keyId)")
    }

    /// The check-in's `attestation` input.
    static func input(nonce: String, assertion: Data, keyId: String) -> [String: Any] {
        ["kind": "app_attest", "nonce": nonce, "token": assertion.base64EncodedString(), "key_id": keyId]
    }

    /// The registration body: `{key_id, attestation}`.
    static func registrationBody(keyId: String, attestation: String) -> [String: Any] {
        ["key_id": keyId, "attestation": attestation]
    }

    /// How long a check-in waits for its attestation before going without.
    static let timeoutSeconds: TimeInterval = 10
}

/// The part of DCAppAttestService the check-in uses, so it can be tested
/// without a device.
protocol CheckInAppAttestService: AnyObject {
    var isSupported: Bool { get }
    func generateKey() async throws -> String
    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data
    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data
}

#if canImport(DeviceCheck)
extension DCAppAttestService: CheckInAppAttestService {}
#endif

/// Makes the check-in's attestation. Never throws: nil means "send the
/// check-in without one".
final class CheckInAttestor: @unchecked Sendable {
    /// Registers the key (`key_id`, base64 attestation) with the scope's
    /// organisation through the run's or the window's route.
    typealias Register = @Sendable (_ keyId: String, _ attestation: String) async throws -> Void

    #if canImport(DeviceCheck) && canImport(Security)
    static let shared = CheckInAttestor(
        service: DCAppAttestService.shared,
        keyStorage: KeychainAddressSecretStorage(account: "check-in-app-attest-key"),
        registrationStorage: KeychainAddressSecretStorage(account: "check-in-app-attest-registration")
    )
    #else
    static let shared = CheckInAttestor(service: nil, keyStorage: InMemoryAddressSecretStorage(), registrationStorage: InMemoryAddressSecretStorage())
    #endif

    /// The server code for a registration that did not verify.
    static let attestationInvalidCode = "attestation_invalid"

    private let service: CheckInAppAttestService?
    private let keyStorage: AddressSecretStorage
    private let registrationStorage: AddressSecretStorage
    private let lock = NSLock()
    /// Scopes (an organisation's window) the key is registered with in this
    /// process. Repeat registrations are harmless (200, no change), so a
    /// new process registers again once per scope.
    private var registered: Set<String> = []

    init(
        service: CheckInAppAttestService?,
        keyStorage: AddressSecretStorage,
        registrationStorage: AddressSecretStorage,
        isInvalidKey: @escaping (Error) -> Bool = CheckInAttestor.isDCInvalidKey
    ) {
        self.service = service
        self.keyStorage = keyStorage
        self.registrationStorage = registrationStorage
        self.isInvalidKey = isInvalidKey
    }

    static func isDCInvalidKey(_ error: Error) -> Bool {
        #if canImport(DeviceCheck)
        return (error as? DCError)?.code == .invalidKey
        #else
        return false
        #endif
    }

    /// The check-in's inputs with `attestation` added when one could be made
    /// within `timeout`; unchanged otherwise. Everything that can wait runs
    /// inside that one deadline, finding the nonce included (in a run it may
    /// mean reading the run again).
    func attach(
        to inputs: [String: Any],
        nonce: @escaping @Sendable () async -> String?,
        scope: String,
        timeout: TimeInterval = CheckInAttestation.timeoutSeconds,
        register: @escaping Register
    ) async -> [String: Any] {
        let burstId = ((inputs["burst"] as? [String: Any])?["burst_id"] as? String) ?? ""
        let sessionId = (inputs["session_id"] as? String) ?? ""
        let text = CheckInAttestation.readingsText(CheckInAttestation.readings(in: inputs))
        let made = await Deadline.run(seconds: timeout) { [self] in
            guard let nonce = await nonce() else { return nil as [String: Any]? }
            return await self.attestation(nonce: nonce, burstId: burstId, sessionId: sessionId, readingsText: text, scope: scope, register: register)
        }
        guard let attestation = made ?? nil else { return inputs }
        var out = inputs
        out["attestation"] = attestation
        return out
    }

    /// The attestation, or nil. A key Apple or the server no longer accepts
    /// (after a reinstall or a restore, say) is replaced and the attestation
    /// tried once more with the new key, so the first check-in after a
    /// reinstall is still attested.
    func attestation(nonce: String?, burstId: String, sessionId: String, readingsText: String, scope: String, register: Register) async -> [String: Any]? {
        guard let nonce, CheckInAttestation.isNonce(nonce), let service, service.isSupported else { return nil }
        for round in 0..<2 {
            switch await attempt(service, nonce: nonce, burstId: burstId, sessionId: sessionId, readingsText: readingsText, scope: scope, register: register) {
            case .made(let input): return input
            case .keyRefused where round == 0:
                rotate()
                continue
            case .keyRefused:
                rotate()
                return nil
            case .failed:
                return nil
            }
        }
        return nil
    }

    private enum Attempt {
        case made([String: Any])
        case keyRefused
        case failed
    }

    private func attempt(_ service: CheckInAppAttestService, nonce: String, burstId: String, sessionId: String, readingsText: String, scope: String, register: Register) async -> Attempt {
        do {
            let keyId = try await key(service)
            let registration = try await registrationAttestation(service, keyId: keyId)
            if !isRegistered(scope) {
                do {
                    try await register(keyId, registration)
                    markRegistered(scope)
                } catch let e as FlowError where e.serverCode == Self.attestationInvalidCode {
                    // The key does not verify for this app.
                    return .keyRefused
                } catch {
                    // Not reached this time; the key may already be known.
                }
            }
            let hash = CheckInAttestation.clientDataHash(nonce: nonce, burstId: burstId, sessionId: sessionId, readingsText: readingsText)
            let assertion = try await service.generateAssertion(keyId, clientDataHash: hash)
            return .made(CheckInAttestation.input(nonce: nonce, assertion: assertion, keyId: keyId))
        } catch {
            USTrace.log("address check-in attestation not made: \(error)")
            return isInvalidKey(error) ? .keyRefused : .failed
        }
    }

    /// DCError.invalidKey: the key is gone (reinstall, restore, reset).
    private let isInvalidKey: (Error) -> Bool

    /// Forgets the key and its registration: the next check-in makes and
    /// registers a new one.
    func rotate() {
        lock.lock()
        defer { lock.unlock() }
        keyStorage.delete()
        registrationStorage.delete()
        registered.removeAll()
    }

    private func key(_ service: CheckInAppAttestService) async throws -> String {
        if let data = keyStorage.read(), let id = String(data: data, encoding: .utf8), !id.isEmpty { return id }
        let id = try await service.generateKey()
        keyStorage.write(Data(id.utf8))
        return id
    }

    /// The key's one attestation, over the registration data, made once and
    /// kept (Apple attests a key only once).
    private func registrationAttestation(_ service: CheckInAppAttestService, keyId: String) async throws -> String {
        if let data = registrationStorage.read(), let text = String(data: data, encoding: .utf8) {
            let parts = text.split(separator: "\n", maxSplits: 1).map(String.init)
            if parts.count == 2, parts[0] == keyId { return parts[1] }
        }
        let object = try await service.attestKey(keyId, clientDataHash: CheckInAttestation.registrationClientDataHash(keyId: keyId))
        let base64 = object.base64EncodedString()
        registrationStorage.write(Data("\(keyId)\n\(base64)".utf8))
        return base64
    }

    private func isRegistered(_ scope: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return registered.contains(scope)
    }

    private func markRegistered(_ scope: String) {
        lock.lock()
        registered.insert(scope)
        lock.unlock()
    }
}
