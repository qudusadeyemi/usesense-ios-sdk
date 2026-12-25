#if canImport(UIKit)
import UIKit
@_spi(UseSenseAddress) import UseSenseSDK

/// The optional photo of the building front on a location step: one upload,
/// owned by one step.
///
/// The runner makes a new one for each location step and cancels it when the
/// step ends, so an upload that finishes late can only ever write to its own
/// step's object, never to the step that came after.
@MainActor
final class FrontagePhotoUpload {
    enum Status: Equatable {
        case idle
        case uploading
        case done(documentId: String)
        case failed
    }

    /// How long Continue waits for an upload that is still in flight.
    static let settleTimeoutNs: UInt64 = 10_000_000_000

    private(set) var status: Status = .idle
    private var task: Task<Void, Never>?
    private var generation = 0
    private var cancelled = false
    private let onChange: (Status) -> Void

    init(onChange: @escaping (Status) -> Void) {
        self.onChange = onChange
    }

    var documentId: String? {
        if case .done(let id) = status { return id }
        return nil
    }

    var isUploading: Bool { status == .uploading }

    /// Starts an upload. A photo picked while another is uploading replaces it.
    func start(_ upload: @escaping () async throws -> FlowsClient.UploadDocumentResponse) {
        guard !cancelled else { return }
        task?.cancel()
        generation += 1
        let mine = generation
        set(.uploading)
        task = Task { [weak self] in
            let result: Status
            do {
                let response = try await upload()
                result = response.status == "failed" ? .failed : .done(documentId: response.documentId)
            } catch {
                result = .failed
            }
            // The step ended, or a newer photo took over: say nothing.
            guard let self, !self.cancelled, self.generation == mine else { return }
            self.set(result)
        }
    }

    /// The photo could not be prepared for upload.
    func markFailed() {
        guard !cancelled else { return }
        set(.failed)
    }

    /// Waits for an upload in flight, for at most `timeoutNs`, and returns the
    /// document id if there is one. On timeout the upload is cancelled and the
    /// step goes on without the photo.
    func settle(timeoutNs: UInt64 = FrontagePhotoUpload.settleTimeoutNs) async -> String? {
        guard isUploading, let task else { return documentId }
        let timer = Task {
            try? await Task.sleep(nanoseconds: timeoutNs)
            if !Task.isCancelled { task.cancel() }
        }
        await task.value
        timer.cancel()
        return documentId
    }

    /// Ends the upload for good. Nothing is reported afterwards.
    func cancel() {
        cancelled = true
        task?.cancel()
        task = nil
    }

    private func set(_ next: Status) {
        status = next
        onChange(next)
    }
}

/// Delegate for the frontage photo picker, separate from the runner's
/// document picker delegate so a frontage pick can never be taken for a
/// document upload, or the other way round.
final class FrontagePickerCoordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate, UIAdaptivePresentationControllerDelegate {
    /// The picked image and how it was supplied ("camera" or "upload").
    var onPick: ((UIImage, String) -> Void)?
    /// The picker is gone, whichever way it went.
    var onEnd: (() -> Void)?

    /// The `captureMethod` the documents endpoint is told: the truth about
    /// where the image came from.
    static func captureMethod(for sourceType: UIImagePickerController.SourceType) -> String {
        sourceType == .camera ? "camera" : "upload"
    }

    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        let image = info[.originalImage] as? UIImage
        let method = Self.captureMethod(for: picker.sourceType)
        picker.dismiss(animated: true) { [weak self] in
            if let image { self?.onPick?(image, method) }
            self?.onEnd?()
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true) { [weak self] in self?.onEnd?() }
    }

    /// A swipe-down dismissal calls neither delegate method above.
    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        onEnd?()
    }
}
#endif
