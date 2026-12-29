//
//  ObservationClient.swift
//  UseSenseAddress
//
//  The ingest routes (contract sections 4 and 5), with the observation
//  token, and the answers they give:
//
//    POST /v1/address/ingest/batches      gzip JSON, optional App Attest header
//    POST /v1/address/ingest/heartbeats   a heartbeat alone (launch, relaunch)
//

import Foundation
@_spi(UseSenseAddress) import UseSenseSDK

enum IngestOutcome {
    /// 200, with the command envelope.
    case ok(ObservationEnvelope?)
    /// 401 token_expired / token_invalid: keep the queue, wait for a new token.
    case unauthorized
    /// 410 window_ended: stop and delete the window's queue.
    case windowEnded
    /// 400 invalid_request, or 409 idempotency_conflict (the batch_id was
    /// used for another window): this batch can never succeed; dropped.
    case invalid
    /// 413 payload_too_large.
    case tooLarge
    /// 429 rate_limited, or 503 unavailable (nothing stored), with
    /// retry_after seconds: the same batch goes again after it.
    case rateLimited(TimeInterval)
    /// Anything else (network, 5xx): back off and try again.
    case failed

    static func from(status: Int, data: Data, retryAfterHeader: String?) -> IngestOutcome {
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        switch status {
        case 200..<300: return .ok(ObservationEnvelope.decode(body))
        case 401: return .unauthorized
        case 410: return .windowEnded
        case 400: return .invalid
        case 413: return .tooLarge
        case 409 where (body?["code"] as? String) == "idempotency_conflict": return .invalid
        case 429, 503:
            let seconds = (body?["retry_after"] as? NSNumber)?.doubleValue ?? retryAfterHeader.flatMap(Double.init)
            // A 503 without retry_after is an ordinary failure (back off).
            if status == 503 && seconds == nil { return .failed }
            return .rateLimited(max(1, seconds ?? 60))
        default: return .failed
        }
    }
}

final class ObservationClient: @unchecked Sendable {
    typealias Fetcher = (URLRequest) async throws -> (Data, URLResponse)
    private let fetcher: Fetcher

    init(fetcher: @escaping Fetcher = { try await FlowsClient.defaultSession.data(for: $0) }) {
        self.fetcher = fetcher
    }

    static func request(base: URL, path: String, token: String) -> URLRequest {
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        c.path = path
        var r = URLRequest(url: c.url!)
        r.httpMethod = "POST"
        r.timeoutInterval = 30
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("UseSense-iOS-SDK/\(UseSense.version)", forHTTPHeaderField: "User-Agent")
        #if canImport(UIKit)
        r.setValue(Bundle.main.bundleIdentifier ?? "", forHTTPHeaderField: "X-UseSense-App-Id")
        #endif
        return r
    }

    /// A batch: `gzipped` is the gzip of the exact body the attestation hashed.
    static func batchRequest(base: URL, token: String, batchId: String, gzipped: Data, attestation: String?) -> URLRequest {
        var r = request(base: base, path: "/v1/address/ingest/batches", token: token)
        r.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
        r.setValue(batchId, forHTTPHeaderField: "Idempotency-Key")
        if let attestation { r.setValue(attestation, forHTTPHeaderField: "X-UseSense-Batch-Attestation") }
        r.httpBody = gzipped
        return r
    }

    static func heartbeatRequest(base: URL, token: String, windowId: String, heartbeat: [String: Any], replacedBy: String? = nil) -> URLRequest? {
        var body: [String: Any] = ["window_id": windowId, "sdk": ObservationBatch.sdk(), "heartbeat": heartbeat]
        if let replacedBy { body["replaced_by"] = replacedBy }
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return nil }
        var r = request(base: base, path: "/v1/address/ingest/heartbeats", token: token)
        r.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "Idempotency-Key")
        r.httpBody = data
        return r
    }

    func send(_ request: URLRequest) async -> IngestOutcome {
        guard let (data, response) = try? await fetcher(request), let http = response as? HTTPURLResponse else { return .failed }
        return IngestOutcome.from(status: http.statusCode, data: data, retryAfterHeader: http.value(forHTTPHeaderField: "Retry-After"))
    }
}
