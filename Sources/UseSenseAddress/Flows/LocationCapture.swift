//
//  LocationCapture.swift
//  UseSenseAddress
//
//  The `location` capture kind: the here-now burst.
//
//  The contract-critical half is kept pure and separate from CoreLocation on
//  purpose. What goes on the wire is a frozen contract that five clients
//  implement independently (see location-capture-contract.md in the watchtower
//  repo), so payload construction is a plain function with its own tests
//  rather than something buried in a delegate callback.
//
//  The governing rule of this whole surface: it never terminates the step in
//  failure. A denied permission, a device that cannot get a fix, Location
//  Services switched off entirely: every one of those still submits the
//  descriptors and advances, at a lower rung. Blocking would abandon exactly
//  the subjects the capture ladder exists to include, and a low-confidence
//  record that can be upgraded is worth more than a failed onboarding.
//

import Foundation
@_spi(UseSenseAddress) import UseSenseSDK
#if canImport(CoreLocation)
import CoreLocation
#endif

/// How a subject's position was established, strongest first. Shared
/// vocabulary with the server.
public enum CaptureRung: String, Sendable, Equatable {
    case validatedAutocomplete = "validated_autocomplete"
    case atTheDoor = "at_the_door"
    case passiveInference = "passive_inference"
    case walkTrace = "walk_trace"
    case spokenDescription = "spoken_description"
    case neighbourMatch = "neighbour_match"
    case agentVisit = "agent_visit"
}

/// A position fix as the device reports it.
public struct LocationFix: Sendable, Equatable {
    public let latitude: Double
    public let longitude: Double
    /// Horizontal accuracy in metres, when the device reported a valid one.
    public let accuracyM: Double?
    /// Whether the fix passed hardware attestation. Always false today: this
    /// SDK does not attest a position yet, and `requireAttestation` on the
    /// step is decoded and not acted on.
    public let attested: Bool
    /// True when iOS marked any reading in the burst as produced by software
    /// (`CLLocationSourceInformation.isSimulatedBySoftware`). The frozen wire
    /// shape has no field for it, so a simulated position could not be told
    /// from a real one on the server. It is therefore never submitted: the
    /// step goes up with the descriptors only (see `buildInputs`).
    public let simulated: Bool

    public init(
        latitude: Double,
        longitude: Double,
        accuracyM: Double? = nil,
        attested: Bool = false,
        simulated: Bool = false
    ) {
        self.latitude = latitude
        self.longitude = longitude
        self.accuracyM = accuracyM
        self.attested = attested
        self.simulated = simulated
    }
}

/// One position reading inside a burst, free of CoreLocation so the reduction
/// can be tested without a device.
struct LocationReading: Equatable {
    let latitude: Double
    let longitude: Double
    /// Horizontal accuracy in metres. Negative means CoreLocation marked the
    /// coordinate invalid.
    let accuracyM: Double
    /// When the device took the reading (not when it was delivered).
    let timestamp: Date
    let simulated: Bool
    /// True when iOS gave source information for the reading, so `simulated`
    /// is a real answer rather than "not known".
    var simulationKnown: Bool = false
}

/// The here-now burst: the best few readings taken inside the wait budget,
/// reduced on the device to the single fix the frozen wire shape carries.
///
/// The contract asks the client to keep sampling until it reaches the accuracy
/// target or the wait budget runs out, then to send the best fix with the
/// accuracy it really achieved. So only two things end a burst: the target
/// (here) and the clock (the fixer). Holding five readings does not.
struct LocationBurst {
    /// The burst keeps its best readings, at most this many. A better reading
    /// replaces the worst one held.
    static let maxReadings = 5
    /// With precise location, a reading older than this when it arrives is a
    /// cached position, not where the person is now. CoreLocation usually
    /// delivers its last known position first, and that can be minutes old.
    static let maxReadingAgeS: TimeInterval = 15
    /// With approximate location iOS recomputes the position only a few times
    /// an hour, so the one reading it delivers is often minutes old. Holding
    /// it to 15 seconds would turn an approximate grant into "could not get
    /// your location". Twenty minutes covers one recompute interval; the
    /// reading is kilometres wide either way and goes up with that accuracy.
    static let maxApproximateReadingAgeS: TimeInterval = 20 * 60

    let accuracyTargetM: Double?
    private(set) var readings: [LocationReading] = []
    /// True once iOS has marked any reading offered to this burst as
    /// simulated, kept or not. It never resets: a clean reading that arrives
    /// later cannot launder the burst.
    private(set) var sawSimulated = false

    init(accuracyTargetM: Double? = nil) {
        // A target that is not a positive number is no target.
        if let target = accuracyTargetM, target.isFinite, target > 0 {
            self.accuracyTargetM = target
        } else {
            self.accuracyTargetM = nil
        }
    }

    /// The staleness limit for a reading under this accuracy authorisation.
    static func maxAge(approximate: Bool) -> TimeInterval {
        approximate ? maxApproximateReadingAgeS : maxReadingAgeS
    }

    /// Offers a reading. Returns whether it is now held.
    @discardableResult
    mutating func add(
        _ reading: LocationReading,
        now: Date = Date(),
        maxAgeS: TimeInterval = LocationBurst.maxReadingAgeS
    ) -> Bool {
        if reading.simulated { sawSimulated = true }
        guard reading.accuracyM.isFinite, reading.accuracyM >= 0 else { return false }
        guard LocationCapture.isUsableFix(latitude: reading.latitude, longitude: reading.longitude) else { return false }
        guard now.timeIntervalSince(reading.timestamp) <= maxAgeS else { return false }
        if readings.count < Self.maxReadings {
            readings.append(reading)
            return true
        }
        // Full: the new reading has to beat the worst one held.
        guard let worst = readings.indices.max(by: { readings[$0].accuracyM < readings[$1].accuracyM }),
              reading.accuracyM < readings[worst].accuracyM else { return false }
        readings.remove(at: worst)
        readings.append(reading)
        return true
    }

    /// The most accurate reading so far. On a tie the later one wins.
    var best: LocationReading? {
        readings.reduce(nil) { best, next in
            guard let best else { return next }
            return next.accuracyM <= best.accuracyM ? next : best
        }
    }

    /// True when the best reading has reached the accuracy target. With no
    /// target the burst runs for the whole wait budget. The target only ever
    /// ends a burst early; it never rejects a fix.
    var hasReachedTarget: Bool {
        guard let target = accuracyTargetM, let best else { return false }
        return best.accuracyM <= target
    }

    /// The burst as one fix: the best reading's coordinates and accuracy.
    /// `simulated` is true if any reading offered to the burst was.
    func reduced(attested: Bool = false) -> LocationFix? {
        guard let best else { return nil }
        return LocationFix(
            latitude: best.latitude,
            longitude: best.longitude,
            accuracyM: best.accuracyM,
            attested: attested,
            simulated: sawSimulated
        )
    }
}

/// What the fixer does first, decided from the permission state alone.
enum LocationStartDecision: Equatable {
    /// Permission is already granted: sample.
    case sample
    /// Never asked: ask for when-in-use, then sample if granted.
    case requestThenSample
    /// No position is possible. Report this state and submit without one.
    case finish(LocationCaptureState)
}

/// What the surface knows about the position, for the status line.
public enum LocationCaptureState: String, Sendable, Equatable {
    case idle
    /// The system permission prompt is up and has not been answered.
    case awaitingPermission
    case acquiring
    case ready
    case denied
    case unavailable
    /// A position arrived but iOS marked it as simulated, so it is not sent.
    case unconfirmed
}

public enum LocationCapture {

    /// Keys a descriptor may never use, because the position fields own them
    /// (and their common aliases). A descriptor field declared with one of
    /// these names is dropped, so typed text can never pose as a position.
    static let reservedInputKeys: Set<String> = [
        "latitude", "longitude", "accuracy_m", "attested", "rung", "frontage_document_id",
        "lat", "lng", "accuracyM",
    ]

    /// The server's wait budget, held to 1 to 60 seconds. Zero or a negative
    /// value would end the burst before it began, and a huge one would keep
    /// the GPS on long after the person has moved on.
    static func clampedWaitMs(_ maxWaitMs: Int) -> Int {
        min(max(maxWaitMs, 1_000), 60_000)
    }

    /// A fix is usable only if both coordinates are in range and it is not
    /// null island.
    ///
    /// `0, 0` means the device failed and reported zeroes. Submitting it would
    /// mint a Place in the Gulf of Guinea inside a registry shared across every
    /// customer, and a poisoned Place propagates to every future subject who
    /// resolves onto it. The server rejects it too; catching it here saves a
    /// pointless round trip and lets the subject retry.
    public static func isUsableFix(latitude: Double, longitude: Double) -> Bool {
        guard latitude.isFinite, longitude.isFinite else { return false }
        guard latitude >= -90, latitude <= 90, longitude >= -180, longitude <= 180 else { return false }
        if latitude == 0 && longitude == 0 { return false }
        return true
    }

    /// Builds the exact `inputs` payload for an advance call.
    ///
    /// Rules enforced here rather than trusted to the caller:
    /// - Descriptors never carry a reserved key (`reservedInputKeys`).
    /// - No usable fix means no coordinates at all, at rung
    ///   `spoken_description`: the descriptors are still worth having and the
    ///   rung says what this evidence is.
    /// - A simulated fix counts as no fix. Nothing on the frozen wire shape
    ///   could tell the server it was simulated.
    /// - With a fix the rung is `at_the_door`, the one thing this surface
    ///   performs. The rung the step asked for is a ceiling the server already
    ///   holds and is never echoed, so the client cannot claim more than it
    ///   did.
    /// - `attested` is always false: this SDK does not attest a position.
    public static func buildInputs(
        fix: LocationFix?,
        descriptors: [String: Any],
        frontageDocumentId: String? = nil
    ) -> [String: Any] {
        var out = descriptors.filter { !reservedInputKeys.contains($0.key) }
        if let id = frontageDocumentId, !id.isEmpty {
            out["frontage_document_id"] = id
        }

        guard let fix, !fix.simulated, isUsableFix(latitude: fix.latitude, longitude: fix.longitude) else {
            out["rung"] = CaptureRung.spokenDescription.rawValue
            return out
        }

        out["latitude"] = fix.latitude
        out["longitude"] = fix.longitude
        if let accuracy = fix.accuracyM, accuracy.isFinite, accuracy >= 0 {
            out["accuracy_m"] = Int(accuracy.rounded())
        }
        // Always false. Nothing in this SDK attests a position yet, so no
        // caller can make the payload claim otherwise.
        out["attested"] = false
        out["rung"] = CaptureRung.atTheDoor.rawValue
        return out
    }

    /// Whether Continue should stop once to ask for the frontage photo.
    ///
    /// A step that sets `requireFrontagePhoto` needs the photo, so the first
    /// Continue without one asks for it. It asks once only: the second
    /// Continue goes through without it, because this step never traps anyone.
    static func shouldAskForFrontage(required: Bool, hasPhoto: Bool, uploading: Bool, alreadyAsked: Bool) -> Bool {
        required && !hasPhoto && !uploading && !alreadyAsked
    }

    /// Human status text for each state.
    ///
    /// Every string that reports a problem also says the subject can continue,
    /// because they can. Telling them otherwise is how a recoverable moment
    /// becomes an abandoned onboarding.
    public static func statusText(
        for state: LocationCaptureState,
        accuracyM: Double? = nil,
        approximate: Bool = false
    ) -> String? {
        switch state {
        case .idle:
            return nil
        case .awaitingPermission:
            return "Waiting for you to allow location. You can still continue below."
        case .acquiring:
            return "Finding your location..."
        case .ready:
            if approximate {
                // The person chose approximate location. The fix is real but
                // kilometres wide, so a figure in metres would read as a fault.
                return "Approximate location found. You can still continue below."
            }
            if let accuracy = accuracyM, accuracy.isFinite {
                return "Location found, accurate to about \(Int(accuracy.rounded())) m"
            }
            return "Location found"
        case .denied:
            return "Location is off. You can still continue by describing where you live."
        case .unavailable:
            return "We could not get your location. You can still continue below."
        case .unconfirmed:
            return "We could not confirm your location. You can still continue below."
        }
    }

    #if canImport(CoreLocation)
    /// What to do when a location capture starts.
    ///
    /// - Location Services off for the whole device: nothing to ask for.
    /// - Denied or restricted: no second prompt. iOS would not show one.
    /// - Not determined: ask, but only if the host app has the purpose
    ///   string. Without it iOS never shows the prompt and no answer ever
    ///   arrives, so the capture ends at once instead of waiting.
    /// - Authorised, precise or approximate: sample. An approximate grant is a
    ///   grant; the fix goes up with its real, wide accuracy.
    static func startDecision(
        servicesEnabled: Bool,
        status: CLAuthorizationStatus,
        hasPurposeString: Bool
    ) -> LocationStartDecision {
        guard servicesEnabled else { return .finish(.unavailable) }
        switch status {
        case .authorizedWhenInUse, .authorizedAlways:
            return .sample
        case .denied, .restricted:
            return .finish(.denied)
        case .notDetermined:
            return hasPurposeString ? .requestThenSample : .finish(.unavailable)
        @unknown default:
            return .finish(.unavailable)
        }
    }

    /// A CoreLocation reading as a burst reading.
    ///
    /// Only `isSimulatedBySoftware` marks a reading as simulated.
    /// `isProducedByAccessory` does not: an accessory is real hardware (CarPlay,
    /// an external GNSS receiver), common on delivery and fleet phones, and
    /// dropping those positions would fail honest people. Nothing is lost by
    /// keeping them, because the fix goes up with `attested: false` anyway.
    static func reading(from location: CLLocation) -> LocationReading {
        LocationReading(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            accuracyM: location.horizontalAccuracy,
            timestamp: location.timestamp,
            simulated: location.sourceInformation?.isSimulatedBySoftware ?? false,
            simulationKnown: location.sourceInformation != nil
        )
    }
    #endif
}
/// Everything a location capture step asks for.
///
/// Every field is optional and decoding never throws: a client that meets an
/// unknown field must ignore it and render sensible defaults, because the
/// alternative on a frozen contract is a crash mid-verification.
public struct LocationCaptureSpec: Sendable, Equatable {
    public let toolId: String?
    /// Which rung the step asks for. A ceiling the server holds; the client
    /// reports only what it performed and never echoes this.
    public let rung: CaptureRung?
    /// Advisory, never a gate. We take the best fix inside the wait budget and
    /// report the accuracy actually achieved. Treating it as a requirement
    /// would hang in exactly the markets this exists for, where positioning
    /// error from wireless and cell sources runs 20 to 50 m.
    public let accuracyTargetM: Double?
    public let maxWaitMs: Int
    /// The step needs a photo of the building front. The surface asks for it
    /// once and still lets the person continue without it.
    public let requireFrontagePhoto: Bool
    /// Decoded and not acted on: this SDK does not attest a position yet, so
    /// every fix goes up with `attested: false` whatever this says.
    public let requireAttestation: Bool
    /// Descriptors collected alongside the position. Same shape as a form
    /// capture's fields.
    public let descriptorFields: [FormField]

    public init(
        toolId: String? = nil,
        rung: CaptureRung? = nil,
        accuracyTargetM: Double? = nil,
        maxWaitMs: Int = 20_000,
        requireFrontagePhoto: Bool = false,
        requireAttestation: Bool = false,
        descriptorFields: [FormField] = []
    ) {
        self.toolId = toolId
        self.rung = rung
        self.accuracyTargetM = accuracyTargetM
        self.maxWaitMs = maxWaitMs
        self.requireFrontagePhoto = requireFrontagePhoto
        self.requireAttestation = requireAttestation
        self.descriptorFields = descriptorFields
    }

    static func decode(_ raw: [String: Any]) -> LocationCaptureSpec {
        let rungRaw = raw["locationRung"] as? String
        let fields = (raw["descriptorFields"] as? [Any] ?? []).map(FormField.decode)
        return LocationCaptureSpec(
            toolId: raw["toolId"] as? String,
            // An unrecognised rung is ignored rather than fatal. The server
            // takes the weaker of its own ceiling and whatever we report, so
            // falling back to nil here costs nothing and cannot overstate.
            rung: rungRaw.flatMap(CaptureRung.init(rawValue:)),
            accuracyTargetM: (raw["locationAccuracyTargetM"] as? NSNumber)?.doubleValue,
            maxWaitMs: (raw["locationMaxWaitMs"] as? NSNumber)?.intValue ?? 20_000,
            requireFrontagePhoto: (raw["requireFrontagePhoto"] as? Bool) ?? false,
            requireAttestation: (raw["requireAttestation"] as? Bool) ?? false,
            descriptorFields: fields
        )
    }
}

