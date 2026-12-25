//
//  AddressProgressCopy.swift
//  UseSenseAddress
//
//  The words of the progress screen (SDK-36, 17.2), from the progress view.
//  Plain, outcome-led, and never blaming the customer.
//

import Foundation
@_spi(UseSenseAddress) import UseSenseSDK

enum AddressProgressCopy {
    static func unitWord(_ profile: String, plural: Bool) -> String {
        if profile == "shop" { return plural ? "trading days" : "trading day" }
        return plural ? "nights" : "night"
    }

    static func placeWord(_ profile: String) -> String { profile == "shop" ? "shop" : "home" }

    /// The claimed address in short form (R12): "Ikeja, Lagos". Never more
    /// than the server sent: no street, no position.
    static func place(area: String?, region: String?) -> String? {
        let parts = [area, region].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// "Address: Ikeja, Lagos" and "Requested by Acme Bank", as far as the
    /// server said.
    static func whose(area: String?, region: String?, operatorName: String?) -> [String] {
        var lines: [String] = []
        if let place = place(area: area, region: region) { lines.append("Address: \(place)") }
        if let operatorName, !operatorName.isEmpty { lines.append("Requested by \(operatorName)") }
        return lines
    }

    static func whose(_ p: AddressProgress) -> [String] {
        whose(area: p.subjectArea, region: p.subjectRegion, operatorName: p.operatorName)
    }

    /// The check-in explanation's line (contract "Progress"): "Checking in
    /// for your address in Ikeja, Lagos, for Acme Bank." Either part left
    /// out when the server sent none; nil when it sent neither.
    static func checkingInFor(area: String?, region: String?, operatorName: String?) -> String? {
        let where_ = place(area: area, region: region)
        let who = operatorName.flatMap { $0.isEmpty ? nil : $0 }
        switch (where_, who) {
        case let (p?, o?): return "Checking in for your address in \(p), for \(o)."
        case let (p?, nil): return "Checking in for your address in \(p)."
        case let (nil, o?): return "Checking in for your address, for \(o)."
        default: return nil
        }
    }

    /// How a held check is named when the person is asked to switch.
    static func label(_ t: AddressToken) -> String {
        let place = place(area: t.subjectArea, region: t.subjectRegion)
        switch (place, t.operatorName) {
        case let (place?, name?): return "\(place), for \(name)"
        case let (place?, nil): return place
        case let (nil, name?): return "An address check for \(name)"
        default: return "Another address check"
        }
    }

    /// The two checks on the switch prompt, named so the person can tell
    /// them apart: by place and operator, and, when those read the same (two
    /// checks at one address), by when each was added to this phone.
    static func switchLabels(current: AddressToken, incoming: AddressToken, now: Date = Date(),
                             calendar: Calendar = .current, locale: Locale = Locale(identifier: "en_GB")) -> (current: String, incoming: String) {
        let a = label(current), b = label(incoming)
        guard a == b else { return (a, b) }
        let added = { (t: AddressToken) in "\(a), added \(addedWhen(t.firstSeenAt, now: now, calendar: calendar, locale: locale))" }
        return (added(current), added(incoming))
    }

    /// "today at 18:36", "yesterday at 09:10", "4 Dec".
    static func addedWhen(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        let time = DateFormatter()
        time.locale = locale
        time.calendar = calendar
        time.timeZone = calendar.timeZone
        time.dateFormat = "HH:mm"
        if calendar.isDate(date, inSameDayAs: now) { return "today at \(time.string(from: date))" }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: y) { return "yesterday at \(time.string(from: date))" }
        let day = DateFormatter()
        day.locale = locale
        day.calendar = calendar
        day.timeZone = calendar.timeZone
        day.dateFormat = "d MMM"
        return day.string(from: date)
    }

    /// "2 of 3 nights confirmed. Ends Sunday." or, once ended, the stop
    /// code's message.
    static func headline(_ p: AddressProgress, calendar: Calendar = .current, locale: Locale = Locale(identifier: "en_GB")) -> String {
        if p.isEnded {
            switch p.stopCode {
            case "completed": return "Your \(placeWord(p.profile)) address is confirmed."
            case "timed_out": return "We confirmed \(p.unitsConfirmed) of \(p.unitsNeeded) \(unitWord(p.profile, plural: true)), which isn't enough yet. You can finish another way."
            case "permission_lost": return "Location access was turned off, so we couldn't finish. You can turn it back on or finish another way."
            case "readings_stopped": return "We stopped hearing from your phone. If you still want to confirm your address, start again."
            case "moved": return "It looks like you're staying somewhere else. Has your address changed?"
            case "cancelled": return "We've stopped your address check, as you asked."
            default: return "Your address check has ended."
            }
        }
        var line = "\(p.unitsConfirmed) of \(p.unitsNeeded) \(unitWord(p.profile, plural: p.unitsNeeded != 1)) confirmed."
        if let ends = p.endsAt {
            let f = DateFormatter()
            f.locale = locale
            f.calendar = calendar
            f.timeZone = calendar.timeZone
            f.dateFormat = "EEEE"
            line += " Ends \(f.string(from: ends))."
        }
        return line
    }

    static func missedReason(_ reason: String?) -> String {
        switch reason {
        case "no_readings": return "no readings from your phone"
        case "too_short": return "not long enough at the place"
        case "away": return "you were away"
        case "outside": return "your phone was somewhere else"
        case "phone_off": return "your phone was off"
        default: return "it could not be counted"
        }
    }

    /// One line per unit date, with times and the reading count.
    static func dayLine(_ d: AddressProgress.Day, calendar: Calendar = .current, locale: Locale = Locale(identifier: "en_GB")) -> String {
        let parse = DateFormatter()
        parse.locale = Locale(identifier: "en_US_POSIX")
        parse.calendar = Calendar(identifier: .gregorian)
        parse.timeZone = calendar.timeZone
        parse.dateFormat = "yyyy-MM-dd"
        var label = d.date
        if let date = parse.date(from: d.date) {
            let f = DateFormatter()
            f.locale = locale
            f.timeZone = calendar.timeZone
            f.dateFormat = "EEE d MMM"
            label = f.string(from: date)
        }
        switch d.state {
        case "confirmed":
            var s = "\(label): confirmed"
            if let a = d.firstInside, let b = d.lastInside { s += ", \(a) to \(b)" }
            if let n = d.observations { s += ", \(n) \(n == 1 ? "reading" : "readings")" }
            return s
        case "missed":
            return "\(label): not counted, \(missedReason(d.reason))"
        default:
            return "\(label): \(d.state.replacingOccurrences(of: "_", with: " "))"
        }
    }

    /// PR-7: always "working" or the reason it is not.
    static func health(_ state: String?) -> (text: String, needsFix: Bool) {
        switch state {
        case "working": return ("Your check is working.", false)
        case "degraded": return ("Your check needs attention. One setting may need changing.", true)
        case "not_working": return ("Your check is not working. One setting needs changing.", true)
        case "setting_up": return ("Your check is being set up.", false)
        default: return ("We are waiting to hear from your phone.", false)
        }
    }

    static func nextAction(_ n: AddressProgress.NextAction, profile: String, calendar: Calendar = .current) -> String? {
        guard n.kind == "check_in" else {
            return n.kind == "door_capture" ? "When you're at the \(placeWord(profile)), show us your front door." : nil
        }
        if n.availableNow { return "You can check in at the \(placeWord(profile)) now. It takes 10 seconds." }
        guard let opens = n.opensAt else { return "Your next check-in is coming up." }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.timeZone = calendar.timeZone
        f.dateFormat = "EEEE HH:mm"
        var s = "Your next check-in opens \(f.string(from: opens))"
        if let closes = n.closesAt {
            f.dateFormat = "HH:mm"
            s += " and closes at \(f.string(from: closes))"
        }
        return s + "."
    }

    /// "What's collected" titles for each purpose (20.1).
    static func purposeTitle(_ purpose: String) -> String {
        switch purpose {
        case "address.claim": return "Your address"
        case "address.background_location": return "Location in the background"
        case "address.physical_activity": return "Physical activity"
        case "address.door_capture": return "Photos of your door"
        case "address.check_in": return "Check-ins (location and a selfie)"
        case "address.document": return "Proof of address document"
        case "address.agent_visit": return "Agent visit"
        case "address.monitoring": return "Ongoing address checks"
        default: return purpose
        }
    }

    static func purposeState(_ state: String) -> String {
        switch state {
        case "granted": return "On"
        case "withdrawn": return "Stopped"
        default: return "Not asked"
        }
    }

    /// What a claim's link asks (17.2: NT-REFRESH, NT-EVIDENCE-REQUEST,
    /// NT-MOVE-CHECK; 15.5), with the short address and the operator's name
    /// as far as the exchange said. `task` is `refresh`, `check_in`, `move`
    /// or `result`.
    static func claimLine(_ task: String, token: AddressToken) -> String {
        let at = place(area: token.subjectArea, region: token.subjectRegion) ?? "your address"
        switch task {
        case "refresh": return FlowCopyResolver.text(help: "address.refresh.title", "It's been a while. Please confirm you still live at \(at).")
        case "check_in": return FlowCopyResolver.text(help: "address.evidence.check_in", "\(token.operatorName.map { $0 + " needs" } ?? "We need") one more thing to confirm your address: a quick check-in there.")
        case "move": return FlowCopyResolver.text(help: "address.move.title", "Still at \(at)?")
        case "reenter": return FlowCopyResolver.text(help: "address.recapture.title", "\(token.operatorName.map { $0 + " needs" } ?? "We need") you to enter your address again.")
        case "document": return FlowCopyResolver.text(help: "address.document.title", "\(token.operatorName.map { $0 + " needs" } ?? "We need") a recent bill or other proof of address. Your photo of it is sent to be checked.")
        case "visit": return FlowCopyResolver.text(help: "address.visit.prompt", "\(token.operatorName.map { $0 + " would" } ?? "We would") like an agent to visit your address.")
        case "booked": return FlowCopyResolver.text(help: "address.visit.booked", "Your agent visit is booked. The agent will never ask for money, a PIN or a code.")
        case "bill": return FlowCopyResolver.text(help: "address.bill.title", "Your bill shows a different address from where we've seen you. Which is right?")
        case "elsewhere": return FlowCopyResolver.text(help: "address.requested.elsewhere", "\(token.operatorName ?? "The company that asked for this check") needs one more thing, which can't be done in this app yet. Contact them for help.")
        default: return FlowCopyResolver.text(help: "address.dispute.prompt", "If something about your address check is wrong, tell us and we'll look at it again.")
        }
    }

    /// "This is wrong" (15.5): the five explanations, their words, and the
    /// words for each answer.
    static let disputeKeys = ["i_live_there", "bill_is_mine", "i_was_travelling", "address_typed_wrong", "other"]
    static let disputeWords = ["I do live there", "That bill is mine", "I was travelling", "The address was typed wrong", "Something else"]

    /// `{explanation, statement?}` from the picker; the run route adds
    /// `claim_id`. A blank statement is left out, a long one cut to 500.
    /// Nil until an explanation is chosen.
    static func disputeBody(_ values: [String: String]) -> [String: Any]? {
        guard let explanation = values["explanation"], !explanation.isEmpty else { return nil }
        var body: [String: Any] = ["explanation": explanation]
        let statement = (values["statement"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !statement.isEmpty { body["statement"] = String(statement.prefix(500)) }
        return body
    }

    /// After a 201: the next step comes as a message when the reviewer
    /// needs something (`requested_evidence`). A refusal that ends the
    /// matter is said too; anything else can be tried again.
    static func disputeAnswer(_ answer: Any?, error: Error?, operatorName: String?) -> String {
        switch (error as? FlowError)?.serverCode {
        case nil where error == nil:
            let sent = FlowCopyResolver.text(help: "address.dispute.sent", "We're looking at it again.")
            guard let asked = (answer as? [String: Any])?["requested_evidence"] as? [Any], !asked.isEmpty else { return sent }
            return sent + " " + FlowCopyResolver.text(help: "address.dispute.next_step", "We'll send you a message with the next step.")
        case "dispute_open": return FlowCopyResolver.text(help: "address.dispute.already_open", "We're already looking at this.")
        case "dispute_limit_reached":
            return FlowCopyResolver.text(help: "address.dispute.limit", "You've asked us to look again 3 times. Contact \(operatorName ?? "the company that asked for this check") for help.")
        default: return "That did not go through. Check your connection and try again."
        }
    }
}
