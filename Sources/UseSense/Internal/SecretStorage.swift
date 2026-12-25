//
//  SecretStorage.swift
//  UseSense
//
//  A small Keychain item store, shared by the install's App Attest key
//  (AppAttestManager) and the optional UseSenseAddress module (its tokens
//  and queue key). The service name is the address module's, kept as it
//  was so existing items are still found.
//

import Foundation
#if canImport(Security)
import Security
#endif

/// Where the token bytes live. The Keychain in the app; memory in tests.
@_spi(UseSenseAddress) public protocol AddressSecretStorage: AnyObject {
    func read() -> Data?
    @discardableResult func write(_ data: Data) -> Bool
    func delete()
}

#if canImport(Security)
/// A generic password item, this device only, readable after first unlock.
@_spi(UseSenseAddress) public final class KeychainAddressSecretStorage: AddressSecretStorage {
    @_spi(UseSenseAddress) public static let service = "ai.usesense.address"
    @_spi(UseSenseAddress) public static let account = "observation-token"
    private let account: String

    @_spi(UseSenseAddress) public init(account: String = KeychainAddressSecretStorage.account) {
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
    @_spi(UseSenseAddress) public private(set) var lastStatus: OSStatus = errSecSuccess

    @_spi(UseSenseAddress) public func read() -> Data? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        lastStatus = SecItemCopyMatching(query as CFDictionary, &result)
        return lastStatus == errSecSuccess ? result as? Data : nil
    }

    @discardableResult
    @_spi(UseSenseAddress) public func write(_ data: Data) -> Bool {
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

    @_spi(UseSenseAddress) public func delete() {
        lastStatus = SecItemDelete(baseQuery as CFDictionary)
    }
}
#endif

/// A storage that lives in memory, for tests.
@_spi(UseSenseAddress) public final class InMemoryAddressSecretStorage: AddressSecretStorage {
    @_spi(UseSenseAddress) public private(set) var data: Data?
    @_spi(UseSenseAddress) public init() {}
    @_spi(UseSenseAddress) public func read() -> Data? { data }
    @discardableResult @_spi(UseSenseAddress) public func write(_ data: Data) -> Bool { self.data = data; return true }
    @_spi(UseSenseAddress) public func delete() { data = nil }
}

