//
//  LocationCapture.swift
//  UseSense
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
    /// Whether the fix passed hardware attestation and mock-provider checks.
    public let attested: Bool
    /// True when iOS marked any reading behind this fix as produced by
    /// software (`CLLocationSourceInformation.isSimulatedBySoftware`). The
    /// frozen wire shape has no field for it: a simulated fix is still
    /// submitted, and always with `attested: false`.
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
}

/// The here-now burst: up to five usable readings, reduced on the device to
/// the single fix the frozen wire shape carries.
///
/// The contract asks the client to keep sampling until it reaches the accuracy
/// target or the wait budget runs out, then to send the best fix with the
/// accuracy it really achieved. The fixer owns the clock; this type owns
/// which readings count and which one wins.
struct LocationBurst {
    /// A burst never holds more than this many readings.
    static let maxReadings = 5
    /// A reading older than this when it arrives is a cached position, not
    /// where the person is now, and is dropped.
    static let maxReadingAgeS: TimeInterval = 60

    let accuracyTargetM: Double?
    private(set) var readings: [LocationReading] = []

    init(accuracyTargetM: Double? = nil) {
        // A target that is not a positive number is no target.
        if let target = accuracyTargetM, target.isFinite, target > 0 {
            self.accuracyTargetM = target
        } else {
            self.accuracyTargetM = nil
        }
    }

    /// Adds a reading if it is usable. Returns whether it was kept.
    @discardableResult
    mutating func add(_ reading: LocationReading, now: Date = Date()) -> Bool {
        guard readings.count < Self.maxReadings else { return false }
        guard reading.accuracyM.isFinite, reading.accuracyM >= 0 else { return false }
        guard LocationCapture.isUsableFix(latitude: reading.latitude, longitude: reading.longitude) else { return false }
        guard now.timeIntervalSince(reading.timestamp) <= Self.maxReadingAgeS else { return false }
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

    /// True when sampling can stop early: the burst is full, or the best
    /// reading has reached the accuracy target. The target only ever ends a
    /// burst early. It never rejects a fix.
    var isComplete: Bool {
        if readings.count >= Self.maxReadings { return true }
        if let target = accuracyTargetM, let best, best.accuracyM <= target { return true }
        return false
    }

    /// The burst as the one fix that goes on the wire: the best reading's
    /// coordinates and accuracy. `simulated` is true if any reading in the
    /// burst was, so one honest-looking reading cannot launder the rest.
    func reduced(attested: Bool = false) -> LocationFix? {
        guard let best else { return nil }
        return LocationFix(
            latitude: best.latitude,
            longitude: best.longitude,
            accuracyM: best.accuracyM,
            attested: attested,
            simulated: readings.contains { $0.simulated }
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
    case acquiring
    case ready
    case denied
    case unavailable
}

public enum LocationCapture {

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
    /// Two rules from the contract are enforced here rather than trusted to
    /// the caller. No fix means no coordinates at all and the rung drops to
    /// `spoken_description`, because the descriptors are still worth having
    /// and the rung says precisely what this evidence is. And we never report
    /// a rung higher than we performed.
    public static func buildInputs(
        fix: LocationFix?,
        descriptors: [String: Any],
        requestedRung: CaptureRung?,
        frontageDocumentId: String? = nil
    ) -> [String: Any] {
        var out = descriptors
        if let id = frontageDocumentId, !id.isEmpty {
            out["frontage_document_id"] = id
        }

        guard let fix, isUsableFix(latitude: fix.latitude, longitude: fix.longitude) else {
            out["rung"] = CaptureRung.spokenDescription.rawValue
            return out
        }

        out["latitude"] = fix.latitude
        out["longitude"] = fix.longitude
        if let accuracy = fix.accuracyM, accuracy.isFinite, accuracy >= 0 {
            out["accuracy_m"] = Int(accuracy.rounded())
        }
        // A fix iOS marked as simulated is never reported as attested. The
        // contract asks for exactly this: submit it, do not block.
        out["attested"] = fix.attested && !fix.simulated
        out["rung"] = (requestedRung ?? .atTheDoor).rawValue
        return out
    }

    /// Human status text for each state.
    ///
    /// The denied and unavailable strings both say the subject can continue,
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
        }
    }

    #if canImport(CoreLocation)
    /// Maps an authorization status to the state the surface should show.
    ///
    /// Note what is absent: `.authorizedAlways` is never requested. This
    /// contract covers foreground capture only, and asking for background
    /// location to satisfy it would be both a review risk and a promise we do
    /// not need to make.
    public static func state(for status: CLAuthorizationStatus) -> LocationCaptureState {
        switch status {
        case .authorizedWhenInUse, .authorizedAlways:
            return .acquiring
        case .denied, .restricted:
            return .denied
        case .notDetermined:
            return .idle
        @unknown default:
            return .unavailable
        }
    }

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
    static func reading(from location: CLLocation) -> LocationReading {
        LocationReading(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            accuracyM: location.horizontalAccuracy,
            timestamp: location.timestamp,
            simulated: location.sourceInformation?.isSimulatedBySoftware ?? false
        )
    }

    /// Whether a CoreLocation reading is trustworthy enough to submit as a fix.
    ///
    /// A negative `horizontalAccuracy` is CoreLocation's way of saying the
    /// coordinate is invalid, and it is easy to miss because the struct still
    /// carries plausible-looking numbers.
    public static func isTrustworthy(_ location: CLLocation) -> Bool {
        guard location.horizontalAccuracy >= 0 else { return false }
        return isUsableFix(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude
        )
    }

    /// Turns a CoreLocation reading into a fix.
    ///
    /// `attested` is passed in rather than derived here: App Attest lives in
    /// the device-trust layer and this module stays free of it, so the caller
    /// supplies the verdict. A failed attestation is never a rejection; it
    /// simply records a weaker evidence class, because rejecting it would push
    /// honest subjects on unusual handsets off the ladder.
    public static func fix(from location: CLLocation, attested: Bool) -> LocationFix? {
        guard isTrustworthy(location) else { return nil }
        return LocationFix(
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            accuracyM: location.horizontalAccuracy,
            attested: attested,
            simulated: location.sourceInformation?.isSimulatedBySoftware ?? false
        )
    }
    #endif
}
