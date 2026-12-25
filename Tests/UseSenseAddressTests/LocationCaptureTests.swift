import XCTest
import CoreLocation
@_spi(UseSenseAddress) @testable import UseSenseSDK
@_spi(UseSenseAR) @testable import UseSenseAddress

/// Tests for location capture (address ladder rung 0).
///
/// These guard a frozen wire contract that five clients implement
/// independently, so they assert the exact payload rather than "something
/// reasonable". The rule that matters most is that no failure path terminates
/// the step: a denied permission still submits and still advances.
final class LocationCaptureTests: XCTestCase {
    override class func setUp() {
        super.setUp()
        AddressCheck.register()
    }

    private let lagos = LocationFix(latitude: 6.4281, longitude: 3.4219, accuracyM: 24, attested: true)
    private let descriptors: [String: Any] = ["street_name": "Adeola Odeku Street", "locality": "Victoria Island"]

    // MARK: - Usable fix

    func testAcceptsANormalCoordinate() {
        XCTAssertTrue(LocationCapture.isUsableFix(latitude: 6.4281, longitude: 3.4219))
    }

    func testRejectsNullIsland() {
        // The device failed and reported zeroes. Submitting it would mint a
        // Place in the Gulf of Guinea inside a registry shared across every
        // customer, and a poisoned Place reaches every future subject who
        // resolves onto it.
        XCTAssertFalse(LocationCapture.isUsableFix(latitude: 0, longitude: 0))
    }

    func testRejectsOutOfRangeAndNonFinite() {
        XCTAssertFalse(LocationCapture.isUsableFix(latitude: 91, longitude: 3))
        XCTAssertFalse(LocationCapture.isUsableFix(latitude: 6, longitude: 181))
        XCTAssertFalse(LocationCapture.isUsableFix(latitude: .nan, longitude: 3.4219))
        XCTAssertFalse(LocationCapture.isUsableFix(latitude: .infinity, longitude: 3.4219))
    }

    // MARK: - Payload

    func testSendsCoordinateAccuracyAttestationAndRung() {
        let out = LocationCapture.buildInputs(fix: lagos, descriptors: descriptors)
        XCTAssertEqual(out["latitude"] as? Double, 6.4281)
        XCTAssertEqual(out["longitude"] as? Double, 3.4219)
        XCTAssertEqual(out["accuracy_m"] as? Int, 24)
        // Never true, even for a fix built with attested: true. Nothing in
        // this SDK attests a position yet.
        XCTAssertEqual(out["attested"] as? Bool, false)
        XCTAssertEqual(out["rung"] as? String, "at_the_door")
        XCTAssertEqual(out["street_name"] as? String, "Adeola Odeku Street")
    }

    func testRoundsAccuracyToWholeMetres() {
        let fix = LocationFix(latitude: 6.4281, longitude: 3.4219, accuracyM: 23.7419)
        let out = LocationCapture.buildInputs(fix: fix, descriptors: [:])
        XCTAssertEqual(out["accuracy_m"] as? Int, 24)
    }

    func testOmitsAccuracyWhenTheDeviceDidNotReportOne() {
        let fix = LocationFix(latitude: 6.4281, longitude: 3.4219, accuracyM: nil)
        let out = LocationCapture.buildInputs(fix: fix, descriptors: [:])
        XCTAssertNil(out["accuracy_m"])
    }

    func testAFixIsAlwaysReportedAsAtTheDoor() {
        // The one thing this surface performs. The rung the step asked for is
        // a ceiling the server holds; the client never echoes it.
        let out = LocationCapture.buildInputs(fix: lagos, descriptors: [:])
        XCTAssertEqual(out["rung"] as? String, "at_the_door")
    }

    func testDescriptorsCannotCarryAReservedKey() {
        // Typed text must never pose as a position, an attestation or a rung.
        let hostile: [String: Any] = [
            "latitude": "51.5", "longitude": "-0.12", "accuracy_m": 1, "attested": true,
            "rung": "agent_visit", "frontage_document_id": "doc_forged",
            "lat": 51.5, "lng": -0.12, "accuracyM": 1,
            "street_name": "Adeola Odeku Street",
        ]
        let withoutFix = LocationCapture.buildInputs(fix: nil, descriptors: hostile)
        XCTAssertEqual(Set(withoutFix.keys), ["street_name", "rung"])
        XCTAssertEqual(withoutFix["rung"] as? String, "spoken_description")

        let withFix = LocationCapture.buildInputs(fix: lagos, descriptors: hostile, frontageDocumentId: "doc_real")
        XCTAssertEqual(withFix["latitude"] as? Double, 6.4281)
        XCTAssertEqual(withFix["longitude"] as? Double, 3.4219)
        XCTAssertEqual(withFix["accuracy_m"] as? Int, 24)
        XCTAssertEqual(withFix["rung"] as? String, "at_the_door")
        XCTAssertEqual(withFix["frontage_document_id"] as? String, "doc_real")
        XCTAssertNil(withFix["lat"])
        XCTAssertNil(withFix["lng"])
        XCTAssertNil(withFix["accuracyM"])
        XCTAssertEqual(withFix["street_name"] as? String, "Adeola Odeku Street")
    }

    func testCarriesTheFrontagePhotoWhenThereIsOne() {
        let out = LocationCapture.buildInputs(
            fix: lagos, descriptors: [:], frontageDocumentId: "doc_1"
        )
        XCTAssertEqual(out["frontage_document_id"] as? String, "doc_1")
    }

    func testUnattestedIsSubmittedRatherThanRejected() {
        // An unattested fix is a weaker evidence class, not a failure.
        // Rejecting it would push honest subjects on unusual handsets off the
        // ladder entirely.
        let fix = LocationFix(latitude: 6.4281, longitude: 3.4219, accuracyM: 30, attested: false)
        let out = LocationCapture.buildInputs(fix: fix, descriptors: [:])
        XCTAssertEqual(out["attested"] as? Bool, false)
        XCTAssertEqual(out["rung"] as? String, "at_the_door")
    }

    func testTheFrozenWireShapeHasNoOtherKeys() {
        // The contract is frozen: a fix is exactly these five keys beside the
        // descriptors. No timestamp, no provider, no simulated flag. Anything
        // new needs a new capture kind, not a new key here.
        let out = LocationCapture.buildInputs(fix: lagos, descriptors: descriptors)
        XCTAssertEqual(
            Set(out.keys),
            ["latitude", "longitude", "accuracy_m", "attested", "rung", "street_name", "locality"]
        )
        XCTAssertTrue(out["accuracy_m"] is Int, "accuracy_m is whole metres")
        XCTAssertTrue(JSONSerialization.isValidJSONObject(out))
    }

    func testASimulatedPositionIsNeverSubmitted() {
        // The wire shape cannot say "simulated", so the server could not tell
        // this position from a real one. It is not sent: descriptors only, at
        // the no-fix rung.
        let fix = LocationFix(latitude: 6.4281, longitude: 3.4219, accuracyM: 5, attested: true, simulated: true)
        let out = LocationCapture.buildInputs(fix: fix, descriptors: descriptors)
        XCTAssertEqual(Set(out.keys), ["street_name", "locality", "rung"])
        XCTAssertEqual(out["rung"] as? String, "spoken_description")
    }

    // MARK: - No position is not a failure

    func testNoFixSubmitsDescriptorsAloneAtALowerRung() {
        let out = LocationCapture.buildInputs(fix: nil, descriptors: descriptors)
        XCTAssertNil(out["latitude"])
        XCTAssertNil(out["longitude"])
        XCTAssertEqual(out["rung"] as? String, "spoken_description")
        XCTAssertEqual(out["locality"] as? String, "Victoria Island")
    }

    func testNullIslandIsTreatedAsNoFixAtAll() {
        let fix = LocationFix(latitude: 0, longitude: 0, accuracyM: 5)
        let out = LocationCapture.buildInputs(fix: fix, descriptors: [:])
        XCTAssertNil(out["latitude"])
        XCTAssertEqual(out["rung"] as? String, "spoken_description")
    }

    func testNeverClaimsARungHigherThanItPerformed() {
        // No fix: whatever the step asked for, only a description was given.
        let none = LocationCapture.buildInputs(fix: nil, descriptors: [:])
        XCTAssertEqual(none["rung"] as? String, "spoken_description")

        // With a fix: a foreground fix is `at_the_door` and nothing more. A
        // step that asked for an agent visit, a walk trace or passive
        // inference does not get that rung echoed back, because buildInputs
        // does not take the requested rung at all.
        for requested in ["agent_visit", "walk_trace", "passive_inference", "neighbour_match"] {
            let action = PendingAction.decodeLenient(["kind": "capture", "capture": "location", "locationRung": requested])
            guard let spec = action.locationSpec else { return XCTFail("should decode") }
            XCTAssertEqual(spec.rung?.rawValue, requested)
            let out = LocationCapture.buildInputs(fix: lagos, descriptors: [:])
            XCTAssertEqual(out["rung"] as? String, "at_the_door", "asked for \(requested)")
        }
    }

    // MARK: - Status copy

    func testEveryProblemStateSaysTheSubjectCanContinue() {
        for state in [LocationCaptureState.denied, .unavailable, .unconfirmed, .awaitingPermission] {
            XCTAssertTrue(LocationCapture.statusText(for: state)!.contains("still continue"), "\(state)")
        }
        XCTAssertTrue(LocationCapture.statusText(for: .unconfirmed)!.contains("could not confirm"))
        XCTAssertTrue(LocationCapture.statusText(for: .awaitingPermission)!.contains("allow location"))
    }

    // MARK: - Wait budget and the required photo

    func testTheWaitBudgetIsHeldToOneToSixtySeconds() {
        XCTAssertEqual(LocationCapture.clampedWaitMs(0), 1_000)
        XCTAssertEqual(LocationCapture.clampedWaitMs(-500), 1_000)
        XCTAssertEqual(LocationCapture.clampedWaitMs(999), 1_000)
        XCTAssertEqual(LocationCapture.clampedWaitMs(20_000), 20_000)
        XCTAssertEqual(LocationCapture.clampedWaitMs(60_000), 60_000)
        XCTAssertEqual(LocationCapture.clampedWaitMs(3_600_000), 60_000)
    }

    func testARequiredPhotoIsAskedForOnceAndNeverTraps() {
        // First Continue without a photo: ask.
        XCTAssertTrue(LocationCapture.shouldAskForFrontage(required: true, hasPhoto: false, uploading: false, alreadyAsked: false))
        // Second Continue: go on without it.
        XCTAssertFalse(LocationCapture.shouldAskForFrontage(required: true, hasPhoto: false, uploading: false, alreadyAsked: true))
        // A photo, or one on its way, needs no ask.
        XCTAssertFalse(LocationCapture.shouldAskForFrontage(required: true, hasPhoto: true, uploading: false, alreadyAsked: false))
        XCTAssertFalse(LocationCapture.shouldAskForFrontage(required: true, hasPhoto: false, uploading: true, alreadyAsked: false))
        // Not required: never asked.
        XCTAssertFalse(LocationCapture.shouldAskForFrontage(required: false, hasPhoto: false, uploading: false, alreadyAsked: false))
    }

    func testReportsTheAccuracyAchievedNotTheOneRequested() {
        XCTAssertTrue(LocationCapture.statusText(for: .ready, accuracyM: 137)!.contains("137 m"))
    }

    func testAnApproximateFixSaysSoAndStillLetsThePersonContinue() {
        let text = LocationCapture.statusText(for: .ready, accuracyM: 4200, approximate: true)!
        XCTAssertTrue(text.contains("Approximate"))
        XCTAssertTrue(text.contains("still continue"))
        XCTAssertFalse(text.contains("4200"))
    }

    // MARK: - Permission states

    func testAGrantedPermissionSamples() {
        for status in [CLAuthorizationStatus.authorizedWhenInUse, .authorizedAlways] {
            XCTAssertEqual(
                LocationCapture.startDecision(servicesEnabled: true, status: status, hasPurposeString: true),
                .sample
            )
        }
    }

    func testDeniedAndRestrictedDoNotPromptAgain() {
        for status in [CLAuthorizationStatus.denied, .restricted] {
            XCTAssertEqual(
                LocationCapture.startDecision(servicesEnabled: true, status: status, hasPurposeString: true),
                .finish(.denied)
            )
        }
    }

    func testNotDeterminedAsksOnce() {
        XCTAssertEqual(
            LocationCapture.startDecision(servicesEnabled: true, status: .notDetermined, hasPurposeString: true),
            .requestThenSample
        )
    }

    func testNotDeterminedWithoutThePurposeStringNeverAsks() {
        // iOS would not show the prompt, and no answer would ever arrive.
        XCTAssertEqual(
            LocationCapture.startDecision(servicesEnabled: true, status: .notDetermined, hasPurposeString: false),
            .finish(.unavailable)
        )
    }

    func testLocationServicesOffIsUnavailableWhateverThePermission() {
        XCTAssertEqual(
            LocationCapture.startDecision(servicesEnabled: false, status: .authorizedWhenInUse, hasPurposeString: true),
            .finish(.unavailable)
        )
    }

    // MARK: - The burst

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func reading(
        _ accuracy: Double, age: TimeInterval = 1, lat: Double = 6.4281, lng: Double = 3.4219, simulated: Bool = false
    ) -> LocationReading {
        LocationReading(
            latitude: lat, longitude: lng, accuracyM: accuracy,
            timestamp: now.addingTimeInterval(-age), simulated: simulated
        )
    }

    func testTheBurstReducesToItsMostAccurateReading() {
        var burst = LocationBurst()
        burst.add(reading(65, lat: 6.4290), now: now)
        burst.add(reading(18, lat: 6.4281), now: now)
        burst.add(reading(40, lat: 6.4285), now: now)
        let fix = burst.reduced()
        XCTAssertEqual(fix?.latitude, 6.4281)
        XCTAssertEqual(fix?.accuracyM, 18)
        XCTAssertEqual(fix?.attested, false)
        XCTAssertEqual(fix?.simulated, false)
        XCTAssertFalse(burst.hasReachedTarget)
    }

    func testOnATieTheLaterReadingWins() {
        var burst = LocationBurst()
        burst.add(reading(20, lat: 6.1), now: now)
        burst.add(reading(20, lat: 6.2), now: now)
        XCTAssertEqual(burst.reduced()?.latitude, 6.2)
    }

    func testAFullBurstKeepsSamplingAndKeepsItsBestFive() {
        // Five readings do not end a burst. Only the target or the clock does.
        var burst = LocationBurst(accuracyTargetM: 20)
        for accuracy in [50.0, 45, 40, 35, 30] {
            XCTAssertTrue(burst.add(reading(accuracy), now: now))
        }
        XCTAssertFalse(burst.hasReachedTarget, "five readings short of the target is not the end")

        XCTAssertFalse(burst.add(reading(60), now: now), "worse than everything held: dropped")
        XCTAssertTrue(burst.add(reading(25), now: now), "better than the worst held: replaces it")
        XCTAssertEqual(burst.readings.count, LocationBurst.maxReadings)
        XCTAssertEqual(burst.readings.map(\.accuracyM).sorted(), [25, 30, 35, 40, 45])
        XCTAssertFalse(burst.hasReachedTarget)

        XCTAssertTrue(burst.add(reading(12), now: now))
        XCTAssertTrue(burst.hasReachedTarget)
        XCTAssertEqual(burst.reduced()?.accuracyM, 12)
    }

    func testWithNoTargetOnlyTheClockEndsTheBurst() {
        var burst = LocationBurst()
        for accuracy in [50.0, 45, 40, 35, 30, 5, 4, 3] { burst.add(reading(accuracy), now: now) }
        XCTAssertFalse(burst.hasReachedTarget)
        XCTAssertEqual(burst.reduced()?.accuracyM, 3)
    }

    func testReachingTheAccuracyTargetEndsTheBurstEarly() {
        var burst = LocationBurst(accuracyTargetM: 150)
        burst.add(reading(400), now: now)
        XCTAssertFalse(burst.hasReachedTarget)
        burst.add(reading(120), now: now)
        XCTAssertTrue(burst.hasReachedTarget)
    }

    func testMissingTheTargetNeverRejectsTheFix() {
        // The target is advisory. The best fix goes up with its real accuracy.
        var burst = LocationBurst(accuracyTargetM: 50)
        burst.add(reading(900), now: now)
        XCTAssertFalse(burst.hasReachedTarget)
        XCTAssertEqual(burst.reduced()?.accuracyM, 900)
    }

    func testANonsenseTargetIsNoTarget() {
        XCTAssertNil(LocationBurst(accuracyTargetM: 0).accuracyTargetM)
        XCTAssertNil(LocationBurst(accuracyTargetM: -5).accuracyTargetM)
        XCTAssertNil(LocationBurst(accuracyTargetM: .nan).accuracyTargetM)
    }

    func testACachedReadingIsDropped() {
        // CoreLocation usually delivers its last known position first. It
        // says where the phone was, not where the person is now, and with a
        // loose target it would otherwise complete the burst on its own.
        var burst = LocationBurst(accuracyTargetM: 150)
        XCTAssertFalse(burst.add(reading(10, age: 16), now: now))
        XCTAssertFalse(burst.add(reading(10, age: 60), now: now))
        XCTAssertFalse(burst.hasReachedTarget)
        XCTAssertTrue(burst.add(reading(10, age: 15), now: now))
        XCTAssertEqual(burst.readings.count, 1)
        XCTAssertEqual(LocationBurst.maxAge(approximate: false), 15)
    }

    func testAnApproximateReadingMayBeMinutesOld() {
        // With approximate location iOS recomputes the position a few times an
        // hour, so the one reading it delivers is often minutes old. The 15
        // second rule would turn that grant into "could not get your location".
        let limit = LocationBurst.maxAge(approximate: true)
        XCTAssertEqual(limit, 20 * 60)
        var burst = LocationBurst()
        XCTAssertTrue(burst.add(reading(3000, age: 12 * 60), now: now, maxAgeS: limit))
        XCTAssertFalse(burst.add(reading(3000, age: 21 * 60), now: now, maxAgeS: limit))
        XCTAssertEqual(burst.reduced()?.accuracyM, 3000)
    }

    func testInvalidReadingsAreDropped() {
        var burst = LocationBurst()
        XCTAssertFalse(burst.add(reading(-1), now: now), "negative accuracy means an invalid coordinate")
        XCTAssertFalse(burst.add(reading(.nan), now: now))
        XCTAssertFalse(burst.add(reading(10, lat: 0, lng: 0), now: now), "null island")
        XCTAssertFalse(burst.add(reading(10, lat: 91), now: now))
        XCTAssertNil(burst.reduced())
        XCTAssertNil(burst.best)
    }

    func testOneSimulatedReadingMarksTheWholeBurst_andNoPositionGoesUp() {
        // The most accurate reading is clean, but the burst is not.
        var burst = LocationBurst()
        burst.add(reading(80, simulated: true), now: now)
        burst.add(reading(12), now: now)
        let fix = burst.reduced()
        XCTAssertEqual(fix?.accuracyM, 12)
        XCTAssertEqual(fix?.simulated, true)
        let out = LocationCapture.buildInputs(fix: fix, descriptors: ["locality": "Yaba"])
        XCTAssertEqual(Set(out.keys), ["locality", "rung"])
        XCTAssertEqual(out["rung"] as? String, "spoken_description")
    }

    func testASimulatedReadingCountsEvenWhenItIsDroppedOrPushedOut() {
        // Dropped as stale: still seen.
        var stale = LocationBurst()
        XCTAssertFalse(stale.add(reading(10, age: 500, simulated: true), now: now))
        stale.add(reading(10), now: now)
        XCTAssertTrue(stale.sawSimulated)
        XCTAssertEqual(stale.reduced()?.simulated, true)

        // Pushed out by better readings: still seen.
        var full = LocationBurst()
        full.add(reading(90, simulated: true), now: now)
        for accuracy in [50.0, 45, 40, 35, 30] { full.add(reading(accuracy), now: now) }
        XCTAssertFalse(full.readings.contains { $0.simulated })
        XCTAssertEqual(full.reduced()?.simulated, true)
    }

    func testACoreLocationReadingBecomesABurstReading() {
        let taken = Date(timeIntervalSince1970: 1_800_000_000)
        let location = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 6.4281, longitude: 3.4219),
            altitude: 12, horizontalAccuracy: 23.7, verticalAccuracy: 4, timestamp: taken
        )
        let reading = LocationCapture.reading(from: location)
        XCTAssertEqual(reading.latitude, 6.4281)
        XCTAssertEqual(reading.longitude, 3.4219)
        XCTAssertEqual(reading.accuracyM, 23.7)
        XCTAssertEqual(reading.timestamp, taken)
        XCTAssertFalse(reading.simulated, "a reading with no source information is not marked simulated")
    }

    func testANegativeAccuracyFromCoreLocationIsDropped() {
        let location = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 6.4281, longitude: 3.4219),
            altitude: 0, horizontalAccuracy: -1, verticalAccuracy: -1, timestamp: now
        )
        var burst = LocationBurst()
        XCTAssertFalse(burst.add(LocationCapture.reading(from: location), now: now))
        XCTAssertNil(burst.reduced())
    }

    // MARK: - Decoding the action

    private func decode(_ raw: [String: Any]) throws -> PendingAction {
        try PendingAction.decode(raw)
    }

    func testDecodesALocationCapture() throws {
        let action = try decode([
            "kind": "capture",
            "capture": "location",
            "toolId": "address_capture",
            "locationRung": "at_the_door",
            "locationAccuracyTargetM": 150,
            "locationMaxWaitMs": 25000,
            "requireFrontagePhoto": true,
            "requireAttestation": true,
            "descriptorFields": [["key": "street_name", "type": "text", "label": "Street"]],
        ])
        guard let spec = action.locationSpec else {
            return XCTFail("expected a location capture, got \(action)")
        }
        XCTAssertEqual(spec.rung, .atTheDoor)
        XCTAssertEqual(spec.maxWaitMs, 25000)
        XCTAssertEqual(spec.accuracyTargetM, 150)
        XCTAssertTrue(spec.requireFrontagePhoto)
        XCTAssertEqual(spec.descriptorFields.count, 1)
        XCTAssertEqual(spec.descriptorFields.first?.key, "street_name")
    }

    func testDecodingSurvivesAnEmptyAction() {
        // Every field is optional on the wire. A client that meets an action
        // with nothing set must render defaults, not fall over: this is a
        // frozen contract and the alternative is a crash mid-verification.
        let action = try? decode(["kind": "capture", "capture": "location"])
        guard let spec = action?.locationSpec else {
            return XCTFail("an empty location action should still decode")
        }
        XCTAssertNil(spec.rung)
        XCTAssertEqual(spec.maxWaitMs, 20_000)
        XCTAssertFalse(spec.requireAttestation)
        XCTAssertTrue(spec.descriptorFields.isEmpty)
    }

    func testAnUnrecognisedRungIsIgnoredRatherThanFatal() {
        // The server takes the weaker of its own ceiling and whatever we
        // report, so falling back to nil costs nothing and cannot overstate.
        let action = try? decode(["kind": "capture", "capture": "location", "locationRung": "teleportation"])
        guard let spec = action?.locationSpec else {
            return XCTFail("should still decode")
        }
        XCTAssertNil(spec.rung)
    }

    func testAnUnknownCaptureVariantStillThrows() {
        // The reason the whole downgrade exists: this decoder is strict, so a
        // build that has not declared the capability must never be sent a kind
        // it does not know.
        XCTAssertThrowsError(try decode(["kind": "capture", "capture": "retina_scan"]))
    }

    func testARunViewDecodesALocationCaptureInsteadOfUnsupported() {
        // Main decodes run views leniently: an unknown capture becomes
        // `.unsupported` and the runner shows a retry screen. A location
        // capture must reach the runner as itself.
        let action = PendingAction.decodeLenient(["kind": "capture", "capture": "location", "locationMaxWaitMs": 15000])
        guard let spec = action.locationSpec else {
            return XCTFail("expected a location capture, got \(action)")
        }
        XCTAssertEqual(spec.maxWaitMs, 15000)
    }
}
