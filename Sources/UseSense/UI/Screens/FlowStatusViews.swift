#if canImport(UIKit) && canImport(SwiftUI)
import SwiftUI

// MARK: - FlowLoadingView
//
// Branded loading screen (link resolution / busy), matching the hosted page's
// centered spinner + title.

public struct FlowLoadingView: View {
    private let title: String
    private let branding: USBrandingHeader?

    public init(title: String = "Loading", branding: USBrandingHeader? = nil) {
        self.title = title
        self.branding = branding
    }

    public var body: some View {
        USScreenScaffold(branding: branding) {
            VStack(spacing: 18) {
                Spacer()
                UseSenseIllustrationSlot(name: .gettingReady)
                loader
                Text(title)
                    .font(.usDisplay(20, .bold))
                    .foregroundColor(USColors.foreground)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        }
    }

    /// A custom `loader.imageUrl` asset when the appearance sets one, else the
    /// built-in brand spinner. Presentation-only white-label override (Phase 5).
    @ViewBuilder private var loader: some View {
        if let url = FlowAppearanceResolver.loaderImageURL {
            AsyncImage(url: url) { image in
                image.resizable().scaledToFit()
            } placeholder: {
                USBrandSpinner()
            }
            .frame(width: 64, height: 64)
        } else {
            // appearance.loader.style: spinner, dots or bar.
            USLoaderIndicator()
        }
    }
}

// MARK: - FlowErrorView
//
// Friendly terminal/error screen — never a raw stack or code.

public struct FlowErrorView: View {
    private let title: String
    private let message: String
    private let retryTitle: String?
    private let onRetry: (() -> Void)?
    private let branding: USBrandingHeader?
    private let code: String?
    private let secondaryTitle: String?
    private let onSecondary: (() -> Void)?

    public init(
        title: String = "Unavailable",
        message: String,
        retryTitle: String? = nil,
        onRetry: (() -> Void)? = nil,
        branding: USBrandingHeader? = nil,
        code: String? = nil,
        secondaryTitle: String? = nil,
        onSecondary: (() -> Void)? = nil
    ) {
        self.title = title
        self.message = message
        self.retryTitle = retryTitle
        self.onRetry = onRetry
        self.branding = branding
        self.code = code
        self.secondaryTitle = secondaryTitle
        self.onSecondary = onSecondary
    }

    public var body: some View {
        USScreenScaffold(branding: branding) {
            VStack(spacing: 16) {
                Spacer()
                if UseSenseIllustrationLayout.showsArt {
                    UseSenseIllustrationSlot(name: art)
                } else {
                    ZStack {
                        Circle().fill(USColors.warning.opacity(0.12)).frame(width: 88, height: 88)
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 34, weight: .regular))
                            .foregroundColor(USColors.warning)
                    }
                }
                Text(title)
                    .font(.usDisplay(22, .bold))
                    .foregroundColor(USColors.foreground)
                    .multilineTextAlignment(.center)
                Text(message)
                    .font(USType.body)
                    .foregroundColor(USColors.mutedForeground)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                if let code {
                    // A stable reference for support and the host app.
                    Text("Error code: \(code)")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(USColors.mutedForeground)
                        .accessibilityIdentifier("usesense.flow.error.code")
                }
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } footer: {
            VStack(spacing: 12) {
                if let retryTitle, let onRetry {
                    USButton(retryTitle, variant: .primary, size: .large, action: onRetry)
                }
                if let secondaryTitle, let onSecondary {
                    USButton(secondaryTitle, variant: .secondary, size: .large, action: onSecondary)
                }
            }
        }
    }
}

extension FlowErrorView {
    /// "Try again" art when the page offers one, else "not verified".
    var art: UseSenseArt { onRetry == nil ? .notVerified : .tryAgain }
}

// MARK: - USBrandSpinner

/// Brand-blue indeterminate ring used on loading / processing surfaces.
public struct USBrandSpinner: View {
    private let size: CGFloat
    @State private var spinning = false

    public init(size: CGFloat = 48) { self.size = size }

    public var body: some View {
        ZStack {
            Circle()
                .stroke(USColors.border, lineWidth: 4)
                .frame(width: size, height: size)
            Circle()
                .trim(from: 0, to: 0.3)
                .stroke(USColors.primary, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .frame(width: size, height: size)
                .rotationEffect(.degrees(spinning ? 360 : 0))
                .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: spinning)
        }
        .onAppear { spinning = true }
    }
}

#if DEBUG
#Preview("Loading — Light") { FlowLoadingView() }
#Preview("Loading — Dark") { FlowLoadingView().preferredColorScheme(.dark) }
#Preview("Error — Light") { FlowErrorView(message: "This link is invalid or has expired.", retryTitle: "Try again", onRetry: {}) }
#Preview("Error — Dark") { FlowErrorView(message: "This link is invalid or has expired.", retryTitle: "Try again", onRetry: {}).preferredColorScheme(.dark) }
#endif
#endif
