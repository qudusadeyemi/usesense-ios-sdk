//
//  DoorScanCoreAdapter.swift
//  UseSenseAR
//
//  `DoorScanCore` over what the core lends (`DoorScanHost`): in a run, the
//  run's client and the core's consent call; out of a run, the window's
//  routes (contract section 6) called from here with the observation token.
//  The App Attest gate and assertion always go through the core, so the
//  shared key's counter order holds across check-ins, batches and scans.
//

import Foundation
@_spi(UseSenseAddress) import UseSenseSDK
@_spi(UseSenseAR) import UseSenseAddress

final class DoorScanCoreAdapter: DoorScanCore, DoorScanItemUploading {
    let run: FlowsClient?
    let window: DoorScanWindowAPI?
    let attestor: CheckInAttestor
    /// How long the scan waits for its assertion before going without.
    var assertionTimeout: TimeInterval = 10

    init(run: FlowsClient?, window: [String]?, attestor: CheckInAttestor = .shared) {
        self.run = run
        self.attestor = attestor
        if let w = window, w.count == 3, let base = URL(string: w[0]) {
            self.window = DoorScanWindowAPI(base: base, token: w[1], windowId: w[2])
        } else {
            self.window = nil
        }
    }

    func recordConsent(textVersion: String, screenId: String) async throws {
        if let window { return try await window.consent(textVersion: textVersion, screenId: screenId) }
        guard let run else { throw FlowError(code: .unknown, message: "No run") }
        try await run.recordAddressConsent(AddressConsent.Purpose(key: "address.door_capture", textVersion: textVersion, screenId: screenId))
    }

    func uploadKeyframe(_ jpeg: Data) async throws -> String {
        if let window { return try await window.upload(jpeg) }
        guard let run else { throw FlowError(code: .unknown, message: "No run") }
        let r = try await run.uploadDocument(data: jpeg.base64EncodedString(), mimeType: "image/jpeg", side: "single",
                                             documentType: "frontage", captureMethod: "scan_keyframe")
        guard r.status != "failed" else { throw FlowError(code: .invalidInput, message: r.message ?? "The keyframe was not accepted") }
        return r.documentId
    }

    func beginSend() async { await attestor.beginSend() }

    // MARK: DoorScanItemUploading (UPLOAD-v1)

    @MainActor func uploadKeyframe(_ jpeg: Data, item: UploadItem) async throws -> String {
        if let window { return try await window.upload(jpeg, item: item) }
        guard let run else { throw FlowError(code: .unknown, message: "No run") }
        let r = try await run.uploadDocument(data: jpeg.base64EncodedString(), mimeType: "image/jpeg", side: "single",
                                             documentType: "frontage", captureMethod: "scan_keyframe", item: item)
        guard r.status != "failed" else { throw FlowError(code: .invalidInput, message: r.message ?? "The keyframe was not accepted") }
        return r.documentId
    }
    func endSend() async { await attestor.endSend() }

    /// The shared key's assertion, registered with the run's or the
    /// window's organisation first when needed. Never more than 10 seconds:
    /// past that the scan goes without one (an assertion still finishing is
    /// never sent, so counters stay in order).
    func assertion(_ clientDataHash: Data) async -> (keyId: String, assertion: String)? {
        let attestor = self.attestor
        let scope: String
        let register: CheckInAttestor.Register
        if let window {
            scope = "window:" + window.windowId
            register = { try await window.registerKey(keyId: $0, attestation: $1) }
        } else if let run {
            scope = "run"
            register = { try await run.registerAppAttestKey(keyId: $0, attestation: $1) }
        } else {
            return nil
        }
        let once = ResumeOnce()
        let timeout = assertionTimeout
        let made: (keyId: String, assertion: Data)? = await withCheckedContinuation { c in
            Task {
                let value = await attestor.assertion(clientDataHash: clientDataHash, scope: scope, register: register)
                once.run { c.resume(returning: value) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once.run { c.resume(returning: nil) } }
        }
        return made.map { ($0.keyId, $0.assertion.base64EncodedString()) }
    }

    func send(_ inputs: [String: Any]) async throws -> [String: Any] {
        if let window { return try await window.doorCapture(inputs) }
        guard let run else { throw FlowError(code: .unknown, message: "No run") }
        return try await run.advance(inputs: inputs).door ?? [:]
    }
}

final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }
}

/// The window's routes out of a run (contract section 6), with the
/// observation token as `Authorization: Bearer`.
struct DoorScanWindowAPI {
    typealias Fetcher = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    let base: URL
    let token: String
    let windowId: String
    /// Set in tests; nil uses the network (uploads with byte progress).
    var fetch: Fetcher?

    /// Registers the shared App Attest key with the window's organisation
    /// (the Phase 1 route), when the core asks.
    func registerKey(keyId: String, attestation: String) async throws {
        _ = try await send(try json("/attestation/app-attest-key", ["key_id": keyId, "attestation": attestation]))
    }

    func request(_ suffix: String, body: Data, contentType: String) -> URLRequest {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        let id = windowId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? windowId
        components.path = "/v1/address/windows/\(id)\(suffix)"
        var r = URLRequest(url: components.url!)
        r.httpMethod = "POST"
        r.timeoutInterval = 60
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        r.setValue(contentType, forHTTPHeaderField: "Content-Type")
        r.setValue("UseSense-iOS-SDK-AR", forHTTPHeaderField: "User-Agent")
        r.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "Idempotency-Key")
        r.httpBody = body
        return r
    }

    func json(_ suffix: String, _ body: [String: Any]) throws -> URLRequest {
        request(suffix, body: try JSONSerialization.data(withJSONObject: body), contentType: "application/json")
    }

    /// `POST .../consents`, the same body as in a run.
    func consent(textVersion: String, screenId: String) async throws {
        _ = try await send(try json("/consents", [
            "purpose": "address.door_capture", "action": "granted",
            "text_version": textVersion, "locale": AddressConsent.locale, "screen_id": screenId,
        ]))
    }

    /// The contract's cap on one frontage upload.
    static let maxUploadBytes = 4 * 1024 * 1024

    /// The multipart body of a keyframe: the field `captureMethod`
    /// (`scan_keyframe`) and the image in part `file` (image/jpeg).
    static func multipart(_ jpeg: Data, boundary: String) -> Data {
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"captureMethod\"\r\n\r\nscan_keyframe\r\n".utf8))
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"keyframe.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n".utf8))
        body.append(jpeg)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    /// `POST .../frontage-uploads`: `{document_id}`. Through the upload
    /// engine (UPLOAD-v1): retries, timeouts, offline pause, and the item's
    /// id as the Idempotency-Key on every attempt.
    func upload(_ jpeg: Data, item: UploadItem? = nil) async throws -> String {
        guard jpeg.count <= Self.maxUploadBytes else { throw FlowError(code: .invalidInput, message: "The keyframe is too large") }
        let boundary = "usesense-" + UUID().uuidString
        var r = request("/frontage-uploads", body: Self.multipart(jpeg, boundary: boundary), contentType: "multipart/form-data; boundary=\(boundary)")
        r.timeoutInterval = UploadLimits.standard.totalTimeout
        let http: UploadHTTP = fetch.map { FetcherUploadHTTP($0) } ?? URLSessionUploadHTTP.shared
        let (data, response, _) = try await FlowsClient.sendUpload(r, item: item, kind: .doorKeyframe, http: http)
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(response.statusCode) else { throw Self.error(status: response.statusCode, body: body) }
        guard let id = body["document_id"] as? String, !id.isEmpty else {
            throw FlowError(code: .unknown, message: "Malformed upload response")
        }
        return id
    }

    /// `POST .../door-captures`: `{outcome, checks, message_key, rescan_allowed, retries_left}`.
    func doorCapture(_ inputs: [String: Any]) async throws -> [String: Any] {
        try await send(try json("/door-captures", inputs))
    }

    func send(_ request: URLRequest) async throws -> [String: Any] {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await (fetch ?? { try await URLSession.shared.data(for: $0) })(request)
        } catch {
            throw FlowError(code: .networkUnavailable, message: error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if (200..<300).contains(status) { return body }
        throw Self.error(status: status, body: body)
    }

    /// `{error, code}` as a FlowError carrying the server's code.
    static func error(status: Int, body: [String: Any]) -> FlowError {
        let code = body["code"] as? String
        let message = body["error"] as? String ?? "Request failed with status \(status)"
        switch status {
        case 401: return FlowError(code: .tokenExpired, message: message, serverCode: code)
        case 410: return FlowError(code: .tokenInvalid, message: message, serverCode: code)
        case 400: return FlowError(code: .invalidInput, message: message, serverCode: code)
        case 500...: return FlowError(code: .providerUnavailable, message: message, serverCode: code)
        default: return FlowError(code: .unknown, message: message, serverCode: code)
        }
    }
}
