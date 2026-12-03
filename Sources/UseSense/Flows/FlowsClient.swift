import Foundation

/// HTTP client for the SDK Runner endpoints (/v1/sdk/flow-runs/*). Bearer
/// auth (Authorization: Bearer <sdkToken>) so the token never lands in URLs
/// (which end up in server logs and browser history). The transport is
/// injectable for tests — pass a `URLSession` configured with a stub
/// `URLProtocol` to verify behaviour without hitting the network.
public final class FlowsClient: @unchecked Sendable {
    public typealias Fetcher = @Sendable (_ request: URLRequest) async throws -> (Data, URLResponse)

    private let flowRunId: String
    private let sdkToken: String
    private let baseURL: URL
    private let fetcher: Fetcher
    /// What this client tells the server it can render, sent as `?caps=` on
    /// load and as `client.capabilities` on every post. Read once from the
    /// host app; a `var` so tests can pin it.
    var capabilities: [String] = FlowRunnerCapability.current

    /// Default per-request idle timeout for the JSON runner calls.
    public static let requestTimeout: TimeInterval = 60
    /// Documents are megabytes of base64; give them longer.
    public static let documentUploadTimeout: TimeInterval = 120

    /// URLSession.shared bounds only the idle gap between packets (60s) and
    /// lets a transfer run for 7 days. This one caps the whole transfer.
    public static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = documentUploadTimeout + 30
        return URLSession(configuration: config)
    }()

    public init(flowRunId: String, sdkToken: String, apiBaseURL: URL, session: URLSession = FlowsClient.defaultSession) {
        self.flowRunId = flowRunId
        self.sdkToken = sdkToken
        self.baseURL = apiBaseURL
        self.fetcher = { request in try await session.data(for: request) }
    }

    /// Direct fetcher constructor used by tests.
    public init(flowRunId: String, sdkToken: String, apiBaseURL: URL, fetcher: @escaping Fetcher) {
        self.flowRunId = flowRunId
        self.sdkToken = sdkToken
        self.baseURL = apiBaseURL
        self.fetcher = fetcher
    }

    private func url(_ suffix: String, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = "/v1/sdk/flow-runs/\(flowRunId)\(suffix)"
        if !query.isEmpty { components.queryItems = query }
        return components.url!
    }

    private func makeRequest(method: String, suffix: String, query: [URLQueryItem] = [], body: [String: Any]? = nil) throws -> URLRequest {
        var request = URLRequest(url: url(suffix, query: query))
        request.httpMethod = method
        request.timeoutInterval = Self.requestTimeout
        request.setValue("Bearer \(sdkToken)", forHTTPHeaderField: "Authorization")
        // Identify the platform to the server at the first device contact
        // (init-session), so the flow capture session is scored on the iOS
        // surface from creation rather than defaulting to web. Mirrors the
        // session API client's User-Agent.
        request.setValue("UseSense-iOS-SDK/\(UseSenseAPIClient.sdkVersion)", forHTTPHeaderField: "User-Agent")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    private func send(_ request: URLRequest) async throws -> Any {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await fetcher(request)
        } catch {
            throw FlowError(code: .networkUnavailable, message: error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw FlowError(code: .unknown, message: "Non-HTTP response")
        }
        if (200..<300).contains(http.statusCode) {
            return try JSONSerialization.jsonObject(with: data)
        }
        let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let code = envelope?["code"] as? String
        let message = (envelope?["error"] as? String) ?? "Request failed with status \(http.statusCode)"
        // 422 invalid_input — flatten details.errors into [field_key: message]
        // so the runner can highlight each offending field inline.
        var details: [String: String] = [:]
        if code == "invalid_input",
           let detailsRaw = envelope?["details"] as? [String: Any],
           let errors = detailsRaw["errors"] as? [[String: Any]] {
            for e in errors {
                if let key = e["field_key"] as? String, let msg = e["message"] as? String {
                    details[key] = msg
                }
            }
        }
        throw FlowsClient.translate(status: http.statusCode, code: code, message: message, details: details)
    }

    /// As `send`, for a route that may answer 2xx with no body (204).
    private func sendAllowingEmpty(_ request: URLRequest) async throws -> Any? {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await fetcher(request)
        } catch {
            throw FlowError(code: .networkUnavailable, message: error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw FlowError(code: .unknown, message: "Non-HTTP response")
        }
        if (200..<300).contains(http.statusCode) {
            return data.isEmpty ? nil : try? JSONSerialization.jsonObject(with: data)
        }
        let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        throw FlowsClient.translate(
            status: http.statusCode,
            code: envelope?["code"] as? String,
            message: (envelope?["error"] as? String) ?? "Request failed with status \(http.statusCode)"
        )
    }

    /// Map server HTTP/JSON error to the SDK's FlowError taxonomy. Kept as a
    /// static so tests can verify the translation independently of any I/O.
    static func translate(status: Int, code: String?, message: String, details: [String: String] = [:]) -> FlowError {
        switch (status, code) {
        case (401, _), (_, "token_expired"):
            return FlowError(code: .tokenExpired, message: message, serverCode: code)
        case (403, "consent_required"):
            // A missing consent grant, not a bad token: the step may be tried
            // again once the grant is recorded.
            return FlowError(code: .unknown, message: message, serverCode: code)
        case (403, _), (_, "forbidden"):
            return FlowError(code: .tokenInvalid, message: message, serverCode: code)
        case (_, "invalid_input"):
            return FlowError(code: .invalidInput, message: message, serverCode: code, details: details)
        case (500..., _), (_, "provider_unavailable"), (_, "internal"):
            return FlowError(code: .providerUnavailable, message: message, serverCode: code)
        default:
            return FlowError(code: .unknown, message: message, serverCode: code)
        }
    }

    // MARK: - Public methods

    /// Declares the runner's capabilities (see `FlowRunnerCapability`), so a
    /// Device Trust step is served as a device capture rather than settled
    /// from the network alone, and a location capture is only sent to a
    /// client that can take one.
    public func get() async throws -> FlowRunView {
        let caps = capabilities.joined(separator: ",")
        var request = try makeRequest(method: "GET", suffix: "", query: [URLQueryItem(name: "caps", value: caps)])
        request.setValue(ClientDevice.header, forHTTPHeaderField: "X-UseSense-Device")
        return try FlowRunView.decode(try await send(request))
    }

    public func advance(inputs: [String: Any]) async throws -> FlowRunView {
        let body: [String: Any] = [
            "inputs": inputs,
            "client": ["capabilities": capabilities, "device": ClientDevice.json],
        ]
        let request = try makeRequest(method: "POST", suffix: "/advance", body: body)
        return try FlowRunView.decode(try await send(request))
    }

    /// Settle a parked Device Trust step with the device's signals (no camera).
    /// `nonce` is the parked action's single-use nonce.
    public func submitDeviceSignals(nonce: String, channelIntegrity: [String: Any]) async throws -> FlowRunView {
        let body: [String: Any] = [
            "nonce": nonce,
            "channel_integrity": channelIntegrity,
            "client": ["capabilities": capabilities, "device": ClientDevice.json],
        ]
        let request = try makeRequest(method: "POST", suffix: "/device-signals", body: body)
        return try FlowRunView.decode(try await send(request))
    }

    public func cancel() async throws -> FlowRunView {
        let request = try makeRequest(method: "POST", suffix: "/cancel")
        return try FlowRunView.decode(try await send(request))
    }

    /// Initialise a face-capture session for the parked Flows step. Returns a
    /// `CreateSessionResponse` so the runner can hand it straight to
    /// `UseSenseSession.injectHostedSessionData`. The server response shape is
    /// nearly identical; the only difference is `expires_at` is omitted (the
    /// run's wall-clock is enforced by the parent flow run, not the session),
    /// so we inject a synthetic 15-minute expiry to satisfy the Codable model.
    public func initSession(toolId: String?) async throws -> CreateSessionResponse {
        try await initSession(toolId: toolId, deviceBinding: nil)
    }

    /// Start a face capture. `deviceBinding` (see `DeviceBinding`) lets the
    /// server reuse a Device Trust check from earlier in the run only when it
    /// came from this device.
    func initSession(toolId: String?, deviceBinding: [String: Any]?, purpose: String? = nil) async throws -> CreateSessionResponse {
        var body: [String: Any] = toolId.map { ["toolId": $0] } ?? [:]
        // What this SDK can do, e.g. run a server step-up round.
        body["capabilities"] = StepUpCapability.all
        if let deviceBinding { body["device_binding"] = deviceBinding }
        // The check-in's face session says what it is for (contract: purpose
        // "check_in"). The face step sends none, as before.
        if let purpose { body["purpose"] = purpose }
        let request = try makeRequest(method: "POST", suffix: "/init-session", body: body)
        return try Self.decodeInitSession(try await send(request))
    }

    /// An init-session response as a `CreateSessionResponse`, with a
    /// synthetic 15-minute expiry when the server sends none. Shared with the
    /// out-of-run check-in, whose init-session has the same shape.
    static func decodeInitSession(_ any: Any?) throws -> CreateSessionResponse {
        guard var json = any as? [String: Any] else {
            throw FlowError(code: .unknown, message: "Malformed init-session response")
        }
        if json["expires_at"] == nil {
            let formatter = ISO8601DateFormatter()
            json["expires_at"] = formatter.string(from: Date().addingTimeInterval(15 * 60))
        }
        do {
            let data = try JSONSerialization.data(withJSONObject: json)
            return try JSONDecoder().decode(CreateSessionResponse.self, from: data)
        } catch {
            throw FlowError(code: .unknown, message: "Failed to decode init-session response: \(error.localizedDescription)")
        }
    }

    // MARK: - Address reference data and consent (HaA spec 16.2, 20.1)

    /// The country profile, read under the run (AC-6). Cacheable for 24 hours
    /// by the server's Cache-Control, which URLSession honours.
    func addressProfile(country: String) async throws -> AddressProfile {
        let code = country.uppercased().filter { $0.isLetter }
        let request = try makeRequest(method: "GET", suffix: "/address/profiles/\(code)")
        guard let profile = AddressProfile.decode(try await send(request)) else {
            throw FlowError(code: .unknown, message: "Malformed address profile")
        }
        return profile
    }

    /// Regions under `parent` (nil: level 1), or a name and alias search with
    /// `query`.
    func addressRegions(country: String, parent: String?, query: String? = nil, limit: Int? = nil) async throws -> AddressRegionListing {
        var items = [URLQueryItem(name: "country", value: country.uppercased())]
        if let parent, !parent.isEmpty { items.append(URLQueryItem(name: "parent", value: parent)) }
        if let query, !query.trimmingCharacters(in: .whitespaces).isEmpty {
            items.append(URLQueryItem(name: "q", value: String(query.prefix(100))))
        }
        if let limit { items.append(URLQueryItem(name: "limit", value: String(limit))) }
        let request = try makeRequest(method: "GET", suffix: "/address/regions", query: items)
        guard let listing = AddressRegionListing.decode(try await send(request)) else {
            throw FlowError(code: .unknown, message: "Malformed region list")
        }
        return listing
    }

    /// D1: registers the check-in's App Attest key with the run's
    /// organisation (`{key_id, attestation}`; 200, or 422
    /// attestation_invalid).
    @_spi(UseSenseAR) public func registerAppAttestKey(keyId: String, attestation: String) async throws {
        let request = try makeRequest(method: "POST", suffix: "/address/attestation/app-attest-key",
                                      body: CheckInAttestation.registrationBody(keyId: keyId, attestation: attestation))
        _ = try await sendAllowingEmpty(request)
    }

    /// Records a consent grant made on our own explanation screen (PR-1,
    /// PR-3). The route answers 204.
    /// "This is wrong" on the result screen (Phase 4 contract): `{claim_id,
    /// explanation, statement?}`; the claim must be one the run wrote.
    func openDispute(_ body: [String: Any]) async throws -> Any? {
        try await sendAllowingEmpty(try makeRequest(method: "POST", suffix: "/address/disputes", body: body))
    }

    /// AV-21 "Change or cancel": `POST .../address/visits/{visitId}/availability`
    /// (`{availability: {days, band}}`) or `.../cancel`; the visit must be the run's.
    func visitPost(_ visitId: String, _ suffix: String, body: [String: Any]) async throws -> Any? {
        let id = visitId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? visitId
        return try await sendAllowingEmpty(try makeRequest(method: "POST", suffix: "/address/visits/\(id)/\(suffix)", body: body))
    }

    @_spi(UseSenseAR) public func recordAddressConsent(_ purpose: AddressConsent.Purpose) async throws {
        let request = try makeRequest(method: "POST", suffix: "/address/consents", body: AddressConsent.body(purpose))
        _ = try await sendAllowingEmpty(request)
    }

    /// Phase 2 setup (contract section 3): `POST .../observation/setup`.
    /// The app id goes as `X-UseSense-App-Id` (readiness, PR-19).
    func observationSetup(body: [String: Any]) async throws -> Any {
        var request = try makeRequest(method: "POST", suffix: "/observation/setup", body: body)
        request.setValue(Bundle.main.bundleIdentifier ?? "", forHTTPHeaderField: "X-UseSense-App-Id")
        request.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "Idempotency-Key")
        return try await send(request)
    }

    public struct UploadDocumentResponse {
        public let documentId: String
        public let status: String
        public let reason: String?
        /// The server's instruction for the reasons where our built-in copy
        /// would be wrong ("too_large", "incomplete"): only the server knows
        /// the limit that was exceeded, or that the bytes arrived cut short.
        public let message: String?
        /// The address vision check's `vision` (frontage photos), in words
        /// for the review screen (DR-16).
        var seen: String? = nil
    }

    /// - Parameter captureMethod: how the subject supplied the document --
    ///   `"camera"` for a live scan, `"upload"` for a file they chose. The
    ///   server tailors failure guidance to it: "hold the document still and
    ///   wait for the camera to focus" is right for a scan and meaningless for
    ///   someone who picked an existing file. Optional; omitting it makes the
    ///   server fall back to the step's configured capture methods.
    public func uploadDocument(
        data: String,
        mimeType: String,
        side: String,
        documentType: String?,
        captureMethod: String? = nil
    ) async throws -> UploadDocumentResponse {
        var body: [String: Any] = ["data": data, "mimeType": mimeType, "side": side]
        if let documentType { body["documentType"] = documentType }
        if let captureMethod { body["captureMethod"] = captureMethod }
        var request = try makeRequest(method: "POST", suffix: "/documents", body: body)
        request.timeoutInterval = Self.documentUploadTimeout
        guard let json = try await send(request) as? [String: Any],
              let documentId = json["document_id"] as? String,
              let status = json["status"] as? String else {
            throw FlowError(code: .unknown, message: "Malformed documents response")
        }
        return UploadDocumentResponse(
            documentId: documentId,
            status: status,
            reason: json["reason"] as? String,
            message: json["message"] as? String,
            seen: DoorPhotoCapture.seen(json["vision"])
        )
    }
}
