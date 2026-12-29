import Foundation
@_spi(UseSenseAddress) import UseSenseSDK

/// The agent visit screens, capture kind `visit` (HaA spec 12.2, AV-21;
/// Phase 3 contract "SDK capture kind `visit`"). Sent only to a client that
/// announced `visit_v1`. Availability is drawn on the shared form screen
/// from the action's own fallback fields (the server's words), with a box
/// per day so several can be ticked and without the consent tick, which
/// the what-to-expect screen asks for and the consents route records.
public struct VisitCaptureSpec: Sendable, Equatable {
    let fields: [FormField]
    /// AV-11: a second attempt after one that could not be completed.
    let rebooking: Bool
    let workingDays: Int
    /// The description the agent will use to find the place.
    let description: String?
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

    /// "Change or cancel" (AV-21 Booked screen): the next 7 days from
    /// tomorrow and the three bands, on the same form.
    static func change(from now: Date = Date(), calendar: Calendar = .current, booking: Bool = false) -> VisitCaptureSpec {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.dateFormat = "yyyy-MM-dd"
        let days = (1...7).compactMap { calendar.date(byAdding: .day, value: $0, to: now).map(f.string) }
        let bands = [("morning", "Morning, 9 to 12"), ("afternoon", "Afternoon, 12 to 4"), ("evening", "Evening, 4 to 6")].map { ["value": $0.0, "label": $0.1] }
        var fields: [[String: Any]] = [["key": "visit_band", "type": "select", "label": FlowCopyResolver.text(help: "address.visit.band", "Usually there in the"), "options": bands]]
        if booking {
            // Booking from a link: the phone only when the claim's last visit holds none (the server says), directions optional.
            fields.append(["key": "visit_phone", "type": "tel", "label": FlowCopyResolver.text(help: "address.visit.phone", "Phone for the agent (if new)"), "required": false])
            fields.append(["key": "visit_directions", "type": "text", "label": FlowCopyResolver.text(help: "address.visit.directions", "How would someone find you?"), "required": false])
        }
        return decode(["visitConfig": ["days": days, "expect": ["working_days": 2]], "fallback": ["fields": fields]])
    }

    /// The change route's body from the form's answers.
    static func availability(_ inputs: [String: Any]) -> [String: Any] {
        ["availability": ["days": inputs["visit_days"] ?? [], "band": inputs["visit_band"] ?? ""]]
    }

    /// Booking from a link (`POST /v1/address/claims/{id}/visits`): the
    /// availability, the phone and directions when given, and the consent
    /// block for the words on the screen.
    func bookingBody(_ inputs: [String: Any]) -> [String: Any] {
        var body = Self.availability(inputs)
        if let phone = inputs["visit_phone"] { body["contact_phone"] = phone }
        if let directions = inputs["visit_directions"] { body["directions"] = directions }
        body["consent"] = ["purpose": "address.agent_visit", "text_version": consentTextVersion, "locale": AddressConsent.locale, "screen_id": consentScreenId]
        return body
    }

    /// The words for the change or cancel answer.
    static func changeAnswer(_ error: Error?, cancelled: Bool) -> String {
        switch (error as? FlowError)?.serverCode {
        case nil where error == nil:
            return cancelled ? FlowCopyResolver.text(help: "address.visit.cancelled", "Your visit is cancelled.")
                : FlowCopyResolver.text(help: "address.visit.changed", "Your visit times are changed.")
        case "visit_already_booked": return FlowCopyResolver.text(help: "address.visit.already_booked", "The agent has this visit now. You can still cancel it.")
        case "conflict": return FlowCopyResolver.text(help: "address.visit.finished", "This visit has finished.")
        default: return "That did not go through. Check your connection and try again."
        }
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
            } else if f.type == .tel && (f.required || !v.isEmpty) && v.filter(\.isNumber).count < 7 {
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

#if canImport(UIKit) && canImport(SwiftUI)
import UIKit

/// AV-21 "Change or cancel" on the visit form, in a run or from a link:
/// new days and a band (only while `canChange`), or cancel. Cancelling may
/// still be charged, so it takes one inline confirmation on the same
/// screen. The answer is said on the screen; Continue then closes it.
/// Static functions over the form's model, not a class (SDK-1).
enum VisitChangeSheet {
    typealias Send = (String, [String: Any]) async throws -> Any?
    /// After an answer (or a refusal): true when the caller took it (the
    /// sheet is gone), else the answer is said on the sheet.
    typealias Done = @MainActor (Any?, Error?) -> Bool

    /// The form's model and its Continue action. `canChange` nil: booking
    /// from a link (the booking form, no cancel); else change or cancel.
    @MainActor static func make(canChange: Bool?, send: @escaping Send, done: @escaping Done, dismiss: @escaping () -> Void) -> (model: FormModel, onContinue: () -> Void) {
        let spec: VisitCaptureSpec = canChange == false ? .decode([:]) : .change(booking: canChange == nil)
        let model = FormModel(fields: spec.fields)
        model.title = canChange == nil ? spec.title : FlowCopyResolver.text(help: "address.visit.change", "Change or cancel the visit")
        model.subtitle = canChange == nil ? spec.subtitle : canChange == true
            ? FlowCopyResolver.text(help: "address.visit.change_body", "Tick new days, or cancel the visit.")
            : FlowCopyResolver.text(help: "address.visit.cancel_only", "The agent has this visit. You can cancel it.")
        if canChange != nil { offerCancel(model, confirm: false, send: send, done: done) }
        return (model, { [weak model] in
            guard let model, !model.isBusy else { return }
            if model.statusIsGood || spec.fields.isEmpty { return dismiss() }
            let read = spec.read(values: model.values, booleans: model.booleans)
            model.errors = read.errors
            if let inputs = read.inputs { run(model, "availability", canChange == nil ? spec.bookingBody(inputs) : VisitCaptureSpec.availability(inputs), send: send, done: done) }
        })
    }

    /// Cancel, then "Yes, cancel the visit" after the warning.
    @MainActor static func offerCancel(_ model: FormModel, confirm: Bool, send: @escaping Send, done: @escaping Done) {
        model.secondaryAction = FormModel.SecondaryAction(title: confirm
            ? FlowCopyResolver.text(help: "address.visit.cancel_confirm", "Yes, cancel the visit")
            : FlowCopyResolver.text(help: "address.visit.cancel", "Cancel the visit")) { [weak model] in
            guard let model, !model.isBusy else { return }
            guard confirm else {
                model.statusIsGood = false
                model.statusLine = FlowCopyResolver.text(help: "address.visit.cancel_warning", "Cancelling may still be charged. Tap again to cancel.")
                AccessibilityAnnouncer.announce(model.statusLine ?? "")
                return offerCancel(model, confirm: true, send: send, done: done)
            }
            run(model, "cancel", [:], send: send, done: done)
        }
    }

    @MainActor static func run(_ model: FormModel, _ suffix: String, _ body: [String: Any], send: @escaping Send, done: @escaping Done) {
        model.isBusy = true
        Task { @MainActor in
            var answer: Any?
            var failure: Error?
            do { answer = try await send(suffix, body) } catch { failure = error }
            model.isBusy = false
            if done(answer, failure) { return }
            model.statusLine = VisitCaptureSpec.changeAnswer(failure, cancelled: suffix == "cancel")
            model.statusIsGood = failure == nil
            if failure == nil && suffix == "cancel" { model.secondaryAction = nil }
            AccessibilityAnnouncer.announce(model.statusLine ?? "")
        }
    }
}
#endif
