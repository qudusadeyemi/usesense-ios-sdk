#if canImport(UIKit) && canImport(SwiftUI)
import SwiftUI
import UIKit

/// The FlowAppearance tokens for UIKit screens (the AR door scan): the
/// brand fonts at Dynamic Type sizes, the theme colours and radii. The
/// same values the SwiftUI screens read through USColors and the font ramp.
@_spi(UseSenseAddress) public enum USUIKitTheme {
    /// Display (heading) font: the appearance's display family, else Outfit.
    public static func displayFont(_ size: CGFloat, textStyle: UIFont.TextStyle = .title2) -> UIFont {
        UseSenseFonts.registerIfNeeded()
        let base = FlowAppearanceResolver.displayFamily.flatMap { UIFont(name: $0, size: size) }
            ?? UIFont(name: "Outfit-Bold", size: size)
            ?? .systemFont(ofSize: size, weight: .bold)
        return UIFontMetrics(forTextStyle: textStyle).scaledFont(for: base)
    }

    /// Body font: the appearance's body family, else DM Sans.
    public static func bodyFont(_ size: CGFloat, semibold: Bool = false, textStyle: UIFont.TextStyle = .body) -> UIFont {
        UseSenseFonts.registerIfNeeded()
        let base = FlowAppearanceResolver.bodyFamily.flatMap { UIFont(name: $0, size: size) }
            ?? UIFont(name: semibold ? "DMSans-SemiBold" : "DMSans-Regular", size: size)
            ?? .systemFont(ofSize: size, weight: semibold ? .semibold : .regular)
        return UIFontMetrics(forTextStyle: textStyle).scaledFont(for: base)
    }

    public static var primary: UIColor { UIColor(USColors.primary) }
    public static var primaryForeground: UIColor { UIColor(USColors.primaryForeground) }
    public static var foreground: UIColor { UIColor(USColors.foreground) }
    public static var mutedForeground: UIColor { UIColor(USColors.mutedForeground) }
    public static var card: UIColor { UIColor(USColors.card) }
    public static var border: UIColor { UIColor(USColors.border) }

    public static var cardRadius: CGFloat { FlowAppearanceResolver.cardRadius }
    public static var buttonRadius: CGFloat { FlowAppearanceResolver.buttonRadius }
}
#endif
