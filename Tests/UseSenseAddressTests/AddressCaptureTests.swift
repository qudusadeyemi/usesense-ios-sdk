import XCTest
import UIKit
@_spi(UseSenseAddress) @testable import UseSenseSDK
@_spi(UseSenseAR) @testable import UseSenseAddress

/// The `address` capture kind (address_capture_v1): decoding, the country
/// profile, the sanity nudges, the opening hours and the exact advance
/// payload, held against modules/address/capture/inputs.ts on the server.
final class AddressCaptureTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    // MARK: Decoding

    func test_decodesTheAddressAction_withItsConfig() throws {
        let action = try PendingAction.decode([
            "kind": "capture", "capture": "address", "toolId": "address_capture",
            "addressConfig": ["place_type": "shop", "countries": ["ng", "GH", "NG"], "entry_modes": ["typed"], "here_now": "require"],
        ])
        XCTAssertEqual(action.addressSpec, (AddressCaptureSpec(
            toolId: "address_capture", placeType: .shop, countries: ["NG", "GH"], entryModes: ["typed"], hereNow: .require
        )))
    }

    func test_unknownConfigValuesFallBackToTheServersDefaults() {
        // readAddressConfig: place_type ask, entry_modes both, here_now offer.
        let spec = AddressCaptureSpec.decode(["addressConfig": ["place_type": "castle", "countries": ["NGA", 7], "entry_modes": ["drone"], "here_now": "maybe"]])
        XCTAssertEqual(spec, AddressCaptureSpec(toolId: nil, placeType: .ask, countries: [], entryModes: ["map", "typed"], hereNow: .offer))
        XCTAssertEqual(AddressCaptureSpec.decode([:]), AddressCaptureSpec())
    }

    func test_aMapOnlyStepIsNotOfferedTypedEntry() {
        XCTAssertFalse(AddressCaptureSpec(entryModes: ["map"]).offersTypedEntry)
        XCTAssertTrue(AddressCaptureSpec(entryModes: ["map", "typed"]).offersTypedEntry)
    }

    func test_profileDecode_readsTheSdkProjection() throws {
        let json: [String: Any] = [
            "country": "NG",
            "profile": [
                "country": "NG", "version": 3,
                "levels": [
                    ["level": 2, "label": "LGA", "input": "picked", "source": "address_regions"],
                    ["level": 1, "label": "State", "input": "picked", "source": "iso3166_2"],
                    ["level": 3, "label": "Area", "input": "typed"],
                ],
                "fields": ["street", "number", "building", "unit", "area", "landmark", "directions"],
                "postcode": NSNull(),
            ],
            "sanity_rules": ["min_letters": 7, "keyboard_run": ["min_token_letters": 5, "max_adjacent_ratio": 0.5]],
            "attributions": [["source": "geoBoundaries", "text": "Boundaries: geoBoundaries", "licence": "CC BY 4.0"]],
        ]
        let p = try XCTUnwrap(AddressProfile.decode(json))
        XCTAssertEqual(p.pickedLevels.map(\.label), ["State", "LGA"])
        // building and unit have no key on the server, so they are not shown.
        XCTAssertEqual(p.textFields, [.street, .number, .area, .landmark, .directions])
        XCTAssertEqual(p.sanityRules.minLetters, 7)
        XCTAssertEqual(p.sanityRules.keyboardRunMaxAdjacentRatio, 0.5)
        // A rule the profile leaves out keeps the server default.
        XCTAssertEqual(p.sanityRules.repeatedCharRun, 4)
        XCTAssertEqual(p.attributions, ["Boundaries: geoBoundaries"])
    }

    func test_profileWithAPostcode_showsIt_beforeDirections() throws {
        let p = try XCTUnwrap(AddressProfile.decode([
            "profile": ["country": "GB", "levels": [], "fields": ["street", "postcode", "directions"],
                        "postcode": ["label": "Postcode", "required": true, "pattern": NSNull(), "example": NSNull()]],
        ]))
        XCTAssertEqual(p.textFields, [.street, .postcode, .directions])
        XCTAssertEqual(p.postcode?.required, true)
    }

    func test_regionListingDecode() throws {
        let l = try XCTUnwrap(AddressRegionListing.decode([
            "country": "NG", "version": "ng-2026-11", "source": "address_regions", "attribution": "geoBoundaries",
            "regions": [["id": "NG:la:ikeja", "name": "Ikeja", "level": 2, "parent": "NG-LA", "has_children": false], ["name": "no id"]],
        ]))
        XCTAssertEqual(l.regions, [AddressRegion(id: "NG:la:ikeja", name: "Ikeja", level: 2, parent: "NG-LA", hasChildren: false)])
        XCTAssertEqual(l.version, "ng-2026-11")
    }

    // MARK: Sanity (7.6), the same rules as typed-tests.ts

    private let rules = AddressSanityRules.default

    func test_foldMatchesTheServer() {
        XCTAssertEqual(AddressSanity.fold("  Ìkẹjà  "), "ikeja")
        XCTAssertEqual(AddressSanity.fold("Jama'are"), "jamaare")
        XCTAssertEqual(AddressSanity.fold("Ɗanɓatta"), "danbatta")
        XCTAssertEqual(AddressSanity.fold("Same-as, ABOVE!"), "same as above")
    }

    func test_eachRuleFires() {
        func f(_ fields: [AddressTextField: String]) -> [AddressSanity.Failure] { AddressSanity.failures(fields, rules: rules) }
        XCTAssertEqual(f([.street: "Ab", .directions: "Blue gate by the market"]), [.tooFewLetters])
        XCTAssertTrue(f([.street: "qwerty road", .directions: "Blue gate by the market"]).contains(.keyboardRun))
        XCTAssertTrue(f([.street: "Aaaaa Street", .directions: "Blue gate by the market"]).contains(.repeatedCharacters))
        XCTAssertTrue(f([.street: "Brghtstrng Road", .directions: "Blue gate by the market"]).contains(.fewVowels))
        XCTAssertTrue(f([.street: "N/A", .area: "Ikeja GRA", .directions: "Blue gate by the market"]).contains(.placeholder))
        XCTAssertTrue(f([.street: "12 34", .area: "Ikeja GRA", .directions: "Blue gate by the market"]).contains(.digitsOnly))
        XCTAssertTrue(f([.landmark: "Shoprite mall", .street: "Allen Avenue", .directions: "Blue gate by the market"]).contains(.landmarkWithoutArea))
        XCTAssertEqual(
            f([.street: "Adeyemi Opeyemi", .area: "Ikeja", .directions: "Blue gate by the market"]),
            [], "the own-name rule needs the name, which the SDK does not have"
        )
        XCTAssertEqual(
            AddressSanity.failures([.street: "Adeyemi Opeyemi", .area: "Ikeja"], rules: rules, fullName: "Adeyemi Opeyemi"),
            [.ownNameAsStreet]
        )
    }

    func test_aGoodAddressPasses() {
        XCTAssertEqual(AddressSanity.failures([
            .street: "Allen Avenue", .number: "14", .area: "Ikeja", .landmark: "Opposite Shoprite",
            .directions: "Blue gate after the filling station",
        ], rules: rules), [])
    }

    func test_nudgesSitUnderTheirField_andSayNothingBeforeTyping() {
        XCTAssertEqual(AddressSanity.nudges([:], rules: rules), [:])
        XCTAssertEqual(AddressSanity.nudges([.street: ""], rules: rules), [:])
        let n = AddressSanity.nudges([.street: "qwerty", .landmark: "Shoprite"], rules: rules)
        XCTAssertEqual(n[.street], AddressSanity.Failure.keyboardRun.nudge)
        XCTAssertEqual(n[.landmark], AddressSanity.Failure.landmarkWithoutArea.nudge)
        let few = AddressSanity.nudges([.number: "4"], rules: rules)
        XCTAssertEqual(few[.area], AddressSanity.Failure.tooFewLetters.nudge)
    }

    func test_theProfilesRulesDriveTheNudges() {
        var strict = rules
        strict.placeholders = ["unknown"]
        XCTAssertNotNil(AddressSanity.nudges([.street: "Unknown"], rules: strict)[.street])
        XCTAssertNil(AddressSanity.nudges([.street: "Unknown Close", .area: "Lekki"], rules: rules)[.street])
    }

    // MARK: Opening hours (7.1)

    func test_openingHours_needFourHoursOnThreeDays() {
        var week = Array(repeating: AddressDayHours(), count: 7)
        week[0] = AddressDayHours(isOpen: true, open: "09:00", close: "13:00")
        week[1] = AddressDayHours(isOpen: true, open: "09:00", close: "13:00")
        XCTAssertNotNil(AddressOpeningHours.problem(week))
        week[2] = AddressDayHours(isOpen: true, open: "22:00", close: "02:00") // past midnight: 4 hours
        XCTAssertNil(AddressOpeningHours.problem(week))
        week[2].close = "01:59"
        XCTAssertNotNil(AddressOpeningHours.problem(week))
    }

    func test_openingHoursPayload_listsOpenDaysOnly() {
        var week = Array(repeating: AddressDayHours(), count: 7)
        week[0] = AddressDayHours(isOpen: true, open: "08:00", close: "18:00")
        week[6] = AddressDayHours(isOpen: true, open: "10:00", close: "14:00")
        let payload = AddressOpeningHours.payload(week)
        XCTAssertEqual(Set(payload.keys), ["mon", "sun"])
        XCTAssertEqual(payload["mon"] as? [String: String], ["open": "08:00", "close": "18:00"])
    }

    // MARK: The advance payload (16.3)

    private func build(
        placeType: AddressPlaceType = .home,
        fields: [AddressTextField: String] = [.street: "  Allen Avenue ", .number: "", .directions: " Blue gate after the station "],
        hours: [AddressDayHours]? = nil,
        hereNowConfig: AddressCaptureSpec.HereNowConfig = .offer,
        hereNow: Bool = false
    ) -> [String: Any] {
        AddressCaptureInputs.build(
            country: "ng", regionIds: ["NG-LA", "NG:la:ikeja"], placeType: placeType, fields: fields,
            openingHours: hours, hereNowConfig: hereNowConfig, hereNow: hereNow, sdkVersion: "4.14.1"
        )
    }

    func test_payloadIsWhatTheServerReads() {
        let p = build()
        XCTAssertEqual(Set(p.keys), ["country", "region_ids", "place_type", "entry_mode", "street", "directions", "here_now", "sdk"])
        XCTAssertEqual(p["country"] as? String, "NG")
        XCTAssertEqual(p["region_ids"] as? [String], ["NG-LA", "NG:la:ikeja"])
        XCTAssertEqual(p["place_type"] as? String, "home")
        XCTAssertEqual(p["entry_mode"] as? String, "typed", "map search is not built (AC-13)")
        XCTAssertEqual(p["street"] as? String, "Allen Avenue", "trimmed")
        XCTAssertNil(p["number"], "a blank optional field is left out")
        XCTAssertEqual(p["directions"] as? String, "Blue gate after the station")
        XCTAssertEqual(p["here_now"] as? Bool, false, "AC-18: defaults to no")
        XCTAssertEqual(p["sdk"] as? [String: String], ["platform": "ios", "version": "4.14.1"])
        for key in ["pin", "provider_place_id", "started_location", "opening_hours"] { XCTAssertNil(p[key]) }
    }

    func test_hereNowIsSentOnlyWhenTheStepOffersTheQuestion() {
        XCTAssertEqual(build(hereNow: true)["here_now"] as? Bool, true)
        XCTAssertNil(build(hereNowConfig: .require, hereNow: true)["here_now"], "the server reads require as yes")
        XCTAssertNil(build(hereNowConfig: .off, hereNow: true)["here_now"])
    }

    func test_openingHoursGoOnlyWithAShop() {
        var week = Array(repeating: AddressDayHours(), count: 7)
        week[0].isOpen = true
        XCTAssertNil(build(placeType: .home, hours: week)["opening_hours"])
        XCTAssertNotNil(build(placeType: .shop, hours: week)["opening_hours"])
        XCTAssertNotNil(build(placeType: .both, hours: week)["opening_hours"])
    }

    func test_serverErrorKeysMapToTheirScreen() {
        XCTAssertEqual(AddressCaptureInputs.stage(forErrorKey: "region_ids"), .regions)
        XCTAssertEqual(AddressCaptureInputs.stage(forErrorKey: "directions"), .typed)
        XCTAssertEqual(AddressCaptureInputs.stage(forErrorKey: "opening_hours"), .hours)
        XCTAssertEqual(AddressCaptureInputs.stage(forErrorKey: "entry_mode"), .confirm)
    }

    // MARK: Consent (PR-1, PR-3)

    func test_consentBodiesPassTheServersValidation() throws {
        let textVersion = try NSRegularExpression(pattern: "^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$")
        let locale = try NSRegularExpression(pattern: "^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8}){0,3}$")
        let screen = try NSRegularExpression(pattern: "^[A-Za-z0-9][A-Za-z0-9._:/-]{0,127}$")
        func matches(_ r: NSRegularExpression, _ s: String) -> Bool { r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil }
        for purpose in [AddressConsent.claim, AddressConsent.checkIn, AddressConsent.doorCapture] {
            let body = AddressConsent.body(purpose)
            XCTAssertEqual(body["action"] as? String, "granted")
            XCTAssertTrue(matches(textVersion, body["text_version"] as! String))
            XCTAssertTrue(matches(locale, body["locale"] as! String))
            // A grant must name the screen shown before the system prompt.
            XCTAssertTrue(matches(screen, body["screen_id"] as! String))
        }
        XCTAssertEqual(
            [AddressConsent.claim.key, AddressConsent.checkIn.key, AddressConsent.doorCapture.key],
            ["address.claim", "address.check_in", "address.door_capture"]
        )
    }

    // MARK: Surface

    func test_theAddressAndDoorSurfacesAreTheirOwnKind() {
        let a = FormSurface.key(for: .address(), stepId: "s1")
        let d = FormSurface.key(for: .door(), stepId: "s1")
        XCTAssertEqual(a?.kind, "address")
        XCTAssertEqual(d?.kind, "door")
        XCTAssertEqual(FormSurface.decide(current: a, next: a), .reuse)
        XCTAssertEqual(FormSurface.decide(current: a, next: FormSurface.key(for: .location(), stepId: "s1")), .replace)
        XCTAssertNil(FormSurface.key(for: .checkIn(), stepId: "s1"))
    }
}

/// The capture screens' model: which screens a step shows, the client echo
/// of the server's checks, and server errors.
@MainActor
final class AddressCaptureModelTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private var submitted: [[String: Any]] = []
    private var consents = 0
    private var announcements: [String] = []

    private let profile = AddressProfile(
        country: "NG",
        levels: [.init(level: 1, label: "State", picked: true), .init(level: 2, label: "LGA", picked: true), .init(level: 3, label: "Area", picked: false)],
        fields: ["street", "number", "area", "landmark", "directions"],
        postcode: nil,
        sanityRules: .default,
        attributions: []
    )

    private func model(_ spec: AddressCaptureSpec, asksHereNow: Bool = true) -> AddressCaptureModel {
        let profile = self.profile
        return AddressCaptureModel(spec: spec, asksHereNow: asksHereNow, sdkVersion: "test", dependencies: .init(
            loadProfile: { _ in profile },
            loadRegions: { _, parent, _ in
                AddressRegionListing(version: "v", attribution: "geoBoundaries", regions: [
                    AddressRegion(id: parent == nil ? "NG-LA" : "NG:la:ikeja", name: parent == nil ? "Lagos" : "Ikeja", level: parent == nil ? 1 : 2, parent: parent, hasChildren: parent == nil),
                ])
            },
            recordConsent: { [weak self] in self?.consents += 1 },
            submit: { [weak self] in self?.submitted.append($0) },
            cancel: {},
            announce: { [weak self] in self?.announcements.append($0) },
            screenChanged: {}
        ))
    }

    private func settle() async { for _ in 0..<20 { await Task.yield() } }

    func test_screensFollowTheStepConfig() {
        let ask = model(AddressCaptureSpec(placeType: .ask, countries: [], hereNow: .offer))
        XCTAssertEqual(ask.screens, [.intro, .country, .placeType, .region(0), .typed, .hereNow, .confirm])
        let fixed = model(AddressCaptureSpec(placeType: .home, countries: ["NG"], hereNow: .off))
        XCTAssertEqual(fixed.screens, [.intro, .region(0), .typed, .confirm])
        XCTAssertEqual(fixed.country, "NG")
        XCTAssertEqual(fixed.placeType, .home)
        // No location possible in this host: the question is not asked.
        XCTAssertFalse(model(AddressCaptureSpec(hereNow: .offer), asksHereNow: false).screens.contains(.hereNow))
        let shop = model(AddressCaptureSpec(placeType: .shop, countries: ["NG"], hereNow: .off))
        XCTAssertTrue(shop.screens.contains(.hours))
    }

    func test_walksTheScreens_recordsConsentOnce_andSubmitsTheServerShape() async {
        let m = model(AddressCaptureSpec(placeType: .home, countries: ["NG"], hereNow: .offer))
        m.next() // intro: records address.claim
        await settle()
        XCTAssertEqual(consents, 1)
        XCTAssertEqual(m.screen, .region(0), "the fixed country's profile was read on the way")
        XCTAssertEqual(m.screens, [.intro, .region(0), .region(1), .typed, .hereNow, .confirm])
        m.next()
        XCTAssertEqual(m.errors["region_ids"], "Pick your state from the list.")
        await settle()
        m.pick(AddressRegion(id: "NG-LA", name: "Lagos", level: 1, parent: nil, hasChildren: true), level: 0)
        m.next()
        await settle()
        XCTAssertEqual(m.screen, .region(1))
        m.pick(AddressRegion(id: "NG:la:ikeja", name: "Ikeja", level: 2, parent: "NG-LA", hasChildren: false), level: 1)
        m.next()
        XCTAssertEqual(m.screen, .typed)
        m.fields[.directions] = "short"
        m.next()
        XCTAssertNotNil(m.errors["directions"], "10 to 280 characters, as the server checks")
        m.fields[.street] = "qwerty"
        XCTAssertNotNil(m.nudges[.street])
        m.fields[.directions] = "Blue gate after the filling station"
        m.next()
        XCTAssertEqual(m.screen, .hereNow, "a nudge never blocks")
        XCTAssertFalse(m.hereNow)
        m.hereNow = true
        m.next()
        m.next()
        XCTAssertEqual(submitted.count, 1)
        XCTAssertEqual(submitted[0]["region_ids"] as? [String], ["NG-LA", "NG:la:ikeja"])
        XCTAssertEqual(submitted[0]["here_now"] as? Bool, true)
        XCTAssertTrue(m.isBusy)
        m.back()
        XCTAssertEqual(m.screen, .confirm, "no going back while the submit is in flight")
    }

    func test_changingAParentClearsTheDeeperPick() async {
        let m = model(AddressCaptureSpec(placeType: .home, countries: ["NG"]))
        m.next()
        await settle()
        m.pick(AddressRegion(id: "NG-LA", name: "Lagos", level: 1, parent: nil, hasChildren: true), level: 0)
        m.pick(AddressRegion(id: "NG:la:ikeja", name: "Ikeja", level: 2, parent: "NG-LA", hasChildren: false), level: 1)
        m.pick(AddressRegion(id: "NG-OY", name: "Oyo", level: 1, parent: nil, hasChildren: true), level: 0)
        XCTAssertNil(m.picks[1])
        XCTAssertNil(m.inputs())
    }

    func test_serverErrorsOpenTheFirstScreenWithOne_andKeepTheAnswers() async {
        let m = model(AddressCaptureSpec(placeType: .home, countries: ["NG"], hereNow: .off))
        m.next()
        await settle()
        m.fields[.street] = "Allen Avenue"
        m.isBusy = true
        m.applyServerErrors(["directions": "Tell us how someone would find you.", "entry_mode": "x"])
        XCTAssertEqual(m.screen, .typed)
        XCTAssertFalse(m.isBusy)
        XCTAssertEqual(m.fields[.street], "Allen Avenue")
        XCTAssertTrue(announcements.contains { $0.contains("find you") || $0 == "x" })
        m.applyServerErrors(["region_ids": "Pick your region from the list."])
        XCTAssertEqual(m.screen, .region(0))
    }
}

/// Which capture kinds this install announces (brief: only when the kind can
/// work in this host).
final class AddressCapabilityTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private func host(location: Bool = true, camera: Bool = true, front: Bool = true, rear: Bool = true) -> AddressCapability.Host {
        AddressCapability.Host(hasLocationPurposeString: location, hasCameraPurposeString: camera, hasFrontCamera: front, hasRearCamera: rear)
    }

    func test_everythingDeclared_whenTheHostCanDoEverything() {
        XCTAssertEqual(
            AddressCapability.declared(host: host()),
            ["device_signals_v1", "location_v1", "address_capture_v1", "agent_visit_v1", "check_in_v1", "door_photo_v1"]
        )
    }

    func test_addressNeedsNoPermission() {
        let caps = AddressCapability.declared(host: host(location: false, camera: false, front: false, rear: false))
        XCTAssertEqual(caps, ["device_signals_v1", "address_capture_v1", "agent_visit_v1"])
    }

    func test_checkInNeedsLocationCameraAndAFrontCamera() {
        XCTAssertFalse(AddressCapability.declared(host: host(location: false)).contains("check_in_v1"))
        XCTAssertFalse(AddressCapability.declared(host: host(camera: false)).contains("check_in_v1"))
        XCTAssertFalse(AddressCapability.declared(host: host(front: false)).contains("check_in_v1"))
    }

    func test_doorPhotoNeedsACameraPurposeStringAndARearCamera() {
        XCTAssertFalse(AddressCapability.declared(host: host(camera: false)).contains("door_photo_v1"))
        XCTAssertFalse(AddressCapability.declared(host: host(rear: false)).contains("door_photo_v1"))
        // Location is not required: the photo goes up without a burst.
        XCTAssertTrue(AddressCapability.declared(host: host(location: false)).contains("door_photo_v1"))
    }

    func test_cameraPurposeStringCheck_readsTheBundle() {
        XCTAssertFalse(AddressCapability.hasCameraPurposeString(in: Bundle(for: AddressCapabilityTests.self)))
        XCTAssertEqual(AddressCapability.cameraPurposeStringKey, "NSCameraUsageDescription")
    }

    func test_theCurrentHostIsWhatIsDeclared() {
        XCTAssertEqual(FlowRunnerCapability.current, AddressCapability.declared(host: AddressCapability.currentHost))
        // The simulator has no camera: neither camera kind is announced.
        #if targetEnvironment(simulator)
        XCTAssertFalse(FlowRunnerCapability.current.contains("check_in_v1"))
        XCTAssertFalse(FlowRunnerCapability.current.contains("door_photo_v1"))
        #endif
    }
}

/// The reference routes and the consent route, read under the run's token.
final class AddressReferenceClientTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private let baseURL = URL(string: "https://api.usesense.ai")!

    private func client(status: Int = 200, body: Any?, captured: LockedBox<URLRequest>) -> FlowsClient {
        FlowsClient(flowRunId: "fr_1", sdkToken: "tok", apiBaseURL: baseURL) { request in
            captured.set(request)
            let data = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
            return (data, HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    func test_profileIsReadUnderTheRun() async throws {
        let captured = LockedBox<URLRequest>()
        let c = client(body: ["country": "NG", "profile": ["country": "NG", "levels": [], "fields": ["directions"]]], captured: captured)
        let p = try await c.addressProfile(country: "ng")
        XCTAssertEqual(p.country, "NG")
        XCTAssertEqual(captured.value?.url?.path, "/v1/sdk/flow-runs/fr_1/address/profiles/NG")
        XCTAssertEqual(captured.value?.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertFalse(captured.value!.url!.absoluteString.contains("tok"))
    }

    func test_regionsCarryCountryParentAndQuery() async throws {
        let captured = LockedBox<URLRequest>()
        let c = client(body: ["regions": []], captured: captured)
        _ = try await c.addressRegions(country: "ng", parent: "NG-LA", query: "ike")
        let url = try XCTUnwrap(captured.value?.url)
        XCTAssertEqual(url.path, "/v1/sdk/flow-runs/fr_1/address/regions")
        let q = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(q, ["country": "NG", "parent": "NG-LA", "q": "ike"])
    }

    func test_regionDataUnavailable_isAnError() async {
        let captured = LockedBox<URLRequest>()
        let c = client(status: 503, body: ["error": "not active", "code": "region_data_unavailable"], captured: captured)
        do {
            _ = try await c.addressRegions(country: "NG", parent: nil)
            XCTFail("expected an error")
        } catch let e as FlowError {
            XCTAssertEqual(e.code, .providerUnavailable)
        } catch { XCTFail("\(error)") }
    }

    func test_consentIsPostedAndA204IsSuccess() async throws {
        let captured = LockedBox<URLRequest>()
        let c = client(status: 204, body: nil, captured: captured)
        try await c.recordAddressConsent(AddressConsent.claim)
        XCTAssertEqual(captured.value?.url?.path, "/v1/sdk/flow-runs/fr_1/address/consents")
        XCTAssertEqual(captured.value?.httpMethod, "POST")
        let body = try JSONSerialization.jsonObject(with: captured.value!.httpBody!) as? [String: String]
        XCTAssertEqual(body?["purpose"], "address.claim")
        XCTAssertEqual(body?["screen_id"], "ios/address/claim-intro")
    }
}

/// I10: VoiceOver posts from the address step reach UIAccessibility on the
/// main thread only, whoever triggers them.
@MainActor
final class AccessibilityAnnouncerTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private var original: ((UIAccessibility.Notification, Any?) -> Void)!

    override func setUp() {
        super.setUp()
        original = AccessibilityAnnouncer.sink
    }

    override func tearDown() {
        AccessibilityAnnouncer.sink = original
        super.tearDown()
    }

    func test_theAddressStepsDefaultAnnouncementsGoThroughTheAnnouncer() {
        var posted: [String] = []
        var screenChanges = 0
        AccessibilityAnnouncer.sink = { notification, argument in
            if notification == .announcement, let text = argument as? String { posted.append(text) }
            if notification == .screenChanged { screenChanges += 1 }
        }
        let deps = AddressCaptureModel.Dependencies(
            loadProfile: { _ in throw URLError(.cancelled) },
            loadRegions: { _, _, _ in throw URLError(.cancelled) },
            recordConsent: {}, submit: { _ in }, cancel: {}
        )
        deps.announce("Hello")
        deps.screenChanged()
        XCTAssertEqual(posted, ["Hello"])
        XCTAssertEqual(screenChanges, 1)
    }

    func test_aPostFromAnotherThreadLandsOnTheMainThread() {
        let landed = expectation(description: "posted")
        AccessibilityAnnouncer.sink = { _, _ in
            XCTAssertTrue(Thread.isMainThread)
            landed.fulfill()
        }
        DispatchQueue.global().async { AccessibilityAnnouncer.announce("From the background") }
        wait(for: [landed], timeout: 2)
    }
}
