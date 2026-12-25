//
//  FlowsClient+Address.swift
//  UseSenseAddress
//
//  The run's address routes, under the run's token: reference data,
//  consents, the check-in key, disputes, visits and observation setup.
//

import Foundation
@_spi(UseSenseAddress) import UseSenseSDK

extension FlowsClient {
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
}
