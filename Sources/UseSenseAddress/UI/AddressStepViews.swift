#if canImport(UIKit) && canImport(SwiftUI)
import Combine
import SwiftUI
@_spi(UseSenseAddress) import UseSenseSDK
import UIKit

// MARK: - Our explanation screen (PR-3)
//
// Shown before any system prompt the next screens can raise (camera,
// location, notifications). Continue records the purpose's grant; nothing
// system-level is asked until it is tapped.

struct CaptureExplanationView: View {
    let title: String
    let message: String
    let bullets: [String]
    let primaryTitle: String
    let secondaryTitle: String?
    let brandColor: Color
    let branding: USBrandingHeader?
    /// The art above the title, scaled to the room the page has.
    var illustration: AddressArt? = nil
    /// A status line under the bullets (why no photo can be taken).
    var note: String? = nil
    /// The primary button shows progress and ignores taps.
    var isBusy: Bool = false
    let onPrimary: () -> Void
    let onSecondary: (() -> Void)?

    var body: some View {
        USScreenScaffold(branding: branding) {
            GeometryReader { room in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        AddressIllustrationHeader(name: illustration, available: room.size.height)
                        Text(title)
                            .font(.usDisplay(24, .bold))
                            .foregroundColor(USColors.foreground)
                            .accessibilityAddTraits(.isHeader)
                        Text(message)
                            .font(.usBody(15))
                            .foregroundColor(USColors.mutedForeground)
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(bullets, id: \.self) { text in
                            HStack(alignment: .top, spacing: 10) {
                                Text("\u{2022}").foregroundColor(brandColor).accessibilityHidden(true)
                                Text(text).font(.usBody(15)).foregroundColor(USColors.foreground).fixedSize(horizontal: false, vertical: true)
                            }
                            .accessibilityElement(children: .combine)
                        }
                        if let note {
                            Text(note).font(.usBody(14)).foregroundColor(USColors.criticalText).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.top, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } footer: {
            VStack(spacing: 8) {
                USButton(primaryTitle, variant: .primary, size: .large, isLoading: isBusy, action: { if !isBusy { onPrimary() } })
                if let secondaryTitle, let onSecondary {
                    USButton(secondaryTitle, variant: .ghost, size: .default, action: onSecondary)
                }
            }
        }
    }
}

extension CaptureExplanationView {
    /// The art on the check-in, door and location-blocked explanations.
    static let checkInArt = AddressArt.checkIn
    static let doorArt = AddressArt.door
    static let locationBlockedArt = AddressArt.location
}

// MARK: - Door photos (9.6)

@MainActor
final class DoorPhotoModel: ObservableObject {
    struct Taken: Identifiable {
        let id = UUID()
        let thumbnail: UIImage
        let photo: DoorPhotoCapture.Photo
        /// What the vision check saw (DR-16).
        var seen: String? = nil
        /// The tray item it came from (UPLOAD-v1), when uploaded here.
        var itemId: String? = nil
    }

    let spec: DoorPhotoCaptureSpec
    @Published private(set) var taken: [Taken] = []
    @Published var uploading = false
    @Published var status: String?
    @Published var statusIsGood = false
    @Published var isBusy = false
    /// The server's error for the step, if any.
    @Published var error: String?
    /// The customer has not yet granted `address.door_capture`, or no photo
    /// can be taken and the intro offers to go on without one.
    @Published var showsExplanation = true
    /// Set when no photo can be taken (contract `camera_error`).
    @Published var cameraError: DoorPhotoCapture.CameraError?

    var announce: @MainActor (String) -> Void = { AccessibilityAnnouncer.announce($0) }

    /// The photos on their way and sent (UPLOAD-v1 thumbnail tray). The
    /// person keeps shooting while earlier photos send.
    let group = UploadGroup()
    /// Continue was tapped with photos still sending: it says so and goes on
    /// once they settle.
    @Published var waitingForUploads = false
    private var groupChanges: AnyCancellable?

    init(spec: DoorPhotoCaptureSpec) {
        self.spec = spec
        groupChanges = group.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// Photos sent plus photos still sending (a retake or failed one does
    /// not hold a place).
    private var placesUsed: Int { taken.count + group.inFlight.count }

    var canTakeMore: Bool { placesUsed < spec.maxPhotos && !uploading && !isBusy && !waitingForUploads }
    var canContinue: Bool {
        guard !uploading && !isBusy && !waitingForUploads else { return false }
        return placesUsed >= spec.minPhotos || (taken.isEmpty && group.items.isEmpty && cameraError != nil)
    }

    /// What the vision check saw, by tray item.
    var captions: [String: String] {
        var out: [String: String] = [:]
        for t in taken { if let id = t.itemId, let seen = t.seen { out[id] = seen } }
        return out
    }

    /// Takes a tray item away (Remove, or before its retake).
    func removeItem(_ item: UploadItem) {
        group.remove(item)
        taken.removeAll { $0.itemId == item.id }
    }

    /// The intro offers this when no photo can be taken.
    var offersContinueWithoutPhotos: Bool { taken.isEmpty && cameraError != nil }

    func add(_ taken: Taken) {
        self.taken.append(taken)
        // A tray item says "Photo n added" itself.
        if taken.itemId == nil { setStatus("Photo \(self.taken.count) added.", good: true) }
    }

    /// The server set the photos aside (door outcome `retake`).
    func clear() {
        taken = []
        group.removeAll()
    }

    func remove(_ id: UUID) {
        taken.removeAll { $0.id == id }
        setStatus("Photo removed.", good: false)
    }

    func setStatus(_ text: String?, good: Bool) {
        status = text
        statusIsGood = good
        if let text { announce(text) }
    }

    var photos: [DoorPhotoCapture.Photo] { taken.map(\.photo) }
}

struct DoorPhotoScreen: View {
    @ObservedObject var model: DoorPhotoModel
    let brandColor: Color
    let branding: USBrandingHeader?
    let onExplained: () -> Void
    let onDecline: () -> Void
    let onTakePhoto: () -> Void
    let onContinue: () -> Void

    var body: some View {
        if model.showsExplanation {
            CaptureExplanationView(
                title: "Show us your front door",
                message: "Take 1 to 3 photos of the front of the building, from outside. They help confirm the place.",
                bullets: DoorPhotoCapture.explanationBullets,
                primaryTitle: model.offersContinueWithoutPhotos ? "Continue without photos" : "Open the camera",
                secondaryTitle: model.offersContinueWithoutPhotos ? (model.cameraError == .denied ? "Open Settings" : nil) : "Cancel",
                brandColor: brandColor,
                branding: branding,
                illustration: CaptureExplanationView.doorArt,
                note: model.offersContinueWithoutPhotos ? model.status : nil,
                onPrimary: model.offersContinueWithoutPhotos ? onContinue : onExplained,
                onSecondary: model.offersContinueWithoutPhotos ? (model.cameraError == .denied ? openSettings : nil) : onDecline
            )
        } else {
            review
        }
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }

    private var review: some View {
        USScreenScaffold(branding: branding) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Your photos")
                        .font(.usDisplay(24, .bold))
                        .foregroundColor(USColors.foreground)
                        .accessibilityAddTraits(.isHeader)
                    Text(DoorPhotoCapture.guidance)
                        .font(.usBody(15))
                        .foregroundColor(USColors.mutedForeground)
                        .fixedSize(horizontal: false, vertical: true)
                    if let error = model.error {
                        Text(error).font(.usBody(13.5)).foregroundColor(USColors.criticalText)
                    }
                    UploadThumbnailTray(group: model.group, captions: model.captions, onRemove: model.isBusy ? nil : { model.removeItem($0) })
                    ForEach(Array(model.taken.filter { $0.itemId == nil }.enumerated()), id: \.element.id) { index, item in
                        HStack(spacing: 12) {
                            Image(uiImage: item.thumbnail)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 72, height: 72)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .accessibilityLabel("Photo \(index + 1)")
                            Text("Photo \(index + 1)" + (item.seen.map { ". " + $0 } ?? "")).font(.usBody(15)).foregroundColor(USColors.foreground)
                            Spacer()
                            Button("Remove") { model.remove(item.id) }
                                .font(.usBody(14))
                                .foregroundColor(brandColor)
                                .disabled(model.isBusy)
                                .accessibilityLabel("Remove photo \(index + 1)")
                        }
                    }
                    if model.canTakeMore {
                        USButton(model.taken.isEmpty ? "Take a photo" : "Take another photo", icon: "camera", variant: .secondary, size: .default) {
                            onTakePhoto()
                        }
                    }
                    if let status = model.status {
                        HStack(spacing: 8) {
                            Text(model.statusIsGood ? "\u{2713}" : "\u{2022}")
                                .foregroundColor(model.statusIsGood ? brandColor : USColors.mutedForeground)
                                .accessibilityHidden(true)
                            Text(status).font(.usBody(13.5)).foregroundColor(USColors.mutedForeground)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .padding(.top, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } footer: {
            USButton(model.waitingForUploads ? UploadCopyText.waiting : FlowCopyResolver.text(\.buttons?.continue, default: "Continue"),
                     variant: .primary, size: .large, isLoading: model.isBusy || model.uploading || model.waitingForUploads) {
                onContinue()
            }
            .disabled(!model.canContinue)
            .opacity(model.canContinue ? 1 : 0.5)
        }
    }
}

extension CaptureExplanationView {
    /// The check-in cannot read a location: Settings, or back to the
    /// check-in's explanation. Shown before the selfie, never after it.
    static func checkInLocationBlocked(
        _ block: CheckInCapture.LocationBlock,
        branding: USBrandingHeader?,
        onBack: @escaping () -> Void
    ) -> CaptureExplanationView {
        CaptureExplanationView(
            title: block.title,
            message: block.message,
            bullets: [],
            primaryTitle: "Open Settings",
            secondaryTitle: "Back",
            brandColor: USColors.primary,
            branding: branding,
            illustration: locationBlockedArt,
            onPrimary: {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            },
            onSecondary: onBack
        )
    }
}

/// The camera overlay for a door photo (DR-16): the framing guidance and the
/// location accuracy, over the system camera. It never takes touches, so the
/// shutter and the camera controls work as usual.
final class DoorCameraOverlay: UIView {
    private let guidance = UILabel()
    private let accuracy = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        let stack = UIStackView(arrangedSubviews: [guidance, accuracy])
        stack.axis = .vertical
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.isLayoutMarginsRelativeArrangement = true
        stack.layoutMargins = UIEdgeInsets(top: 10, left: 14, bottom: 10, right: 14)
        stack.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        stack.layer.cornerRadius = 12
        for label in [guidance, accuracy] {
            label.textColor = .white
            label.numberOfLines = 0
            label.textAlignment = .center
            label.adjustsFontForContentSizeCategory = true
        }
        guidance.font = .preferredFont(forTextStyle: .headline)
        accuracy.font = .preferredFont(forTextStyle: .subheadline)
        guidance.text = DoorPhotoCapture.guidance
        accuracy.text = DoorPhotoCapture.accuracyText(nil)
        accuracy.accessibilityTraits.insert(.updatesFrequently)
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 60),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Where VoiceOver announcements go. The announcer in the app.
    var announce: (String) -> Void = { AccessibilityAnnouncer.announce($0) }
    private var announcedKind: DoorPhotoCapture.AccuracyKind = DoorPhotoCapture.accuracyKind(nil)

    /// Shows the reading under the guidance. The label follows every
    /// change; VoiceOver hears only a change of kind (found, approximate,
    /// off...), never each metre of accuracy, which would talk over the
    /// camera the whole time it is open.
    func setAccuracy(_ update: LocationFixer.Update?) {
        let text = DoorPhotoCapture.accuracyText(update)
        if accuracy.text != text { accuracy.text = text }
        let kind = DoorPhotoCapture.accuracyKind(update)
        guard kind != announcedKind else { return }
        announcedKind = kind
        announce(text)
    }

    var accuracyText: String? { accuracy.text }
}
#endif
