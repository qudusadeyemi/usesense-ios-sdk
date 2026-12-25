import Foundation
#if canImport(DeviceCheck)
import DeviceCheck
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

// MARK: - The install's one App Attest key

/// The part of DCAppAttestService the SDK uses, so the key can be tested
/// without a device.
@_spi(UseSenseAddress) public protocol AppAttestService: AnyObject {
    var isSupported: Bool { get }
    func generateKey() async throws -> String
    func attestKey(_ keyId: String, clientDataHash: Data) async throws -> Data
    func generateAssertion(_ keyId: String, clientDataHash: Data) async throws -> Data
}

#if canImport(DeviceCheck)
@_spi(UseSenseAddress) extension DCAppAttestService: AppAttestService {}
#endif

/// The one App Attest key this install has, shared by the DeepSense face
/// capture (its channel_integrity attestation, its session assertion and
/// its binding v2 assertion) and the address check-in's attestation.
///
/// The server grants a check-in tier `hardware` only when the check-in was
/// signed with the same key its face session's binding v2 assertion
/// verified with ("One phone for the burst and the selfie"), so there is
/// exactly one key: a reset (a lost key, a key the server refused) replaces
/// it for both.
///
/// Apple attests a key once. The attestation is kept with the key and
/// reused: by DeepSense on every face upload (the server registers the key
/// for the session's organisation from it), and by the check-in's
/// registration route when it was made over that route's client data.
@_spi(UseSenseAddress) public final class AppAttestKeyStore: @unchecked Sendable {
    #if canImport(Security)
    public static let shared = AppAttestKeyStore(
        keyId: KeychainHelperSecretStorage(key: "com.usesense.sdk.appAttest.keyId"),
        attestation: KeychainHelperSecretStorage(key: "com.usesense.sdk.appAttest.attestation"),
        registration: KeychainAddressSecretStorage(account: "check-in-app-attest-registration")
    )
    #else
    public static let shared = AppAttestKeyStore(keyId: InMemoryAddressSecretStorage(), attestation: InMemoryAddressSecretStorage(),
                                          registration: InMemoryAddressSecretStorage())
    #endif

    /// The key id DCAppAttestService returned (base64).
    let keyIdStorage: AddressSecretStorage
    /// The key's one attestation object, whatever it was made over.
    let attestationStorage: AddressSecretStorage
    /// "<key id>\n<base64 attestation>" when that attestation was made over
    /// the address registration data SHA-256("usesense-address-key|" + key id).
    let registrationStorage: AddressSecretStorage
    private let gate = AsyncSerialGate()

    public init(keyId: AddressSecretStorage, attestation: AddressSecretStorage, registration: AddressSecretStorage) {
        self.keyIdStorage = keyId
        self.attestationStorage = attestation
        self.registrationStorage = registration
    }

    /// Runs `body` alone: making the key and attesting it never overlap
    /// between the face capture and a check-in (two generateKey calls would
    /// leave two keys; a second attestKey on one key is refused).
    public func serialized<T>(_ body: () async throws -> T) async throws -> T {
        await gate.acquire()
        do {
            let value = try await body()
            await gate.release()
            return value
        } catch {
            await gate.release()
            throw error
        }
    }

    public var keyId: String? {
        guard let data = keyIdStorage.read(), let id = String(data: data, encoding: .utf8), !id.isEmpty else { return nil }
        return id
    }

    public func setKeyId(_ keyId: String) { keyIdStorage.write(Data(keyId.utf8)) }

    public var attestation: Data? { attestationStorage.read() }

    public func setAttestation(_ data: Data) { attestationStorage.write(data) }

    /// The base64 registration attestation, when the key's attestation was
    /// made over the registration data for `keyId`.
    public func registrationAttestation(keyId: String) -> String? {
        guard let data = registrationStorage.read(), let text = String(data: data, encoding: .utf8) else { return nil }
        let parts = text.split(separator: "\n", maxSplits: 1).map(String.init)
        return parts.count == 2 && parts[0] == keyId ? parts[1] : nil
    }

    public func setRegistrationAttestation(keyId: String, attestation: String) {
        registrationStorage.write(Data("\(keyId)\n\(attestation)".utf8))
    }

    /// Forgets the key and its attestation: the next face capture or
    /// check-in makes a new key, and both use it.
    public func reset() {
        keyIdStorage.delete()
        attestationStorage.delete()
        registrationStorage.delete()
    }
}

/// One holder at a time, in arrival order.
@_spi(UseSenseAddress) public actor AsyncSerialGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init() {}

    public func acquire() async {
        guard busy else { busy = true; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    public func release() {
        if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
    }
}

#if canImport(Security)
/// A KeychainHelper item as AddressSecretStorage (the DeepSense key's
/// existing Keychain items, so an install keeps its key).
final class KeychainHelperSecretStorage: AddressSecretStorage {
    private let key: String
    init(key: String) { self.key = key }
    func read() -> Data? { KeychainHelper.shared.getData(forKey: key) }
    @discardableResult func write(_ data: Data) -> Bool { KeychainHelper.shared.setData(data, forKey: key); return true }
    func delete() { KeychainHelper.shared.delete(forKey: key) }
}
#endif

// MARK: - DeepSense use of the key

#if canImport(DeviceCheck) && canImport(CryptoKit)
actor AppAttestManager {
    private let service: AppAttestService
    private let store: AppAttestKeyStore
    private let isInvalidKey: (Error) -> Bool

    // Retry attestKey() up to 2 times with exponential backoff (Apple network call)
    private static let attestRetryDelays: [UInt64] = [1_000_000_000, 3_000_000_000] // 1s, 3s

    init(service: AppAttestService = DCAppAttestService.shared, store: AppAttestKeyStore = .shared,
         isInvalidKey: @escaping (Error) -> Bool = AppAttestManager.isDCInvalidKey) {
        self.service = service
        self.store = store
        self.isInvalidKey = isInvalidKey
    }

    /// DCError.invalidKey: the key is gone (reinstall, restore, reset).
    static func isDCInvalidKey(_ error: Error) -> Bool {
        (error as? DCError)?.code == .invalidKey
    }

    var isSupported: Bool { service.isSupported }

    /// The App Attest key id this device already has, without generating one
    /// (no network call). Nil when App Attest is unsupported or no key exists.
    func existingKeyId() -> String? {
        guard isSupported else { return nil }
        return store.keyId
    }

    /// The install's key when it has been attested (so the server can know
    /// it), without any App Attest call. A face capture whose own attest
    /// fields came too late still signs its binding v2 assertion with it.
    func attestedKeyId() -> String? {
        guard isSupported, store.attestation != nil else { return nil }
        return store.keyId
    }

    // MARK: - Key Generation

    /// Ensures an App Attest key exists, generating one if needed.
    /// Returns the key ID, or nil if App Attest is not supported.
    func ensureKeyExists() async throws -> String? {
        guard isSupported else { return nil }
        let service = self.service, store = self.store
        return try await store.serialized {
            if let existing = store.keyId { return existing }
            let keyId = try await service.generateKey()
            store.setKeyId(keyId)
            return keyId
        }
    }

    // MARK: - Attestation (one-time per key, stored in Keychain)

    /// Attests the key with Apple's servers. Only called once per key; result is stored.
    /// clientDataHash = SHA256(nonce). Uses the first session nonce, unless a
    /// check-in attested the key first (then that attestation is reused).
    ///
    /// - Parameter nonce: The session nonce string from createSession
    /// - Returns: Base64-encoded attestation object, or nil
    func attestKey(nonce: String) async throws -> String? {
        let service = self.service, store = self.store
        return try await store.serialized {
            guard let keyId = store.keyId else { return nil }

            // Check if we already have a stored attestation
            if let existingAttestation = store.attestation {
                return existingAttestation.base64EncodedString()
            }

            // Compute clientDataHash = SHA256(nonce)
            let clientDataHash = Data(SHA256.hash(data: Data(nonce.utf8)))

            // Attest the key with retry (Apple network call, can be slow/flaky)
            var attestation: Data?
            var lastError: Error?

            // First attempt (no delay)
            do {
                attestation = try await service.attestKey(keyId, clientDataHash: clientDataHash)
            } catch {
                lastError = error
                // Retry up to 2 more times with backoff
                for delay in Self.attestRetryDelays {
                    try? await Task.sleep(nanoseconds: delay)
                    do {
                        attestation = try await service.attestKey(keyId, clientDataHash: clientDataHash)
                        lastError = nil
                        break
                    } catch {
                        lastError = error
                    }
                }
            }

            guard let attestationData = attestation else {
                if let error = lastError {
                    throw error
                }
                return nil
            }

            // Store for future sessions (attestation is reusable)
            store.setAttestation(attestationData)
            return attestationData.base64EncodedString()
        }
    }

    // MARK: - Assertion (per session)

    /// Generates a per-session assertion proving this request came from the attested device.
    /// This is fast (~50-100ms, local crypto only, no Apple network call).
    ///
    /// - Parameter nonce: The session nonce string from createSession
    /// - Returns: Base64-encoded assertion object, or nil
    func generateSessionAssertion(nonce: String) async throws -> String? {
        guard let keyId = store.keyId else {
            return nil
        }

        let nonceData = Data(nonce.utf8)
        let clientDataHash = Data(SHA256.hash(data: nonceData))

        // One assertion at a time on the install's key (the face capture, a
        // check-in and an address batch): the server needs the counter to rise.
        let service = self.service
        let assertion = try await store.serialized { try await service.generateAssertion(keyId, clientDataHash: clientDataHash) }
        return assertion.base64EncodedString()
    }

    /// EVIDENCE-v1 binding v2: an assertion over `clientData` (the evidence
    /// digest's 64 hex characters), clientDataHash = SHA256(UTF-8(clientData)),
    /// with the key the session's attestation registered.
    func generateAssertion(keyId: String, clientData: String) async throws -> String {
        let clientDataHash = Data(SHA256.hash(data: Data(clientData.utf8)))
        let service = self.service
        let assertion = try await store.serialized { try await service.generateAssertion(keyId, clientDataHash: clientDataHash) }
        return assertion.base64EncodedString()
    }

    // MARK: - Build web_integrity fields

    /// Returns the App Attest fields to merge into the web_integrity / channel_integrity metadata.
    /// Call this during metadata assembly, after receiving the session nonce.
    ///
    /// - Parameter sessionNonce: The nonce from createSession response
    /// - Returns: Dictionary of fields to merge into channel_integrity
    func getAttestFields(sessionNonce: String) async -> [String: Any] {
        var fields: [String: Any] = [
            "app_attest_supported": service.isSupported
        ]

        guard service.isSupported else {
            return fields
        }

        do {
            // Ensure key exists
            guard let keyId = try await ensureKeyExists() else {
                return fields
            }
            fields["app_attest_key_id"] = keyId

            // Get or create attestation (one-time, stored in keychain)
            if let attestation = try await attestKey(nonce: sessionNonce) {
                fields["app_attest_attestation"] = attestation
            }

            // Generate per-session assertion (counter N; the binding v2
            // assertion at upload is N+1, a check-in after the selfie N+2)
            if let assertion = try await generateSessionAssertion(nonce: sessionNonce) {
                fields["app_attest_assertion"] = assertion
            }

            fields["app_attest_nonce_used"] = sessionNonce

        } catch let error where isInvalidKey(error) {
            // The key was invalidated (reinstall, restore, etc.). Rotate it so
            // the NEXT session, and the next check-in, get a fresh one.
            rotateKey()
            print("[UseSense] App Attest key invalidated, rotated for next session: \(error.localizedDescription)")
        } catch {
            // Log but do not crash: the server will fall back to presence-based scoring
            print("[UseSense] App Attest error: \(error.localizedDescription)")
        }

        return fields
    }

    // MARK: - Key Rotation

    /// Clears stored key and attestation, forcing fresh generation on next use
    /// by the face capture and the check-in alike.
    func rotateKey() {
        store.reset()
    }
}
#endif
