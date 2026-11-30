import XCTest
import CoreLocation
@testable import UseSenseSDK

/// Tests for location capture (address ladder rung 0).
///
/// These guard a frozen wire contract that five clients implement
/// independently, so they assert the exact payload rather than "something
/// reasonable". The rule that matters most is that no failure path terminates
/// the step: a denied permission still submits and still advances.
final class LocationCaptureTests: XCTestCase {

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
        let out = LocationCapture.buildInputs(fix: lagos, descriptors: descriptors, requestedRung: .atTheDoor)
        XCTAssertEqual(out["latitude"] as? Double, 6.4281)
        XCTAssertEqual(out["longitude"] as? Double, 3.4219)
        XCTAssertEqual(out["accuracy_m"] as? Int, 24)
        XCTAssertEqual(out["attested"] as? Bool, true)
        XCTAssertEqual(out["rung"] as? String, "at_the_door")
        XCTAssertEqual(out["street_name"] as? String, "Adeola Odeku Street")
    }

    func testRoundsAccuracyToWholeMetres() {
        let fix = LocationFix(latitude: 6.4281, longitude: 3.4219, accuracyM: 23.7419)
        let out = LocationCapture.buildInputs(fix: fix, descriptors: [:], requestedRung: nil)
        XCTAssertEqual(out["accuracy_m"] as? Int, 24)
    }

    func testOmitsAccuracyWhenTheDeviceDidNotReportOne() {
        let fix = LocationFix(latitude: 6.4281, longitude: 3.4219, accuracyM: nil)
        let out = LocationCapture.buildInputs(fix: fix, descriptors: [:], requestedRung: nil)
        XCTAssertNil(out["accuracy_m"])
    }

    func testDefaultsTheRungWhenTheStepDidNotNameOne() {
        let out = LocationCapture.buildInputs(fix: lagos, descriptors: [:], requestedRung: nil)
        XCTAssertEqual(out["rung"] as? String, "at_the_door")
    }

    func testCarriesTheFrontagePhotoWhenThereIsOne() {
        let out = LocationCapture.buildInputs(
            fix: lagos, descriptors: [:], requestedRung: .atTheDoor, frontageDocumentId: "doc_1"
        )
        XCTAssertEqual(out["frontage_document_id"] as? String, "doc_1")
    }

    func testUnattestedIsSubmittedRatherThanRejected() {
        // An unattested fix is a weaker evidence class, not a failure.
        // Rejecting it would push honest subjects on unusual handsets off the
        // ladder entirely.
        let fix = LocationFix(latitude: 6.4281, longitude: 3.4219, accuracyM: 30, attested: false)
        let out = LocationCapture.buildInputs(fix: fix, descriptors: [:], requestedRung: .atTheDoor)
        XCTAssertEqual(out["attested"] as? Bool, false)
        XCTAssertEqual(out["rung"] as? String, "at_the_door")
    }

    func testTheFrozenWireShapeHasNoOtherKeys() {
        // The contract is frozen: a fix is exactly these five keys beside the
        // descriptors. No timestamp, no provider, no simulated flag. Anything
        // new needs a new capture kind, not a new key here.
        let fix = LocationFix(latitude: 6.4281, longitude: 3.4219, accuracyM: 24, attested: false, simulated: true)
        let out = LocationCapture.buildInputs(fix: fix, descriptors: descriptors, requestedRung: .atTheDoor)
        XCTAssertEqual(
            Set(out.keys),
            ["latitude", "longitude", "accuracy_m", "attested", "rung", "street_name", "locality"]
        )
        XCTAssertTrue(out["accuracy_m"] is Int, "accuracy_m is whole metres")
        XCTAssertTrue(JSONSerialization.isValidJSONObject(out))
    }

    func testASimulatedFixIsSubmittedButNeverAttested() {
        // iOS said software produced this position. The contract's answer is
        // to send it with attested false and not to block.
        let fix = LocationFix(latitude: 6.4281, longitude: 3.4219, accuracyM: 5, attested: true, simulated: true)
        let out = LocationCapture.buildInputs(fix: fix, descriptors: [:], requestedRung: .atTheDoor)
        XCTAssertEqual(out["attested"] as? Bool, false)
        XCTAssertEqual(out["latitude"] as? Double, 6.4281)
        XCTAssertEqual(out["rung"] as? String, "at_the_door")
    }

    // MARK: - No position is not a failure

    func testNoFixSubmitsDescriptorsAloneAtALowerRung() {
        let out = LocationCapture.buildInputs(fix: nil, descriptors: descriptors, requestedRung: .atTheDoor)
        XCTAssertNil(out["latitude"])
        XCTAssertNil(out["longitude"])
        XCTAssertEqual(out["rung"] as? String, "spoken_description")
        XCTAssertEqual(out["locality"] as? String, "Victoria Island")
    }

    func testNullIslandIsTreatedAsNoFixAtAll() {
        let fix = LocationFix(latitude: 0, longitude: 0, accuracyM: 5)
        let out = LocationCapture.buildInputs(fix: fix, descriptors: [:], requestedRung: .atTheDoor)
        XCTAssertNil(out["latitude"])
        XCTAssertEqual(out["rung"] as? String, "spoken_description")
    }

    func testNeverClaimsARungHigherThanItPerformed() {
        let out = LocationCapture.buildInputs(fix: nil, descriptors: [:], requestedRung: .agentVisit)
        XCTAssertEqual(out["rung"] as? String, "spoken_description")
    }

    // MARK: - Status copy

    func testDeniedAndUnavailableBothSayTheSubjectCanContinue() {
        XCTAssertTrue(LocationCapture.statusText(for: .denied)!.contains("still continue"))
        XCTAssertTrue(LocationCapture.statusText(for: .unavailable)!.contains("still continue"))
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

    func testAuthorizationStatusMapsToTheStateShown() {
        XCTAssertEqual(LocationCapture.state(for: .authorizedWhenInUse), .acquiring)
        XCTAssertEqual(LocationCapture.state(for: .authorizedAlways), .acquiring)
        XCTAssertEqual(LocationCapture.state(for: .denied), .denied)
        XCTAssertEqual(LocationCapture.state(for: .restricted), .denied)
        XCTAssertEqual(LocationCapture.state(for: .notDetermined), .idle)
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
        XCTAssertFalse(burst.isComplete)
    }

    func testOnATieTheLaterReadingWins() {
        var burst = LocationBurst()
        burst.add(reading(20, lat: 6.1), now: now)
        burst.add(reading(20, lat: 6.2), now: now)
        XCTAssertEqual(burst.reduced()?.latitude, 6.2)
    }

    func testTheBurstStopsAtFiveReadings() {
        var burst = LocationBurst()
        for accuracy in [50.0, 45, 40, 35, 30] {
            XCTAssertTrue(burst.add(reading(accuracy), now: now))
        }
        XCTAssertTrue(burst.isComplete)
        XCTAssertFalse(burst.add(reading(5), now: now), "a sixth reading is not taken")
        XCTAssertEqual(burst.readings.count, LocationBurst.maxReadings)
        XCTAssertEqual(burst.reduced()?.accuracyM, 30)
    }

    func testReachingTheAccuracyTargetEndsTheBurstEarly() {
        var burst = LocationBurst(accuracyTargetM: 150)
        burst.add(reading(400), now: now)
        XCTAssertFalse(burst.isComplete)
        burst.add(reading(120), now: now)
        XCTAssertTrue(burst.isComplete)
    }

    func testMissingTheTargetNeverRejectsTheFix() {
        // The target is advisory. The best fix goes up with its real accuracy.
        var burst = LocationBurst(accuracyTargetM: 50)
        burst.add(reading(900), now: now)
        XCTAssertFalse(burst.isComplete)
        XCTAssertEqual(burst.reduced()?.accuracyM, 900)
    }

    func testANonsenseTargetIsNoTarget() {
        XCTAssertNil(LocationBurst(accuracyTargetM: 0).accuracyTargetM)
        XCTAssertNil(LocationBurst(accuracyTargetM: -5).accuracyTargetM)
        XCTAssertNil(LocationBurst(accuracyTargetM: .nan).accuracyTargetM)
    }

    func testAReadingOlderThanSixtySecondsIsDropped() {
        // CoreLocation often delivers a cached position first. It says where
        // the phone was, not where the person is now.
        var burst = LocationBurst()
        XCTAssertFalse(burst.add(reading(10, age: 61), now: now))
        XCTAssertTrue(burst.add(reading(10, age: 60), now: now))
        XCTAssertEqual(burst.readings.count, 1)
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

    func testOneSimulatedReadingMarksTheWholeBurst() {
        // The most accurate reading is clean, but the burst is not.
        var burst = LocationBurst()
        burst.add(reading(80, simulated: true), now: now)
        burst.add(reading(12), now: now)
        let fix = burst.reduced(attested: true)
        XCTAssertEqual(fix?.accuracyM, 12)
        XCTAssertEqual(fix?.simulated, true)
        let out = LocationCapture.buildInputs(fix: fix, descriptors: [:], requestedRung: nil)
        XCTAssertEqual(out["attested"] as? Bool, false)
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

    func testANegativeAccuracyFromCoreLocationIsNotTrustworthy() {
        let location = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 6.4281, longitude: 3.4219),
            altitude: 0, horizontalAccuracy: -1, verticalAccuracy: -1, timestamp: Date()
        )
        XCTAssertFalse(LocationCapture.isTrustworthy(location))
        XCTAssertNil(LocationCapture.fix(from: location, attested: false))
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
        guard case .captureLocation(let spec) = action else {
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
        guard case .captureLocation(let spec)? = action else {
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
        guard case .captureLocation(let spec)? = action else {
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
        guard case .captureLocation(let spec) = action else {
            return XCTFail("expected a location capture, got \(action)")
        }
        XCTAssertEqual(spec.maxWaitMs, 15000)
    }
}
