//
//  AddressTokenStore.swift
//  UseSense
//
//  The address module's observation token (SDK-8, API-11), kept in the
//  Keychain and nowhere else: never in UserDefaults, a file or a log.
//
//  One token per window: a link for another window is stored beside the
//  one held, never over it, and the progress screen switches to it only
//  when the person says so. Readable after the first unlock (a later
//  background launch must reach it) and never leaves this device in a
//  backup.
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
    /// Whose address this is, from the window's progress (R12): the claimed
    /// address's short form and the operator's display name. Never the
    /// street or a position. Nil until the progress has said.
    var subjectArea: String? = nil
    var subjectRegion: String? = nil
    var operatorName: String? = nil
    /// The Place's IANA time zone (the window's), from its prompts. Quiet
    /// hours and the reminders scheduled on this phone use it. Nil until a
    /// prompt has said; then the phone's own zone is used.
    var placeTimeZone: String? = nil
    /// What a claim's link asks, from the exchange's `requested` (Phases 4
    /// and 5): `check_in`, `bill` (which_is_right), `elsewhere` (a kind this
    /// SDK does not take: re_enter_address, document, agent_visit), or
    /// `done` when the request is no longer open. Nil: the link's action.
    var requested: String? = nil
    /// The exchange's `purpose` for a claim's token (`evidence_request`,
    /// `dispute`, `monitoring`, `operator`). Only a `dispute` token may
    /// open a dispute on the claim's route.
    var purpose: String? = nil

    /// One entry per window; a claim's token, which has no window, by claim.
    var key: String { windowId.map { "window:\($0)" } ?? "claim:\(claimId ?? token)" }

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

    /// Forgets this install's id (`UseSenseAddress.clear()`): the next
    /// exchange makes a new one.
    static func reset(storage: AddressSecretStorage = KeychainAddressSecretStorage(account: account)) {
        storage.delete()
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

/// What the Keychain item holds: every token this device has, and which
/// one the progress screen shows.
struct AddressTokenWallet: Codable, Equatable {
    var tokens: [AddressToken] = []
    var activeKey: String?
}

final class AddressTokenStore {
    private let storage: AddressSecretStorage
    private let now: () -> Date
    private let lock = NSLock()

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

    /// The wallet as stored. A single token stored by an earlier build is
    /// read as a wallet holding it, active.
    private func readWallet() -> AddressTokenWallet {
        guard let data = storage.read() else { return AddressTokenWallet() }
        if let wallet = try? Self.decoder.decode(AddressTokenWallet.self, from: data) { return wallet }
        if let single = try? Self.decoder.decode(AddressToken.self, from: data) {
            return AddressTokenWallet(tokens: [single], activeKey: single.key)
        }
        return AddressTokenWallet()
    }

    private func writeWallet(_ wallet: AddressTokenWallet) {
        if wallet.tokens.isEmpty {
            storage.delete()
        } else if let data = try? Self.encoder.encode(wallet) {
            storage.write(data)
        }
    }

    private func locked<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    /// Every token held that has not expired.
    func all() -> [AddressToken] {
        locked { readWallet().tokens.filter { !$0.isExpired(now: now()) } }
    }

    /// The token the progress screen shows: the active one, else (none
    /// chosen, or it expired) the first window's token held, else any.
    /// Reading never deletes: an expired token is only skipped here, and
    /// `removeExpired` takes it out (so its reminders go with it).
    func load() -> AddressToken? {
        locked {
            let wallet = readWallet()
            let valid = wallet.tokens.filter { !$0.isExpired(now: now()) }
            if let key = wallet.activeKey, let active = valid.first(where: { $0.key == key }) { return active }
            return valid.first(where: \.isObservation) ?? valid.first
        }
    }

    /// The window's token, if this device holds one that has not expired.
    func load(windowId: String) -> AddressToken? {
        all().first { $0.windowId == windowId }
    }

    /// Stores `token` beside the others. A token for a window already held
    /// replaces that window's entry and keeps the day it was first seen and
    /// whose address it is. It becomes the one shown only when nothing
    /// valid is shown yet: a link for another window never takes over by
    /// itself (the person confirms the switch), and a claim's address token
    /// never takes over from a window's observation token.
    @discardableResult
    func save(_ token: AddressToken) -> AddressToken {
        locked {
            var wallet = readWallet()
            var next = token
            if let i = wallet.tokens.firstIndex(where: { $0.key == token.key }) {
                let held = wallet.tokens[i]
                if !held.isExpired(now: now()) { next.firstSeenAt = min(held.firstSeenAt, token.firstSeenAt) }
                next.subjectArea = token.subjectArea ?? held.subjectArea
                next.subjectRegion = token.subjectRegion ?? held.subjectRegion
                next.operatorName = token.operatorName ?? held.operatorName
                next.placeTimeZone = token.placeTimeZone ?? held.placeTimeZone
                wallet.tokens[i] = next
            } else {
                wallet.tokens.append(next)
            }
            let activeValid = wallet.activeKey.flatMap { key in wallet.tokens.first { $0.key == key } }.map { !$0.isExpired(now: now()) } ?? false
            if !activeValid { wallet.activeKey = next.key }
            writeWallet(wallet)
            return next
        }
    }

    /// Makes the window's token the one shown. False when none is held.
    @discardableResult
    func activate(windowId: String) -> Bool {
        locked {
            var wallet = readWallet()
            guard let token = wallet.tokens.first(where: { $0.windowId == windowId && !$0.isExpired(now: now()) }) else { return false }
            wallet.activeKey = token.key
            writeWallet(wallet)
            return true
        }
    }

    /// Records whose address a window is (R12), from its progress.
    func annotate(windowId: String, area: String? = nil, region: String? = nil, operatorName: String? = nil, placeTimeZone: String? = nil) {
        locked {
            var wallet = readWallet()
            guard let i = wallet.tokens.firstIndex(where: { $0.windowId == windowId }) else { return }
            if let area { wallet.tokens[i].subjectArea = area }
            if let region { wallet.tokens[i].subjectRegion = region }
            if let operatorName { wallet.tokens[i].operatorName = operatorName }
            if let placeTimeZone { wallet.tokens[i].placeTimeZone = placeTimeZone }
            writeWallet(wallet)
        }
    }

    /// Removes one token (the server refused it, or the window ended).
    @discardableResult
    func remove(_ token: AddressToken) -> AddressToken? {
        locked {
            var wallet = readWallet()
            guard let i = wallet.tokens.firstIndex(where: { $0.key == token.key }) else { return nil }
            let removed = wallet.tokens.remove(at: i)
            if wallet.activeKey == removed.key { wallet.activeKey = nil }
            writeWallet(wallet)
            return removed
        }
    }

    /// Deletes every expired token and returns them, so the caller can
    /// cancel what they left behind.
    func removeExpired() -> [AddressToken] {
        locked {
            var wallet = readWallet()
            let expired = wallet.tokens.filter { $0.isExpired(now: now()) }
            guard !expired.isEmpty else { return [] }
            wallet.tokens.removeAll { $0.isExpired(now: now()) }
            if let key = wallet.activeKey, !wallet.tokens.contains(where: { $0.key == key }) { wallet.activeKey = nil }
            writeWallet(wallet)
            return expired
        }
    }

    /// Removes every token.
    func clear() {
        locked { storage.delete() }
    }
}
