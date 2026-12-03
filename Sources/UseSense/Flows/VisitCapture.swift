import Foundation

/// The agent visit screens, capture kind `visit` (HaA spec 12.2, AV-21;
/// Phase 3 contract "SDK capture kind `visit`"). Sent only to a client that
/// announced `visit_v1`. Availability is drawn on the shared form screen
/// from the action's own fallback fields (the server's words), with a box
/// per day so several can be ticked and without the consent tick, which
/// the what-to-expect screen asks for and the consents route records.
public struct VisitCaptureSpec: Sendable, Equatable {
    public let fields: [FormField]
    /// AV-11: a second attempt after one that could not be completed.
    public let rebooking: Bool
    public let workingDays: Int
    /// The description the agent will use to find the place.
    public let description: String?
    let consentTextVersion: String
    let consentScreenId: String

    static let dayPrefix = "visit_day:"

    static func decode(_ raw: [String: Any]) -> VisitCaptureSpec {
        let c = raw["visitConfig"] as? [String: Any] ?? [:]
        let consent = c["consent"] as? [String: Any] ?? [:]
        let expect = c["expect"] as? [String: Any] ?? [:]
        let given = ((raw["fallback"] as? [String: Any])?["fields"] as? [Any] ?? []).map(FormField.decode)
        var fields = given.filter { $0.key == "visit_choice" }
        fields += (c["days"] as? [String] ?? []).map {
            FormField.decode(["key": dayPrefix + $0, "type": "checkbox", "label": dayLabel($0), "required": false])
        }
        fields += given.filter { !["visit_choice", "visit_days", "visit_consent"].contains($0.key) }
        return VisitCaptureSpec(
            fields: fields,
            rebooking: (c["rebooking"] as? Bool) ?? false,
            workingDays: (expect["working_days"] as? NSNumber)?.intValue ?? 2,
            description: CheckInCapture.text(expect["description"]),
            consentTextVersion: CheckInCapture.text(consent["text_version"]) ?? "visit_consent_v1",
            consentScreenId: CheckInCapture.text(consent["screen_id"]) ?? "visit.availability"
        )
    }

    /// "Mon 7 Dec" for a Place date; the raw value when it does not parse.
    static func dayLabel(_ day: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        guard let d = f.date(from: day) else { return day }
        f.dateFormat = "EEE d MMM"
        return f.string(from: d)
    }

    /// The grant recorded through the run's consents route before booking.
    var consent: AddressConsent.Purpose {
        AddressConsent.Purpose(key: "address.agent_visit", textVersion: consentTextVersion, screenId: consentScreenId)
    }

    /// The contract's inputs from the form: `visit_days` (a list),
    /// `visit_band`, `visit_phone` when asked, `visit_directions` when given,
    /// `visit_choice` when offered; "Another way" sends the choice alone.
    /// Else the field errors, in the person's words.
    func read(values: [String: String], booleans: [String: Bool]) -> (inputs: [String: Any]?, errors: [String: String]) {
        if values["visit_choice"] == "other" { return (["visit_choice": "other"], [:]) }
        var out: [String: Any] = [:]
        var errors: [String: String] = [:]
        var days: [String] = []
        for f in fields {
            let v = (values[f.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if f.key.hasPrefix(Self.dayPrefix) {
                if booleans[f.key] == true { days.append(String(f.key.dropFirst(Self.dayPrefix.count))) }
            } else if f.type == .tel && v.filter(\.isNumber).count < 7 {
                errors[f.key] = FlowCopyResolver.text(help: "address.visit.phone_needed", "Enter a phone number the agent can call.")
            } else if v.isEmpty {
                if f.required { errors[f.key] = FlowCopyResolver.text(help: "address.visit.required", "Choose or enter this.") }
            } else {
                out[f.key] = String(v.prefix(500))
            }
        }
        if days.isEmpty, let first = fields.first(where: { $0.key.hasPrefix(Self.dayPrefix) }) {
            errors[first.key] = FlowCopyResolver.text(help: "address.visit.pick_days", "Tick at least one day.")
        }
        out["visit_days"] = days
        return errors.isEmpty ? (out, [:]) : (nil, errors)
    }

    var title: String {
        rebooking
            ? FlowCopyResolver.text(help: "address.visit.rebook_title", "Choose new times for your visit")
            : FlowCopyResolver.text(help: "address.visit.title", "When are you usually at the address?")
    }

    /// Under the title: when to be there, what to expect (12.2) and what
    /// booking shares (the consent), above the fields.
    var subtitle: String {
        var lines = [
            rebooking
                ? FlowCopyResolver.text(help: "address.visit.rebook_body", "The agent couldn't finish the visit. Tick the days you're usually there, or choose another way.")
                : FlowCopyResolver.text(help: "address.visit.body", "This is not an appointment. Tick the days you're usually there."),
            FlowCopyResolver.text(help: "address.visit.expect", "An agent will come within about \(workingDays) working days, on a day you gave. They will carry ID and will never ask for money, a PIN or a code."),
        ]
        if let description { lines.append(FlowCopyResolver.text(help: "address.visit.expect_find", "To find you, they will use:") + " " + description) }
        lines.append(FlowCopyResolver.text(help: "address.visit.consent", "Booking a visit shares your name, phone number, address, directions, photo and the times you gave with the visiting agent."))
        return lines.joined(separator: "\n\n")
    }
}
