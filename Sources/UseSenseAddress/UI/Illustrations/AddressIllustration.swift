//
//  AddressIllustration.swift
//  UseSenseAddress
//
//  The line drawings above the titles of the address pages, drawn by the
//  core renderer (UseSenseIllustrationView) with the address set. Tones
//  come from the resolved appearance, as on the core pages.
//

#if canImport(UIKit) && canImport(SwiftUI)
import SwiftUI
@_spi(UseSenseAddress) import UseSenseSDK

/// The illustrations in AddressIllustrationData, by name.
enum AddressArt: String, CaseIterable {
    case address
    case mapSearch = "map_search"
    case location
    case locationAlways = "location_always"
    case precise
    case motion
    case reminders
    case overnight
    case usualTimes = "usual_times"
    case settingUp = "setting_up"
    case allSet = "all_set"
    case checkInInstead = "check_in_instead"
    case checkIn = "check_in"
    case door
    case bill
    case visit
    case progress
    case ended
    case error

    /// The address set, parsed once per illustration.
    static let set = UseSenseIllustrationSet(AddressIllustrationData.all)
}

/// One address illustration, scaled to fit its frame at 4:3.
struct AddressIllustration: View {
    let name: AddressArt

    var body: some View {
        UseSenseIllustrationView(set: AddressArt.set, name: name.rawValue)
    }
}

/// The art above an address page's title, sized by the page's room (the
/// core rule: at most 150 pt, a quarter of the room, none when short or at
/// accessibility text sizes).
struct AddressIllustrationHeader: View {
    let name: AddressArt?
    /// The height of the page's scrolling area.
    let available: CGFloat
    var cap: CGFloat = UseSenseIllustrationLayout.maxHeight

    var body: some View {
        UseSenseIllustrationHeader(set: AddressArt.set, name: name?.rawValue, available: available, cap: cap)
    }
}
#endif
