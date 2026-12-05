//
//  AddressReminders.swift
//  UseSenseAddress
//
//  Local notifications the address module schedules itself (SDK-37), so a
//  prompt reaches the customer without the operator's push setup:
//
//    NT-FIRST-EVENING  18:30 on the first day           (device-scheduled)
//    NT-CHECKIN-SLOT   when each upcoming check-in slot opens
//
//  Both respect quiet hours (NT-4: nothing between 21:00 and 07:00) and both
//  open the progress screen. Permission is asked only after our own screen
//  (PR-3), never on its own. The texts are the catalogue defaults (17.2);
//  shop wording swaps "home" for "shop" and "night" for "trading day".
//
//  Times are the device's: the progress view does not carry the Place's time
//  zone, and the customer's phone is, by the nature of the check, at the
//  Place. See the report.
//

import Foundation
@_spi(UseSenseAddress) import UseSenseSDK
#if canImport(UserNotifications)
import UserNotifications
#endif

struct PlannedReminder: Equatable {
    /// NT-FIRST-EVENING, NT-CHECKIN-SLOT.
    let template: String
    let fireAt: Date
    let title: String
    let body: String
    let link: URL
    /// Tells apart reminders of one template in one window (a check-in
    /// slot's start); nil for a template sent once.
    var key: String? = nil

    /// One identifier per template, key and window, so planning again
    /// replaces and the slots' reminders live side by side.
    func identifier(windowId: String) -> String {
        "\(AddressReminderPlanner.identifierPrefix)\(template)\(key.map { ".\($0)" } ?? "").\(windowId)"
    }
}

enum AddressReminderPlanner {
    static let identifierPrefix = "ai.usesense.address."
    /// Where a local notification carries its deep link.
    static let userInfoLinkKey = "usesense_address_link"
    static let quietStartHour = 21
    static let quietEndHour = 7
    static let firstEveningHour = 18
    static let firstEveningMinute = 30
    /// Check-in slot reminders per window (the server sends at most 14).
    static let maxSlotReminders = 14

    /// The deep link a notification of ours carries, or nil for anyone else's.
    static func link(fromUserInfo info: [AnyHashable: Any]) -> URL? {
        guard let link = info[userInfoLinkKey] as? String, let url = URL(string: link), AddressPrompt.parseLocal(url) != nil else { return nil }
        return url
    }

    /// The calendar quiet hours and reminder times are read in: the Place's
    /// zone when a prompt has said it (contract "Local prompts"), else the
    /// phone's.
    static func calendar(placeTimeZone: String?, base: Calendar = .current) -> Calendar {
        var c = base
        if let id = placeTimeZone, let zone = TimeZone(identifier: id) { c.timeZone = zone }
        return c
    }

    static func isQuiet(_ date: Date, calendar: Calendar) -> Bool {
        let hour = calendar.component(.hour, from: date)
        return hour >= quietStartHour || hour < quietEndHour
    }

    /// NT-4: a time inside quiet hours moves to 07:00 that morning (or the
    /// next morning, after 21:00).
    static func outsideQuietHours(_ date: Date, calendar: Calendar) -> Date {
        guard isQuiet(date, calendar: calendar) else { return date }
        var day = calendar.startOfDay(for: date)
        if calendar.component(.hour, from: date) >= quietStartHour {
            day = calendar.date(byAdding: .day, value: 1, to: day) ?? day
        }
        return calendar.date(bySettingHour: quietEndHour, minute: 0, second: 0, of: day) ?? date
    }

    static func firstEveningBody(profile: String) -> String {
        profile == "shop"
            ? "Today is trading day 1. Keep your phone on and with you at your shop."
            : "Tonight is night 1. Keep your phone on and with you at home."
    }

    static func checkInSlotBody(profile: String) -> String {
        profile == "shop"
            ? "You can check in at your shop now. It takes 10 seconds."
            : "You can check in at home now. It takes 10 seconds."
    }

    static let title = "Address check"

    /// What to schedule for this window now. Nothing for a window that has
    /// ended; nothing in the past; nothing in quiet hours.
    ///
    /// Nothing either at or after `tokenExpiresAt`: a reminder must not
    /// outlive the token it would open the screen with.
    static func plan(progress: AddressProgress, firstSeenAt: Date, now: Date, tokenExpiresAt: Date? = nil, calendar: Calendar = .current) -> [PlannedReminder] {
        guard !progress.isEnded else { return [] }
        if let tokenExpiresAt, tokenExpiresAt <= now { return [] }
        var out: [PlannedReminder] = []

        // NT-FIRST-EVENING: 18:30 on the first day, while nothing is counted yet.
        if progress.unitsConfirmed == 0,
           let evening = calendar.date(bySettingHour: firstEveningHour, minute: firstEveningMinute, second: 0, of: firstSeenAt),
           evening > now {
            out.append(PlannedReminder(
                template: "NT-FIRST-EVENING",
                fireAt: evening,
                title: title,
                body: firstEveningBody(profile: progress.profile),
                link: AddressPrompt.link(notificationId: "local-first-evening", action: "open_progress", windowId: progress.windowId)
            ))
        }

        // NT-CHECKIN-SLOT: when each upcoming slot opens, if it is still
        // open by the time quiet hours allow a message. One per slot, so the
        // reminders go on without the screen being opened again.
        if progress.nextAction.kind == "check_in" {
            var times = Set<Date>()
            for slot in progress.nextAction.slots.sorted(by: { $0.opensAt < $1.opensAt }) {
                let at = outsideQuietHours(slot.opensAt, calendar: calendar)
                guard at > now, slot.closesAt.map({ at < $0 }) ?? true,
                      tokenExpiresAt.map({ at < $0 }) ?? true, times.insert(at).inserted else { continue }
                out.append(PlannedReminder(
                    template: "NT-CHECKIN-SLOT",
                    fireAt: at,
                    title: title,
                    body: checkInSlotBody(profile: progress.profile),
                    link: AddressPrompt.link(notificationId: "local-check-in-slot", action: "check_in", windowId: progress.windowId),
                    key: slotKey(slot.opensAt)
                ))
                if times.count == maxSlotReminders { break }
            }
        }
        if let tokenExpiresAt { out.removeAll { $0.fireAt >= tokenExpiresAt } }
        return out
    }

    /// A slot's start in UTC, as in an identifier: `20261204T0400Z`.
    static func slotKey(_ opensAt: Date) -> String {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? utc.timeZone
        let c = utc.dateComponents([.year, .month, .day, .hour, .minute], from: opensAt)
        return String(format: "%04d%02d%02dT%02d%02dZ", c.year ?? 0, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
    }
}

#if canImport(UserNotifications)
/// The part of UNUserNotificationCenter the module uses, so scheduling can be
/// tested without a device.
protocol AddressNotificationCenter: AnyObject {
    func authorization() async -> UNAuthorizationStatus
    func requestAuthorization() async -> Bool
    func pendingIdentifiers() async -> [String]
    func add(_ request: UNNotificationRequest) async throws
    func removePending(_ identifiers: [String])
}

final class SystemAddressNotificationCenter: AddressNotificationCenter {
    private var center: UNUserNotificationCenter { .current() }

    func authorization() async -> UNAuthorizationStatus {
        await center.notificationSettings().authorizationStatus
    }

    func requestAuthorization() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
    }

    func pendingIdentifiers() async -> [String] {
        await center.pendingNotificationRequests().map(\.identifier)
    }

    func add(_ request: UNNotificationRequest) async throws {
        try await center.add(request)
    }

    func removePending(_ identifiers: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }
}

/// Puts a plan on the system schedule.
final class AddressReminderScheduler {
    private let center: AddressNotificationCenter
    private let calendar: Calendar

    init(center: AddressNotificationCenter, calendar: Calendar = .current) {
        self.center = center
        self.calendar = calendar
    }

    static func canDeliver(_ status: UNAuthorizationStatus) -> Bool {
        switch status {
        case .authorized, .provisional: return true
        default:
            if #available(iOS 14.0, *), status == .ephemeral { return true }
            return false
        }
    }

    /// iOS keeps at most 64 pending notifications per app (the host's
    /// included) and drops the rest silently.
    static let pendingLimit = 64

    /// Replaces this window's pending reminders, and only this window's,
    /// with `plan`, earliest first while the app's 64 pending allow. Does
    /// nothing at all (and asks nothing) without permission.
    @discardableResult
    func apply(_ plan: [PlannedReminder], windowId: String) async -> Int {
        guard Self.canDeliver(await center.authorization()) else { return 0 }
        await cancel(windowId: windowId)
        let room = max(0, Self.pendingLimit - (await center.pendingIdentifiers().count))
        var added = 0
        for reminder in plan.sorted(by: { $0.fireAt < $1.fireAt }).prefix(room) {
            let content = UNMutableNotificationContent()
            content.title = reminder.title
            content.body = reminder.body
            content.sound = .default
            content.userInfo = [AddressReminderPlanner.userInfoLinkKey: reminder.link.absoluteString]
            // In the calendar's zone (the Place's), not the phone's.
            var parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: reminder.fireAt)
            parts.timeZone = calendar.timeZone
            let trigger = UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)
            let request = UNNotificationRequest(identifier: reminder.identifier(windowId: windowId), content: content, trigger: trigger)
            if (try? await center.add(request)) != nil { added += 1 }
        }
        return added
    }

    /// One window's reminders, and only those: its token was refused,
    /// expired or removed.
    func cancel(windowId: String) async {
        let suffix = ".\(windowId)"
        let theirs = await center.pendingIdentifiers().filter { $0.hasPrefix(AddressReminderPlanner.identifierPrefix) && $0.hasSuffix(suffix) }
        if !theirs.isEmpty { center.removePending(theirs) }
    }

    /// SDK-30: stopping cancels the module's notifications (every
    /// window's), and only those. Planning one window never calls this.
    func cancelAll() async {
        let ours = await center.pendingIdentifiers().filter { $0.hasPrefix(AddressReminderPlanner.identifierPrefix) }
        if !ours.isEmpty { center.removePending(ours) }
    }
}
#endif
