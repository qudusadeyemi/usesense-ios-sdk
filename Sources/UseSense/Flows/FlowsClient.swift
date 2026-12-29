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
    /// The upload transport (UPLOAD-v1): real byte progress with the
    /// default session, the fetcher as it is in tests.
    @_spi(UseSenseAddress) public let uploadHTTP: UploadHTTP
    /// What this client tells the server it can render, sent as `?caps=` on
    /// load and as `client.capabilities` on every post. Read once from the
    /// host app and the registered extensions; a `var` so tests can pin it.
    @_spi(UseSenseAddress) public var capabilities: [String] = FlowRunnerCapability.current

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
        self.uploadHTTP = session === FlowsClient.defaultSession ? URLSessionUploadHTTP.shared : URLSessionUploadHTTP(session: session)
    }

    /// Direct fetcher constructor used by tests.
    public init(flowRunId: String, sdkToken: String, apiBaseURL: URL, fetcher: @escaping Fetcher) {
        self.flowRunId = flowRunId
        self.sdkToken = sdkToken
        self.baseURL = apiBaseURL
        self.fetcher = fetcher
        self.uploadHTTP = FetcherUploadHTTP(fetcher)
    }

    private func url(_ suffix: String, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.path = "/v1/sdk/flow-runs/\(flowRunId)\(suffix)"
        if !query.isEmpty { components.queryItems = query }
        return components.url!
    }

    @_spi(UseSenseAddress) public func makeRequest(method: String, suffix: String, query: [URLQueryItem] = [], body: [String: Any]? = nil) throws -> URLRequest {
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

    @_spi(UseSenseAddress) public func send(_ request: URLRequest) async throws -> Any {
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
        return try Self.interpret(data: data, http: http)
    }

    /// A JSON answer, or the server's error as a FlowError.
    static func interpret(data: Data, http: HTTPURLResponse) throws -> Any {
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
    @_spi(UseSenseAddress) public func sendAllowingEmpty(_ request: URLRequest) async throws -> Any? {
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
    @_spi(UseSenseAddress) public static func translate(status: Int, code: String?, message: String, details: [String: String] = [:]) -> FlowError {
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
    @_spi(UseSenseAddress) public static func decodeInitSession(_ any: Any?) throws -> CreateSessionResponse {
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

    public struct UploadDocumentResponse {
        public let documentId: String
        public let status: String
        public let reason: String?
        /// The server's instruction for the reasons where our built-in copy
        /// would be wrong ("too_large", "incomplete"): only the server knows
        /// the limit that was exceeded, or that the bytes arrived cut short.
        public let message: String?
        /// The response's `vision` (the address module's check of a
        /// frontage photo), as the server sent it.
        @_spi(UseSenseAddress) public var vision: Any? = nil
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
        try await uploadDocument(data: data, mimeType: mimeType, side: side, documentType: documentType, captureMethod: captureMethod, item: nil)
    }

    /// As above, moving `item` through its states (UPLOAD-v1) as it sends.
    @_spi(UseSenseAddress) public func uploadDocument(
        data: String,
        mimeType: String,
        side: String,
        documentType: String?,
        captureMethod: String? = nil,
        item: UploadItem?
    ) async throws -> UploadDocumentResponse {
        var body: [String: Any] = ["data": data, "mimeType": mimeType, "side": side]
        if let documentType { body["documentType"] = documentType }
        if let captureMethod { body["captureMethod"] = captureMethod }
        var request = try makeRequest(method: "POST", suffix: "/documents", body: body)
        request.timeoutInterval = Self.documentUploadTimeout
        let kind = Self.uploadKind(documentType: documentType, captureMethod: captureMethod)
        let (data, http, attempts) = try await sendUpload(request, item: item, kind: kind)
        let answer: Any
        do {
            answer = try Self.interpret(data: data, http: http)
        } catch let e as FlowError where attempts > 1 && Self.isRunStateAnswer(status: http.statusCode, error: e) {
            // A retry (automatic or Try again, same key) can still meet a
            // run that already moved on. Say so, so the runner reads the run
            // again instead of failing.
            throw FlowError(code: .unknown, message: e.message, serverCode: Self.runStateChanged)
        }
        guard let json = answer as? [String: Any],
              let documentId = json["document_id"] as? String,
              let status = json["status"] as? String else {
            throw FlowError(code: .unknown, message: "Malformed documents response")
        }
        return UploadDocumentResponse(
            documentId: documentId,
            status: status,
            reason: json["reason"] as? String,
            message: json["message"] as? String,
            vision: json["vision"]
        )
    }

    // MARK: - Uploads (UPLOAD-v1)

    /// The serverCode a Flow document upload is given when a retry met a run
    /// that had already moved on: read the run again and continue.
    @_spi(UseSenseAddress) public static let runStateChanged = "run_state_changed"

    static func isRunStateAnswer(status: Int, error: FlowError) -> Bool {
        // upload_in_progress is the same upload still running, never run
        // state (the engine waits and re-sends it; this is a guard).
        if error.serverCode == UploadInProgress.code { return false }
        if status == 409 { return true }
        let words = (error.message + " " + (error.serverCode ?? "")).lowercased()
        return words.contains("not awaiting") || words.contains("not_awaiting")
    }

    /// The upload kind for a document type and capture method.
    static func uploadKind(documentType: String?, captureMethod: String?) -> UploadKind {
        if captureMethod == "scan_keyframe" { return .doorKeyframe }
        switch documentType {
        case "frontage": return .frontagePhoto
        case "proof_of_address": return .proofOfAddress
        default: return .document
        }
    }

    /// Sends an upload through the engine: queue, retries, timeouts, offline
    /// pause, byte progress and a stable Idempotency-Key. Without an item
    /// from the screen one is made, so the events still go out; its last
    /// state is set here. Thrown: FlowError (networkUnavailable) when
    /// nothing came back.
    @_spi(UseSenseAddress) public func sendUpload(_ request: URLRequest, item given: UploadItem?, kind: UploadKind) async throws -> (Data, HTTPURLResponse, Int) {
        try await Self.sendUpload(request, item: given, kind: kind, http: uploadHTTP)
    }

    /// As above, for any client's transport (the address routes use it too).
    @_spi(UseSenseAddress) public static func sendUpload(_ request: URLRequest, item given: UploadItem?, kind: UploadKind, http uploadHTTP: UploadHTTP) async throws -> (Data, HTTPURLResponse, Int) {
        let owned = given == nil
        let item: UploadItem
        if let given { item = given } else { item = await UploadItem(kind: kind) }
        let engine = await UploadEngine.with(uploadHTTP)
        do {
            let (data, http) = try await engine.send(item, request: request)
            let attempts = await item.attempts
            if !(200..<300).contains(http.statusCode) {
                // upload_failed carries the server's code when there is one.
                let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let code = (json?["code"] as? String) ?? ((json?["error"] as? [String: Any])?["code"] as? String)
                await MainActor.run { item.failureReason = code ?? (http.statusCode >= 500 || http.statusCode == 429 ? "network" : "http_\(http.statusCode)") }
            }
            if owned {
                let ok = (200..<300).contains(http.statusCode)
                await MainActor.run { ok ? item.markDone() : item.set(.failed(message: UploadCopyText.failed(item.noun), retryable: http.statusCode >= 500)) }
            }
            return (data, http, attempts)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let message: String
            switch error {
            case UploadTransportError.timedOut: message = "The upload timed out."
            case UploadTransportError.noResponse(let m): message = m
            default: message = error.localizedDescription
            }
            if owned {
                await MainActor.run { item.set(.failed(message: UploadCopyText.failed(item.noun), retryable: true)) }
            }
            throw FlowError(code: .networkUnavailable, message: message)
        }
    }
}
