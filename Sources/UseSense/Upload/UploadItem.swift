import Foundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - UPLOAD-v1: one model for every upload
//
// Every photo or file the SDK sends is one `UploadItem`, with the same states
// on every surface (thumbnail tray, inline card, capture sheet):
//
//   queued -> preparing -> sending(sent, total) -> checking -> done
//   side states: paused (offline), retrying(attempt), needsRetake, failed
//
// The item is presentation state, read and written on the main thread. The
// transport (`UploadEngine`) moves it through the states; the screens only
// draw it. Wire formats are unchanged (UPLOAD-v1 decision 4).

/// What is being sent. The raw value is the `kind` in the upload events.
@_spi(UseSenseAddress) public enum UploadKind: String, CaseIterable, Sendable {
    case faceScan = "face_scan"
    case document
    case proofOfAddress = "proof_of_address"
    case frontagePhoto = "frontage_photo"
    case doorPhoto = "door_photo"
    case doorKeyframe = "door_keyframe"
    case video

    /// The `{item}` word in the copy: photo, document or scan.
    var nounKey: UploadCopyText.Noun {
        switch self {
        case .document, .proofOfAddress: return .document
        case .faceScan, .doorKeyframe, .video: return .scan
        case .frontagePhoto, .doorPhoto: return .photo
        }
    }
}

/// One upload's state (UPLOAD-v1 section 2).
@_spi(UseSenseAddress) public enum UploadState: Equatable, Sendable {
    case queued
    case preparing
    case sending(sent: Int64, total: Int64)
    /// From the last byte sent until the server answers.
    case checking
    case done
    /// The device is offline; resumes by itself.
    case paused
    /// A quiet retry (network, 5xx or 429). `attempt` counts from 1.
    case retrying(attempt: Int)
    /// The server refused the content: retake this item only.
    case needsRetake(reason: String, message: String)
    /// Retries exhausted. The run stays open; Try again re-sends.
    case failed(message: String, retryable: Bool)

    /// Still on its way (counts as "waiting" for a Continue).
    public var isInFlight: Bool {
        switch self {
        case .queued, .preparing, .sending, .checking, .paused, .retrying: return true
        case .done, .needsRetake, .failed: return false
        }
    }

    /// The bar's fill for this state: bytes while sending, full once the
    /// bytes are out. Nil when the bar has no meaning (queued, failed).
    public var fraction: Double? {
        switch self {
        case .sending(let sent, let total):
            guard total > 0 else { return 0 }
            return min(1, max(0, Double(sent) / Double(total)))
        case .checking, .done: return 1
        default: return nil
        }
    }

    /// Whole percent sent, for the copy and the events.
    public var percent: Int { Int(((fraction ?? 0) * 100).rounded(.down)) }
}

/// The slow hints (UPLOAD-v1 section 2): no progress for 8 s, then 30 s.
@_spi(UseSenseAddress) public enum UploadSlowHint: Equatable, Sendable {
    case slow
    /// Offers Keep waiting / Try again.
    case verySlow
}

/// One upload. Created by the screen that owns it, moved through its states
/// by the transport, drawn by the upload components.
@MainActor
@_spi(UseSenseAddress) public final class UploadItem: ObservableObject, Identifiable {
    /// Stable for the life of the item: the `Idempotency-Key` of every
    /// attempt, and `item_id` in the events.
    public let id: String
    public let kind: UploadKind
    /// The image shown in the tray or on the card (nil for a PDF).
    #if canImport(UIKit)
    @Published public var thumbnail: UIImage?
    #endif
    /// A file's name, shown on the card (a PDF tile shows it).
    @Published public var fileName: String?
    @Published public var isPDF = false
    /// Bytes to send once prepared (0 until known).
    @Published public var totalBytes: Int64 = 0
    /// 1-based position in a tray ("Photo 2 added"), nil when alone.
    @Published public var index: Int?

    @Published public private(set) var state: UploadState = .queued {
        didSet { stateChanged(from: oldValue) }
    }
    @Published public internal(set) var slowHint: UploadSlowHint?
    /// Attempts made so far (0 before the first). After a retry the Flow
    /// documents route may answer with a run-state error: see `FlowsClient`.
    public internal(set) var attempts = 0

    /// The document id (or any result value) once done.
    public var resultId: String?

    /// Set by the owner: Try again re-sends, Retake reopens the camera or
    /// picker for this item, Cancel stops it.
    public var onRetry: (() -> Void)?
    public var onRetake: (() -> Void)?
    public var onCancel: (() -> Void)?

    /// Where announcements and haptics go (a recorder in tests).
    public static var announce: @MainActor (String) -> Void = UploadFeedback.announce
    public static var successHaptic: @MainActor () -> Void = UploadFeedback.successHaptic

    /// The task sending the item, so Cancel can stop it.
    public var task: Task<Void, Never>?
    /// Set by Keep waiting / Try again on the very-slow hint.
    var userRetryRequested = false
    /// The reason an `upload_failed` event carries: the server's code when
    /// it answered with one, else "network" or "timeout".
    public var failureReason: String?
    private var announcedQuarter = -1
    private var startedEmitted = false
    private var lastEmittedPercent = -1

    public init(kind: UploadKind, id: String = UUID().uuidString.lowercased(), fileName: String? = nil) {
        self.kind = kind
        self.id = id
        self.fileName = fileName
    }

    // MARK: State changes

    public func set(_ next: UploadState) {
        guard next != state else { return }
        state = next
    }

    /// Done, with the server's id for the item.
    public func markDone(resultId: String? = nil) {
        if let resultId { self.resultId = resultId }
        set(.done)
    }

    /// Put a failed item back to the start for another try of the same
    /// bytes. The id (the Idempotency-Key) and the attempt count are kept,
    /// so the server replays or dedupes and a run-state answer after a
    /// retry is still read as one.
    public func reset() {
        slowHint = nil
        failureReason = nil
        announcedQuarter = -1
        startedEmitted = false
        lastEmittedPercent = -1
        resultId = nil
        state = .queued
    }

    /// Stops the send in flight (Cancel). Nothing is reported afterwards.
    public func cancel() {
        task?.cancel()
        task = nil
    }

    /// Keep waiting: hide the very-slow hint and keep the attempt going.
    public func keepWaiting() {
        slowHint = nil
        keptWaiting = true
    }
    /// Set by Keep waiting; cleared when the item moves again.
    var keptWaiting = false

    /// Try again on the very-slow hint: the attempt in flight is dropped
    /// and a new one starts at once (not counted as a retry).
    public func retryNow() {
        // Never while checking: the body is out and the server is working.
        guard state != .checking else { return keepWaiting() }
        slowHint = nil
        keptWaiting = false
        userRetryRequested = true
    }

    /// Whether the very-slow hint offers Try again: only while bytes are
    /// still going out, never while checking (the server has the body).
    public var offersTryAgainNow: Bool {
        guard slowHint == .verySlow else { return false }
        if case .sending = state { return true }
        return false
    }

    /// The `{item}` word for this item.
    public var noun: String { UploadCopyText.noun(kind.nounKey) }

    private func stateChanged(from old: UploadState) {
        // Any change (bytes moving included) clears a slow hint.
        slowHint = nil
        keptWaiting = false
        UploadEvents.itemChanged(self, from: old)
        announce(old: old)
    }

    /// Screen readers hear the stage changes and every 25% (section 8).
    private func announce(old: UploadState) {
        switch state {
        case .preparing:
            if old != .preparing { Self.announce(UploadCopyText.preparing) }
        case .sending(let sent, let total):
            guard total > 0 else { return }
            let quarter = Int((Double(sent) / Double(total)) * 4)
            if case .sending = old {} else {
                announcedQuarter = 0
                Self.announce(UploadCopyText.sending(noun))
                return
            }
            if quarter > announcedQuarter, quarter < 4 {
                announcedQuarter = quarter
                Self.announce("\(quarter * 25)%")
            }
        case .checking:
            if old != .checking { Self.announce(UploadCopyText.checking(kind)) }
        case .done:
            Self.successHaptic()
            Self.announce(UploadCopyText.added(kind: kind, index: index))
        case .paused:
            if old != .paused { Self.announce(UploadCopyText.offline) }
        case .needsRetake(_, let message):
            Self.announce(message)
        case .failed(let message, _):
            Self.announce(message)
        case .queued, .retrying:
            break
        }
    }

    // Event bookkeeping, used by UploadEvents.
    func takeStarted() -> Bool { defer { startedEmitted = true }; return !startedEmitted }
    func takePercentChange(_ percent: Int) -> Bool {
        guard percent != lastEmittedPercent else { return false }
        lastEmittedPercent = percent
        return true
    }
}

/// Announcements and the success haptic.
@_spi(UseSenseAddress) public enum UploadFeedback {
    @MainActor public static func announce(_ text: String) {
        #if canImport(UIKit)
        guard UIAccessibility.isVoiceOverRunning else { return }
        UIAccessibility.post(notification: .announcement, argument: text)
        #endif
    }

    @MainActor public static func successHaptic() {
        #if canImport(UIKit)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
    }
}

@_spi(UseSenseAddress) public extension UploadItem {
    /// The state a thrown upload error leaves an item in: a network or
    /// server failure is `failed` with Try again (the work is kept); a
    /// refusal of the content is `needsRetake` with its reason. `words`
    /// gives a surface's own wording for a server code (e.g. the address
    /// vision refusals).
    nonisolated static func failureState(for error: Error, noun: String, words: ((Error) -> String?)? = nil) -> UploadState {
        let custom = words?(error)
        guard let e = error as? FlowError else {
            return .failed(message: custom ?? UploadCopyText.failed(noun), retryable: true)
        }
        switch e.code {
        case .networkUnavailable, .providerUnavailable:
            return .failed(message: custom ?? UploadCopyText.failed(noun), retryable: true)
        case .tokenExpired, .tokenInvalid:
            return .failed(message: custom ?? e.message, retryable: false)
        default:
            return .needsRetake(reason: e.serverCode ?? "invalid", message: custom ?? UploadCopyText.failed(noun))
        }
    }
}
