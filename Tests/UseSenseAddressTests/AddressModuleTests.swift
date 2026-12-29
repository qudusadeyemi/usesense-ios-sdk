import XCTest
import UserNotifications
@_spi(UseSenseAddress) @testable import UseSenseSDK
@_spi(UseSenseAR) @testable import UseSenseAddress

/// The address module, first cut: the token in the Keychain, the routes it
/// calls with that token, the deep link, the progress copy and the local
/// reminders.
final class AddressPromptTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    func test_parsesTheRelayDeepLinkOnTheHostsOwnScheme() throws {
        let url = try XCTUnwrap(URL(string: "acmebank://prompt?n=ntf_1&a=check_in&w=win_1&c=clm_1&code=xc_abc"))
        XCTAssertEqual(AddressPrompt.parse(url, scheme: "acmebank"),
                       AddressPrompt(notificationId: "ntf_1", action: "check_in", windowId: "win_1", claimId: "clm_1", exchangeCode: "xc_abc", scheme: "acmebank"))
        XCTAssertEqual(AddressPrompt.parse(URL(string: "AcmeBank://prompt?n=1")!, scheme: "acmebank")?.scheme, "acmebank", "schemes are not case sensitive")
    }

    /// D2: no shared scheme. Only the configured one is accepted, and with
    /// none configured nothing is.
    func test_refusesAnythingElse_includingTheOldSharedScheme() {
        for s in ["https://usesense.ai/prompt?n=1", "acmebank://other?n=1", "acmebank://prompt", "acmebank://prompt?x=1",
                  "otherapp://prompt?n=1", "usesense-address://prompt?n=1&code=xc"] {
            XCTAssertNil(AddressPrompt.parse(URL(string: s)!, scheme: "acmebank"), s)
        }
        XCTAssertNil(AddressPrompt.parse(URL(string: "acmebank://prompt?n=1")!, scheme: nil), "no scheme configured: nothing accepted")
        XCTAssertNil(AddressPrompt.parseLocal(URL(string: "acmebank://prompt?n=1")!), "a host link is not a local one")
    }

    /// The contract's rules for a scheme.
    func test_aSchemeFollowsTheContractsRules() {
        for ok in ["acmebank", "acme-bank.app", "a1+b", "abc"] { XCTAssertTrue(AddressDeepLinkScheme.isValid(ok), ok) }
        for bad in ["ab", "1acme", "acme_bank", "Acme", "usesense-address", "usesense", "usesense-acme", "http", "https", "tel",
                    "x-apple-health", "app-settings", "itms-apps", String(repeating: "a", count: 65)] {
            XCTAssertFalse(AddressDeepLinkScheme.isValid(bad), bad)
        }
        XCTAssertEqual(AddressDeepLinkScheme.normalised(" AcmeBank "), "acmebank")
        XCTAssertNil(AddressDeepLinkScheme.normalised("usesense-address"))
    }

    func test_aLocalNotificationsLinkRoundTrips() {
        let link = AddressPrompt.link(notificationId: "local-first-evening", action: "open_progress", windowId: "win_1")
        XCTAssertNotEqual(link.scheme, "usesense-address")
        XCTAssertEqual(AddressPrompt.parseLocal(link)?.windowId, "win_1")
        XCTAssertNil(AddressPrompt.parseLocal(link)?.exchangeCode, "a local link never carries a code")
        XCTAssertNil(AddressPrompt.parse(link, scheme: "acmebank"), "never accepted as an incoming link")
        XCTAssertEqual(AddressReminderPlanner.link(fromUserInfo: [AddressReminderPlanner.userInfoLinkKey: link.absoluteString]), link)
        XCTAssertNil(AddressReminderPlanner.link(fromUserInfo: ["other": "x"]), "someone else's notification")
        XCTAssertNil(AddressReminderPlanner.link(fromUserInfo: [AddressReminderPlanner.userInfoLinkKey: "https://evil.example/prompt?n=1"]))
    }

    func test_publicHandle_claimsOnlyLinksOnTheConfiguredScheme() {
        let before = AddressDeepLinkScheme.configured
        defer { AddressDeepLinkScheme.configured = before }
        AddressCheck.configure(deepLinkScheme: "acmebank")
        XCTAssertFalse(AddressCheck.handle(url: URL(string: "https://example.com")!))
        XCTAssertFalse(AddressCheck.handle(url: URL(string: "usesense-address://prompt?n=ntf_1&w=win_1")!))
        XCTAssertTrue(AddressCheck.handle(url: URL(string: "acmebank://prompt?n=ntf_1&w=win_1")!))
        AddressCheck.configure(deepLinkScheme: "usesense-address")
        XCTAssertNil(AddressDeepLinkScheme.configured, "a refused scheme accepts nothing")
        XCTAssertFalse(AddressCheck.handle(url: URL(string: "usesense-address://prompt?n=ntf_1&w=win_1")!))
    }

    /// Setting the link scheme later (a wrapper does) keeps the API base set
    /// at launch: no base means "keep the current one", and production only
    /// when none was ever set.
    @MainActor
    func test_settingTheSchemeLater_keepsTheBaseSetAtLaunch() async {
        let scheme = AddressDeepLinkScheme.configured
        let base = AddressModule.shared.apiBaseURL
        defer { AddressDeepLinkScheme.configured = scheme; AddressModule.shared.apiBaseURL = base }
        let staging = URL(string: "https://staging.api.test")!
        AddressCheck.configure(deepLinkScheme: "acmebank", apiBaseURL: staging)
        for _ in 0..<5 { await Task.yield() }
        AddressCheck.configure(deepLinkScheme: "acmebank")
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(AddressModule.shared.apiBaseURL, staging, "still staging")
        XCTAssertEqual(AddressDeepLinkScheme.configured, "acmebank")
        XCTAssertEqual(AddressModule().apiBaseURL, URL(string: "https://api.usesense.ai")!, "production when nothing was set")
    }
}

final class AddressTokenStoreTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private var now = Date(timeIntervalSince1970: 1_800_000_000)

    private func token(window: String? = "win_1", expires: TimeInterval? = 3600, firstSeen: TimeInterval = 0) -> AddressToken {
        AddressToken(token: "obs_secret", windowId: window, claimId: "clm_1",
                     expiresAt: expires.map { now.addingTimeInterval($0) },
                     firstSeenAt: now.addingTimeInterval(firstSeen), apiBaseURL: "https://api.usesense.ai")
    }

    func test_savesLoadsAndClears() {
        let storage = InMemoryAddressSecretStorage()
        let store = AddressTokenStore(storage: storage, now: { self.now })
        XCTAssertNil(store.load())
        store.save(token())
        XCTAssertEqual(store.load()?.token, "obs_secret")
        store.clear()
        XCTAssertNil(store.load())
        XCTAssertNil(storage.data)
    }

    func test_anExpiredTokenIsNotReturned_andRemoveExpiredDeletesIt() {
        let storage = InMemoryAddressSecretStorage()
        let store = AddressTokenStore(storage: storage, now: { self.now })
        store.save(token(expires: -1))
        XCTAssertNil(store.load())
        XCTAssertEqual(store.removeExpired().map(\.windowId), ["win_1"], "handed back, so its reminders can go with it")
        XCTAssertNil(storage.data)
    }

    /// I3: one token per window. A second window's token is kept beside the
    /// first, never over it, and becomes the one shown only when asked.
    func test_eachWindowKeepsItsOwnToken_andTheShownOneChangesOnlyWhenAsked() {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage(), now: { self.now })
        store.save(token(window: "win_1"))
        store.save(AddressToken(token: "obs_two", tokenType: "observation", windowId: "win_2", claimId: nil, expiresAt: nil, firstSeenAt: now, apiBaseURL: "x"))
        XCTAssertEqual(store.load()?.windowId, "win_1", "a link for another window does not replace the one shown")
        XCTAssertEqual(store.load(windowId: "win_2")?.token, "obs_two")
        XCTAssertEqual(store.all().count, 2)
        XCTAssertTrue(store.activate(windowId: "win_2"))
        XCTAssertEqual(store.load()?.windowId, "win_2")
        XCTAssertEqual(store.load(windowId: "win_1")?.token, "obs_secret", "the other stays held")
        XCTAssertFalse(store.activate(windowId: "win_9"))
        store.remove(store.load(windowId: "win_2")!)
        XCTAssertEqual(store.load()?.windowId, "win_1", "removing the shown one falls back to a held one")
    }

    func test_aSingleTokenFromAnEarlierBuildIsReadAsTheShownOne() throws {
        let storage = InMemoryAddressSecretStorage()
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        storage.write(try e.encode(token()))
        let store = AddressTokenStore(storage: storage, now: { self.now })
        XCTAssertEqual(store.load()?.token, "obs_secret")
    }

    func test_whoseAddressIsKeptWithTheWindowsToken() {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage(), now: { self.now })
        store.save(token())
        store.annotate(windowId: "win_1", area: "Ikeja", region: "Lagos", operatorName: "Acme Bank")
        store.save(token(firstSeen: 60)) // the same window's token again
        let held = store.load()
        XCTAssertEqual(held?.subjectArea, "Ikeja")
        XCTAssertEqual(held?.operatorName, "Acme Bank")
    }

    func test_theSameWindowKeepsItsFirstDay_anotherWindowStartsAgain() {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage(), now: { self.now })
        store.save(token(firstSeen: 0))
        XCTAssertEqual(store.save(token(firstSeen: 86_400)).firstSeenAt, now)
        XCTAssertEqual(store.save(token(window: "win_2", firstSeen: 86_400)).firstSeenAt, now.addingTimeInterval(86_400))
    }

    func test_theKeychainItemIsThisDeviceOnly_andRoundTrips() throws {
        let storage = KeychainAddressSecretStorage()
        storage.delete()
        guard storage.write(Data("x".utf8)) else {
            throw XCTSkip("No Keychain access in this test runner (status \(storage.lastStatus))")
        }
        defer { storage.delete() }
        XCTAssertEqual(storage.read(), Data("x".utf8))
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: KeychainAddressSecretStorage.service,
            kSecAttrAccount as String: KeychainAddressSecretStorage.account,
            kSecReturnAttributes as String: true,
        ]
        var result: AnyObject?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        let attrs = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(attrs[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertTrue(storage.write(Data("y".utf8)), "a second write updates in place")
        XCTAssertEqual(storage.read(), Data("y".utf8))
    }
}

final class AddressModuleClientTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private let base = URL(string: "https://api.usesense.ai")!
    private let token = AddressToken(token: "obs_secret", windowId: "win_1", claimId: nil, expiresAt: nil, firstSeenAt: Date(), apiBaseURL: "https://api.usesense.ai")

    private func client(status: Int = 200, body: Any?, captured: LockedBox<URLRequest>) -> AddressModuleClient {
        AddressModuleClient(baseURL: base) { request in
            captured.set(request)
            let data = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
            return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    func test_exchangeSendsExactlyCodeAndBinding_andReadsToken() async throws {
        let captured = LockedBox<URLRequest>()
        let prompt = AddressPrompt(notificationId: "n", action: nil, windowId: "win_1", claimId: "clm_1", exchangeCode: "xc_1", scheme: "acmebank")
        let c = client(body: [
            "token": "obs_new", "token_type": "observation", "window_id": "win_9",
            "expires_at": "2027-01-15T08:00:00Z", "attestation_tier": "none",
            "observation_token": "obs_wrong",
        ], captured: captured)
        let t = try await c.exchange(code: "xc_1", binding: "install-1234", prompt: prompt)
        XCTAssertEqual(t.token, "obs_new", "read from token only")
        XCTAssertEqual(t.tokenType, "observation")
        XCTAssertTrue(t.isObservation)
        XCTAssertEqual(t.windowId, "win_9")
        XCTAssertEqual(t.expiresAt, Date(timeIntervalSince1970: 1_800_000_000))
        let r = try XCTUnwrap(captured.value)
        XCTAssertEqual(r.url?.path, "/v1/address/tokens/exchange")
        XCTAssertNil(r.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(r.value(forHTTPHeaderField: "Idempotency-Key"), AddressModuleClient.exchangeIdempotencyKey("xc_1"))
        XCTAssertFalse(r.url!.absoluteString.contains("xc_1"), "the code goes in the body, never the URL")
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: r.httpBody!) as? [String: String])
        XCTAssertEqual(body, ["code": "xc_1", "binding": "install-1234", "scheme": "acmebank"], "D2: the scheme the link arrived on")
    }

    /// D2: a code issued under another scheme is refused 403 scheme_mismatch;
    /// the screen says the link is for another app.
    @MainActor func test_aSchemeMismatchIsReportedAsSuch() async {
        let c = client(status: 403, body: ["error": "wrong app", "code": "scheme_mismatch"], captured: LockedBox())
        do {
            _ = try await c.exchange(code: "x", binding: "install-1234", prompt: AddressPrompt(notificationId: "n", action: nil, windowId: nil, claimId: nil, exchangeCode: "x", scheme: "acmebank"))
            XCTFail("expected an error")
        } catch let e as FlowError {
            XCTAssertEqual(e.serverCode, "scheme_mismatch")
            XCTAssertTrue(AddressProgressModel.failureMessage(e).contains("different app"))
        } catch { XCTFail("\(error)") }
    }

    func test_anAddressTokenIsNotTheWindowsToken() async throws {
        let prompt = AddressPrompt(notificationId: "n", action: nil, windowId: "win_1", claimId: "clm_1", exchangeCode: "xc")
        let c = client(body: ["token": "adt_1", "token_type": "address", "claim_id": "clm_1", "expires_at": "2027-01-15T08:00:00Z"], captured: LockedBox())
        let t = try await c.exchange(code: "xc", binding: "install-1234", prompt: prompt)
        XCTAssertFalse(t.isObservation)
        XCTAssertNil(t.windowId, "check-ins belong to windows; a claim token has none")
    }

    func test_bindingIsEightTo128SafeCharacters() {
        XCTAssertTrue(AddressBinding.isValid(UUID().uuidString.lowercased()))
        XCTAssertFalse(AddressBinding.isValid("short"))
        XCTAssertFalse(AddressBinding.isValid(String(repeating: "a", count: 129)))
        XCTAssertFalse(AddressBinding.isValid("has space here"))
        let storage = InMemoryAddressSecretStorage()
        let id = AddressBinding.id(storage: storage)
        XCTAssertEqual(AddressBinding.id(storage: storage), id, "stable per install, so a repeated exchange gets the same token")
    }

    func test_anUsedOrExpiredCodeIsReportedAsSuch() async {
        let c = client(status: 410, body: ["error": "gone", "code": "code_invalid"], captured: LockedBox())
        do {
            _ = try await c.exchange(code: "x", binding: "install-1234", prompt: AddressPrompt(notificationId: "n", action: nil, windowId: nil, claimId: nil, exchangeCode: "x"))
            XCTFail("expected an error")
        } catch let e as FlowError {
            XCTAssertEqual(e.code, .tokenInvalid)
            XCTAssertEqual(e.serverCode, "code_invalid")
        } catch { XCTFail("\(error)") }
    }

    func test_progressIsReadWithTheObservationToken() async throws {
        let captured = LockedBox<URLRequest>()
        let c = client(body: AddressProgressTests.sample, captured: captured)
        let p = try await c.progress(token: token)
        XCTAssertEqual(p.unitsConfirmed, 2)
        let r = try XCTUnwrap(captured.value)
        XCTAssertEqual(r.url?.path, "/v1/address/windows/win_1/progress")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Bearer obs_secret")
        XCTAssertFalse(r.url!.absoluteString.contains("obs_secret"))
    }

    func test_anExpiredTokenIsTokenExpired() async {
        let c = client(status: 401, body: ["error": "expired", "code": "token_expired"], captured: LockedBox())
        do {
            _ = try await c.progress(token: token)
            XCTFail("expected an error")
        } catch let e as FlowError {
            XCTAssertEqual(e.code, .tokenExpired)
        } catch { XCTFail("\(error)") }
    }

    func test_stopAndWithdrawAreIdempotentWrites() async throws {
        let captured = LockedBox<URLRequest>()
        let c = client(status: 204, body: nil, captured: captured)
        try await c.stop(token: token)
        XCTAssertEqual(captured.value?.url?.path, "/v1/address/windows/win_1/stop")
        XCTAssertNotNil(captured.value?.value(forHTTPHeaderField: "Idempotency-Key"))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: captured.value!.httpBody!) as? [String: String])?["reason"], "customer")
        try await c.withdraw(token: token, purpose: "address.check_in", textVersion: "ios-check-in-1")
        let body = try JSONSerialization.jsonObject(with: captured.value!.httpBody!) as? [String: String]
        XCTAssertEqual(body?["purpose"], "address.check_in")
        XCTAssertEqual(body?["action"], "withdrawn")
        XCTAssertEqual(captured.value?.url?.path, "/v1/address/windows/win_1/consents")
    }

    func test_outOfRunCheckIn_initSessionAndSubmit() async throws {
        let captured = LockedBox<URLRequest>()
        let c = client(body: ["result": "counted", "unit_date": "2027-01-15", "message_key": "check_in.counted"], captured: captured)
        _ = try? await c.checkInInitSession(token: token)
        var r = try XCTUnwrap(captured.value)
        XCTAssertEqual(r.url?.path, "/v1/address/windows/win_1/check-ins/init-session")
        XCTAssertEqual(r.httpMethod, "POST")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Bearer obs_secret")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: r.httpBody!) as? [String: String], ["purpose": "check_in"])

        let inputs = CheckInCapture.buildInputs(sessionId: "sess_1", burstId: "b1", readings: [], burstEndedAt: Date())
        let result = try await c.submitCheckIn(token: token, inputs: inputs)
        XCTAssertEqual(result, CheckInResult(result: "counted", unitDate: "2027-01-15", messageKey: "check_in.counted"))
        r = try XCTUnwrap(captured.value)
        XCTAssertEqual(r.url?.path, "/v1/address/windows/win_1/check-ins")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Bearer obs_secret")
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: r.httpBody!) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["burst", "session_id"])
        XCTAssertEqual((body["burst"] as? [String: Any])?["readings"] as? [String], [], "an empty burst is still sent")
    }

    func test_outOfRunInitSessionWithoutEnvironmentIsAnError_neverProduction() async {
        let session: [String: Any] = ["session_id": "s", "session_token": "t", "nonce": "n", "policy": [:], "upload": [:]]
        let c = client(body: session, captured: LockedBox())
        do {
            _ = try await c.checkInInitSession(token: token)
            XCTFail("expected an error")
        } catch let e as FlowError {
            XCTAssertEqual(e.serverCode, AddressModuleClient.missingEnvironmentCode)
        } catch { XCTFail("\(error)") }
        var bad = session
        bad["environment"] = "staging"
        do {
            _ = try await client(body: bad, captured: LockedBox()).checkInInitSession(token: token)
            XCTFail("an unknown environment is no environment")
        } catch let e as FlowError {
            XCTAssertEqual(e.serverCode, AddressModuleClient.missingEnvironmentCode)
        } catch { XCTFail("\(error)") }
    }

    func test_outOfRunConsentGoesToTheWindowsConsents() async throws {
        let captured = LockedBox<URLRequest>()
        let c = client(status: 204, body: nil, captured: captured)
        try await c.grant(token: token, purpose: AddressConsent.checkIn)
        XCTAssertEqual(captured.value?.url?.path, "/v1/address/windows/win_1/consents")
        let body = try JSONSerialization.jsonObject(with: captured.value!.httpBody!) as? [String: String]
        XCTAssertEqual(body?["purpose"], "address.check_in")
        XCTAssertEqual(body?["action"], "granted")
    }
}

final class AddressProgressTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    /// The 16.4 example.
    static let sample: [String: Any] = [
        "window_id": "win_1", "profile": "home", "route": "passive", "state": "observing",
        "units": ["confirmed": 2, "needed": 3],
        "days": [
            ["date": "2026-12-01", "state": "confirmed", "first_inside": "22:10", "last_inside": "06:40", "observations": 31],
            ["date": "2026-12-03", "state": "missed", "reason": "no_readings", "readings_stopped_at": "20:52"],
        ],
        "ends_at": "2026-12-06T22:00:00Z", "extended": false,
        "health": ["state": "working", "last_reading_at": "2026-12-04T19:56:00Z", "fix": NSNull()],
        "next_action": ["kind": "none"],
        "headline_key": "progress.home.two_of_three",
    ]

    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    func test_decodesTheProgressView() throws {
        let p = try XCTUnwrap(AddressProgress.decode(Self.sample))
        XCTAssertEqual(p.unitsNeeded, 3)
        XCTAssertEqual(p.days.count, 2)
        XCTAssertEqual(p.healthState, "working")
        XCTAssertEqual(p.nextAction.kind, "none")
        XCTAssertFalse(p.isEnded)
    }

    func test_headlineSaysTheCountAndTheEndDay() throws {
        let p = try XCTUnwrap(AddressProgress.decode(Self.sample))
        XCTAssertEqual(AddressProgressCopy.headline(p, calendar: utc), "2 of 3 nights confirmed. Ends Sunday.")
        var shop = Self.sample
        shop["profile"] = "shop"
        XCTAssertEqual(AddressProgressCopy.headline(AddressProgress.decode(shop)!, calendar: utc), "2 of 3 trading days confirmed. Ends Sunday.")
        var ended = Self.sample
        ended["state"] = "ended"
        ended["stop_code"] = "completed"
        XCTAssertEqual(AddressProgressCopy.headline(AddressProgress.decode(ended)!, calendar: utc), "Your home address is confirmed.")
    }

    func test_eachDayHasItsTimesCountOrReason() throws {
        let p = try XCTUnwrap(AddressProgress.decode(Self.sample))
        XCTAssertEqual(AddressProgressCopy.dayLine(p.days[0], calendar: utc), "Tue 1 Dec: confirmed, 22:10 to 06:40, 31 readings")
        XCTAssertEqual(AddressProgressCopy.dayLine(p.days[1], calendar: utc), "Thu 3 Dec: not counted, no readings from your phone")
    }

    func test_healthAlwaysSaysWorkingOrWhyNot() {
        XCTAssertFalse(AddressProgressCopy.health("working").needsFix)
        XCTAssertTrue(AddressProgressCopy.health("not_working").needsFix)
        XCTAssertFalse(AddressProgressCopy.health(nil).text.isEmpty)
    }
}

final class AddressReminderTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    private func at(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }

    private func progress(confirmed: Int = 0, state: String = "observing", profile: String = "home", next: [String: Any] = ["kind": "none"]) -> AddressProgress {
        var j = AddressProgressTests.sample
        j["units"] = ["confirmed": confirmed, "needed": 3]
        j["state"] = state
        j["profile"] = profile
        j["next_action"] = next
        return AddressProgress.decode(j)!
    }

    func test_firstEveningIsAt1830OnTheFirstDay() throws {
        let plan = AddressReminderPlanner.plan(progress: progress(), firstSeenAt: at("2026-12-01T10:00:00Z"), now: at("2026-12-01T12:00:00Z"), calendar: utc)
        let first = try XCTUnwrap(plan.first { $0.template == "NT-FIRST-EVENING" })
        XCTAssertEqual(first.fireAt, at("2026-12-01T18:30:00Z"))
        XCTAssertEqual(first.body, "Tonight is night 1. Keep your phone on and with you at home.")
        XCTAssertEqual(AddressPrompt.parseLocal(first.link)?.windowId, "win_1")
        XCTAssertEqual(first.identifier(windowId: "win_1"), "ai.usesense.address.NT-FIRST-EVENING.win_1")
    }

    func test_firstEveningIsNotScheduledLateOrOnceANightCounts() {
        let first = at("2026-12-01T10:00:00Z")
        XCTAssertTrue(AddressReminderPlanner.plan(progress: progress(), firstSeenAt: first, now: at("2026-12-01T19:00:00Z"), calendar: utc).isEmpty)
        XCTAssertTrue(AddressReminderPlanner.plan(progress: progress(confirmed: 1), firstSeenAt: first, now: at("2026-12-01T12:00:00Z"), calendar: utc).isEmpty)
        XCTAssertTrue(AddressReminderPlanner.plan(progress: progress(state: "ended"), firstSeenAt: first, now: at("2026-12-01T12:00:00Z"), calendar: utc).isEmpty)
        XCTAssertEqual(
            AddressReminderPlanner.plan(progress: progress(profile: "shop"), firstSeenAt: first, now: at("2026-12-01T12:00:00Z"), calendar: utc).first?.body,
            "Today is trading day 1. Keep your phone on and with you at your shop."
        )
    }

    func test_aCheckInSlotIsAnnounced_outsideQuietHours() throws {
        let now = at("2026-12-02T12:00:00Z")
        let first = at("2026-11-30T10:00:00Z")
        let daytime = AddressReminderPlanner.plan(progress: progress(next: ["kind": "check_in", "opens_at": "2026-12-02T18:00:00.000Z", "closes_at": "2026-12-02T21:00:00.000Z"]), firstSeenAt: first, now: now, calendar: utc)
        XCTAssertEqual(daytime.map(\.fireAt), [at("2026-12-02T18:00:00Z")])
        // Opens at 05:00, inside quiet hours: moved to 07:00 while still open.
        let early = AddressReminderPlanner.plan(progress: progress(next: ["kind": "check_in", "opens_at": "2026-12-03T05:00:00Z", "closes_at": "2026-12-03T09:00:00Z"]), firstSeenAt: first, now: now, calendar: utc)
        XCTAssertEqual(early.map(\.fireAt), [at("2026-12-03T07:00:00Z")])
        // Closed before quiet hours end: not announced at all.
        let gone = AddressReminderPlanner.plan(progress: progress(next: ["kind": "check_in", "opens_at": "2026-12-02T22:00:00Z", "closes_at": "2026-12-03T01:00:00Z"]), firstSeenAt: first, now: now, calendar: utc)
        XCTAssertTrue(gone.isEmpty)
    }

    func test_quietHoursAre21To07() {
        XCTAssertTrue(AddressReminderPlanner.isQuiet(at("2026-12-02T21:00:00Z"), calendar: utc))
        XCTAssertTrue(AddressReminderPlanner.isQuiet(at("2026-12-02T06:59:00Z"), calendar: utc))
        XCTAssertFalse(AddressReminderPlanner.isQuiet(at("2026-12-02T07:00:00Z"), calendar: utc))
        XCTAssertEqual(AddressReminderPlanner.outsideQuietHours(at("2026-12-02T23:30:00Z"), calendar: utc), at("2026-12-03T07:00:00Z"))
    }

    private final class FakeCenter: AddressNotificationCenter {
        var status: UNAuthorizationStatus
        var pending: [String]
        var added: [UNNotificationRequest] = []
        var removed: [String] = []
        var permissionRequests = 0
        init(status: UNAuthorizationStatus, pending: [String] = []) { self.status = status; self.pending = pending }
        func authorization() async -> UNAuthorizationStatus { status }
        func requestAuthorization() async -> Bool { permissionRequests += 1; return true }
        func pendingIdentifiers() async -> [String] { pending }
        func add(_ request: UNNotificationRequest) async throws { added.append(request) }
        func removePending(_ identifiers: [String]) { removed += identifiers }
    }

    private var plan: [PlannedReminder] {
        AddressReminderPlanner.plan(progress: progress(), firstSeenAt: at("2026-12-01T10:00:00Z"), now: at("2026-12-01T12:00:00Z"), calendar: utc)
    }

    func test_withoutPermission_nothingIsScheduled_andNothingIsAsked() async {
        let center = FakeCenter(status: .notDetermined)
        let added = await AddressReminderScheduler(center: center, calendar: utc).apply(plan, windowId: "win_1")
        XCTAssertEqual(added, 0)
        XCTAssertEqual(center.permissionRequests, 0, "PR-3: only our screen leads to the system prompt")
        XCTAssertTrue(center.added.isEmpty)
    }

    func test_withPermission_replacesOnlyThisWindowsPendingReminders() async throws {
        let center = FakeCenter(status: .authorized, pending: [
            "ai.usesense.address.NT-FIRST-EVENING.win_0", "ai.usesense.address.NT-CHECKIN-SLOT.20261202T1800Z.win_0",
            "ai.usesense.address.NT-FIRST-EVENING.win_1", "ai.usesense.address.NT-CHECKIN-SLOT.20261202T1800Z.win_1", "host.app.reminder",
        ])
        let added = await AddressReminderScheduler(center: center, calendar: utc).apply(plan, windowId: "win_1")
        XCTAssertEqual(added, 1)
        XCTAssertEqual(center.removed, ["ai.usesense.address.NT-FIRST-EVENING.win_1", "ai.usesense.address.NT-CHECKIN-SLOT.20261202T1800Z.win_1"],
                       "another window's reminders and the host app's own are untouched")
        let request = try XCTUnwrap(center.added.first)
        XCTAssertEqual(request.identifier, "ai.usesense.address.NT-FIRST-EVENING.win_1")
        XCTAssertNotNil(AddressReminderPlanner.link(fromUserInfo: request.content.userInfo))
        let trigger = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
        XCTAssertEqual(trigger.dateComponents.hour, 18)
        XCTAssertEqual(trigger.dateComponents.minute, 30)
        XCTAssertFalse(trigger.repeats)
    }

    /// `upcoming_slots`: one reminder per slot, each with its own
    /// identifier, so they live side by side.
    func test_everyUpcomingSlotGetsItsOwnReminder() throws {
        let now = at("2026-12-02T12:00:00Z")
        let p = progress(next: ["kind": "check_in", "opens_at": "2026-12-02T18:00:00Z", "closes_at": "2026-12-02T21:00:00Z", "upcoming_slots": [
            ["opens_at": "2026-12-02T10:00:00Z", "closes_at": "2026-12-02T13:00:00Z"], // open now: its reminder time has passed
            ["opens_at": "2026-12-02T18:00:00Z", "closes_at": "2026-12-02T21:00:00Z"],
            ["opens_at": "2026-12-03T18:00:00Z", "closes_at": "2026-12-03T21:00:00Z"],
            ["opens_at": "2026-12-04T18:00:00.000Z", "closes_at": "2026-12-04T21:00:00.000Z"],
        ]])
        XCTAssertEqual(p.nextAction.upcomingSlots?.count, 4)
        let plan = AddressReminderPlanner.plan(progress: p, firstSeenAt: at("2026-11-30T10:00:00Z"), now: now, calendar: utc)
        XCTAssertEqual(plan.map(\.fireAt), [at("2026-12-02T18:00:00Z"), at("2026-12-03T18:00:00Z"), at("2026-12-04T18:00:00Z")])
        XCTAssertEqual(plan.map { $0.identifier(windowId: "win_1") }, [
            "ai.usesense.address.NT-CHECKIN-SLOT.20261202T1800Z.win_1",
            "ai.usesense.address.NT-CHECKIN-SLOT.20261203T1800Z.win_1",
            "ai.usesense.address.NT-CHECKIN-SLOT.20261204T1800Z.win_1",
        ])
        XCTAssertEqual(Set(plan.map { $0.identifier(windowId: "win_1") }).count, plan.count, "distinct identifiers")
        XCTAssertTrue(plan.allSatisfy { AddressPrompt.parseLocal($0.link)?.windowId == "win_1" })
        // Not after the token expires.
        let short = AddressReminderPlanner.plan(progress: p, firstSeenAt: at("2026-11-30T10:00:00Z"), now: now,
                                                tokenExpiresAt: at("2026-12-03T19:00:00Z"), calendar: utc)
        XCTAssertEqual(short.map(\.fireAt), [at("2026-12-02T18:00:00Z"), at("2026-12-03T18:00:00Z")])
        // An empty list from the server means no slot is left.
        let none = progress(next: ["kind": "check_in", "opens_at": "2026-12-02T18:00:00Z", "upcoming_slots": [Any]()])
        XCTAssertTrue(AddressReminderPlanner.plan(progress: none, firstSeenAt: at("2026-11-30T10:00:00Z"), now: now, calendar: utc).isEmpty)
    }

    /// A 05:00 to 08:00 morning slot: the reminder moves out of quiet hours
    /// to 07:00 and still fits; a slot that closes before 07:00 gets none.
    func test_upcomingSlots_quietHoursShift() {
        let now = at("2026-12-02T12:00:00Z")
        let p = progress(next: ["kind": "check_in", "upcoming_slots": [
            ["opens_at": "2026-12-03T05:00:00Z", "closes_at": "2026-12-03T08:00:00Z"],
            ["opens_at": "2026-12-03T22:00:00Z", "closes_at": "2026-12-04T01:00:00Z"],
            ["opens_at": "2026-12-04T05:00:00Z", "closes_at": "2026-12-04T08:00:00Z"],
        ]])
        let plan = AddressReminderPlanner.plan(progress: p, firstSeenAt: at("2026-11-30T10:00:00Z"), now: now, calendar: utc)
        XCTAssertEqual(plan.map(\.fireAt), [at("2026-12-03T07:00:00Z"), at("2026-12-04T07:00:00Z")])
        XCTAssertEqual(plan.first?.identifier(windowId: "w"), "ai.usesense.address.NT-CHECKIN-SLOT.20261203T0500Z.w", "keyed by the slot's start")
    }

    /// Never more than 14 slot reminders a window, and never past the
    /// app's 64 pending notifications.
    func test_slotReminders_capped() async {
        var slots: [[String: Any]] = []
        let f = ISO8601DateFormatter()
        for day in 0..<20 {
            let opens = at("2026-12-02T18:00:00Z").addingTimeInterval(Double(day) * 86_400)
            slots.append(["opens_at": f.string(from: opens), "closes_at": f.string(from: opens.addingTimeInterval(3 * 3600))])
        }
        let p = progress(confirmed: 1, next: ["kind": "check_in", "upcoming_slots": slots])
        let plan = AddressReminderPlanner.plan(progress: p, firstSeenAt: at("2026-11-30T10:00:00Z"), now: at("2026-12-02T12:00:00Z"), calendar: utc)
        XCTAssertEqual(plan.count, AddressReminderPlanner.maxSlotReminders)
        let center = FakeCenter(status: .authorized, pending: (0..<60).map { "host.app.\($0)" })
        let added = await AddressReminderScheduler(center: center, calendar: utc).apply(plan, windowId: "win_1")
        XCTAssertEqual(added, 4, "only the room left under 64")
        XCTAssertEqual(center.added.first?.identifier, "ai.usesense.address.NT-CHECKIN-SLOT.20261202T1800Z.win_1", "earliest first")
    }

    /// An old server sends no `upcoming_slots`: the next slot alone.
    func test_withoutUpcomingSlots_theNextSlotAlone() {
        let p = progress(next: ["kind": "check_in", "opens_at": "2026-12-02T18:00:00Z", "closes_at": "2026-12-02T21:00:00Z"])
        XCTAssertNil(p.nextAction.upcomingSlots)
        XCTAssertEqual(p.nextAction.slots, [AddressProgress.NextAction.Slot(opensAt: at("2026-12-02T18:00:00Z"), closesAt: at("2026-12-02T21:00:00Z"))])
    }

    func test_cancelWindow_leavesOtherWindows() async {
        let center = FakeCenter(status: .authorized, pending: [
            "ai.usesense.address.NT-CHECKIN-SLOT.20261202T1800Z.win_1", "ai.usesense.address.NT-CHECKIN-SLOT.20261202T1800Z.win_2", "host.app.reminder",
        ])
        await AddressReminderScheduler(center: center).cancel(windowId: "win_1")
        XCTAssertEqual(center.removed, ["ai.usesense.address.NT-CHECKIN-SLOT.20261202T1800Z.win_1"])
    }

    func test_stoppingCancelsOnlyOurs() async {
        let center = FakeCenter(status: .authorized, pending: ["ai.usesense.address.NT-CHECKIN-SLOT.win_1", "host.app.reminder"])
        await AddressReminderScheduler(center: center).cancelAll()
        XCTAssertEqual(center.removed, ["ai.usesense.address.NT-CHECKIN-SLOT.win_1"])
    }
}

/// The module: a deep link's code is exchanged once and the token stored.
@MainActor
final class AddressModuleTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    func test_aCodeIsExchangedAndStored_andAFailedExchangeFallsBackToTheHeldToken() async {
        let module = AddressModule()
        let storage = InMemoryAddressSecretStorage()
        module.store = AddressTokenStore(storage: storage)
        module.bindingId = { "install-1234" }
        let calls = LockedBox<Int>()
        calls.set(0)
        let statusBox = LockedBox<Int>()
        statusBox.set(200)
        module.makeClient = { base in
            AddressModuleClient(baseURL: base) { request in
                calls.set((calls.value ?? 0) + 1)
                let status = statusBox.value ?? 200
                let body: [String: Any] = status == 200 ? ["token": "obs_1", "token_type": "observation", "window_id": "win_9"] : ["error": "gone", "code": "code_invalid"]
                return (try JSONSerialization.data(withJSONObject: body), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
        }
        module.accept(AddressPrompt(notificationId: "n", action: nil, windowId: nil, claimId: "c", exchangeCode: "xc"))
        guard case .success(let token) = await module.currentToken() else { return XCTFail("expected a token") }
        XCTAssertEqual(token.token, "obs_1")
        XCTAssertEqual(module.store.load()?.windowId, "win_9")
        XCTAssertEqual(calls.value, 1)

        statusBox.set(410)
        module.accept(AddressPrompt(notificationId: "n", action: nil, windowId: nil, claimId: "c", exchangeCode: "used"))
        guard case .success(let held) = await module.currentToken() else { return XCTFail("the held token still serves") }
        XCTAssertEqual(held.token, "obs_1")

        module.store.clear()
        module.accept(AddressPrompt(notificationId: "n", action: nil, windowId: nil, claimId: "c", exchangeCode: "used"))
        guard case .failure(let e) = await module.currentToken() else { return XCTFail("expected a failure") }
        XCTAssertEqual(e.serverCode, "code_invalid")
    }

    func test_aCodeIsIgnoredWhenTheWindowsObservationTokenIsHeld() async {
        let module = AddressModule()
        module.store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        module.store.save(AddressToken(token: "obs_held", tokenType: "observation", windowId: "win_1", claimId: nil, expiresAt: nil, firstSeenAt: Date(), apiBaseURL: "https://api.usesense.ai"))
        let calls = LockedBox<Int>()
        module.makeClient = { base in AddressModuleClient(baseURL: base) { _ in calls.set(1); throw URLError(.cancelled) } }
        module.accept(AddressPrompt(notificationId: "n", action: "check_in", windowId: "win_1", claimId: nil, exchangeCode: "xc"))
        XCTAssertNil(module.exchange)
        guard case .success(let t) = await module.currentToken() else { return XCTFail("the held token serves") }
        XCTAssertEqual(t.token, "obs_held")
        XCTAssertNil(calls.value)
        // Another window's code is exchanged.
        module.accept(AddressPrompt(notificationId: "n", action: "check_in", windowId: "win_2", claimId: nil, exchangeCode: "xc"))
        XCTAssertNotNil(module.exchange)
    }

    func test_anAddressTokenNeverReplacesTheWindowsObservationToken() {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        store.save(AddressToken(token: "obs_held", tokenType: "observation", windowId: "win_1", claimId: nil, expiresAt: nil, firstSeenAt: Date(), apiBaseURL: "x"))
        store.save(AddressToken(token: "adt_1", tokenType: "address", windowId: nil, claimId: "clm_1", expiresAt: nil, firstSeenAt: Date(), apiBaseURL: "x"))
        XCTAssertEqual(store.load()?.token, "obs_held")
        store.save(AddressToken(token: "obs_2", tokenType: "observation", windowId: "win_2", claimId: nil, expiresAt: nil, firstSeenAt: Date(), apiBaseURL: "x"))
        XCTAssertEqual(store.load()?.token, "obs_held", "a newer window's token is held beside it, not over it (I3)")
    }

    func test_aLinkWithoutACodeCallsNothing() async {
        let module = AddressModule()
        module.store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        let calls = LockedBox<Int>()
        module.makeClient = { base in AddressModuleClient(baseURL: base) { _ in calls.set(1); throw URLError(.cancelled) } }
        module.accept(AddressPrompt(notificationId: "n", action: "open_progress", windowId: "win_1", claimId: nil, exchangeCode: nil))
        XCTAssertNil(module.exchange)
        _ = await module.currentToken()
        XCTAssertNil(calls.value)
    }
}

/// The notification center as the module sees it, for the I3, I5 and I7
/// tests: pending identifiers in memory.
private final class RecordingCenter: AddressNotificationCenter {
    var pending: [String]
    init(pending: [String]) { self.pending = pending }
    func authorization() async -> UNAuthorizationStatus { .authorized }
    func requestAuthorization() async -> Bool { true }
    func pendingIdentifiers() async -> [String] { pending }
    func add(_ request: UNNotificationRequest) async throws { pending.append(request.identifier) }
    func removePending(_ identifiers: [String]) { pending.removeAll { identifiers.contains($0) } }
}

/// A center that reports what is added.
private final class AddingCenter: AddressNotificationCenter {
    let onAdd: (UNNotificationRequest) -> Void
    init(onAdd: @escaping (UNNotificationRequest) -> Void) { self.onAdd = onAdd }
    func authorization() async -> UNAuthorizationStatus { .authorized }
    func requestAuthorization() async -> Bool { true }
    func pendingIdentifiers() async -> [String] { [] }
    func add(_ request: UNNotificationRequest) async throws { onAdd(request) }
    func removePending(_ identifiers: [String]) {}
}

/// Whose address a check is (R12), one token per window (I3), reminders
/// that go with their token (I5) and `clear()` (I7).
@MainActor
final class AddressWindowsTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    nonisolated let handled = LockedBox<String>()

    // MARK: Local prompts: the Place's time zone

    func test_promptsAreDecodedWithThePlacesTimeZone() {
        let prompts = AddressLocalPrompt.decode(["prompts": [[
            "notification_id": "ntf_1", "template": "NT-NIGHT-MISSED", "title": "T", "body": "B",
            "actions": [["id": "open_progress", "label": "Open"]], "expires_at": "2027-01-15T08:00:00Z", "time_zone": "America/Santiago",
        ]]])
        XCTAssertEqual(prompts, [AddressLocalPrompt(
            notificationId: "ntf_1", template: "NT-NIGHT-MISSED", title: "T", body: "B",
            actions: [.init(id: "open_progress", label: "Open")], expiresAt: Date(timeIntervalSince1970: 1_800_000_000), timeZone: "America/Santiago"
        )])
        XCTAssertEqual(prompts.first?.zone?.identifier, "America/Santiago")
        XCTAssertEqual(AddressLocalPrompt.decode(["prompts": [["template": "x"]]]), [], "no id, no prompt")
    }

    /// Quiet hours are the Place's: 21:30 in Lagos is quiet even when the
    /// phone's zone says 20:30.
    func test_remindersUseThePlacesTimeZoneForQuietHours() throws {
        var j = AddressProgressTests.sample
        j["units"] = ["confirmed": 0, "needed": 3]
        j["next_action"] = ["kind": "check_in", "opens_at": "2026-12-01T20:30:00Z", "closes_at": "2026-12-02T09:00:00Z"]
        let p = try XCTUnwrap(AddressProgress.decode(j))
        let f = ISO8601DateFormatter()
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let lagos = AddressReminderPlanner.calendar(placeTimeZone: "Africa/Lagos", base: utc)
        XCTAssertEqual(lagos.timeZone.identifier, "Africa/Lagos")
        XCTAssertEqual(AddressReminderPlanner.calendar(placeTimeZone: "Not/AZone", base: utc).timeZone, utc.timeZone)
        let firstSeen = f.date(from: "2026-12-01T10:00:00Z")!
        let now = f.date(from: "2026-12-01T12:00:00Z")!
        let phone = AddressReminderPlanner.plan(progress: p, firstSeenAt: firstSeen, now: now, calendar: utc)
        XCTAssertEqual(phone.first { $0.template == "NT-CHECKIN-SLOT" }?.fireAt, f.date(from: "2026-12-01T20:30:00Z"))
        let place = AddressReminderPlanner.plan(progress: p, firstSeenAt: firstSeen, now: now, calendar: lagos)
        XCTAssertEqual(place.first { $0.template == "NT-CHECKIN-SLOT" }?.fireAt, f.date(from: "2026-12-02T06:00:00Z"), "07:00 in Lagos")
        XCTAssertEqual(place.first { $0.template == "NT-FIRST-EVENING" }?.fireAt, f.date(from: "2026-12-01T17:30:00Z"), "18:30 in Lagos")
    }

    func test_aScheduledReminderFiresInThePlacesZone() async throws {
        var added: [UNNotificationRequest] = []
        let recording = AddingCenter { added.append($0) }
        var j = AddressProgressTests.sample
        j["units"] = ["confirmed": 0, "needed": 3]
        let p = try XCTUnwrap(AddressProgress.decode(j))
        let lagos = AddressReminderPlanner.calendar(placeTimeZone: "Africa/Lagos")
        let now = Date()
        let plan = [PlannedReminder(template: "NT-FIRST-EVENING", fireAt: now.addingTimeInterval(3600), title: "t", body: "b",
                                    link: AddressPrompt.link(notificationId: "local-first-evening", action: "open_progress", windowId: p.windowId))]
        _ = await AddressReminderScheduler(center: recording, calendar: lagos).apply(plan, windowId: p.windowId)
        let trigger = try XCTUnwrap(added.first?.trigger as? UNCalendarNotificationTrigger)
        XCTAssertEqual(trigger.dateComponents.timeZone?.identifier, "Africa/Lagos")
        XCTAssertEqual(trigger.nextTriggerDate().map { abs($0.timeIntervalSince(now.addingTimeInterval(3600))) < 61 }, true)
    }

    func test_theProgressScreenTakesThePromptsAndKeepsThePlacesZone() async {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        store.save(obs("win_1"))
        let model = AddressProgressModel(module: module(store: store, center: RecordingCenter(pending: [])))
        await model.load()
        XCTAssertEqual(model.prompts.map(\.notificationId), ["ntf_7"], "shown at once on the screen")
        XCTAssertEqual(store.load(windowId: "win_1")?.placeTimeZone, "Africa/Lagos")
        XCTAssertEqual(handled.value, "/v1/address/windows/win_1/prompts/ntf_7/handled", "NT-2: opened")
    }

    private func obs(_ window: String, expires: Date? = nil) -> AddressToken {
        AddressToken(token: "obs_\(window)", tokenType: "observation", windowId: window, claimId: nil, expiresAt: expires, firstSeenAt: Date(), apiBaseURL: "https://api.usesense.ai")
    }

    nonisolated private func progressBody(_ window: String, area: String?, region: String?, operatorName: String?) -> [String: Any] {
        var j = AddressProgressTests.sample
        j["window_id"] = window
        var subject: [String: Any] = [:]
        if let area { subject["area"] = area }
        if let region { subject["region"] = region }
        if !subject.isEmpty { j["subject_address"] = subject }
        if let operatorName { j["operator_name"] = operatorName }
        return j
    }

    /// A server: the exchange gives win_2's token; progress answers per
    /// window; a refused token answers 401 token_expired.
    private func module(store: AddressTokenStore, center: RecordingCenter, refused: Set<String> = [], consentRefused: Set<String> = []) -> AddressModule {
        let module = AddressModule()
        module.store = store
        module.center = center
        module.bindingId = { "install-1234" }
        module.canCheckIn = { true }
        module.makeClient = { base in
            AddressModuleClient(baseURL: base) { request in
                let path = request.url!.path
                let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
                func reply(_ status: Int, _ body: Any) throws -> (Data, URLResponse) {
                    (try JSONSerialization.data(withJSONObject: body), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                }
                if path == "/v1/address/tokens/exchange" {
                    return try reply(200, ["token": "obs_win_2", "token_type": "observation", "window_id": "win_2"])
                }
                if refused.contains(where: { auth.hasSuffix($0) }) { return try reply(401, ["error": "expired", "code": "token_expired"]) }
                if consentRefused.contains(where: { auth.hasSuffix($0) }) { return try reply(403, ["error": "no consent", "code": "consent_required"]) }
                if path.hasSuffix("/win_1/prompts") {
                    return try reply(200, ["prompts": [[
                        "notification_id": "ntf_7", "template": "NT-CHECKIN-SLOT", "title": "Address check", "body": "You can check in now.",
                        "actions": [["id": "check_in", "label": "Check in"]], "expires_at": "2099-01-01T00:00:00Z", "time_zone": "Africa/Lagos",
                    ]]])
                }
                if path.contains("/prompts/") && path.hasSuffix("/handled") {
                    self.handled.set(path)
                    return (Data(), HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!)
                }
                if path.hasSuffix("/win_1/progress") { return try reply(200, self.progressBody("win_1", area: "Ikeja", region: "Lagos", operatorName: "Acme Bank")) }
                if path.hasSuffix("/win_2/progress") { return try reply(200, self.progressBody("win_2", area: nil, region: "Abuja", operatorName: "Kudi Loans")) }
                return try reply(404, ["error": "not found"])
            }
        }
        return module
    }

    // MARK: R12

    func test_theProgressSaysWhoseAddressItIs_whenTheServerSends() throws {
        let p = try XCTUnwrap(AddressProgress.decode(progressBody("win_1", area: "Ikeja", region: "Lagos", operatorName: "Acme Bank")))
        XCTAssertEqual(p.subjectArea, "Ikeja")
        XCTAssertEqual(p.subjectRegion, "Lagos")
        XCTAssertEqual(p.operatorName, "Acme Bank")
        XCTAssertEqual(AddressProgressCopy.whose(p), ["Address: Ikeja, Lagos", "Requested by Acme Bank"])
        XCTAssertEqual(AddressModule.checkInBullets(p).first, "Checking in for your address in Ikeja, Lagos, for Acme Bank.",
                       "the check-in explanation leads with whose address it is")
        let regionOnly = try XCTUnwrap(AddressProgress.decode(progressBody("win_1", area: nil, region: "Lagos", operatorName: nil)))
        XCTAssertEqual(AddressProgressCopy.whose(regionOnly), ["Address: Lagos"])
        let before = try XCTUnwrap(AddressProgress.decode(AddressProgressTests.sample))
        XCTAssertNil(before.subjectArea)
        XCTAssertNil(before.operatorName)
        XCTAssertEqual(AddressProgressCopy.whose(before), [], "a server before R12 sends neither, and nothing is shown")
        XCTAssertEqual(AddressModule.checkInBullets(before).count, 3)
    }

    // MARK: I3

    func test_aLinkForAnotherWindowAsksBeforeSwitching_andNamesBothChecks() async throws {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        store.save(obs("win_1"))
        let module = module(store: store, center: RecordingCenter(pending: []))
        let model = AddressProgressModel(module: module)
        await model.load()
        XCTAssertEqual(model.progress?.windowId, "win_1")
        XCTAssertEqual(store.load()?.operatorName, "Acme Bank", "whose address it is, kept with the token")

        module.accept(AddressPrompt(notificationId: "n", action: "check_in", windowId: "win_2", claimId: nil, exchangeCode: "xc"))
        model.prompt = module.pendingPrompt
        await model.load()
        let request = try XCTUnwrap(model.switchRequest, "the link for win_2 asks first")
        XCTAssertEqual(request.current.windowId, "win_1")
        XCTAssertEqual(request.incoming.windowId, "win_2")
        XCTAssertEqual(AddressProgressCopy.label(request.current), "Ikeja, Lagos, for Acme Bank")
        XCTAssertEqual(AddressProgressCopy.label(request.incoming), "Abuja, for Kudi Loans")
        XCTAssertEqual(store.load()?.windowId, "win_1", "nothing replaced before the person says so")
        XCTAssertNotNil(store.load(windowId: "win_2"), "the link's token is held too")

        await model.keepCurrent()
        XCTAssertNil(model.switchRequest)
        XCTAssertEqual(model.progress?.windowId, "win_1")
        XCTAssertEqual(store.load()?.windowId, "win_1")

        // The same link again, and this time the person switches.
        model.prompt = AddressPrompt(notificationId: "n", action: "check_in", windowId: "win_2", claimId: nil, exchangeCode: nil)
        await model.load()
        XCTAssertNotNil(model.switchRequest)
        await model.confirmSwitch()
        XCTAssertNil(model.switchRequest)
        XCTAssertEqual(store.load()?.windowId, "win_2")
        XCTAssertEqual(model.progress?.windowId, "win_2")
        XCTAssertEqual(model.shownToken?.windowId, "win_2", "a check-in now goes to the shown window")
        XCTAssertNotNil(store.load(windowId: "win_1"), "the first window's token is still held")
    }

    func test_aHeldWindowsLinkIsNotExchanged_evenWhenAnotherIsShown() {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        store.save(obs("win_1"))
        store.save(obs("win_2"))
        let module = module(store: store, center: RecordingCenter(pending: []))
        module.accept(AddressPrompt(notificationId: "n", action: nil, windowId: "win_2", claimId: nil, exchangeCode: "xc"))
        XCTAssertNil(module.exchange)
    }

    // MARK: I5

    func test_aRefusedTokenTakesItsRemindersWithIt() async {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        store.save(obs("win_1"))
        let center = RecordingCenter(pending: [
            "ai.usesense.address.NT-FIRST-EVENING.win_1", "ai.usesense.address.NT-CHECKIN-SLOT.win_2", "host.app.reminder",
        ])
        let model = AddressProgressModel(module: module(store: store, center: center, refused: ["obs_win_1"]))
        await model.load()
        XCTAssertEqual(model.message, AddressProgressModel.endedMessage)
        XCTAssertNil(store.load(windowId: "win_1"))
        XCTAssertEqual(center.pending, ["ai.usesense.address.NT-CHECKIN-SLOT.win_2", "host.app.reminder"],
                       "only the refused window's reminders go")
    }

    /// FS3: a refusal of one try (403 consent_required) never forgets the
    /// window's token; only a 401, a token_* code or window_ended does.
    func test_aConsentRefusalKeepsTheToken() async {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        store.save(obs("win_1"))
        let center = RecordingCenter(pending: ["ai.usesense.address.NT-FIRST-EVENING.win_1"])
        let model = AddressProgressModel(module: module(store: store, center: center, consentRefused: ["obs_win_1"]))
        await model.load()
        XCTAssertNotNil(store.load(windowId: "win_1"), "the token stays")
        XCTAssertEqual(center.pending, ["ai.usesense.address.NT-FIRST-EVENING.win_1"], "and its reminders")
        XCTAssertNotEqual(model.message, AddressProgressModel.endedMessage)
    }

    func test_whichErrorsEndTheToken() {
        func e(_ code: FlowError.Code, _ server: String?) -> FlowError { FlowError(code: code, message: "", serverCode: server) }
        XCTAssertTrue(AddressModule.endsToken(e(.tokenExpired, nil)), "401")
        XCTAssertTrue(AddressModule.endsToken(e(.tokenExpired, "invalid_token")))
        XCTAssertTrue(AddressModule.endsToken(e(.tokenInvalid, "token_revoked")))
        XCTAssertTrue(AddressModule.endsToken(e(.tokenInvalid, "window_ended")), "410 window_ended")
        XCTAssertFalse(AddressModule.endsToken(e(.tokenInvalid, "consent_required")), "matched before tokenInvalid")
        XCTAssertFalse(AddressModule.endsToken(e(.unknown, "consent_required")))
        XCTAssertFalse(AddressModule.endsToken(e(.unknown, "session_invalid")))
        XCTAssertFalse(AddressModule.endsToken(e(.unknown, "session_used")))
        XCTAssertFalse(AddressModule.endsToken(e(.unknown, "rate_limited")))
        XCTAssertFalse(AddressModule.endsToken(e(.tokenInvalid, "forbidden")), "a bare 403 keeps the token")
        XCTAssertEqual(CheckInRefusal.outOfRunMessage(for: e(.unknown, "rate_limited")), "You've reached today's limit for check-ins. You can try again tomorrow.")
    }

    func test_anExpiredTokenTakesItsRemindersWithIt() async {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        store.save(obs("win_1", expires: Date().addingTimeInterval(-60)))
        let center = RecordingCenter(pending: ["ai.usesense.address.NT-FIRST-EVENING.win_1", "host.app.reminder"])
        let module = module(store: store, center: center)
        await module.pruneExpired()
        XCTAssertEqual(center.pending, ["host.app.reminder"])
        XCTAssertTrue(store.all().isEmpty)
    }

    func test_noReminderIsPlannedForAfterTheTokenExpires() {
        var j = AddressProgressTests.sample
        j["units"] = ["confirmed": 0, "needed": 3]
        j["next_action"] = ["kind": "check_in", "opens_at": "2026-12-01T19:00:00Z", "closes_at": "2026-12-01T20:30:00Z"]
        let p = AddressProgress.decode(j)!
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let f = ISO8601DateFormatter()
        let firstSeen = f.date(from: "2026-12-01T10:00:00Z")!
        let now = f.date(from: "2026-12-01T12:00:00Z")!
        XCTAssertEqual(AddressReminderPlanner.plan(progress: p, firstSeenAt: firstSeen, now: now, calendar: utc).count, 2)
        let plan = AddressReminderPlanner.plan(progress: p, firstSeenAt: firstSeen, now: now, tokenExpiresAt: f.date(from: "2026-12-01T18:45:00Z")!, calendar: utc)
        XCTAssertEqual(plan.map(\.template), ["NT-FIRST-EVENING"], "the 19:00 slot reminder would outlive the token")
        XCTAssertEqual(AddressReminderPlanner.plan(progress: p, firstSeenAt: firstSeen, now: now, tokenExpiresAt: now, calendar: utc), [])
    }

    // MARK: I7

    func test_clearForgetsTokensBindingAndReminders_andNothingElse() async {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        store.save(obs("win_1"))
        store.save(obs("win_2"))
        let center = RecordingCenter(pending: ["ai.usesense.address.NT-FIRST-EVENING.win_1", "host.app.reminder"])
        let module = module(store: store, center: center)
        var bindingResets = 0
        module.resetBinding = { bindingResets += 1 }
        module.accept(AddressPrompt(notificationId: "n", action: nil, windowId: "win_3", claimId: nil, exchangeCode: "xc"))
        await module.clear()
        XCTAssertTrue(store.all().isEmpty)
        XCTAssertNil(store.load())
        XCTAssertEqual(bindingResets, 1)
        XCTAssertEqual(center.pending, ["host.app.reminder"], "the host app's own are untouched")
        XCTAssertNil(module.exchange)
        XCTAssertNil(module.pendingPrompt)
    }

    func test_theBindingIsNewAfterAReset() {
        let storage = InMemoryAddressSecretStorage()
        let first = AddressBinding.id(storage: storage)
        XCTAssertEqual(AddressBinding.id(storage: storage), first)
        AddressBinding.reset(storage: storage)
        XCTAssertNotEqual(AddressBinding.id(storage: storage), first)
    }

    func test_clearIsPublic() {
        // Compiles only while the host app can call it (on sign-out).
        let clear: ((() -> Void)?) -> Void = AddressCheck.clear(completion:)
        XCTAssertNotNil(clear)
    }

    func testSwitchLabelsTellSameNamedChecksApartByWhenAdded() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/London")!
        let now = Date(timeIntervalSince1970: 1_797_187_000) // 13 Dec 2026, 18:36 London
        func token(_ id: String, seen: Date, area: String? = nil) -> AddressToken {
            AddressToken(token: "t_\(id)", windowId: id, claimId: nil, expiresAt: nil, firstSeenAt: seen,
                         apiBaseURL: "https://example.test", subjectArea: area, operatorName: "Sense QA")
        }
        // Different places: named by place, no dates needed.
        let a = AddressProgressCopy.switchLabels(current: token("w1", seen: now, area: "Ikeja"), incoming: token("w2", seen: now, area: "Yaba"), now: now, calendar: cal)
        XCTAssertEqual(a.current, "Ikeja, for Sense QA")
        XCTAssertEqual(a.incoming, "Yaba, for Sense QA")
        // Same name: when each was added tells them apart.
        let old = now.addingTimeInterval(-9 * 86_400)
        let b = AddressProgressCopy.switchLabels(current: token("w1", seen: old), incoming: token("w2", seen: now), now: now, calendar: cal)
        XCTAssertEqual(b.current, "An address check for Sense QA, added 4 Dec")
        XCTAssertEqual(b.incoming, "An address check for Sense QA, added today at 18:36")
        let y = AddressProgressCopy.switchLabels(current: token("w1", seen: now.addingTimeInterval(-86_400)), incoming: token("w2", seen: now), now: now, calendar: cal)
        XCTAssertEqual(y.current, "An address check for Sense QA, added yesterday at 18:36")
    }

}
