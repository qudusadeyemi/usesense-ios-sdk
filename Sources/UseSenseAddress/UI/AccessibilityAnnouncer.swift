//
//  AccessibilityAnnouncer.swift
//  UseSenseAddress
//
//  VoiceOver announcements for the address steps and the address module.
//  UIAccessibility.post belongs to the main thread; a closure that is not
//  isolated to it can be called from anywhere, so every post goes through
//  here and lands on the main queue.
//

#if canImport(UIKit)
import Foundation
@_spi(UseSenseAddress) import UseSenseSDK
import UIKit

enum AccessibilityAnnouncer {
    /// Where a post ends up. The system in the app; a recorder in tests.
    static var sink: (UIAccessibility.Notification, Any?) -> Void = { UIAccessibility.post(notification: $0, argument: $1) }

    /// Posts on the main queue: at once when already there, else next.
    static func post(_ notification: UIAccessibility.Notification, argument: Any?) {
        if Thread.isMainThread {
            sink(notification, argument)
        } else {
            DispatchQueue.main.async { sink(notification, argument) }
        }
    }

    static func announce(_ text: String) { post(.announcement, argument: text) }
}
#endif
