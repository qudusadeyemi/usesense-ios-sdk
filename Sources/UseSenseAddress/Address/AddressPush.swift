//
//  AddressPush.swift
//  UseSenseAddress
//
//  Hosted push (optional): when the organisation added its APNs key in
//  Sense, Sense pushes address messages straight to the app. The app hands
//  the SDK its device token; the SDK registers it for every address check
//  this phone holds, and again whenever a new one starts.
//
//  A Sense push carries its fields under `usesense` in the payload:
//  notification_id, template, window_id, claim_id, visit_id, expires_at.
//

import Foundation

struct AddressPushDevice: Equatable {
    /// Lowercase hex of the APNs device token.
    let token: String
    /// "sandbox" for a development-signed build, "production" otherwise.
    let apnsEnvironment: String

    static func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    /// Reads `aps-environment` from the build's provisioning profile: App
    /// Store builds carry none and use production; a development profile
    /// says "development", which is the APNs sandbox.
    static func detectEnvironment(profile: Data? = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision").flatMap { try? Data(contentsOf: $0) }) -> String {
        guard let profile, let text = String(data: profile, encoding: .isoLatin1),
              let key = text.range(of: "<key>aps-environment</key>") else { return "production" }
        let rest = text[key.upperBound...].prefix(120)
        return rest.contains("<string>development</string>") ? "sandbox" : "production"
    }
}

enum AddressPushPayload {
    /// The prompt a tapped Sense push stands for. Nil for anyone else's push.
    static func prompt(fromUserInfo info: [AnyHashable: Any]) -> AddressPrompt? {
        guard let data = info["usesense"] as? [String: Any] else { return nil }
        func s(_ k: String) -> String? { (data[k] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        guard let id = s("notification_id") else { return nil }
        return AddressPrompt(notificationId: id, action: nil, windowId: s("window_id"), claimId: s("claim_id"),
                             exchangeCode: nil, scheme: nil, visitId: s("visit_id"))
    }
    /// The server's nightly silent wake (passive route): `{aps: {content-available: 1}, usesense: {kind: observation_wake}}`.
    static func isWake(_ info: [AnyHashable: Any]) -> Bool {
        (info["usesense"] as? [String: Any])?["kind"] as? String == "observation_wake"
    }
}

/// Where the token handed to `setPushToken` is kept between launches, so a
/// window adopted later is registered too.
enum AddressPushTokenStore {
    static let key = "ai.usesense.address.push-token"
    static var defaults: UserDefaults = .standard

    static func load() -> AddressPushDevice? {
        guard let d = defaults.dictionary(forKey: key), let t = d["token"] as? String, let e = d["env"] as? String else { return nil }
        return AddressPushDevice(token: t, apnsEnvironment: e)
    }

    static func save(_ device: AddressPushDevice?) {
        guard let device else { defaults.removeObject(forKey: key); return }
        defaults.set(["token": device.token, "env": device.apnsEnvironment], forKey: key)
    }
}
