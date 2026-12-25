#if canImport(UIKit) && canImport(SwiftUI)
import SwiftUI
import UIKit

// MARK: - Upload components (UPLOAD-v1 section 3)
//
// Three patterns over one `UploadItem`:
//  - UploadThumbnailTray: photos taken in a row (door photos, scan keyframes)
//  - UploadInlineCard: one photo or file in a step (frontage, ID document,
//    proof of address)
//  - the face scan's capture sheet (GuidedUploadView), byte-driven
// Colours, radius, fonts, loader style and words come from FlowAppearance /
// FlowCopy through the resolvers. No motion under reduced motion.

// MARK: Loader (appearance.loader.style)

/// The loader preset the appearance asks for: spinner, dots or bar. Every
/// SDK loader draws this, so `loader.style` is honoured everywhere.
@_spi(UseSenseAddress) public struct USLoaderIndicator: View {
    private let size: CGFloat
    private let style: AppearanceLoader.Style?
    // UIKit, not a SwiftUI environment read (SDK-1 size guard).
    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }
    @State private var phase = false

    public init(size: CGFloat = 48, style: AppearanceLoader.Style? = nil) {
        self.size = size
        self.style = style
    }

    public var body: some View {
        switch style ?? FlowAppearanceResolver.loaderStyle {
        case .spinner:
            if reduceMotion {
                Circle().stroke(USColors.primary, lineWidth: max(2, size / 12)).frame(width: size, height: size)
            } else {
                USBrandSpinner(size: size)
            }
        case .dots:
            HStack(spacing: size / 6) {
                ForEach(0..<3, id: \.self) { i in
                    Circle()
                        .fill(USColors.primary)
                        .frame(width: size / 4, height: size / 4)
                        .opacity(reduceMotion ? 1 : (phase ? (i == 1 ? 1 : 0.35) : (i == 1 ? 0.35 : 1)))
                }
            }
            .frame(height: size)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.6).repeatForever(autoreverses: true), value: phase)
            .onAppear { phase = true }
        case .bar:
            UploadIndeterminateBar(height: max(4, size / 10))
                .frame(width: size * 2.5)
        }
    }
}

/// An indeterminate bar: a segment sweeping the track (still under reduced
/// motion).
struct UploadIndeterminateBar: View {
    var height: CGFloat = 6
    // UIKit, not a SwiftUI environment read (SDK-1 size guard).
    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }
    @State private var sweep = false

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(USColors.border)
                Capsule().fill(USColors.primary)
                    .frame(width: geo.size.width * 0.35)
                    .offset(x: reduceMotion ? geo.size.width * 0.325 : (sweep ? geo.size.width * 0.65 : 0))
            }
        }
        .frame(height: height)
        .clipShape(Capsule())
        .animation(reduceMotion ? nil : .easeInOut(duration: 1.1).repeatForever(autoreverses: true), value: sweep)
        .onAppear { sweep = true }
        .accessibilityHidden(true)
    }
}

/// The byte bar: determinate while sending, indeterminate while preparing
/// or checking.
@_spi(UseSenseAddress) public struct UploadProgressBar: View {
    let state: UploadState
    var height: CGFloat = 6

    public init(state: UploadState, height: CGFloat = 6) {
        self.state = state
        self.height = height
    }

    public var body: some View {
        Group {
            switch state {
            case .preparing, .checking, .queued, .retrying:
                UploadIndeterminateBar(height: height)
            case .paused:
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(USColors.border)
                        Capsule().fill(USColors.warning).frame(width: geo.size.width * 0.06)
                    }
                }
                .frame(height: height)
            default:
                let f = state.fraction ?? 0
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(USColors.border)
                        Capsule().fill(fill).frame(width: max(height, geo.size.width * CGFloat(f)))
                    }
                }
                .frame(height: height)
                .animation(.linear(duration: 0.2), value: f)
            }
        }
        .accessibilityElement()
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityValue("\(state.percent) percent")
    }

    private var fill: Color {
        switch state {
        case .done: return USColors.success
        case .failed, .needsRetake: return USColors.destructive
        default: return USColors.primary
        }
    }
}

// MARK: Inline card

/// One photo or file in a step: preview, name, size, bar, "{sent} of
/// {total}" for files over 1 MB, the three stages, and the controls the
/// state calls for (Cancel while sending, Try again, Retake, Keep waiting).
@_spi(UseSenseAddress) public struct UploadInlineCard: View {
    @ObservedObject var item: UploadItem
    /// Show the Cancel control while sending.
    var showsCancel: Bool

    public init(item: UploadItem, showsCancel: Bool = true) {
        self.item = item
        self.showsCancel = showsCancel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                preview
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.usBody(15, .semibold))
                        .foregroundColor(USColors.foreground)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if item.totalBytes > 0 {
                        Text(sizeLine)
                            .font(.usMono(12))
                            .foregroundColor(USColors.mutedForeground)
                    }
                }
                Spacer(minLength: 0)
                stateBadge
            }
            UploadProgressBar(state: item.state)
                .accessibilityLabel(UploadCopyText.sending(item.noun))
            stages
            notice
            controls
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: FlowAppearanceResolver.cardRadius, style: .continuous)
                .fill(USColors.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: FlowAppearanceResolver.cardRadius, style: .continuous)
                .stroke(borderColor, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("usesense.upload.card")
    }

    private var title: String {
        if let name = item.fileName, !name.isEmpty { return name }
        return item.noun.prefix(1).uppercased() + item.noun.dropFirst()
    }

    private var sizeLine: String {
        if case .sending(let sent, let total) = item.state, total > 1_000_000 {
            return UploadCopyText.sendingSize(sent: sent, total: total)
        }
        return UploadCopyText.formatBytes(item.totalBytes)
    }

    private var borderColor: Color {
        switch item.state {
        case .needsRetake, .failed: return USColors.destructive.opacity(0.6)
        case .paused: return USColors.warning.opacity(0.6)
        default: return USColors.border
        }
    }

    @ViewBuilder private var preview: some View {
        if item.isPDF || item.thumbnail == nil {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(USColors.secondary)
                VStack(spacing: 2) {
                    Image(systemName: "doc.text").font(.system(size: 20, weight: .regular))
                    if item.isPDF { Text("PDF").font(.usMono(10, medium: true)) }
                }
                .foregroundColor(USColors.mutedForeground)
            }
            .frame(width: 52, height: 52)
            .accessibilityHidden(true)
        } else if let thumb = item.thumbnail {
            Image(uiImage: thumb)
                .resizable()
                .scaledToFill()
                .frame(width: 52, height: 52)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private var stateBadge: some View {
        switch item.state {
        case .done:
            Image(systemName: "checkmark.circle.fill").foregroundColor(USColors.success).font(.system(size: 22))
                .accessibilityLabel(UploadCopyText.added(kind: item.kind, index: item.index))
        case .needsRetake, .failed:
            Image(systemName: "exclamationmark.circle.fill").foregroundColor(USColors.destructive).font(.system(size: 22))
                .accessibilityHidden(true)
        case .sending:
            Text("\(item.state.percent)%").font(.usMono(13, medium: true)).foregroundColor(USColors.foreground)
                .accessibilityHidden(true)
        default:
            EmptyView()
        }
    }

    /// ready / sending N% / checking.
    private var stages: some View {
        VStack(alignment: .leading, spacing: 6) {
            stageRow(text: UploadCopyText.preparing, status: stageStatus(0))
            stageRow(text: sendingText, status: stageStatus(1))
            stageRow(text: UploadCopyText.checking(item.kind), status: stageStatus(2),
                     hint: stageStatus(2) == .active ? UploadCopyText.checkingHint(item.kind, isPDF: item.isPDF) : nil)
        }
    }

    private var sendingText: String {
        if case .sending = item.state { return UploadCopyText.sending(item.noun) + " \(item.state.percent)%" }
        return UploadCopyText.sending(item.noun)
    }

    enum StageStatus { case pending, active, done }

    private func stageStatus(_ index: Int) -> StageStatus {
        let current: Int
        switch item.state {
        case .queued, .preparing: current = 0
        case .sending, .retrying, .paused: current = 1
        case .checking: current = 2
        case .done: current = 3
        case .needsRetake, .failed: current = 3
        }
        if index < current { return .done }
        if index == current { return .active }
        return .pending
    }

    private func stageRow(text: String, status: StageStatus, hint: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Group {
                switch status {
                case .done: Image(systemName: "checkmark").foregroundColor(USColors.success)
                case .active: Image(systemName: "circle.fill").font(.system(size: 7)).foregroundColor(USColors.primary)
                case .pending: Image(systemName: "circle").font(.system(size: 7)).foregroundColor(USColors.mutedForeground)
                }
            }
            .frame(width: 14)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(text)
                    .font(.usBody(13.5, status == .active ? .semibold : .regular))
                    .foregroundColor(status == .pending ? USColors.mutedForeground : USColors.foreground)
                if let hint {
                    Text(hint).font(.usBody(12.5)).foregroundColor(USColors.mutedForeground)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var notice: some View {
        switch item.state {
        case .paused:
            noticeText(UploadCopyText.offline, color: USColors.warningText)
        case .needsRetake(_, let message):
            noticeText(message, color: USColors.criticalText)
        case .failed(let message, _):
            noticeText(message, color: USColors.criticalText)
        default:
            if item.slowHint == .slow {
                noticeText(UploadCopyText.slow, color: USColors.mutedForeground)
            } else if item.slowHint == .verySlow {
                noticeText(UploadCopyText.verySlow, color: USColors.mutedForeground)
            }
        }
    }

    private func noticeText(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.usBody(13.5))
            .foregroundColor(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var controls: some View {
        switch item.state {
        case .needsRetake:
            if let retake = item.onRetake {
                USButton(UploadCopyText.retake(item.index), icon: "camera", variant: .primary, size: .default, action: retake)
            }
        case .failed(_, let retryable):
            if retryable, let retry = item.onRetry {
                USButton(UploadCopyText.retry, variant: .primary, size: .default, action: retry)
            } else if let retake = item.onRetake {
                USButton(UploadCopyText.retake(item.index), icon: "camera", variant: .primary, size: .default, action: retake)
            }
        default:
            if item.slowHint == .verySlow {
                HStack(spacing: 10) {
                    USButton(UploadCopyText.keepWaiting, variant: .secondary, size: .default) { item.keepWaiting() }
                    // Checking: the body is out; never Try again (Keep waiting only).
                    if item.offersTryAgainNow {
                        USButton(UploadCopyText.retry, variant: .primary, size: .default) { item.retryNow() }
                    }
                }
            } else if showsCancel, item.state.isInFlight, let cancel = item.onCancel {
                USButton(UploadCopyText.cancel, variant: .ghost, size: .default, action: cancel)
            }
        }
    }
}

// MARK: Thumbnail tray

/// Photos taken in a row. Each thumbnail draws its own state; the person
/// keeps shooting while others send. A summary line sits under the tray.
@_spi(UseSenseAddress) public struct UploadThumbnailTray: View {
    @ObservedObject var group: UploadGroup
    /// Words under a thumbnail (e.g. what the vision check saw), by item id.
    var captions: [String: String]
    var onRemove: ((UploadItem) -> Void)?

    public init(group: UploadGroup, captions: [String: String] = [:], onRemove: ((UploadItem) -> Void)? = nil) {
        self.group = group
        self.captions = captions
        self.onRemove = onRemove
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(group.items) { item in
                UploadTrayRow(item: item, caption: captions[item.id], onRemove: onRemove)
            }
            if !group.items.isEmpty {
                Text(group.summary)
                    .font(.usBody(13))
                    .foregroundColor(USColors.mutedForeground)
                    .accessibilityAddTraits(.updatesFrequently)
                    .accessibilityIdentifier("usesense.upload.summary")
            }
        }
    }
}

struct UploadTrayRow: View {
    @ObservedObject var item: UploadItem
    let caption: String?
    let onRemove: ((UploadItem) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                UploadThumbnail(item: item)
                VStack(alignment: .leading, spacing: 3) {
                    Text(label)
                        .font(.usBody(15))
                        .foregroundColor(USColors.foreground)
                    if let line = statusLine {
                        Text(line.text)
                            .font(.usBody(13))
                            .foregroundColor(line.color)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                if let onRemove, item.state == .done || isStopped {
                    Button("Remove") { onRemove(item) }
                        .font(.usBody(14))
                        .foregroundColor(USColors.primary)
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityLabel("Remove photo \(item.index ?? 1)")
                }
            }
            switch item.state {
            case .needsRetake:
                if let retake = item.onRetake {
                    USButton(UploadCopyText.retake(item.index), icon: "camera", variant: .secondary, size: .default, action: retake)
                }
            case .failed(_, let retryable):
                if retryable, let retry = item.onRetry {
                    USButton(UploadCopyText.retry, variant: .secondary, size: .default, action: retry)
                } else if let retake = item.onRetake {
                    USButton(UploadCopyText.retake(item.index), icon: "camera", variant: .secondary, size: .default, action: retake)
                }
            default:
                if item.slowHint == .verySlow {
                    HStack(spacing: 10) {
                        USButton(UploadCopyText.keepWaiting, variant: .secondary, size: .small) { item.keepWaiting() }
                        if item.offersTryAgainNow {
                            USButton(UploadCopyText.retry, variant: .secondary, size: .small) { item.retryNow() }
                        }
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var isStopped: Bool {
        switch item.state { case .needsRetake, .failed: return true; default: return false }
    }

    private var label: String {
        let base = "Photo \(item.index ?? 1)"
        if let caption, item.state == .done { return base + ". " + caption }
        return base
    }

    private var statusLine: (text: String, color: Color)? {
        switch item.state {
        case .queued: return (UploadCopyText.waiting, USColors.mutedForeground)
        case .preparing: return (UploadCopyText.preparing, USColors.mutedForeground)
        case .sending: return (UploadCopyText.sending(item.noun) + " \(item.state.percent)%", USColors.mutedForeground)
        case .retrying: return (UploadCopyText.sending(item.noun), USColors.mutedForeground)
        case .checking: return (UploadCopyText.checking(item.kind), USColors.mutedForeground)
        case .paused: return (UploadCopyText.offline, USColors.warningText)
        case .done: return nil
        case .needsRetake(_, let message): return (message, USColors.criticalText)
        case .failed(let message, _): return (message, USColors.criticalText)
        }
    }
}

/// A thumbnail that draws its item's state: progress ring (sending), slow
/// spin (preparing, checking), amber ring (paused), green tick (done), red
/// mark (needs a retake, or failed).
@_spi(UseSenseAddress) public struct UploadThumbnail: View {
    @ObservedObject var item: UploadItem
    var size: CGFloat = 72
    // UIKit, not a SwiftUI environment read (SDK-1 size guard).
    private var reduceMotion: Bool { UIAccessibility.isReduceMotionEnabled }
    @State private var spin = false

    public init(item: UploadItem, size: CGFloat = 72) {
        self.item = item
        self.size = size
    }

    public var body: some View {
        ZStack {
            Group {
                if let thumb = item.thumbnail {
                    Image(uiImage: thumb).resizable().scaledToFill()
                } else {
                    USColors.secondary
                }
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .opacity(item.state == .done ? 1 : 0.75)
            ring
            badge
        }
        .frame(width: size, height: size)
        .accessibilityElement()
        .accessibilityLabel("Photo \(item.index ?? 1)")
        .accessibilityValue(accessibilityValue)
    }

    @ViewBuilder private var ring: some View {
        let r = RoundedRectangle(cornerRadius: 10, style: .continuous)
        switch item.state {
        case .sending:
            r.trim(from: 0, to: CGFloat(item.state.fraction ?? 0))
                .stroke(USColors.primary, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .animation(.linear(duration: 0.2), value: item.state.fraction)
        case .preparing, .checking, .queued, .retrying:
            r.trim(from: 0, to: 0.25)
                .stroke(USColors.primary, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .rotationEffect(.degrees(reduceMotion ? 0 : (spin ? 360 : 0)))
                .animation(reduceMotion ? nil : .linear(duration: 2).repeatForever(autoreverses: false), value: spin)
                .onAppear { spin = true }
        case .paused:
            r.stroke(USColors.warning, lineWidth: 3)
        case .done:
            r.stroke(USColors.success, lineWidth: 2)
        case .needsRetake, .failed:
            r.stroke(USColors.destructive, lineWidth: 3)
        }
    }

    @ViewBuilder private var badge: some View {
        switch item.state {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(USColors.primaryForeground, USColors.success)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(4)
        case .needsRetake, .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(USColors.primaryForeground, USColors.destructive)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                .padding(4)
        case .sending:
            Text("\(item.state.percent)%")
                .font(.usMono(11, medium: true))
                .foregroundColor(.white)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(Capsule().fill(Color.black.opacity(0.55)))
        default:
            EmptyView()
        }
    }

    private var accessibilityValue: String {
        switch item.state {
        case .done: return UploadCopyText.added(kind: item.kind, index: item.index)
        case .sending: return UploadCopyText.sending(item.noun) + ", \(item.state.percent) percent"
        case .checking: return UploadCopyText.checking(item.kind)
        case .paused: return UploadCopyText.offline
        case .needsRetake(_, let m), .failed(let m, _): return m
        default: return UploadCopyText.waiting
        }
    }
}

/// The tray in a row, for a fixed-height panel (the door scan review):
/// each thumbnail draws its state, with the summary and Try again under it.
@_spi(UseSenseAddress) public struct UploadThumbnailStrip: View {
    @ObservedObject var group: UploadGroup
    var size: CGFloat

    public init(group: UploadGroup, size: CGFloat = 96) {
        self.group = group
        self.size = size
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ForEach(group.items) { UploadThumbnail(item: $0, size: size) }
            }
            Text(group.summary)
                .font(.usBody(13))
                .foregroundColor(USColors.mutedForeground)
                .accessibilityAddTraits(.updatesFrequently)
            if let stuck = group.stopped.first {
                switch stuck.state {
                case .failed(let message, _), .needsRetake(_, let message):
                    Text(message).font(.usBody(13)).foregroundColor(USColors.criticalText)
                        .fixedSize(horizontal: false, vertical: true)
                default: EmptyView()
                }
            }
        }
    }
}

// MARK: Full-screen card (a Flow document)

/// The step's screen while its document sends: the inline card in place of
/// the full-screen "Submitting your document…" loader.
@_spi(UseSenseAddress) public struct UploadCardScreen: View {
    @ObservedObject var item: UploadItem
    let branding: USBrandingHeader?
    let title: String

    public init(item: UploadItem, title: String? = nil, branding: USBrandingHeader? = nil) {
        self.item = item
        self.branding = branding
        self.title = title ?? UploadCopyText.sending(item.noun)
    }

    public var body: some View {
        USScreenScaffold(branding: branding) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    Text(title)
                        .font(.usDisplay(24, .bold))
                        .foregroundColor(USColors.foreground)
                        .accessibilityAddTraits(.isHeader)
                    if let thumb = item.thumbnail, !item.isPDF {
                        Image(uiImage: thumb)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 220)
                            .clipShape(RoundedRectangle(cornerRadius: FlowAppearanceResolver.cardRadius, style: .continuous))
                            .accessibilityHidden(true)
                    }
                    UploadInlineCard(item: item)
                }
                .padding(.top, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
#endif
