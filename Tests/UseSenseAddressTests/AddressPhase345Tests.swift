import XCTest
import UIKit
import UserNotifications
@_spi(UseSenseAddress) @testable import UseSenseSDK
@_spi(UseSenseAR) @testable import UseSenseAddress

/// Phases 3 to 5 on iOS: the agent visit screens (visit_v1, AV-21), "This is
/// wrong" (15.5), and a claim's links outside a window (NT-REFRESH,
/// NT-EVIDENCE-REQUEST, NT-MOVE-CHECK, API-11).
final class VisitCaptureTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    /// The contract's action, as residency-agent-visit.ts visitAction builds it.
    static func action(choice: Bool = true, phone: Bool = true, rebooking: Bool = false, description: String? = "Blue gate by the pharmacy") -> [String: Any] {
        var config: [String: Any] = [
            "days": ["2026-12-07", "2026-12-08", "2026-12-09", "2026-12-10"],
            "bands": ["morning", "afternoon", "evening"],
            "choice": choice, "needs_phone": phone,
            "consent": ["purpose": "address.agent_visit", "text_version": "visit_consent_v1", "screen_id": "visit.availability"],
            "expect": ["working_days": 2, "description": description.map { $0 as Any } ?? NSNull()],
        ]
        if rebooking { config["rebooking"] = true }
        var fields: [[String: Any]] = []
        if choice {
            fields.append(["key": "visit_choice", "type": "select", "label": "How would you like to confirm your address?",
                           "options": [["value": "visit", "label": "Have someone visit"], ["value": "other", "label": "Another way"]]])
        }
        fields.append(["key": "visit_days", "type": "select", "label": "When are you usually at the address?",
                       "options": (config["days"] as! [String]).map { ["value": $0, "label": $0] }])
        fields.append(["key": "visit_band", "type": "select", "label": "Usually there in the",
                       "options": [["value": "morning", "label": "Morning, 9 to 12"], ["value": "afternoon", "label": "Afternoon, 12 to 4"]]])
        if phone { fields.append(["key": "visit_phone", "type": "tel", "label": "Phone number the agent can call"]) }
        fields.append(["key": "visit_directions", "type": "text", "label": "How would someone find you?", "required": false])
        fields.append(["key": "visit_consent", "type": "checkbox", "label": "I agree that my name ... are shared with the visiting agent."])
        return ["kind": "capture", "capture": "visit", "toolId": "residency_agent_visit", "visitConfig": config,
                "fallback": ["kind": "capture", "capture": "form", "fields": fields]]
    }

    private func spec(_ raw: [String: Any] = action()) throws -> VisitCaptureSpec {
        guard let spec = try PendingAction.decode(raw).visitSpec else { throw XCTSkip("not a visit") }
        return spec
    }

    func test_decodesTheVisitAction_withABoxPerDay_andNoConsentTick() throws {
        let s = try spec()
        XCTAssertEqual(s.fields.map(\.key), ["visit_choice", "visit_day:2026-12-07", "visit_day:2026-12-08", "visit_day:2026-12-09",
                                             "visit_day:2026-12-10", "visit_band", "visit_phone", "visit_directions"])
        XCTAssertEqual(s.fields[1].type, .checkbox)
        XCTAssertEqual(s.fields[1].label, "Mon 7 Dec")
        XCTAssertEqual(s.fields[5].label, "Usually there in the", "the server's words")
        XCTAssertFalse(s.rebooking)
        XCTAssertEqual(s.workingDays, 2)
        XCTAssertEqual(s.consent, AddressConsent.Purpose(key: "address.agent_visit", textVersion: "visit_consent_v1", screenId: "visit.availability"))
        XCTAssertTrue(s.subtitle.contains("Blue gate by the pharmacy"))
        XCTAssertTrue(s.subtitle.contains("never ask for money, a PIN or a code"))
        XCTAssertFalse(s.subtitle.contains("\u{2014}"), "no em dashes")
    }

    func test_aBareActionGetsSafeDefaults_andRebookingHasItsOwnWords() throws {
        let bare = VisitCaptureSpec.decode(["kind": "capture", "capture": "visit"])
        XCTAssertEqual(bare.fields, [])
        XCTAssertEqual(bare.consent.key, "address.agent_visit")
        XCTAssertEqual(bare.consent.textVersion, "visit_consent_v1")
        let rebook = try spec(Self.action(rebooking: true))
        XCTAssertTrue(rebook.rebooking)
        XCTAssertEqual(rebook.title, "Choose new times for your visit")
        XCTAssertNotEqual(FormSurface.key(for: .visit(Self.action(rebooking: true)), stepId: "s"), FormSurface.key(for: .visit(Self.action()), stepId: "s"),
                          "the rebooking screen replaces the first one")
        XCTAssertEqual(VisitCaptureSpec.dayLabel("not a date"), "not a date")
    }

    func test_readsTheContractsInputs() throws {
        let s = try spec()
        let read = s.read(values: ["visit_choice": "visit", "visit_band": "afternoon", "visit_phone": " 0803 123 4567 ", "visit_directions": "  Blue gate  "],
                          booleans: ["visit_day:2026-12-07": true, "visit_day:2026-12-09": true, "visit_day:2026-12-08": false])
        XCTAssertEqual(read.errors, [:])
        let inputs = try XCTUnwrap(read.inputs)
        XCTAssertEqual(inputs["visit_days"] as? [String], ["2026-12-07", "2026-12-09"], "several days, as a list")
        XCTAssertEqual(inputs["visit_band"] as? String, "afternoon")
        XCTAssertEqual(inputs["visit_phone"] as? String, "0803 123 4567")
        XCTAssertEqual(inputs["visit_directions"] as? String, "Blue gate")
        XCTAssertEqual(inputs["visit_choice"] as? String, "visit")
        XCTAssertNil(inputs["visit_consent"], "the consent goes through the consents route")
    }

    func test_anotherWaySendsTheChoiceAlone() throws {
        let read = try spec().read(values: ["visit_choice": "other", "visit_phone": "0803 123 4567"], booleans: ["visit_day:2026-12-07": true])
        XCTAssertEqual(read.inputs?.count, 1)
        XCTAssertEqual(read.inputs?["visit_choice"] as? String, "other")
    }

    func test_missingAnswersAreSaidOnTheirFields_andNothingIsSent() throws {
        let read = try spec().read(values: ["visit_phone": "12"], booleans: [:])
        XCTAssertNil(read.inputs)
        XCTAssertEqual(Set(read.errors.keys), ["visit_choice", "visit_day:2026-12-07", "visit_band", "visit_phone"])
        XCTAssertEqual(read.errors["visit_phone"], "Enter a phone number the agent can call.")
    }

    func test_noPhoneAsked_noPhoneSent_andDirectionsAreOptionalAndCut() throws {
        let s = try spec(Self.action(choice: false, phone: false, description: nil))
        XCTAssertFalse(s.fields.contains { $0.key == "visit_phone" || $0.key == "visit_choice" })
        let read = s.read(values: ["visit_band": "morning", "visit_directions": String(repeating: "a", count: 600)], booleans: ["visit_day:2026-12-10": true])
        let inputs = try XCTUnwrap(read.inputs)
        XCTAssertNil(inputs["visit_phone"])
        XCTAssertNil(inputs["visit_choice"])
        XCTAssertEqual((inputs["visit_directions"] as? String)?.count, 500)
        XCTAssertNotNil(s.read(values: ["visit_band": "morning"], booleans: ["visit_day:2026-12-10": true]).inputs, "directions may be left out")
    }

    /// SDK-5: the screens are `agent_visit_v1`, on every host (they need no
    /// permission); `visit_v1` keeps its Phase 2 meaning, with observation only.
    func test_theVisitScreensAreAgentVisitV1() {
        var host = AddressCapability.Host(hasLocationPurposeString: false, hasCameraPurposeString: false, hasFrontCamera: false, hasRearCamera: false)
        XCTAssertTrue(AddressCapability.declared(host: host).contains("agent_visit_v1"))
        XCTAssertFalse(AddressCapability.declared(host: host).contains("visit_v1"))
        host.canObserve = true
        XCTAssertEqual(AddressCapability.declared(host: host).filter { $0 == "visit_v1" || $0 == "agent_visit_v1" }, ["agent_visit_v1", "visit_v1"])
    }

    @MainActor func test_copyOverridesComeFromTheHelpSlots() throws {
        FlowCopyResolver.set(FlowCopy(help: ["address.visit.title": "When can we come?", "address.dispute.action": "  "]))
        defer { FlowCopyResolver.reset() }
        XCTAssertEqual(try spec().title, "When can we come?")
        XCTAssertEqual(FlowCopyResolver.text(help: "address.dispute.action", "This is wrong"), "This is wrong", "a blank override keeps the built-in words")
    }
}

/// "This is wrong" (Phase 4 contract): the result screen's claim, the
/// run-token route, the picker's body and the words for each answer.
final class AddressDisputeTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private func view(_ steps: [[String: Any]]) throws -> FlowRunView {
        try FlowRunView.decode([
            "flowRun": ["id": "fr_1", "state": "completed", "outcome": "REJECT", "environment": "production", "pendingAction": NSNull()],
            "stepRuns": steps,
        ])
    }

    func test_theResultScreenOffersItForAnAddressStepInReviewOrReject() throws {
        XCTAssertEqual(try view([
            ["stepId": "face", "verdict": "reject", "signals": [:]],
            ["stepId": "addr", "verdict": "pass", "signals": ["address": ["claim_id": "clm_pass"]]],
            ["stepId": "res", "verdict": "review", "signals": ["address": ["claim_id": "clm_1"]]],
        ]).disputeClaimId, "clm_1")
        XCTAssertNil(try view([["stepId": "addr", "verdict": "pass", "signals": ["address": ["claim_id": "clm_1"]]]]).disputeClaimId)
        XCTAssertNil(try view([]).disputeClaimId)
    }

    func test_theRunRouteCarriesTheClaimAndTheAnswer() async throws {
        let captured = LockedBox<URLRequest>()
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "tok", apiBaseURL: URL(string: "https://api.usesense.ai")!) { request in
            captured.set(request)
            let body: [String: Any] = ["dispute_id": "d1", "status": "open", "requested_evidence": [], "due_at": "2027-01-01T00:00:00Z"]
            return (try JSONSerialization.data(withJSONObject: body), HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!)
        }
        var body = try XCTUnwrap(AddressProgressCopy.disputeBody(["explanation": "i_live_there", "statement": "  I have lived here 4 years  "]))
        body["claim_id"] = "clm_1"
        let answer = try await client.openDispute(body)
        let r = try XCTUnwrap(captured.value)
        XCTAssertEqual(r.url?.path, "/v1/sdk/flow-runs/fr_1/address/disputes")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        let sent = try XCTUnwrap(try JSONSerialization.jsonObject(with: r.httpBody ?? Data()) as? [String: Any])
        XCTAssertEqual(sent as NSDictionary, ["claim_id": "clm_1", "explanation": "i_live_there", "statement": "I have lived here 4 years"])
        XCTAssertEqual(AddressProgressCopy.disputeAnswer(answer, error: nil, operatorName: nil), "We're looking at it again.")
    }

    func test_thePickersBody() {
        XCTAssertNil(AddressProgressCopy.disputeBody(["statement": "x"]), "an explanation is needed")
        XCTAssertEqual(AddressProgressCopy.disputeBody(["explanation": "other", "statement": "   "]) as NSDictionary?, ["explanation": "other"])
        XCTAssertEqual((AddressProgressCopy.disputeBody(["explanation": "other", "statement": String(repeating: "b", count: 700)])?["statement"] as? String)?.count, 500)
        XCTAssertEqual(AddressProgressCopy.disputeKeys, ["i_live_there", "bill_is_mine", "i_was_travelling", "address_typed_wrong", "other"])
        XCTAssertEqual(AddressProgressCopy.disputeWords, ["I do live there", "That bill is mine", "I was travelling", "The address was typed wrong", "Something else"])
    }

    func test_theWordsForEachAnswer() {
        XCTAssertEqual(AddressProgressCopy.disputeAnswer(["requested_evidence": ["check_in"]], error: nil, operatorName: nil),
                       "We're looking at it again. We'll send you a message with the next step.")
        XCTAssertEqual(AddressProgressCopy.disputeAnswer(nil, error: FlowError(code: .unknown, message: "x", serverCode: "dispute_open"), operatorName: nil),
                       "We're already looking at this.")
        XCTAssertEqual(AddressProgressCopy.disputeAnswer(nil, error: FlowError(code: .unknown, message: "x", serverCode: "dispute_limit_reached"), operatorName: "Acme Bank"),
                       "You've asked us to look again 3 times. Contact Acme Bank for help.")
        XCTAssertEqual(AddressProgressCopy.disputeAnswer(nil, error: FlowError(code: .networkUnavailable, message: "x"), operatorName: nil),
                       "That did not go through. Check your connection and try again.")
    }
}

/// A claim's links outside a window: the address token's routes and the
/// progress screen's answers.
@MainActor
final class AddressClaimLinkTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    nonisolated let requests = LockedBox<[URLRequest]>()
    nonisolated(unsafe) var recaptureNext = "check_in"
    nonisolated(unsafe) var documentStatus = "received"
    nonisolated(unsafe) var currentVisit = true

    private func claimToken(_ claim: String = "clm_1") -> AddressToken {
        AddressToken(token: "adt_1", tokenType: "address", windowId: nil, claimId: claim, expiresAt: nil, firstSeenAt: Date(),
                     apiBaseURL: "https://api.usesense.ai", subjectArea: "Ikeja", subjectRegion: "Lagos", operatorName: "Acme Bank")
    }

    /// A server: windows and check-ins open `win_c`; answers 204 (or
    /// `answerCode`); progress for `win_c` offers a check-in now.
    private func module(store: AddressTokenStore, answerCode: String? = nil) -> AddressModule {
        let module = AddressModule()
        module.store = store
        module.canCheckIn = { true }
        module.center = SilentCenter()
        module.makeClient = { base in
            AddressModuleClient(baseURL: base) { request in
                self.requests.set((self.requests.value ?? []) + [request])
                let path = request.url!.path
                func reply(_ status: Int, _ body: Any?) throws -> (Data, URLResponse) {
                    (try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
                }
                if path == "/v1/address/tokens/exchange" {
                    return try reply(200, ["token": "adt_2", "token_type": "address", "claim_id": "clm_2", "operator_name": "Kudi Loans"])
                }
                if path.hasSuffix("/windows") || path.hasSuffix("/check-ins") {
                    return try reply(200, ["window_id": "win_c", "observation_token": "obs_c", "token_expires_at": "2099-01-01T00:00:00Z", "route": "check_in"])
                }
                if path.hasSuffix("/answers") {
                    if let answerCode { return try reply(422, ["error": "no", "code": answerCode]) }
                    return try reply(204, nil)
                }
                if path.hasSuffix("/win_c/progress") {
                    var p = AddressProgressTests.sample
                    p["window_id"] = "win_c"
                    p["route"] = "check_in"
                    p["next_action"] = ["kind": "check_in", "available_now": true]
                    return try reply(200, p)
                }
                if path.hasSuffix("/prompts") { return try reply(200, ["prompts": []]) }
                if path.hasSuffix("/recapture") {
                    if self.recaptureNext == "invalid" {
                        return try reply(422, ["error": "x", "code": "invalid_input", "details": ["errors": [["field_key": "street", "message": "Add the street."]]]])
                    }
                    let setup: Any = self.recaptureNext == "done" ? NSNull() : ["window_id": "win_r", "observation_token": "obs_r", "route": "check_in"]
                    return try reply(201, ["claim_id": "clm_new", "previous_claim_id": "clm_1", "status": "open", "replayed": false,
                                           "address_token": ["token": "adt_new", "expires_at": "2099-01-01T00:00:00Z"],
                                           "next": ["kind": self.recaptureNext, "reason": NSNull(), "setup": setup]])
                }
                if path.hasSuffix("/win_r/progress") {
                    var p = AddressProgressTests.sample
                    p["window_id"] = "win_r"
                    return try reply(200, p)
                }
                if path.hasSuffix("/visits/current") {
                    return self.currentVisit ? try reply(200, ["visit_id": "vis_9", "status": "requested", "can_change": false]) : try reply(404, ["error": "none", "code": "not_found"])
                }
                if path.hasSuffix("/documents") { return try reply(self.documentStatus == "received" ? 201 : 200, ["document_id": "doc_1", "status": self.documentStatus]) }
                if path.contains("/profiles/") || path.hasSuffix("/regions") { return try reply(200, ["ok": true]) }
                return try reply(404, ["error": "not found"])
            }
        }
        return module
    }

    private func body(_ r: URLRequest) -> NSDictionary? {
        (try? JSONSerialization.jsonObject(with: r.httpBody ?? Data())) as? NSDictionary
    }

    func test_eachLinkActionNamesItsTask() {
        XCTAssertEqual(AddressModule.claimTask("check_in"), "refresh")
        XCTAssertEqual(AddressModule.claimTask("still_here"), "move")
        XCTAssertEqual(AddressModule.claimTask("moved"), "move")
        XCTAssertEqual(AddressModule.claimTask("only_away"), "move")
        XCTAssertEqual(AddressModule.claimTask("requested_step"), "check_in")
        XCTAssertEqual(AddressModule.claimTask("open_result"), "result")
        XCTAssertEqual(AddressModule.claimTask(nil), "result")
    }

    func test_theExchangeKeepsWhoseAddressItIs() async throws {
        let client = AddressModuleClient(baseURL: URL(string: "https://api.usesense.ai")!) { request in
            let body: [String: Any] = ["token": "adt_1", "token_type": "address", "claim_id": "clm_1", "expires_at": "2099-01-01T00:00:00Z",
                                       "subject_address": ["area": "Ikeja", "region": "Lagos"], "operator_name": "Acme Bank"]
            return (try JSONSerialization.data(withJSONObject: body), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let t = try await client.exchange(code: "c", binding: "install-1234", prompt: AddressPrompt(notificationId: "n", action: "check_in", windowId: nil, claimId: "clm_1", exchangeCode: "c"))
        XCTAssertEqual(t.subjectArea, "Ikeja")
        XCTAssertEqual(t.operatorName, "Acme Bank")
        XCTAssertEqual(AddressProgressCopy.claimLine("refresh", token: t), "It's been a while. Please confirm you still live at Ikeja, Lagos.")
        XCTAssertEqual(AddressProgressCopy.claimLine("move", token: t), "Still at Ikeja, Lagos?")
        XCTAssertEqual(AddressProgressCopy.claimLine("check_in", token: t), "Acme Bank needs one more thing to confirm your address: a quick check-in there.")
    }

    /// A running check-in names its step with a spinner; finishing clears it
    /// and shows the answer instead.
    func test_checkInStages_showWhatIsHappening_andClearOnFinish() {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        let model = AddressProgressModel(module: module(store: store))
        model.setCheckInStage(CheckInStages.location)
        XCTAssertTrue(model.checkInBusy)
        XCTAssertEqual(model.checkInStage, "Taking a location reading")
        model.setCheckInStage(CheckInStages.starting)
        XCTAssertEqual(model.checkInStage, "Starting your check-in")
        model.setCheckInStage(CheckInStages.saving)
        model.checkInFinished(message: "Check-in counted.")
        XCTAssertFalse(model.checkInBusy)
        XCTAssertNil(model.checkInStage)
        XCTAssertEqual(model.checkInMessage, "Check-in counted.")
        model.setCheckInBusy(true)
        model.setCheckInBusy(false)
        XCTAssertNil(model.checkInStage)
    }

    /// NT-REFRESH: the refresh window from the claim's windows route, with
    /// the setup body and no consent or permissions; then an ordinary window.
    func test_aRefreshOpensTheClaimsWindow_andTheCheckInStarts() async throws {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        store.save(claimToken())
        let model = AddressProgressModel(module: module(store: store))
        model.prompt = AddressPrompt(notificationId: "n", action: "check_in", windowId: nil, claimId: "clm_1", exchangeCode: nil)
        await model.load()
        XCTAssertEqual(model.claimTask, "refresh")
        XCTAssertEqual(model.shownMessage, "It's been a while. Please confirm you still live at Ikeja, Lagos.")
        XCTAssertEqual(model.messageActions.map(\.1), ["check_in"])
        var started = false
        model.startCheckIn = { started = true }
        await model.perform("check_in")
        let open = try XCTUnwrap(requests.value?.first { $0.url!.path.hasPrefix("/v1/address/claims/") })
        XCTAssertEqual(open.url?.path, "/v1/address/claims/clm_1/windows")
        XCTAssertEqual(open.value(forHTTPHeaderField: "Authorization"), "Bearer adt_1")
        let sent = try XCTUnwrap(body(open))
        XCTAssertNotNil(sent["device"])
        XCTAssertNotNil(sent["capabilities"])
        XCTAssertNil(sent["consents"])
        XCTAssertNil(sent["permissions"], "a window opened out of a run uses check-ins")
        XCTAssertEqual(store.load()?.windowId, "win_c", "the window is the one shown")
        XCTAssertEqual(store.load(windowId: "win_c")?.token, "obs_c")
        XCTAssertEqual(store.load(windowId: "win_c")?.claimId, "clm_1")
        XCTAssertNil(model.claimTask)
        XCTAssertEqual(model.progress?.windowId, "win_c")
        XCTAssertTrue(started, "the check-in starts at once")
    }

    /// NT-EVIDENCE-REQUEST: a check-in on the claim's check-ins route.
    func test_anEvidenceRequestChecksInOnTheClaimsCheckInsRoute() async throws {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        store.save(claimToken())
        let model = AddressProgressModel(module: module(store: store))
        model.prompt = AddressPrompt(notificationId: "n", action: "requested_step", windowId: nil, claimId: "clm_1", exchangeCode: nil)
        await model.load()
        XCTAssertEqual(model.claimTask, "check_in")
        await model.perform("check_in")
        XCTAssertEqual(requests.value?.first { $0.url!.path.hasPrefix("/v1/address/claims/") }?.url?.path, "/v1/address/claims/clm_1/check-ins")
    }

    /// NT-MOVE-CHECK: three answers to the claim's answers route.
    func test_theMoveQuestionsAnswersGoToTheAnswersRoute() async throws {
        for (answer, words) in [("still_here", "Thanks. We'll ask you to check in once to confirm."), ("only_away", "Thanks. Nothing more is needed."),
                                ("moved", "Acme Bank needs you to enter your address again.")] {
            requests.set([])
            let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
            store.save(claimToken())
            let model = AddressProgressModel(module: module(store: store))
            model.prompt = AddressPrompt(notificationId: "n", action: "still_here", windowId: nil, claimId: "clm_1", exchangeCode: nil)
            await model.load()
            XCTAssertEqual(model.claimTask, "move")
            XCTAssertEqual(model.messageActions.map(\.1), ["still_here", "moved", "only_away"], "the question is asked, never answered for the person")
            XCTAssertEqual(requests.value?.count ?? 0, 0)
            await model.perform(answer)
            let r = try XCTUnwrap(requests.value?.last)
            XCTAssertEqual(r.url?.path, "/v1/address/claims/clm_1/answers")
            XCTAssertEqual(body(r), ["question": "move_check", "answer": answer])
            XCTAssertEqual(model.claimTask, answer == "moved" ? "reenter" : "done", "I've moved asks for the new address at once")
            XCTAssertEqual(model.shownMessage, words)
            XCTAssertEqual(model.messageActions.map(\.1), answer == "moved" ? ["reenter"] : [])
        }
    }

    func test_aRefusedAnswerSaysSo_andTheQuestionStays() async throws {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        store.save(claimToken())
        let model = AddressProgressModel(module: module(store: store, answerCode: "question_not_open"))
        model.prompt = AddressPrompt(notificationId: "n", action: "moved", windowId: nil, claimId: "clm_1", exchangeCode: nil)
        await model.load()
        await model.perform("moved")
        XCTAssertEqual(model.claimTask, "move")
        XCTAssertEqual(model.shownMessage, "Still at Ikeja, Lagos?\n\nThere is nothing to do here now.")
        XCTAssertEqual(model.messageActions.count, 3)
    }

    /// A dispute's update: "This is wrong", on the claim; any other token's
    /// result link asks nothing more (the route takes dispute tokens only).
    func test_aResultLinkOffersThisIsWrong_onlyWithADisputeToken() async {
        let other = await load(requested: nil, action: "open_result")
        XCTAssertEqual(other.claimTask, "done")
        XCTAssertEqual(other.shownMessage, "Nothing more is needed.")
        XCTAssertTrue(other.messageActions.isEmpty)
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        var t = claimToken()
        t.purpose = "dispute"
        store.save(t)
        let model = AddressProgressModel(module: module(store: store))
        model.prompt = AddressPrompt(notificationId: "n", action: "open_result", windowId: nil, claimId: "clm_1", exchangeCode: nil)
        await model.load()
        XCTAssertEqual(model.claimTask, "result")
        XCTAssertEqual(model.messageActions.map(\.0), ["This is wrong"])
    }

    /// A claim's link is shown even while a window's token is held; the
    /// window stays the one shown next time, and a reload keeps the claim.
    func test_aClaimsLinkIsShownBesideAHeldWindow() async {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        store.save(AddressToken(token: "obs_held", tokenType: "observation", windowId: "win_c", claimId: nil, expiresAt: nil, firstSeenAt: Date(), apiBaseURL: "https://api.usesense.ai"))
        let module = module(store: store)
        module.bindingId = { "install-1234" }
        let link = AddressPrompt(notificationId: "n", action: "requested_step", windowId: nil, claimId: "clm_2", exchangeCode: "xc", scheme: "acmebank")
        module.accept(link)
        let model = AddressProgressModel(module: module)
        model.prompt = link
        await model.load()
        XCTAssertEqual(model.shownToken?.token, "adt_2")
        XCTAssertEqual(model.claimTask, "check_in")
        XCTAssertEqual(model.shownMessage, "Kudi Loans needs one more thing to confirm your address: a quick check-in there.")
        XCTAssertEqual(store.load()?.token, "obs_held", "the window stays the one shown next time")
        await model.load()
        XCTAssertEqual(model.shownToken?.token, "adt_2", "a reload keeps the claim")
        XCTAssertEqual(model.claimTask, "check_in")

        // A link without a code names no token: the window is shown.
        let plain = AddressProgressModel(module: module)
        plain.prompt = AddressPrompt(notificationId: "n", action: "still_here", windowId: nil, claimId: "clm_2", exchangeCode: nil)
        await plain.load()
        XCTAssertEqual(plain.shownToken?.windowId, "win_c")
        XCTAssertNil(plain.claimTask, "a window token without its claim id asks no move question")
    }

    /// RE-6: a window's move question, when the window's token names its claim.
    func test_aWindowsMoveQuestionIsAskedOnItsClaim() async {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        store.save(AddressToken(token: "obs_c", tokenType: "observation", windowId: "win_c", claimId: "clm_1", expiresAt: nil, firstSeenAt: Date(), apiBaseURL: "https://api.usesense.ai"))
        let model = AddressProgressModel(module: module(store: store))
        model.prompt = AddressPrompt(notificationId: "n", action: "moved", windowId: "win_c", claimId: "clm_1", exchangeCode: nil)
        await model.load()
        XCTAssertEqual(model.claimTask, "move")
        XCTAssertEqual(model.progress?.windowId, "win_c")
        await model.perform("only_away")
        XCTAssertEqual(requests.value?.last?.url?.path, "/v1/address/claims/clm_1/answers")
        XCTAssertEqual(requests.value?.last?.value(forHTTPHeaderField: "Authorization"), "Bearer obs_c", "the window's token is accepted for its claim")
    }

    /// The exchange's `requested` names the task, and a request no longer
    /// open asks nothing more.
    func test_whatWasAskedRoutesTheLink() {
        XCTAssertEqual(AddressModuleClient.requestedTask(["kind": "check_in", "state": "open"]), "check_in")
        XCTAssertEqual(AddressModuleClient.requestedTask(["kind": "which_is_right", "state": NSNull()]), "bill")
        XCTAssertEqual(AddressModuleClient.requestedTask(["kind": "document", "state": "open"]), "document")
        XCTAssertEqual(AddressModuleClient.requestedTask(["kind": "re_enter_address"]), "reenter")
        XCTAssertEqual(AddressModuleClient.requestedTask(["kind": "agent_visit"]), "visit")
        XCTAssertEqual(AddressModuleClient.requestedTask(["kind": "something_new"]), "elsewhere", "a kind this SDK does not know")
        XCTAssertEqual(AddressModuleClient.requestedTask(["kind": "check_in", "state": "fulfilled"]), "done")
        XCTAssertNil(AddressModuleClient.requestedTask(nil))
    }

    private func load(requested: String?, action: String = "requested_step") async -> AddressProgressModel {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        var t = claimToken()
        t.requested = requested
        store.save(t)
        let model = AddressProgressModel(module: module(store: store))
        model.prompt = AddressPrompt(notificationId: "n", action: action, windowId: nil, claimId: "clm_1", exchangeCode: nil)
        await model.load()
        return model
    }

    func test_aRequestNoLongerOpenSaysNothingMoreIsNeeded() async {
        let model = await load(requested: "done")
        XCTAssertEqual(model.shownMessage, "Nothing more is needed.")
        XCTAssertTrue(model.messageActions.isEmpty)
    }

    /// which_is_right (TL-16): three answers to the answers route.
    func test_whichIsRightIsAnsweredOnTheAnswersRoute() async throws {
        let model = await load(requested: "bill")
        XCTAssertEqual(model.messageActions.map(\.1), ["live_at_bill_address", "bill_for_another_place", "both_mine"])
        await model.perform("both_mine")
        let r = try XCTUnwrap(requests.value?.last)
        XCTAssertEqual(r.url?.path, "/v1/address/claims/clm_1/answers")
        XCTAssertEqual(body(r), ["question": "bill_home", "answer": "both_mine"])
        XCTAssertEqual(model.claimTask, "done")
    }

    func test_aKindThisSDKDoesNotTakeSaysWhoToContact() async {
        let model = await load(requested: "elsewhere")
        XCTAssertEqual(model.shownMessage, "Acme Bank needs one more thing, which can't be done in this app yet. Contact them for help.")
        XCTAssertTrue(model.messageActions.isEmpty, "never routed to a check-in it did not ask for")
    }

    func test_theExchangeKeepsWhatWasAsked() async throws {
        let client = AddressModuleClient(baseURL: URL(string: "https://api.usesense.ai")!) { request in
            let body: [String: Any] = ["token": "adt_1", "token_type": "address", "claim_id": "clm_1", "purpose": "evidence_request",
                                       "requested": ["kind": "which_is_right", "request_id": "r1", "state": "open"]]
            return (try JSONSerialization.data(withJSONObject: body), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let t = try await client.exchange(code: "c", binding: "install-1234", prompt: AddressPrompt(notificationId: "n", action: "requested_step", windowId: nil, claimId: "clm_1", exchangeCode: "c"))
        XCTAssertEqual(t.requested, "bill")
        XCTAssertEqual(t.purpose, "evidence_request")
    }

    /// API-11: the capture's answer, the `address.claim` grant for the
    /// intro just read, and the setup extras; the new claim's token is held
    /// and its window, when the Flow asks for one, is shown.
    func test_recaptureSendsTheConsent_holdsTheNewClaim_andShowsItsWindow() async throws {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        var t = claimToken()
        t.requested = "reenter"
        t.purpose = "evidence_request"
        store.save(t)
        let module = module(store: store)
        let model = AddressProgressModel(module: module)
        model.prompt = AddressPrompt(notificationId: "n", action: "requested_step", windowId: nil, claimId: "clm_1", exchangeCode: nil)
        await model.load()
        XCTAssertEqual(model.messageActions.map(\.1), ["reenter"])
        XCTAssertEqual(model.shownMessage, "Acme Bank needs you to enter your address again.")
        let window = try await module.recapture(["country": "NG", "region_ids": ["ng-la", "ng-la-ikj"], "place_type": "home", "entry_mode": "typed", "street": "Allen Avenue"], from: t)
        let r = try XCTUnwrap(requests.value?.last { $0.url!.path.hasSuffix("/recapture") })
        XCTAssertEqual(r.url?.path, "/v1/address/claims/clm_1/recapture")
        let sent = try XCTUnwrap(body(r))
        XCTAssertEqual(sent["consent"] as? NSDictionary, ["purpose": "address.claim", "text_version": "ios-address-claim-1", "locale": "en", "screen_id": "address.recapture"])
        XCTAssertEqual(sent["street"] as? String, "Allen Avenue")
        XCTAssertNotNil((sent["setup"] as? NSDictionary)?["device"])
        XCTAssertEqual(store.all().first { $0.claimId == "clm_new" && $0.windowId == nil }?.token, "adt_new")
        XCTAssertEqual(window?.windowId, "win_r")
        XCTAssertEqual(window?.claimId, "clm_new")
        await model.recaptured(window: window)
        XCTAssertEqual(model.progress?.windowId, "win_r")
        XCTAssertEqual(model.message, "Thanks. We have your new address.")
    }

    func test_recaptureWithNothingMoreAsked_andItsFieldErrors() async throws {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        store.save(claimToken())
        let module = module(store: store)
        recaptureNext = "done"
        let none = try await module.recapture(["country": "NG"], from: claimToken())
        XCTAssertNil(none)
        recaptureNext = "invalid"
        do {
            _ = try await module.recapture(["country": "NG"], from: claimToken())
            XCTFail("expected field errors")
        } catch let e as FlowError {
            XCTAssertEqual(e.code, .invalidInput)
            XCTAssertEqual(e.details, ["street": "Add the street."])
        }
    }

    /// The capture screen's reads go to the claim's own routes.
    func test_theReferenceReadsAreTheClaims() async throws {
        let module = module(store: AddressTokenStore(storage: InMemoryAddressSecretStorage()))
        let client = module.client(for: claimToken())
        _ = try await client.claimGet(claimToken(), "/profiles/NG")
        _ = try await client.claimGet(claimToken(), "/regions", query: [URLQueryItem(name: "country", value: "NG"), URLQueryItem(name: "parent", value: "ng-la")])
        XCTAssertEqual(requests.value?.map { $0.url!.path }, ["/v1/address/claims/clm_1/profiles/NG", "/v1/address/claims/clm_1/regions"])
        XCTAssertEqual(requests.value?.last?.url?.query, "country=NG&parent=ng-la")
        XCTAssertEqual(requests.value?.last?.value(forHTTPHeaderField: "Authorization"), "Bearer adt_1")
    }

    /// RV-5 document: multipart with the photo, how it was taken, and the
    /// `address.document` consent parts.
    func test_theDocumentUploadIsMultipartWithItsConsentParts() async throws {
        let client = module(store: AddressTokenStore(storage: InMemoryAddressSecretStorage())).client(for: claimToken())
        let answer = try await client.claimDocument(claimToken(), jpeg: Data([0xFF, 0xD8, 0xFF]), captureMethod: "camera")
        XCTAssertEqual(answer["status"] as? String, "received")
        let r = try XCTUnwrap(requests.value?.last)
        XCTAssertEqual(r.url?.path, "/v1/address/claims/clm_1/documents")
        XCTAssertTrue(r.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") ?? false)
        let text = String(decoding: r.httpBody ?? Data(), as: UTF8.self)
        for part in ["name=\"captureMethod\"\r\n\r\ncamera", "name=\"consent_purpose\"\r\n\r\naddress.document", "name=\"consent_text_version\"\r\n\r\nios-document-1",
                     "name=\"consent_locale\"\r\n\r\nen", "name=\"consent_screen_id\"\r\n\r\naddress.document_upload", "name=\"file\"; filename=\"document.jpg\""] {
            XCTAssertTrue(text.contains(part), part)
        }
    }

    func test_aDocumentReceivedIsDone_anUnreadableOneCanBeTriedAgain() async {
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        var t = claimToken()
        t.requested = "document"
        store.save(t)
        let module = module(store: store)
        let model = AddressProgressModel(module: module)
        model.prompt = AddressPrompt(notificationId: "n", action: "requested_step", windowId: nil, claimId: "clm_1", exchangeCode: nil)
        await model.load()
        XCTAssertEqual(model.messageActions.map(\.1), ["document"])
        XCTAssertTrue(model.shownMessage?.hasPrefix("Acme Bank needs a recent bill or other proof of address.") ?? false)
        let client = module.client(for: t)
        documentStatus = "failed"
        await model.documentSent { try await client.claimDocument(t, jpeg: Data([1]), captureMethod: "upload") }
        XCTAssertEqual(model.claimTask, "document")
        XCTAssertTrue(model.shownMessage?.hasSuffix("We couldn't read that document. Please try again.") ?? false)
        documentStatus = "received"
        await model.documentSent { try await client.claimDocument(t, jpeg: Data([1]), captureMethod: "upload") }
        XCTAssertEqual(model.claimTask, "done")
        XCTAssertEqual(model.shownMessage, "Thanks. We've received your document.")
    }

    /// RV-5 agent_visit from a link: the exchange's requested routes to
    /// booking, or to the Booked screen when a visit exists (or `v=`).
    func test_anAgentVisitLinkBooksOrOpensTheBookedVisit() async throws {
        XCTAssertEqual(AddressModuleClient.requestedTask(["kind": "agent_visit", "state": "open"]), "visit")
        XCTAssertEqual(AddressModuleClient.requestedTask(["kind": "agent_visit", "state": "open", "visit_id": "vis_9"]), "booked")
        XCTAssertEqual(AddressModuleClient.requestedTask(["kind": "agent_visit", "state": "fulfilled", "visit_id": "vis_9"]), "done")
        XCTAssertEqual(AddressPrompt.parse(URL(string: "acmebank://prompt?n=n1&a=view_details&c=clm_1&v=vis_9&code=x")!, scheme: "acmebank")?.visitId, "vis_9")

        let model = await load(requested: "visit")
        XCTAssertEqual(model.messageActions.map(\.1), ["visit"])
        XCTAssertEqual(model.shownMessage, "Acme Bank would like an agent to visit your address.")
        model.visitAnswered("awaiting_authorisation")
        XCTAssertEqual(model.claimTask, "booked")
        XCTAssertEqual(model.messageActions.map(\.1), ["change"])
        XCTAssertTrue(model.shownMessage?.hasSuffix("Your visit is waiting for approval.") ?? false)
        model.visitAnswered(nil)
        XCTAssertEqual(model.shownMessage, "Nothing more is needed.", "409 visit_not_requested")

        // A v= link without requested opens the Booked state.
        let store = AddressTokenStore(storage: InMemoryAddressSecretStorage())
        store.save(claimToken())
        let linked = AddressProgressModel(module: module(store: store))
        linked.prompt = AddressPrompt(notificationId: "n", action: "view_details", windowId: nil, claimId: "clm_1", exchangeCode: nil, visitId: "vis_9")
        await linked.load()
        XCTAssertEqual(linked.claimTask, "booked")
        // No current visit: nothing more is needed.
        currentVisit = false
        await linked.perform("change")
        XCTAssertEqual(requests.value?.last?.url?.path, "/v1/address/claims/clm_1/visits/current")
        XCTAssertEqual(linked.shownMessage, "Nothing more is needed.")
    }

    func test_theBookingBodyHasTheConsentAndOneKeyPerAnswer() throws {
        let spec = VisitCaptureSpec.change(booking: true)
        XCTAssertEqual(spec.fields.suffix(3).map(\.key), ["visit_band", "visit_phone", "visit_directions"])
        XCTAssertTrue(spec.subtitle.contains("Booking a visit shares"))
        let day = try XCTUnwrap(spec.fields.first?.key)
        let noPhone = try XCTUnwrap(spec.read(values: ["visit_band": "morning"], booleans: [day: true]).inputs, "the phone may be left out")
        let body = spec.bookingBody(noPhone)
        XCTAssertNil(body["contact_phone"])
        XCTAssertEqual(body["consent"] as? NSDictionary, ["purpose": "address.agent_visit", "text_version": "visit_consent_v1", "locale": "en", "screen_id": "visit.availability"])
        XCTAssertEqual((body["availability"] as? [String: Any])?["band"] as? String, "morning")
        let withPhone = spec.bookingBody(try XCTUnwrap(spec.read(values: ["visit_band": "morning", "visit_phone": "08031234567", "visit_directions": "Blue gate"], booleans: [day: true]).inputs))
        XCTAssertEqual(withPhone["contact_phone"] as? String, "08031234567")
        XCTAssertEqual(withPhone["directions"] as? String, "Blue gate")
        XCTAssertNotNil(spec.read(values: ["visit_band": "morning", "visit_phone": "12"], booleans: [day: true]).errors["visit_phone"], "a phone given must be one")
        XCTAssertEqual(AddressModuleClient.answerKey(body), AddressModuleClient.answerKey(body), "the same answer, the same key")
        XCTAssertNotEqual(AddressModuleClient.answerKey(body), AddressModuleClient.answerKey(withPhone))
        XCTAssertTrue(AddressModuleClient.answerKey(body).hasPrefix("visit-"))
    }

    func test_whichFailuresSayWhat() {
        XCTAssertEqual(AddressProgressModel.claimFailed(FlowError(code: .unknown, message: "x", serverCode: "conflict")),
                       "This address is no longer in use.")
        XCTAssertEqual(AddressProgressModel.claimFailed(FlowError(code: .unknown, message: "x", serverCode: "monitoring_not_active")), "There is nothing to do here now.")
        XCTAssertEqual(AddressProgressModel.claimFailed(URLError(.notConnectedToInternet)), "That did not go through. Check your connection and try again.")
    }
}

/// AV-21 Booked screen "Change or cancel" in a run.
final class VisitChangeTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    func test_theOpenVisitIsReadFromTheRun() throws {
        func view(_ status: String) throws -> FlowRunView {
            try FlowRunView.decode(["flowRun": ["id": "fr_1", "state": "pending", "environment": "production", "pendingAction": NSNull()],
                                    "stepRuns": [["stepId": "visit", "verdict": "pending", "signals": ["address": ["visit": ["id": "vis_1", "status": status]]]]]])
        }
        XCTAssertEqual(try view("awaiting_authorisation").openVisitId, "vis_1")
        XCTAssertEqual(try view("requested").openVisitId, "vis_1")
        XCTAssertNil(try view("completed").openVisitId)
        XCTAssertNil(try view("cancelled").openVisitId)
    }

    func test_theChangeFormOffersTheNextSevenDaysAndTheBands() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Africa/Lagos")!
        let spec = VisitCaptureSpec.change(from: Date(timeIntervalSince1970: 1_796_000_000), calendar: cal)
        let days = spec.fields.filter { $0.key.hasPrefix("visit_day:") }.map { String($0.key.dropFirst(10)) }
        XCTAssertEqual(days.count, 7)
        XCTAssertEqual(days.first, "2026-12-01", "from tomorrow, in the given calendar")
        XCTAssertEqual(spec.fields.last?.key, "visit_band")
        XCTAssertEqual(spec.fields.last?.options?.map(\.value), ["morning", "afternoon", "evening"])
        let read = spec.read(values: ["visit_band": "evening"], booleans: ["visit_day:" + days[2]: true])
        XCTAssertEqual(VisitCaptureSpec.availability(try XCTUnwrap(read.inputs)) as NSDictionary, ["availability": ["days": [days[2]], "band": "evening"]])
    }

    func test_theRunsVisitRoutes_andTheirWords() async throws {
        let captured = LockedBox<URLRequest>()
        let client = FlowsClient(flowRunId: "fr_1", sdkToken: "tok", apiBaseURL: URL(string: "https://api.usesense.ai")!) { request in
            captured.set(request)
            return (try JSONSerialization.data(withJSONObject: ["error": "x", "code": "visit_already_booked"]), HTTPURLResponse(url: request.url!, statusCode: 409, httpVersion: nil, headerFields: nil)!)
        }
        var failure: Error?
        do { _ = try await client.visitPost("vis_1", "availability", body: ["availability": ["days": ["2026-12-08"], "band": "morning"]]) } catch { failure = error }
        XCTAssertEqual(captured.value?.url?.path, "/v1/sdk/flow-runs/fr_1/address/visits/vis_1/availability")
        XCTAssertEqual(captured.value?.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertEqual(VisitCaptureSpec.changeAnswer(failure, cancelled: false),
                       "The agent has this visit now. You can still cancel it.")
        XCTAssertEqual(VisitCaptureSpec.changeAnswer(nil, cancelled: true), "Your visit is cancelled.")
        XCTAssertEqual(VisitCaptureSpec.changeAnswer(nil, cancelled: false), "Your visit times are changed.")
        XCTAssertEqual(VisitCaptureSpec.changeAnswer(FlowError(code: .unknown, message: "x", serverCode: "conflict"), cancelled: true), "This visit has finished.")
    }
}

/// Cancelling may still be charged: one inline confirmation, on the same
/// screen, before the cancel route; a change only while it can change.
@MainActor
final class VisitChangeSheetTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    func test_cancelTakesOneInlineConfirmation() async throws {
        let sent = LockedBox<[String]>()
        let sheet = VisitChangeSheet.make(canChange: false, send: { suffix, _ in sent.set((sent.value ?? []) + [suffix]); return nil }, done: { _, _ in false }, dismiss: {})
        XCTAssertTrue(sheet.model.fields.isEmpty, "no times to change once the agent has the visit")
        XCTAssertEqual(sheet.model.secondaryAction?.title, "Cancel the visit")
        sheet.model.secondaryAction?.perform()
        XCTAssertNil(sent.value, "nothing is sent on the first tap")
        XCTAssertEqual(sheet.model.secondaryAction?.title, "Yes, cancel the visit")
        XCTAssertTrue(sheet.model.statusLine?.hasPrefix("Cancelling may still be charged") ?? false)
        sheet.model.secondaryAction?.perform()
        for _ in 0..<50 where sheet.model.isBusy || sent.value == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(sent.value, ["cancel"])
        XCTAssertEqual(sheet.model.statusLine, "Your visit is cancelled.")
        XCTAssertNil(sheet.model.secondaryAction)
    }

    func test_aChangeSendsTheNewTimes() async throws {
        let sent = LockedBox<[String: Any]>()
        let sheet = VisitChangeSheet.make(canChange: true, send: { suffix, body in XCTAssertEqual(suffix, "availability"); sent.set(body); return nil }, done: { _, _ in false }, dismiss: {})
        let day = try XCTUnwrap(sheet.model.fields.first?.key)
        sheet.model.booleans[day] = true
        sheet.model.values["visit_band"] = "afternoon"
        sheet.onContinue()
        for _ in 0..<50 where sent.value == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual((sent.value?["availability"] as? [String: Any])?["band"] as? String, "afternoon")
    }
}

/// Reminders are never scheduled in these tests.
private final class SilentCenter: AddressNotificationCenter {
    func authorization() async -> UNAuthorizationStatus { .denied }
    func requestAuthorization() async -> Bool { false }
    func pendingIdentifiers() async -> [String] { [] }
    func add(_ request: UNNotificationRequest) async throws {}
    func removePending(_ identifiers: [String]) {}
}
