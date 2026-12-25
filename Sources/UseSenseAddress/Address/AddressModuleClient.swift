//
//  AddressModuleClient.swift
//  UseSenseAddress
//
//  The address module's routes, called with the observation token (16.1:
//  `Authorization: Bearer obs_...`), never the run's SDK token:
//
//    POST /v1/address/tokens/exchange                 swap a deep link's code (API-20)
//    GET  /v1/address/windows/{id}/progress           the progress screen (16.4)
//    POST /v1/address/windows/{id}/check-ins/init-session  a check-in's face session
//    POST /v1/address/windows/{id}/check-ins          the check-in (contract)
//    POST /v1/address/windows/{id}/consents           a withdrawal (16.3)
//    POST /v1/address/windows/{id}/stop               the customer stops (16.3)
//
//  Every write carries an Idempotency-Key (API-3).
//

import Foundation
@_spi(UseSenseAddress) import UseSenseSDK
#if canImport(CryptoKit)
import CryptoKit
#endif

/// The host app's own deep-link scheme for prompt links (contract D2: a
/// scheme per app; there is no shared one). The same value the organisation
/// set as `deep_link_scheme`; the host registers it as a URL type.
enum AddressDeepLinkScheme {
    /// Schemes the contract refuses for an organisation, so the SDK refuses
    /// them too.
    static let reserved: Set<String> = [
        "usesense-address", "http", "https", "file", "ftp", "mailto", "tel", "telprompt", "sms", "facetime",
        "facetime-audio", "maps", "itms", "itms-apps", "itms-services", "market", "intent", "content", "android-app",
        "javascript", "data", "about", "blob", "ws", "wss", "geo", "shareddocuments", "prefs", "app-settings", "usesense",
    ]

    /// Lowercase, 3 to 64 characters, a letter first, then a-z, 0-9, +, .
    /// or -; none of the reserved ones, `x-apple-*` or `usesense-*`.
    static func isValid(_ scheme: String) -> Bool {
        guard (3...64).contains(scheme.count), let first = scheme.first, first.isASCII, first.isLowercase, first.isLetter else { return false }
        guard scheme.allSatisfy({ $0.isASCII && ($0.isLowercase || $0.isNumber || "+.-".contains($0)) }) else { return false }
        if reserved.contains(scheme) || scheme.hasPrefix("x-apple-") || scheme.hasPrefix("usesense-") { return false }
        return true
    }

    /// The scheme a configure call names, lowercased (URL schemes are not
    /// case sensitive), or nil when it is not one the contract allows.
    static func normalised(_ scheme: String) -> String? {
        let s = scheme.trimmingCharacters(in: .whitespaces).lowercased()
        return isValid(s) ? s : nil
    }

    private static let lock = NSLock()
    private static var stored: String?

    /// Set by `AddressCheck.configure`. Readable from any thread.
    static var configured: String? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// A deep link from a prompt: `<host scheme>://prompt?n=&a=&w=&c=&code=`
/// (notifications/relay.ts buildDeepLink). Only ids and a one-time code.
struct AddressPrompt: Equatable {
    /// The scheme of the links the SDK puts in its own local notifications.
    /// They never leave the notification's userInfo, are never opened by
    /// the system and are read only by `handle(notificationResponse:)`.
    static let localScheme = "usesense-local-prompt"

    let notificationId: String?
    let action: String?
    let windowId: String?
    let claimId: String?
    /// API-20: a one-time exchange code, swapped for a token. Never a token.
    let exchangeCode: String?
    /// The scheme the link arrived on, lowercased. The exchange carries it
    /// (D2: a code is bound to the scheme it was issued under).
    var scheme: String? = nil
    /// `v=`: the agent visit a NT-VISIT-* link is about.
    var visitId: String? = nil

    /// A link on the host's scheme. Nil for any other scheme (including
    /// any scheme at all when none is configured), another host, or a link
    /// that names nothing.
    static func parse(_ url: URL, scheme expected: String?) -> AddressPrompt? {
        guard let expected, let scheme = url.scheme?.lowercased(), scheme == expected.lowercased() else { return nil }
        return parseAny(url, scheme: scheme)
    }

    /// A link the SDK put in one of its own local notifications.
    static func parseLocal(_ url: URL) -> AddressPrompt? {
        guard url.scheme?.lowercased() == localScheme else { return nil }
        return parseAny(url, scheme: nil)
    }

    private static func parseAny(_ url: URL, scheme: String?) -> AddressPrompt? {
        guard url.host?.lowercased() == "prompt",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        func value(_ name: String) -> String? {
            guard let v = items.first(where: { $0.name == name })?.value?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
            return v
        }
        let prompt = AddressPrompt(
            notificationId: value("n"), action: value("a"), windowId: value("w"), claimId: value("c"), exchangeCode: value("code"),
            scheme: scheme, visitId: value("v")
        )
        // A link that names nothing is not ours to act on.
        if prompt.notificationId == nil && prompt.windowId == nil && prompt.claimId == nil && prompt.exchangeCode == nil { return nil }
        return prompt
    }

    /// The link a local notification carries. Never a code.
    static func link(notificationId: String, action: String, windowId: String?) -> URL {
        var c = URLComponents()
        c.scheme = localScheme
        c.host = "prompt"
        var items = [URLQueryItem(name: "n", value: notificationId), URLQueryItem(name: "a", value: action)]
        if let windowId { items.append(URLQueryItem(name: "w", value: windowId)) }
        c.queryItems = items
        return c.url!
    }
}

/// The progress view (16.4), read defensively: every field optional.
struct AddressProgress: Equatable {
    struct Day: Equatable {
        let date: String
        let state: String
        let firstInside: String?
        let lastInside: String?
        let observations: Int?
        let reason: String?
    }
    struct NextAction: Equatable {
        struct Slot: Equatable {
            let opensAt: Date
            let closesAt: Date?
        }
        let kind: String
        let opensAt: Date?
        let closesAt: Date?
        let availableNow: Bool
        /// Phase 2b: the door scan block, when the server offers one here.
        var scan: Data? = nil
        /// `upcoming_slots` (check_in only): every check-in slot still to
        /// end on the window's remaining dates, sorted, at most 14. Nil from
        /// a server that does not send it.
        var upcomingSlots: [Slot]? = nil

        /// The slots to remind about: `upcoming_slots`, else the next one.
        var slots: [Slot] {
            if let upcomingSlots { return upcomingSlots }
            return opensAt.map { [Slot(opensAt: $0, closesAt: closesAt)] } ?? []
        }
    }

    let windowId: String
    let profile: String
    let route: String?
    let state: String
    let unitsConfirmed: Int
    let unitsNeeded: Int
    let days: [Day]
    let endsAt: Date?
    let extended: Bool
    let healthState: String?
    let lastReadingAt: Date?
    let nextAction: NextAction
    let headlineKey: String?
    let stopCode: String?
    /// Whose address this is (R12): the claimed address's short form and the
    /// operator's display name. Optional: a server before R12 sends neither.
    var subjectArea: String? = nil
    var subjectRegion: String? = nil
    var operatorName: String? = nil

    var isEnded: Bool { state == "ended" }

    static func date(_ v: Any?) -> Date? {
        guard let s = v as? String else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    static func decode(_ json: Any) -> AddressProgress? {
        guard let r = json as? [String: Any], let windowId = r["window_id"] as? String else { return nil }
        let units = r["units"] as? [String: Any] ?? [:]
        let health = r["health"] as? [String: Any] ?? [:]
        let next = r["next_action"] as? [String: Any] ?? [:]
        let subject = r["subject_address"] as? [String: Any] ?? [:]
        func text(_ v: Any?) -> String? {
            guard let s = (v as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return s
        }
        return AddressProgress(
            windowId: windowId,
            profile: (r["profile"] as? String) ?? "home",
            route: r["route"] as? String,
            state: (r["state"] as? String) ?? "observing",
            unitsConfirmed: (units["confirmed"] as? NSNumber)?.intValue ?? 0,
            unitsNeeded: (units["needed"] as? NSNumber)?.intValue ?? 0,
            days: (r["days"] as? [[String: Any]] ?? []).compactMap { d in
                guard let date = d["date"] as? String else { return nil }
                return Day(
                    date: date,
                    state: (d["state"] as? String) ?? "pending",
                    firstInside: d["first_inside"] as? String,
                    lastInside: d["last_inside"] as? String,
                    observations: (d["observations"] as? NSNumber)?.intValue,
                    reason: d["reason"] as? String
                )
            },
            endsAt: date(r["ends_at"]),
            extended: (r["extended"] as? Bool) ?? false,
            healthState: health["state"] as? String,
            lastReadingAt: date(health["last_reading_at"]),
            nextAction: NextAction(
                kind: (next["kind"] as? String) ?? "none",
                opensAt: date(next["opens_at"]),
                closesAt: date(next["closes_at"]),
                availableNow: (next["available_now"] as? Bool) ?? false,
                scan: UseSenseDoorScan.block(next["scan"]),
                upcomingSlots: (next["upcoming_slots"] as? [Any]).map { list in
                    list.compactMap { item -> NextAction.Slot? in
                        guard let o = item as? [String: Any], let opens = date(o["opens_at"]) else { return nil }
                        return NextAction.Slot(opensAt: opens, closesAt: date(o["closes_at"]))
                    }.sorted { $0.opensAt < $1.opensAt }
                }
            ),
            headlineKey: r["headline_key"] as? String,
            stopCode: r["stop_code"] as? String,
            subjectArea: text(subject["area"]),
            subjectRegion: text(subject["region"]),
            operatorName: text(r["operator_name"])
        )
    }
}

/// A prompt the server holds for this phone to show
/// (`GET /v1/address/windows/:id/prompts`): `{notification_id, template,
/// title, body, actions: [{id, label}], expires_at, time_zone}`.
struct AddressLocalPrompt: Equatable {
    struct Action: Equatable {
        let id: String
        let label: String
    }
    let notificationId: String
    let template: String
    let title: String
    let body: String
    let actions: [Action]
    let expiresAt: Date?
    /// The Place's IANA zone. Quiet hours (NT-4) are the Place's, not the
    /// phone's.
    let timeZone: String?

    var zone: TimeZone? { timeZone.flatMap(TimeZone.init(identifier:)) }

    static func decode(_ raw: Any?) -> [AddressLocalPrompt] {
        guard let r = raw as? [String: Any], let list = r["prompts"] as? [[String: Any]] else { return [] }
        return list.compactMap { p in
            guard let id = p["notification_id"] as? String, !id.isEmpty else { return nil }
            return AddressLocalPrompt(
                notificationId: id,
                template: (p["template"] as? String) ?? "",
                title: (p["title"] as? String) ?? "",
                body: (p["body"] as? String) ?? "",
                actions: (p["actions"] as? [[String: Any]] ?? []).compactMap { a in
                    guard let id = a["id"] as? String else { return nil }
                    return Action(id: id, label: (a["label"] as? String) ?? id)
                },
                expiresAt: AddressProgress.date(p["expires_at"]),
                timeZone: CheckInCapture.text(p["time_zone"])
            )
        }
    }
}

final class AddressModuleClient: @unchecked Sendable {
    typealias Fetcher = FlowsClient.Fetcher

    let baseURL: URL
    private let fetcher: Fetcher
    /// The upload transport (UPLOAD-v1): real byte progress by default, the
    /// fetcher as it is in tests.
    private let uploadHTTP: UploadHTTP

    init(baseURL: URL, fetcher: Fetcher? = nil) {
        self.baseURL = baseURL
        self.fetcher = fetcher ?? { try await FlowsClient.defaultSession.data(for: $0) }
        self.uploadHTTP = fetcher.map { FetcherUploadHTTP($0) } ?? URLSessionUploadHTTP.shared
    }

    private func request(_ method: String, _ path: String, token: String?, body: [String: Any]? = nil, idempotencyKey: String? = nil) throws -> URLRequest {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = path
        var r = URLRequest(url: components.url!)
        r.httpMethod = method
        r.timeoutInterval = FlowsClient.requestTimeout
        r.setValue("UseSense-iOS-SDK/\(UseSense.version)", forHTTPHeaderField: "User-Agent")
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body {
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        if method == "POST" { r.setValue(idempotencyKey ?? UUID().uuidString.lowercased(), forHTTPHeaderField: "Idempotency-Key") }
        return r
    }

    private func send(_ request: URLRequest) async throws -> Any? {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await fetcher(request)
        } catch {
            throw FlowError(code: .networkUnavailable, message: error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else { throw FlowError(code: .unknown, message: "Non-HTTP response") }
        return try Self.interpret(data: data, http: http)
    }

    /// A JSON answer (nil when empty), or the server's error as a FlowError.
    static func interpret(data: Data, http: HTTPURLResponse) throws -> Any? {
        if (200..<300).contains(http.statusCode) {
            return data.isEmpty ? nil : try? JSONSerialization.jsonObject(with: data)
        }
        let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let code = envelope?["code"] as? String
        let message = (envelope?["error"] as? String) ?? "Request failed with status \(http.statusCode)"
        // 410 code_invalid (API-20) and window_ended are not the transport's
        // fault: keep the server's code for the screen.
        if http.statusCode == 410 { throw FlowError(code: .tokenInvalid, message: message, serverCode: code) }
        // 422 invalid_input (recapture): details.errors as [field_key: message].
        var details: [String: String] = [:]
        for e in (envelope?["details"] as? [String: Any])?["errors"] as? [[String: Any]] ?? [] {
            if let k = e["field_key"] as? String, let m = e["message"] as? String { details[k] = m }
        }
        throw FlowsClient.translate(status: http.statusCode, code: code, message: message, details: details)
    }

    /// The same code always gets the same key, so a retry after a lost
    /// response is the same request (API-20 returns the same token).
    static func exchangeIdempotencyKey(_ code: String) -> String {
        #if canImport(CryptoKit)
        let digest = SHA256.hash(data: Data(code.utf8))
        return "exchange-" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        #else
        return "exchange-" + UUID().uuidString.lowercased()
        #endif
    }

    /// Swaps a one-time code for a token (contract: `{code, binding, scheme}` in,
    /// `{token, token_type, window_id?, claim_id?, expires_at,
    /// attestation_tier}` out). The token is read from `token` only.
    func exchange(code: String, binding: String, prompt: AddressPrompt, now: Date = Date()) async throws -> AddressToken {
        var body: [String: Any] = ["code": code, "binding": binding]
        // D2: the scheme the link arrived on; a code is bound to it.
        if let scheme = prompt.scheme { body["scheme"] = scheme }
        let r = try request("POST", "/v1/address/tokens/exchange", token: nil, body: body, idempotencyKey: Self.exchangeIdempotencyKey(code))
        guard let json = try await send(r) as? [String: Any],
              let token = json["token"] as? String, !token.isEmpty else {
            throw FlowError(code: .unknown, message: "Malformed token exchange response")
        }
        let type = json["token_type"] as? String
        let subject = json["subject_address"] as? [String: Any]
        return AddressToken(
            token: token,
            tokenType: type,
            // A window's id belongs only to an observation token.
            windowId: (json["window_id"] as? String) ?? (type == "address" ? nil : prompt.windowId),
            claimId: (json["claim_id"] as? String) ?? prompt.claimId,
            expiresAt: AddressProgress.date(json["expires_at"]),
            firstSeenAt: now,
            apiBaseURL: baseURL.absoluteString,
            // Whose address this is, so a claim's screen can say so (R12).
            subjectArea: CheckInCapture.text(subject?["area"]),
            subjectRegion: CheckInCapture.text(subject?["region"]),
            operatorName: CheckInCapture.text(json["operator_name"]),
            placeTimeZone: nil,
            requested: Self.requestedTask(json["requested"] as? [String: Any]),
            purpose: json["purpose"] as? String
        )
    }

    /// The exchange's `requested: {kind, state}` as the claim screen's task.
    static func requestedTask(_ r: [String: Any]?) -> String? {
        guard let kind = r?["kind"] as? String else { return nil }
        if let state = r?["state"] as? String, state != "open" { return "done" }
        if r?["visit_id"] is String { return "booked" }
        switch kind {
        case "agent_visit": return "visit"
        case "check_in", "document": return kind
        case "which_is_right": return "bill"
        case "re_enter_address": return "reenter"
        default: return "elsewhere"
        }
    }

    private static func windowPath(_ windowId: String, _ suffix: String) -> String {
        let id = windowId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? windowId
        return "/v1/address/windows/\(id)\(suffix)"
    }

    /// `caps`: what this install can do (`?caps=`, as the run's routes),
    /// so the server offers the door scan only to a phone that announced
    /// `door_scan_v1` (Phase 2b contract section 6).
    func progress(token: AddressToken, caps: [String] = FlowRunnerCapability.current) async throws -> AddressProgress {
        guard let windowId = token.windowId else { throw FlowError(code: .unknown, message: "No window") }
        var r = try request("GET", Self.windowPath(windowId, "/progress"), token: token.token)
        if var c = r.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }) {
            c.queryItems = [URLQueryItem(name: "caps", value: caps.joined(separator: ","))]
            r.url = c.url
        }
        r.setValue(ClientDevice.header, forHTTPHeaderField: "X-UseSense-Device")
        guard let json = try await send(r), let progress = AddressProgress.decode(json) else {
            throw FlowError(code: .unknown, message: "Malformed progress")
        }
        return progress
    }

    /// The prompts the server holds for this window. Taking them marks them
    /// delivered on the server, so they are shown at once.
    func prompts(token: AddressToken) async throws -> [AddressLocalPrompt] {
        guard let windowId = token.windowId else { return [] }
        return AddressLocalPrompt.decode(try await send(try request("GET", Self.windowPath(windowId, "/prompts"), token: token.token)))
    }

    /// NT-2: a prompt was opened (`how: "opened"`), so the server stops its
    /// other channels.
    func promptHandled(token: AddressToken, notificationId: String, how: String = "opened") async throws {
        guard let windowId = token.windowId else { return }
        let id = notificationId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? notificationId
        _ = try await send(try request("POST", Self.windowPath(windowId, "/prompts/\(id)/handled"), token: token.token, body: ["how": how]))
    }

    /// Hosted push: this phone's push token, registered for the window's
    /// person (`PUT .../push-token`). The organisation's own APNs key sends.
    func registerPush(token: AddressToken, device: AddressPushDevice) async throws {
        guard let windowId = token.windowId else { return }
        var body: [String: Any] = ["platform": "ios", "token": device.token]
        body["apns_environment"] = device.apnsEnvironment
        _ = try await send(try request("PUT", Self.windowPath(windowId, "/push-token"), token: token.token, body: body))
    }

    /// Withdraws one purpose (PR-2: the others are untouched).
    func withdraw(token: AddressToken, purpose: String, textVersion: String?) async throws {
        guard let windowId = token.windowId else { return }
        let body: [String: Any] = [
            "purpose": purpose, "action": "withdrawn",
            "text_version": textVersion ?? "ios-collected-1", "locale": AddressConsent.locale,
            "screen_id": "ios/address/whats-collected",
        ]
        _ = try await send(try request("POST", Self.windowPath(windowId, "/consents"), token: token.token, body: body))
    }

    // MARK: Check-in out of a run (contract)

    /// The check-in's face session. Same shape as the in-run init-session;
    /// `environment` when the server includes it, for the capture's routing.
    /// The server code given to a window init-session that names no
    /// environment. The capture cannot be routed without one, so it is an
    /// error, never a guess at production.
    static let missingEnvironmentCode = "environment_missing"

    /// The check-in's face session, its environment, and (D1, a native
    /// client) the attestation nonce bound to that session.
    struct CheckInSessionStart {
        let session: CreateSessionResponse
        let environment: String
        let attestationNonce: String?
        let attestationNonceExpiresAt: Date?
    }

    func checkInInitSession(token: AddressToken) async throws -> CheckInSessionStart {
        guard let windowId = token.windowId else { throw FlowError(code: .unknown, message: "No window") }
        let r = try request("POST", Self.windowPath(windowId, "/check-ins/init-session"), token: token.token, body: ["purpose": CheckInCapture.purpose])
        let json = try await send(r)
        guard let environment = (json as? [String: Any])?["environment"] as? String,
              environment == "sandbox" || environment == "production" else {
            throw FlowError(code: .providerUnavailable, message: "The check-in session named no environment", serverCode: Self.missingEnvironmentCode)
        }
        let body = json as? [String: Any]
        return CheckInSessionStart(
            session: try FlowsClient.decodeInitSession(json),
            environment: environment,
            attestationNonce: CheckInCapture.text(body?["attestation_nonce"]),
            attestationNonceExpiresAt: CheckInCapture.date(body?["attestation_nonce_expires_at"])
        )
    }

    /// D1: registers the check-in's App Attest key with the window's
    /// organisation.
    func registerAppAttestKey(token: AddressToken, keyId: String, attestation: String) async throws {
        guard let windowId = token.windowId else { return }
        _ = try await send(try request("POST", Self.windowPath(windowId, "/attestation/app-attest-key"), token: token.token,
                                       body: CheckInAttestation.registrationBody(keyId: keyId, attestation: attestation)))
    }

    /// The check-in: exactly `{burst, session_id}`. The server answers
    /// `{result, unit_date?, message_key}`.
    func submitCheckIn(token: AddressToken, inputs: [String: Any]) async throws -> CheckInResult {
        guard let windowId = token.windowId else { throw FlowError(code: .unknown, message: "No window") }
        let r = try request("POST", Self.windowPath(windowId, "/check-ins"), token: token.token, body: inputs)
        guard let result = CheckInResult.decode(try await send(r)) else {
            throw FlowError(code: .unknown, message: "Malformed check-in response")
        }
        return result
    }

    /// A grant made on our own screen out of a run (16.3 window consents).
    func grant(token: AddressToken, purpose: AddressConsent.Purpose) async throws {
        guard let windowId = token.windowId else { return }
        _ = try await send(try request("POST", Self.windowPath(windowId, "/consents"), token: token.token, body: AddressConsent.body(purpose)))
    }

    // MARK: Door capture out of a run (Phase 2b contract section 6)

    /// A frontage photo: multipart, the image in part `file` and the field
    /// `captureMethod` (`camera`). Answers `{document_id}`.
    func frontageUpload(token: AddressToken, jpeg: Data, captureMethod: String, item: UploadItem? = nil) async throws -> (id: String, seen: String?) {
        let answer = try await multipart(Self.windowPath(token.windowId ?? "", "/frontage-uploads"), token: token, jpeg: jpeg, fields: [("captureMethod", captureMethod)],
                                         name: "frontage", item: item, kind: .doorPhoto) as? [String: Any]
        guard let id = answer?["document_id"] as? String else {
            throw FlowError(code: .unknown, message: "Malformed upload response")
        }
        return (id, DoorPhotoCapture.seen(answer?["vision"]))
    }

    /// A JPEG in part `file` after `fields`, as multipart (the request's
    /// body sets Content-Length).
    private func multipart(_ path: String, token: AddressToken, jpeg: Data, fields: [(String, String)], name: String = "document",
                           contentType: String = "image/jpeg", fileExtension: String = "jpg",
                           item: UploadItem? = nil, kind: UploadKind) async throws -> Any? {
        let b = "usesense-" + UUID().uuidString
        var body = Data()
        for (name, value) in fields { body.append(Data("--\(b)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)) }
        body.append(Data("--\(b)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(name).\(fileExtension)\"\r\nContent-Type: \(contentType)\r\n\r\n".utf8))
        body.append(jpeg)
        body.append(Data("\r\n--\(b)--\r\n".utf8))
        var r = try request("POST", path, token: token.token)
        r.setValue("multipart/form-data; boundary=\(b)", forHTTPHeaderField: "Content-Type")
        r.httpBody = body
        r.timeoutInterval = UploadLimits.standard.totalTimeout
        // The upload engine (UPLOAD-v1): queue, retries, timeouts, offline
        // pause, byte progress, and the item's id as the Idempotency-Key
        // (these routes honour it, so a retry is the same upload).
        let (data, response, _) = try await FlowsClient.sendUpload(r, item: item, kind: kind, http: uploadHTTP)
        return try Self.interpret(data: data, http: response)
    }

    /// Proof of address outside a run (`POST /v1/address/claims/{id}/documents`):
    /// the photo, how it was taken, and the `address.document` consent parts
    /// for the words shown before it. `{document_id, status, ...}` back.
    func claimDocument(_ token: AddressToken, jpeg: Data, captureMethod: String, isPDF: Bool = false, item: UploadItem? = nil) async throws -> [String: Any] {
        let fields = [("captureMethod", captureMethod), ("consent_purpose", "address.document"), ("consent_text_version", AddressConsent.document.textVersion),
                      ("consent_locale", AddressConsent.locale), ("consent_screen_id", AddressConsent.document.screenId)]
        return (try await multipart(Self.claimPath(token, "/documents"), token: token, jpeg: jpeg, fields: fields,
                                    contentType: isPDF ? "application/pdf" : "image/jpeg", fileExtension: isPDF ? "pdf" : "jpg",
                                    item: item, kind: .proofOfAddress) as? [String: Any]) ?? [:]
    }

    /// The claim's reference reads for the capture screen (recapture):
    /// `/profiles/{country}` and `/regions`.
    func claimGet(_ token: AddressToken, _ suffix: String, query: [URLQueryItem] = []) async throws -> Any {
        var r = try request("GET", Self.claimPath(token, suffix), token: token.token)
        if !query.isEmpty, var c = r.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }) {
            c.queryItems = query
            r.url = c.url
        }
        return try await send(r) ?? [:]
    }

    /// The door answer (the Phase 1 photo body); the reply is
    /// `{outcome, checks, message_key, rescan_allowed, retries_left}`.
    func doorCapture(token: AddressToken, body: [String: Any]) async throws -> [String: Any] {
        (try await send(try request("POST", Self.windowPath(token.windowId ?? "", "/door-captures"), token: token.token, body: body)) as? [String: Any]) ?? [:]
    }

    // MARK: A claim outside a window (16.9, API-11)

    /// A write on the token's claim, `/v1/address/claims/{id}{suffix}`:
    /// `/windows` (the refresh a monitoring prompt starts, MN-5),
    /// `/check-ins` (an evidence request's or a dispute's check-in),
    /// `/answers` (NT-MOVE-CHECK, MN-9) and `/disputes` (15.5).
    func claimPost(_ token: AddressToken, _ suffix: String, _ body: [String: Any], idempotencyKey: String? = nil) async throws -> Any? {
        try await send(try request("POST", Self.claimPath(token, suffix), token: token.token, body: body, idempotencyKey: idempotencyKey))
    }

    /// One key per answer: the same answer sent again (a lost response) is
    /// the same booking; a changed answer is a new one.
    static func answerKey(_ body: [String: Any]) -> String {
        "visit-" + exchangeIdempotencyKey("\(body["availability"] ?? "")|\(body["contact_phone"] ?? "")|\(body["directions"] ?? "")").dropFirst(9)
    }

    private static func claimPath(_ token: AddressToken, _ suffix: String) -> String {
        let id = (token.claimId ?? "").addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? ""
        return "/v1/address/claims/\(id)\(suffix)"
    }

    func stop(token: AddressToken) async throws {
        guard let windowId = token.windowId else { return }
        _ = try await send(try request("POST", Self.windowPath(windowId, "/stop"), token: token.token, body: ["reason": "customer"]))
    }
}
