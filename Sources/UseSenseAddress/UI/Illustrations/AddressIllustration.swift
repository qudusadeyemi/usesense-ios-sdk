//
//  AddressIllustration.swift
//  UseSenseAddress
//
//  The line drawings above the titles of the address pages. Decorative:
//  hidden from VoiceOver. Every colour comes from the resolved appearance
//  (USColors, the same source the address pages use), so a customer's brand
//  colour and light or dark mode tint the art (BRAND-v1).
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
}

/// The colour of each tone, from the resolved appearance.
struct AddressIllustrationPalette {
    var accent: Color
    var soft: Color
    var paper: Color
    var ink: Color
    var muted: Color

    /// The accent's opacity behind the art.
    static func softOpacity(dark: Bool) -> Double { dark ? 0.20 : 0.14 }

    /// Dark when the appearance forces it, or when it follows the system and
    /// the system is dark (the same rule as the resolver's colours).
    static func isDark(mode: AppearanceMode?, scheme: ColorScheme) -> Bool {
        switch mode ?? .auto {
        case .light: return false
        case .dark: return true
        case .auto: return scheme == .dark
        }
    }

    static func resolved(dark: Bool) -> AddressIllustrationPalette {
        AddressIllustrationPalette(
            accent: USColors.primary,
            soft: USColors.primary.opacity(softOpacity(dark: dark)),
            paper: USColors.background,
            ink: USColors.foreground,
            muted: USColors.mutedForeground
        )
    }

    func color(_ tone: AddressIllustrationTone) -> Color {
        switch tone {
        case .accent: return accent
        case .soft: return soft
        case .paper: return paper
        case .ink: return ink
        case .muted: return muted
        }
    }
}

/// One illustration, scaled to fit its frame at 4:3.
struct AddressIllustration: View {
    let name: AddressArt
    @SwiftUI.Environment(\.colorScheme) private var scheme

    var body: some View {
        let palette = AddressIllustrationPalette.resolved(
            dark: AddressIllustrationPalette.isDark(mode: FlowAppearanceResolver.current?.mode, scheme: scheme))
        let layers = AddressIllustrationPath.layers(name.rawValue)
        Canvas { context, size in
            let scale = min(size.width / AddressIllustrationData.width, size.height / AddressIllustrationData.height)
            let dx = (size.width - AddressIllustrationData.width * scale) / 2
            let dy = (size.height - AddressIllustrationData.height * scale) / 2
            let transform = CGAffineTransform(translationX: dx, y: dy).scaledBy(x: scale, y: scale)
            for layer in layers {
                let path = Path(layer.path).applying(transform)
                if let fill = layer.fill {
                    context.fill(path, with: .color(palette.color(fill)))
                }
                if let stroke = layer.stroke, layer.width > 0 {
                    context.stroke(path, with: .color(palette.color(stroke)),
                                   style: StrokeStyle(lineWidth: layer.width * scale, lineCap: .round, lineJoin: .round))
                }
            }
        }
        .aspectRatio(AddressIllustrationData.width / AddressIllustrationData.height, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

/// How tall the art may be on a page: at most 150 pt, a quarter of the
/// room the page has, smaller with large text, and none at all when the
/// room is short (landscape, the keyboard up) or the text is at an
/// accessibility size, so it never crowds the words or the buttons.
enum AddressIllustrationLayout {
    static let maxHeight: CGFloat = 150
    static let largeTextMaxHeight: CGFloat = 110
    static let minHeight: CGFloat = 72

    static func height(available: CGFloat, dynamicType: DynamicTypeSize, cap: CGFloat = maxHeight) -> CGFloat? {
        if dynamicType.isAccessibilitySize { return nil }
        let limit = dynamicType >= .xxLarge ? min(cap, largeTextMaxHeight) : cap
        let height = min(limit, (available * 0.25).rounded(.down))
        return height >= minHeight ? height : nil
    }
}

/// The art above a page's title, sized by `AddressIllustrationLayout`.
struct AddressIllustrationHeader: View {
    let name: AddressArt?
    /// The height of the page's scrolling area.
    let available: CGFloat
    var cap: CGFloat = AddressIllustrationLayout.maxHeight
    @SwiftUI.Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        if let name, let height = AddressIllustrationLayout.height(available: available, dynamicType: dynamicType, cap: cap) {
            AddressIllustration(name: name)
                .frame(height: height)
                .frame(maxWidth: .infinity)
        }
    }
}
#endif
