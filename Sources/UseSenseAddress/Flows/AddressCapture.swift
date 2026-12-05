//
//  AddressCapture.swift
//  UseSenseAddress
//
//  The `address` capture kind (address_capture_v1): typed entry with region
//  pickers, the live sanity nudges, the place type and the "Are you there
//  now?" question that hands over to the existing `location` kind.
//
//  Everything here is pure: decoding the step, reading the country profile,
//  the sanity rules, the opening hours and the exact `inputs` the advance
//  call carries. The server contract it mirrors is
//  modules/address/capture/inputs.ts in usesense-watchtower (readSubmission):
//  where the spec and that file disagree, this follows the file.
//
//  Map search (AC-13 to AC-16) uses Apple's MapKit on iOS: no key, no per-
//  call cost and nothing kept from the provider but the place id (AC-15).
//  A map entry sends `entry_mode: map`, the pin the customer left, the
//  place's own town and first-level division (`map_place`) and no region
//  chain: the server finds the chain (capture/pipeline.ts resolveMapRegions)
//  and asks for the pickers when it cannot.
//

import Foundation
@_spi(UseSenseAddress) import UseSenseSDK

/// Everything an `address` capture step asks for (`addressConfig` on the
/// wire). Decoding never throws: an unknown value falls back to the same
/// default the server's `readAddressConfig` uses.
public struct AddressCaptureSpec: Sendable, Equatable {
    /// Whether the step asks the customer what kind of place this is, or
    /// fixes it.
    public enum PlaceTypeConfig: String, Sendable, Equatable { case ask, home, shop }
    /// The "Are you there now?" question.
    public enum HereNowConfig: String, Sendable, Equatable { case offer, require, off }

    public let toolId: String?
    public let placeType: PlaceTypeConfig
    /// Upper-case ISO 3166-1 alpha-2 codes. Empty: any country.
    public let countries: [String]
    /// `map` and/or `typed`.
    public let entryModes: [String]
    public let hereNow: HereNowConfig

    public init(
        toolId: String? = nil,
        placeType: PlaceTypeConfig = .ask,
        countries: [String] = [],
        entryModes: [String] = ["map", "typed"],
        hereNow: HereNowConfig = .offer
    ) {
        self.toolId = toolId
        self.placeType = placeType
        self.countries = countries
        self.entryModes = entryModes
        self.hereNow = hereNow
    }

    /// True when the step lets this client submit typed entry.
    public var offersTypedEntry: Bool { entryModes.contains("typed") }
    /// True when the step offers map search (AC-13).
    public var offersMapSearch: Bool { entryModes.contains("map") }

    static func decode(_ raw: [String: Any]) -> AddressCaptureSpec {
        let cfg = raw["addressConfig"] as? [String: Any] ?? [:]
        let countries = (cfg["countries"] as? [Any] ?? [])
            .compactMap { $0 as? String }
            .filter { $0.count == 2 && $0.allSatisfy { $0.isASCII && $0.isLetter } }
            .map { $0.uppercased() }
        var seen = Set<String>()
        let unique = countries.filter { seen.insert($0).inserted }
        let modes = (cfg["entry_modes"] as? [Any] ?? []).compactMap { $0 as? String }.filter { $0 == "map" || $0 == "typed" }
        var seenModes = Set<String>()
        let uniqueModes = modes.filter { seenModes.insert($0).inserted }
        return AddressCaptureSpec(
            toolId: raw["toolId"] as? String,
            placeType: (cfg["place_type"] as? String).flatMap(PlaceTypeConfig.init(rawValue:)) ?? .ask,
            countries: unique,
            entryModes: uniqueModes.isEmpty ? ["map", "typed"] : uniqueModes,
            hereNow: (cfg["here_now"] as? String).flatMap(HereNowConfig.init(rawValue:)) ?? .offer
        )
    }
}

/// What the customer says the place is. `both` only when the step asks.
enum AddressPlaceType: String, CaseIterable, Equatable {
    case home, shop, both

    var needsOpeningHours: Bool { self != .home }
}

// MARK: - Country profile (the SDK projection of 7.2)

/// The typed-address sanity rules (7.6), shipped with the profile so the
/// nudges use the same numbers the server uses at submit.
struct AddressSanityRules: Equatable {
    var minLetters: Int
    var keyboardRunMinTokenLetters: Int
    var keyboardRunMaxAdjacentRatio: Double
    var repeatedCharRun: Int
    var vowelShareMinTokenLetters: Int
    var vowelShareMinShare: Double
    var placeholders: [String]
    var rejectOwnNameAsStreet: Bool
    var rejectDigitsOnly: Bool
    var landmarkRequiresArea: Bool

    /// DEFAULT_SANITY_RULES in profiles/generic.ts.
    static let `default` = AddressSanityRules(
        minLetters: 5,
        keyboardRunMinTokenLetters: 6,
        keyboardRunMaxAdjacentRatio: 0.6,
        repeatedCharRun: 4,
        vowelShareMinTokenLetters: 7,
        vowelShareMinShare: 0.15,
        placeholders: ["nil", "none", "n/a", "same as above", "no address", "test", "xxx"],
        rejectOwnNameAsStreet: true,
        rejectDigitsOnly: true,
        landmarkRequiresArea: true
    )

    static func decode(_ raw: Any?) -> AddressSanityRules {
        guard let r = raw as? [String: Any] else { return .default }
        let d = AddressSanityRules.default
        let kb = r["keyboard_run"] as? [String: Any] ?? [:]
        let vs = r["vowel_share"] as? [String: Any] ?? [:]
        func int(_ v: Any?, _ fallback: Int) -> Int { (v as? NSNumber)?.intValue ?? fallback }
        func dbl(_ v: Any?, _ fallback: Double) -> Double { (v as? NSNumber)?.doubleValue ?? fallback }
        return AddressSanityRules(
            minLetters: int(r["min_letters"], d.minLetters),
            keyboardRunMinTokenLetters: int(kb["min_token_letters"], d.keyboardRunMinTokenLetters),
            keyboardRunMaxAdjacentRatio: dbl(kb["max_adjacent_ratio"], d.keyboardRunMaxAdjacentRatio),
            repeatedCharRun: int(r["repeated_char_run"], d.repeatedCharRun),
            vowelShareMinTokenLetters: int(vs["min_token_letters"], d.vowelShareMinTokenLetters),
            vowelShareMinShare: dbl(vs["min_share"], d.vowelShareMinShare),
            placeholders: (r["placeholders"] as? [Any])?.compactMap { $0 as? String } ?? d.placeholders,
            rejectOwnNameAsStreet: (r["reject_own_name_as_street"] as? Bool) ?? d.rejectOwnNameAsStreet,
            rejectDigitsOnly: (r["reject_digits_only"] as? Bool) ?? d.rejectDigitsOnly,
            landmarkRequiresArea: (r["landmark_requires_area"] as? Bool) ?? d.landmarkRequiresArea
        )
    }
}

/// A typed field the address form shows. Only the fields the server reads
/// (inputs.ts TypedFields): a profile's `building` and `unit` have no key on
/// the server yet, so they are not shown.
enum AddressTextField: String, CaseIterable, Equatable {
    case street, number, area, landmark, postcode, directions

    var label: String {
        switch self {
        case .street: return "Street"
        case .number: return "House number"
        case .area: return "Area or neighbourhood"
        case .landmark: return "Nearest landmark"
        case .postcode: return "Postcode"
        case .directions: return "How would someone find you?"
        }
    }
}

/// The country profile as the SDK reference route serves it
/// (`sdkProfileProjection`), reduced to what the capture screens use.
struct AddressProfile: Equatable {
    struct Level: Equatable {
        let level: Int
        let label: String
        let picked: Bool
    }
    struct Postcode: Equatable {
        let label: String
        let required: Bool
        let pattern: String?
        let example: String?
    }

    let country: String
    let levels: [Level]
    let fields: [String]
    let postcode: Postcode?
    let sanityRules: AddressSanityRules
    let attributions: [String]

    /// The picked levels in order: one region picker each.
    var pickedLevels: [Level] { levels.filter(\.picked).sorted { $0.level < $1.level } }

    /// The typed fields to show, in form order. `directions` is always shown
    /// and always required (7.1); the postcode follows the profile's rule.
    var textFields: [AddressTextField] {
        let shown = Set(fields)
        var out: [AddressTextField] = [.street, .number, .area, .landmark].filter { shown.contains($0.rawValue) }
        if postcode != nil { out.append(.postcode) }
        out.append(.directions)
        return out
    }

    /// The response of GET /v1/sdk/flow-runs/:id/address/profiles/:country.
    static func decode(_ json: Any) -> AddressProfile? {
        guard let root = json as? [String: Any] else { return nil }
        let p = root["profile"] as? [String: Any] ?? [:]
        guard let country = (p["country"] as? String) ?? (root["country"] as? String) else { return nil }
        let levels = (p["levels"] as? [[String: Any]] ?? []).compactMap { l -> Level? in
            guard let level = (l["level"] as? NSNumber)?.intValue else { return nil }
            return Level(level: level, label: (l["label"] as? String) ?? "Region", picked: (l["input"] as? String) == "picked")
        }
        let postcode = (p["postcode"] as? [String: Any]).map {
            Postcode(
                label: ($0["label"] as? String) ?? "Postcode",
                required: ($0["required"] as? Bool) ?? false,
                pattern: $0["pattern"] as? String,
                example: $0["example"] as? String
            )
        }
        let attributionsRaw = (root["attributions"] as? [[String: Any]]) ?? (p["attributions"] as? [[String: Any]]) ?? []
        return AddressProfile(
            country: country.uppercased(),
            levels: levels,
            fields: (p["fields"] as? [Any])?.compactMap { $0 as? String } ?? ["street", "number", "area", "landmark", "directions"],
            postcode: postcode,
            sanityRules: AddressSanityRules.decode(root["sanity_rules"] ?? p["sanity_rules"]),
            attributions: attributionsRaw.compactMap { $0["text"] as? String }
        )
    }
}

/// One region from GET /v1/sdk/flow-runs/:id/address/regions.
struct AddressRegion: Equatable, Identifiable {
    let id: String
    let name: String
    let level: Int
    let parent: String?
    let hasChildren: Bool
}

struct AddressRegionListing: Equatable {
    let version: String?
    let attribution: String?
    let regions: [AddressRegion]

    static func decode(_ json: Any) -> AddressRegionListing? {
        guard let root = json as? [String: Any], let rows = root["regions"] as? [[String: Any]] else { return nil }
        return AddressRegionListing(
            version: root["version"] as? String,
            attribution: root["attribution"] as? String,
            regions: rows.compactMap { r in
                guard let id = r["id"] as? String, let name = r["name"] as? String else { return nil }
                return AddressRegion(
                    id: id,
                    name: name,
                    level: (r["level"] as? NSNumber)?.intValue ?? 0,
                    parent: r["parent"] as? String,
                    hasChildren: (r["has_children"] as? Bool) ?? false
                )
            }
        )
    }
}

// MARK: - Sanity nudges (7.6 typed_sanity, run on every keystroke)

/// The client half of `typed_sanity`: the same rules, run as data from the
/// profile, as a port of `sanityFailures` in capture/typed-tests.ts. On the
/// client a failure is a nudge under the field, never a block.
enum AddressSanity {
    enum Failure: String, CaseIterable, Comparable {
        case digitsOnly = "digits_only"
        case fewVowels = "few_vowels"
        case keyboardRun = "keyboard_run"
        case landmarkWithoutArea = "landmark_without_area"
        case ownNameAsStreet = "own_name_as_street"
        case placeholder
        case repeatedCharacters = "repeated_characters"
        case tooFewLetters = "too_few_letters"

        static func < (lhs: Failure, rhs: Failure) -> Bool { lhs.rawValue < rhs.rawValue }

        /// What the customer is told. Plain, and never a refusal.
        var nudge: String {
            switch self {
            case .tooFewLetters: return "Add a little more detail so someone can find the place."
            case .keyboardRun: return "This looks like random keys. Check what you typed."
            case .repeatedCharacters: return "This has a lot of repeated characters. Check what you typed."
            case .fewVowels: return "This does not look like a word. Check the spelling."
            case .placeholder: return "Please give the real address, not a placeholder."
            case .ownNameAsStreet: return "This looks like your name. Give the street name."
            case .digitsOnly: return "Add the name as well as the number."
            case .landmarkWithoutArea: return "Add the area too, so the landmark can be found."
            }
        }
    }

    /// `foldRegionName` in regions/names.ts: lower case, accents removed,
    /// punctuation to spaces, single spaces.
    static func fold(_ value: String) -> String {
        let extra: [Character: String] = [
            "đ": "d", "Đ": "d", "ł": "l", "Ł": "l", "ø": "o", "Ø": "o", "ß": "ss", "æ": "ae", "Æ": "ae", "ı": "i",
            "ɗ": "d", "Ɗ": "d", "ɓ": "b", "Ɓ": "b", "ƙ": "k", "Ƙ": "k", "ƴ": "y", "Ƴ": "y",
        ]
        var s = String(value.flatMap { extra[$0] ?? String($0) })
        s = s.decomposedStringWithCompatibilityMapping
        s = String(String.UnicodeScalarView(s.unicodeScalars.filter { !(0x300...0x36F).contains($0.value) }))
        s = String(String.UnicodeScalarView(s.unicodeScalars.filter { !["'", "\u{2018}", "\u{2019}", "\u{02BC}", "`"].contains($0) }))
        s = s.lowercased()
        let mapped = s.unicodeScalars.map { scalar -> Character in
            let p = scalar.properties
            if isLetter(scalar) || p.numericType != nil || p.isWhitespace { return Character(scalar) }
            return " "
        }
        return String(mapped).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static let keyRows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
    private static let keyPos: [Character: (Int, Int)] = {
        var out: [Character: (Int, Int)] = [:]
        for (r, row) in keyRows.enumerated() {
            for (i, ch) in row.enumerated() { out[ch] = (r, i) }
        }
        return out
    }()

    private static func adjacentKeys(_ a: Character, _ b: Character) -> Bool {
        guard let pa = keyPos[a], let pb = keyPos[b], a != b else { return false }
        if pa.0 == pb.0 { return abs(pa.1 - pb.1) == 1 }
        if abs(pa.0 - pb.0) != 1 { return false }
        let (upper, lower) = pa.0 < pb.0 ? (pa, pb) : (pb, pa)
        return lower.1 == upper.1 || lower.1 == upper.1 - 1
    }

    /// Share of consecutive letter pairs that are neighbouring keys.
    static func adjacentKeyRatio(_ token: String) -> Double {
        let letters = Array(token.lowercased().filter { ("a"..."z").contains($0) })
        guard letters.count >= 2 else { return 0 }
        var n = 0
        for i in 1..<letters.count where adjacentKeys(letters[i - 1], letters[i]) { n += 1 }
        return Double(n) / Double(letters.count - 1)
    }

    /// `\p{L}`: a letter of any script.
    static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
        default: return false
        }
    }

    static func letterCount(_ s: String) -> Int {
        s.unicodeScalars.filter(isLetter).count
    }

    private static func nonBlank(_ v: String?) -> String? {
        guard let v, !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return v
    }

    /// Every rule of 7.6 over the typed fields, sorted, exactly as the server
    /// computes them. `fullName` is the subject's whole name when known; the
    /// SDK does not know it, so in practice the server alone runs that rule.
    static func failures(_ fields: [AddressTextField: String], rules: AddressSanityRules, fullName: String? = nil) -> [Failure] {
        var out = Set<Failure>()
        let addressParts = [fields[.street], fields[.number], fields[.area], fields[.landmark]].compactMap(nonBlank)
        let textParts = [fields[.street], fields[.area], fields[.landmark], fields[.directions]].compactMap(nonBlank)

        if addressParts.reduce(0, { $0 + letterCount($1) }) < rules.minLetters { out.insert(.tooFewLetters) }

        let foldedPlaceholders = Set(rules.placeholders.map(fold))
        let repeatCount = max(1, rules.repeatedCharRun - 1)
        let repeated = try? NSRegularExpression(pattern: "(.)\\1{\(repeatCount),}")
        for value in textParts {
            let folded = fold(value)
            if foldedPlaceholders.contains(folded) { out.insert(.placeholder) }
            let squashed = value.lowercased().components(separatedBy: .whitespacesAndNewlines).joined()
            if let repeated, repeated.firstMatch(in: squashed, range: NSRange(squashed.startIndex..., in: squashed)) != nil {
                out.insert(.repeatedCharacters)
            }
            for token in folded.split(separator: " ").map(String.init) {
                let letters = letterCount(token)
                if letters >= rules.keyboardRunMinTokenLetters && adjacentKeyRatio(token) > rules.keyboardRunMaxAdjacentRatio {
                    out.insert(.keyboardRun)
                }
                if letters >= rules.vowelShareMinTokenLetters {
                    let vowels = token.filter { "aeiou".contains($0) }.count
                    if Double(vowels) / Double(letters) < rules.vowelShareMinShare { out.insert(.fewVowels) }
                }
            }
        }

        if rules.rejectDigitsOnly {
            let digitsOnly = try? NSRegularExpression(pattern: "^[0-9\\s\\p{P}]+$")
            for v in [fields[.street], fields[.area], fields[.landmark]].compactMap({ $0 }) {
                let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if let digitsOnly, digitsOnly.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) != nil,
                   t.contains(where: { ("0"..."9").contains($0) }) {
                    out.insert(.digitsOnly)
                }
            }
        }
        if rules.rejectOwnNameAsStreet, let fullName, let street = fields[.street] {
            let name = fold(fullName)
            if name.split(separator: " ").count >= 2 && fold(street) == name { out.insert(.ownNameAsStreet) }
        }
        if rules.landmarkRequiresArea, nonBlank(fields[.landmark]) != nil, nonBlank(fields[.area]) == nil {
            out.insert(.landmarkWithoutArea)
        }
        return out.sorted()
    }

    /// One nudge per field, for the field it belongs under. A rule about the
    /// whole address (too few letters) sits under the area; one that needs
    /// two fields (a landmark with no area) under the landmark. Empty fields
    /// carry no nudge of their own, and nothing is said before the customer
    /// has typed anything.
    static func nudges(_ fields: [AddressTextField: String], rules: AddressSanityRules) -> [AddressTextField: String] {
        guard fields.values.contains(where: { nonBlank($0) != nil }) else { return [:] }
        var out: [AddressTextField: String] = [:]
        let perValue: Set<Failure> = [.placeholder, .repeatedCharacters, .keyboardRun, .fewVowels, .digitsOnly]
        for key in AddressTextField.allCases where nonBlank(fields[key]) != nil {
            // The field on its own, with the cross-field rules switched off.
            var alone = rules
            alone.minLetters = 0
            alone.landmarkRequiresArea = false
            let own = failures([key: fields[key] ?? ""], rules: alone).filter(perValue.contains)
            if let first = own.first { out[key] = first.nudge }
        }
        let all = failures(fields, rules: rules)
        // Too few letters only once there is an address part to count, and
        // never while the customer is still on the first word of it.
        let hasAddressPart = [AddressTextField.street, .number, .area, .landmark].contains { nonBlank(fields[$0]) != nil }
        if all.contains(.tooFewLetters), hasAddressPart, out[.area] == nil {
            out[.area] = Failure.tooFewLetters.nudge
        }
        if all.contains(.landmarkWithoutArea), out[.landmark] == nil {
            out[.landmark] = Failure.landmarkWithoutArea.nudge
        }
        return out
    }
}

// MARK: - Opening hours (shop details)

/// Hours for one weekday. Closed days are left out of the payload.
struct AddressDayHours: Equatable {
    var isOpen: Bool = false
    /// "HH:MM", 24-hour.
    var open: String = "08:00"
    var close: String = "18:00"
}

enum AddressOpeningHours {
    /// The server's day keys, Monday first.
    static let days = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
    static let dayLabels = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
    /// 7.1: at least 4 hours a day on at least 3 days.
    static let minHours = 4.0
    static let minDays = 3

    private static func minutes(_ hhmm: String) -> Int? {
        let parts = hhmm.split(separator: ":")
        guard parts.count == 2, parts[0].count == 2, parts[1].count == 2,
              let h = Int(parts[0]), let m = Int(parts[1]), (0...23).contains(h), (0...59).contains(m) else { return nil }
        return h * 60 + m
    }

    /// Hours open on one day, as the server's `hoursPerDay` counts them: a
    /// close at or before the open is past midnight.
    static func hours(_ day: AddressDayHours) -> Double? {
        guard day.isOpen else { return 0 }
        guard let o = minutes(day.open), let c = minutes(day.close) else { return nil }
        var span = c - o
        if span <= 0 { span += 24 * 60 }
        return min(24, Double(span) / 60)
    }

    /// The `opening_hours` object: `{mon: {open, close}}` for the open days.
    static func payload(_ week: [AddressDayHours]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (i, day) in week.enumerated() where i < days.count && day.isOpen {
            out[days[i]] = ["open": day.open, "close": day.close]
        }
        return out
    }

    /// The server's own message when the hours fall short, or nil.
    static func problem(_ week: [AddressDayHours]) -> String? {
        var long = 0
        for day in week {
            guard let h = hours(day) else {
                return "Opening hours must give an opening and a closing time (HH:MM) for each day."
            }
            if h >= minHours { long += 1 }
        }
        return long >= minDays ? nil : "The shop must be open at least 4 hours a day on at least 3 days."
    }
}

// MARK: - The advance payload

/// A place the customer picked in map search (AC-15), after they moved the
/// pin. Only what the advance carries: what the provider returned is shown
/// and prefilled, never stored.
struct AddressMapPlace: Equatable {
    /// Upper-case ISO 3166-1 alpha-2, from the provider.
    var country: String
    /// Where the customer left the pin.
    var latitude: Double
    var longitude: Double
    /// The provider's town and first-level division names.
    var locality: String?
    var administrativeArea: String?
    /// The provider's id for the place, when it has one.
    var providerPlaceId: String?
    /// One line for the confirm screen.
    var summary: String
}

enum AddressCaptureInputs {
    static let typedEntryMode = "typed"
    static let mapEntryMode = "map"

    /// The exact `inputs` for an `address` advance (16.3, inputs.ts
    /// readSubmission).
    ///
    /// - Text is trimmed and a blank optional field is left out, so what the
    ///   server stores "exactly as entered" is what the customer typed.
    /// - `place_type` is the customer's answer, or the step's fixed value.
    /// - `opening_hours` only for a shop (or both).
    /// - `here_now` only when the step offers the question: `true` hands
    ///   over to the frozen `location` kind, which the server sends next. A
    ///   step that requires it needs no answer; one that is off gets none.
    /// - Typed entry: the picked region chain, no `pin`, `provider_place_id`
    ///   or `started_location` (the position at submit carries no weight, AC-2).
    /// - Map entry: `entry_mode: map`, the `pin`, `map_place` and
    ///   `provider_place_id`, and no `region_ids` unless the customer picked
    ///   them after the server could not place the address.
    static func build(
        country: String,
        regionIds: [String],
        placeType: AddressPlaceType,
        fields: [AddressTextField: String],
        openingHours: [AddressDayHours]?,
        hereNowConfig: AddressCaptureSpec.HereNowConfig,
        hereNow: Bool,
        sdkVersion: String,
        mapPlace: AddressMapPlace? = nil
    ) -> [String: Any] {
        var out: [String: Any] = [
            "country": country.uppercased(),
            "place_type": placeType.rawValue,
            "entry_mode": mapPlace == nil ? typedEntryMode : mapEntryMode,
            "sdk": ["platform": "ios", "version": sdkVersion],
        ]
        if !regionIds.isEmpty || mapPlace == nil { out["region_ids"] = regionIds }
        if let mapPlace {
            out["pin"] = ["lat": mapPlace.latitude, "lng": mapPlace.longitude]
            var names: [String: String] = [:]
            if let l = mapPlace.locality, !l.isEmpty { names["locality"] = l }
            if let a = mapPlace.administrativeArea, !a.isEmpty { names["administrative_area"] = a }
            out["map_place"] = names
            if let id = mapPlace.providerPlaceId, !id.isEmpty { out["provider_place_id"] = String(id.prefix(256)) }
        }
        for key in AddressTextField.allCases {
            let value = (fields[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if key == .directions || !value.isEmpty { out[key.rawValue] = value }
        }
        if placeType.needsOpeningHours, let openingHours {
            out["opening_hours"] = AddressOpeningHours.payload(openingHours)
        }
        if hereNowConfig == .offer { out["here_now"] = hereNow }
        return out
    }

    /// Which screen of the capture a server field error belongs to.
    enum Stage: Int, Comparable {
        case country, placeType, regions, typed, hours, hereNow, confirm
        static func < (a: Stage, b: Stage) -> Bool { a.rawValue < b.rawValue }
    }

    static func stage(forErrorKey key: String) -> Stage {
        switch key {
        case "country": return .country
        case "place_type": return .placeType
        case "region_ids": return .regions
        case "opening_hours": return .hours
        case let k where AddressTextField(rawValue: k) != nil: return .typed
        default: return .confirm
        }
    }
}

/// The consent purposes this SDK asks for on our own screen before any
/// system prompt (20.1, PR-3), with the copy version recorded against each
/// grant (PR-1).
/// The consent grants recorded on our screens, awaited before the step that
/// needs them is sent: the server refuses a check-in or door photos with no
/// grant (403 consent_required), so the grant's POST must have been answered
/// first. A failed grant is tried once more; the caller shows an inline
/// error when that fails too.
@MainActor
final class ConsentGate {
    typealias Record = (AddressConsent.Purpose) async throws -> Void

    private let record: Record
    private var pending: [String: Task<Bool, Never>] = [:]
    private var granted: Set<String> = []

    init(record: @escaping Record) {
        self.record = record
    }

    /// Records the grant now (our screen was just shown), without waiting.
    func start(_ purpose: AddressConsent.Purpose) {
        granted.remove(purpose.key)
        pending[purpose.key] = makeTask(purpose)
    }

    /// True once the grant is recorded: the one in flight, or else a fresh
    /// one, tried at most twice in all.
    func ensure(_ purpose: AddressConsent.Purpose) async -> Bool {
        if granted.contains(purpose.key) { return true }
        let first = pending[purpose.key] ?? makeTask(purpose)
        pending[purpose.key] = nil
        if await first.value { granted.insert(purpose.key); return true }
        if await makeTask(purpose).value { granted.insert(purpose.key); return true }
        return false
    }

    /// The server says there is no grant (consent_required): the next
    /// `ensure` records it again.
    func forget(_ purpose: AddressConsent.Purpose) {
        granted.remove(purpose.key)
        pending[purpose.key] = nil
    }

    private func makeTask(_ purpose: AddressConsent.Purpose) -> Task<Bool, Never> {
        let record = self.record
        return Task { @MainActor in
            do {
                try await record(purpose)
                return true
            } catch {
                USTrace.log("flows address consent \(purpose.key) not recorded: \(error)")
                return false
            }
        }
    }
}

@_spi(UseSenseAR) public enum AddressConsent {
    public struct Purpose: Equatable {
        let key: String
        let textVersion: String
        let screenId: String

        public init(key: String, textVersion: String, screenId: String) {
            self.key = key
            self.textVersion = textVersion
            self.screenId = screenId
        }
    }

    static let claim = Purpose(key: "address.claim", textVersion: "ios-address-claim-1", screenId: "ios/address/claim-intro")
    static let checkIn = Purpose(key: "address.check_in", textVersion: "ios-check-in-1", screenId: "ios/address/check-in-intro")
    static let doorCapture = Purpose(key: "address.door_capture", textVersion: "ios-door-capture-2", screenId: "ios/address/door-intro")
    /// Phases 4 and 5 outside a run: a proof of address photo, and a new
    /// address (each new claim takes its own `address.claim` grant).
    static let document = Purpose(key: "address.document", textVersion: "ios-document-1", screenId: "address.document_upload")
    static let recapture = Purpose(key: "address.claim", textVersion: "ios-address-claim-1", screenId: "address.recapture")
    /// Phase 2 purposes (setup asks them with the server's text versions;
    /// these are what the progress screen withdraws).
    static let backgroundLocation = Purpose(key: "address.background_location", textVersion: "ios-background-location-1", screenId: "ios/address/observation-explain")
    static let physicalActivity = Purpose(key: "address.physical_activity", textVersion: "ios-physical-activity-1", screenId: "ios/address/observation-motion")

    /// The copy ships in English only (NT-7), so the locale is the language
    /// the text was shown in.
    public static let locale = "en"

    /// The body of POST /v1/sdk/flow-runs/:id/address/consents.
    static func body(_ purpose: Purpose, action: String = "granted") -> [String: Any] {
        [
            "purpose": purpose.key,
            "action": action,
            "text_version": purpose.textVersion,
            "locale": locale,
            "screen_id": purpose.screenId,
        ]
    }
}
