//
//  AddressTokenStore.swift
//  UseSense
//
//  The address module's observation token (SDK-8, API-11), kept in the
//  Keychain and nowhere else: never in UserDefaults, a file or a log.
//
//  One token per device: the newest one stored replaces the last. It is
//  readable after the first unlock (a later background launch must reach it)
//  and never leaves this device in a backup.
//

import Foundation
#if canImport(Security)
import Security
#endif

/// A token for one window (or, outside a window, one claim), as the server
/// issued it.
struct AddressToken: Codable, Equatable {
    /// `obs_...` or `adt_...`, sent as `Authorization: Bearer`.
    let token: String
    /// `observation` (one window) or `address` (one claim), as the exchange
    /// said. Nil for a token stored before the field existed.
    var tokenType: String? = nil
    var windowId: String?
    var claimId: String?
    /// When the server says it expires. Nil: the server did not say, and the
    /// token is kept until the server refuses it.
    var expiresAt: Date?
    /// When this device first held a token for this window. The first
    /// evening reminder (NT-FIRST-EVENING) is on this day.
    var firstSeenAt: Date
    /// The API the token belongs to.
    var apiBaseURL: String

    /// An observation token is the window's token. A token stored without a
    /// type but with a window is one too.
    var isObservation: Bool { tokenType == "observation" || (tokenType == nil && windowId != nil) }

    func isExpired(now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= now
    }
}

/// Where the token bytes live. The Keychain in the app; memory in tests.
protocol AddressSecretStorage: AnyObject {
    func read() -> Data?
    @discardableResult func write(_ data: Data) -> Bool
    func delete()
}

#if canImport(Security)
/// A generic password item, this device only, readable after first unlock.
final class KeychainAddressSecretStorage: AddressSecretStorage {
    static let service = "ai.usesense.address"
    static let account = "observation-token"
    private let account: String

    init(account: String = KeychainAddressSecretStorage.account) {
        self.account = account
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
    }

    /// The last status SecItem returned, for tests that must skip where the
    /// test runner has no Keychain access.
    private(set) var lastStatus: OSStatus = errSecSuccess

    func read() -> Data? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        lastStatus = SecItemCopyMatching(query as CFDictionary, &result)
        return lastStatus == errSecSuccess ? result as? Data : nil
    }

    @discardableResult
    func write(_ data: Data) -> Bool {
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        lastStatus = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
        if lastStatus == errSecItemNotFound {
            var add = baseQuery
            add.merge(update) { $1 }
            lastStatus = SecItemAdd(add as CFDictionary, nil)
        }
        return lastStatus == errSecSuccess
    }

    func delete() {
        lastStatus = SecItemDelete(baseQuery as CFDictionary)
    }
}
#endif

#if canImport(Security)
/// The exchange's `binding` for a native app with no device key yet: a
/// random id made once per install and kept in the Keychain, so repeating an
/// exchange from this app returns the same token (API-20).
enum AddressBinding {
    static let account = "exchange-binding"

    static func id(storage: AddressSecretStorage = KeychainAddressSecretStorage(account: account)) -> String {
        if let data = storage.read(), let id = String(data: data, encoding: .utf8), isValid(id) { return id }
        let id = UUID().uuidString.lowercased()
        storage.write(Data(id.utf8))
        return id
    }

    /// The contract: 8 to 128 safe characters.
    static func isValid(_ id: String) -> Bool {
        (8...128).contains(id.count) && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
    }
}
#endif

/// A storage that lives in memory, for tests.
final class InMemoryAddressSecretStorage: AddressSecretStorage {
    private(set) var data: Data?
    func read() -> Data? { data }
    func write(_ data: Data) -> Bool { self.data = data; return true }
    func delete() { data = nil }
}

final class AddressTokenStore {
    private let storage: AddressSecretStorage
    private let now: () -> Date

    init(storage: AddressSecretStorage, now: @escaping () -> Date = Date.init) {
        self.storage = storage
        self.now = now
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// The token held, or nil. An expired token is deleted, not returned.
    func load() -> AddressToken? {
        guard let data = storage.read(), let token = try? Self.decoder.decode(AddressToken.self, from: data) else { return nil }
        if token.isExpired(now: now()) {
            storage.delete()
            return nil
        }
        return token
    }

    /// Stores `token`. A token for the window already held keeps the day the
    /// window was first seen. An address token never replaces a window's
    /// observation token that is still valid: the window's token is the one
    /// the progress screen, reminders and check-ins need.
    @discardableResult
    func save(_ token: AddressToken) -> AddressToken {
        var next = token
        if let held = load() {
            if held.isObservation && !token.isObservation { return held }
            if held.windowId != nil, held.windowId == token.windowId {
                next.firstSeenAt = min(held.firstSeenAt, token.firstSeenAt)
            }
        }
        if let data = try? Self.encoder.encode(next) { storage.write(data) }
        return next
    }

    func clear() {
        storage.delete()
    }
}
