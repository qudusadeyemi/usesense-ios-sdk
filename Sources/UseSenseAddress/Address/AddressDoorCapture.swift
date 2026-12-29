//
//  AddressDoorCapture.swift
//  UseSenseAddress
//
//  Door capture out of a run (Phase 2b contract section 6), opened from the
//  progress screen when the door is the next action. Frontage photos are
//  always offered, with or without UseSenseAR: one to three photos from the
//  in-app camera, each tied to a location burst from its shutter, on the
//  Phase 1 door screens. The consent is recorded first; photos go up to
//  `frontage-uploads` (multipart `file`, `captureMethod: camera`) and the
//  answer to `door-captures`. With UseSenseAR registered and the scan
//  offered, the scan runs first and a failed or declined scan comes here.
//

#if canImport(UIKit) && canImport(SwiftUI) && canImport(UserNotifications)
import AVFoundation
@_spi(UseSenseAddress) import UseSenseSDK
import SwiftUI
import UIKit

enum AddressDoorWords {
    /// The server's message keys for a door answer (contract section 8),
    /// and a generic line for any other.
    static func message(_ key: String?) -> String {
        switch key {
        case "door.photos_received": return "Thank you. We've received your photos."
        case "door.camera_unavailable": return "No photos were taken because the camera isn't available. You can try again later."
        case "door.scan_accepted": return "Your door is saved. Thank you."
        case "door.scan_received": return "Thank you. We've received your scan."
        case "door.scan_photos_only": return "Please take photos of your door instead."
        case "door.retake.shop_front": return FlowCopyResolver.text(help: "door.retake.shop_front", "We need a photo of the shop front. Please take it again from outside the shop.")
        case "door.retake.frontage": return FlowCopyResolver.text(help: "door.retake.frontage", "We couldn't make out your front door in those photos. Please take them again in daylight, from outside, with the door and any building name or number in view.")
        case "door.retake.not_at_place": return FlowCopyResolver.text(help: "door.retake.not_at_place", "Those photos weren't taken at your address. Please take them again when you're at the front door.")
        default: return "Thank you. Your door capture was received."
        }
    }

    /// An upload's refusal words out of a run, nil for a transfer failure
    /// (the tray says "Couldn't send this photo" with Try again).
    static func uploadWords(_ error: Error) -> String? {
        guard let e = error as? FlowError, e.code != .networkUnavailable, e.code != .providerUnavailable else { return nil }
        return refusal(e)
    }

    /// Refusals of the door answer or an upload out of a run.
    static func refusal(_ e: FlowError) -> String {
        if let words = DoorPhotoCapture.visionRefusal(e) { return words }
        switch e.serverCode {
        case "consent_required": return "We couldn't save your consent. Please try again."
        case "door_not_pending": return "Your door doesn't need to be captured now."
        case "window_ended": return "This address check has ended."
        default: return "Your photos were not sent. Check your connection and try again."
        }
    }
}

@MainActor
final class AddressDoorPhotos {
    private let client: AddressModuleClient
    private let token: AddressToken
    private let finish: (String?) -> Void
    private let model = DoorPhotoModel(spec: DoorPhotoCaptureSpec())
    private let consent: ConsentGate
    private weak var host: UIViewController?
    private var collector: LocationBurstCollector?
    private var picker: DoorPickerCoordinator?
    /// Kept alive while the screens are up.
    private static var current: AddressDoorPhotos?

    /// `finish` gets the words to show on the progress screen (nil when the
    /// person left without sending).
    init(client: AddressModuleClient, token: AddressToken, finish: @escaping (String?) -> Void) {
        self.client = client
        self.token = token
        self.finish = finish
        consent = ConsentGate { purpose in try await client.grant(token: token, purpose: purpose) }
    }

    func present(over presenter: UIViewController) {
        Self.current = self
        let screen = UIHostingController(rootView: DoorPhotoScreen(
            model: model,
            brandColor: USColors.primary,
            branding: nil,
            onExplained: { [weak self] in self?.explained() },
            onDecline: { [weak self] in self?.close(nil) },
            onTakePhoto: { [weak self] in self?.openCamera() },
            onContinue: { [weak self] in self?.submit() }
        ))
        screen.modalPresentationStyle = .fullScreen
        host = screen
        presenter.usTopPresenter.present(screen, animated: true)
    }

    private func close(_ message: String?) {
        collector?.cancel()
        let finish = self.finish
        host?.dismiss(animated: true) { finish(message) }
        Self.current = nil
    }

    /// Our screen was read: `address.door_capture` is recorded before the
    /// camera prompt.
    private func explained() {
        if model.offersContinueWithoutPhotos { return submit() }
        consent.start(AddressConsent.doorCapture)
        if let error = cameraError() { return noCamera(error) }
        model.showsExplanation = false
        openCamera()
    }

    /// The camera, if it can be used now. Without the host's camera purpose
    /// string iOS would end the app, so that counts as unavailable.
    private func cameraError() -> DoorPhotoCapture.CameraError? {
        guard AddressCapability.hasCameraPurposeString() else { return .unavailable }
        return DoorPhotoCapture.cameraError(
            sourceAvailable: UIImagePickerController.isSourceTypeAvailable(.camera),
            authorization: AVCaptureDevice.authorizationStatus(for: .video)
        )
    }

    private func noCamera(_ error: DoorPhotoCapture.CameraError) {
        model.cameraError = error
        if model.taken.isEmpty { model.showsExplanation = true }
        model.setStatus(
            error == .denied
                ? "Camera access is off for this app. You can continue without photos, or allow the camera in Settings."
                : "The camera is not available on this device. You can continue without photos.",
            good: false
        )
    }

    private func openCamera() {
        guard model.canTakeMore, let host else { return }
        if let error = cameraError() { return noCamera(error) }
        let presenter = host.usTopPresenter
        if presenter is UIImagePickerController { return }
        let overlay = DoorCameraOverlay(frame: presenter.view.bounds)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collector?.cancel()
        let display = LocationBurstCollector()
        collector = display
        display.onUpdate = { [weak overlay] update in overlay?.setAccuracy(update) }
        display.start(timeoutMs: DoorPhotoCapture.cameraBurstMs, accuracyTargetM: nil)

        let coordinator = DoorPickerCoordinator()
        coordinator.onPick = { [weak self] image, shutterAt in self?.take(image, shutterAt: shutterAt, seen: display.log) }
        coordinator.onEnd = { [weak self] in
            display.cancel()
            guard let self else { return }
            self.picker = nil
            if let error = self.cameraError() { self.noCamera(error) }
        }
        picker = coordinator
        let camera = UIImagePickerController()
        camera.sourceType = .camera
        camera.cameraDevice = UIImagePickerController.isCameraDeviceAvailable(.rear) ? .rear : .front
        camera.cameraOverlayView = overlay
        camera.delegate = coordinator
        camera.presentationController?.delegate = coordinator
        presenter.present(camera, animated: true)
    }

    /// As in a run: 960 px, quality 80, no EXIF, its own burst from the
    /// shutter (up to 10 s), uploaded with `captureMethod: camera`. The photo
    /// goes in the thumbnail tray at once and uploads in the background
    /// (UPLOAD-v1), so the next one can be taken while it sends.
    private func take(_ image: UIImage, shutterAt: Date, seen: [LocationReading]) {
        let item = UploadItem(kind: .doorPhoto)
        item.thumbnail = DoorPhotoCapture.thumbnail(image)
        model.group.append(item)
        item.onRetake = { [weak self, weak item] in
            guard let self else { return }
            if let item { self.model.removeItem(item) }
            self.openCamera()
        }
        guard let jpeg = DoorPhotoCapture.encode(image) else {
            item.set(.needsRetake(reason: "unreadable", message: "That photo could not be used. Please take it again."))
            return
        }
        item.totalBytes = Int64(jpeg.count)
        let burstId = CheckInCapture.newBurstId()
        let remainingMs = DoorPhotoCapture.remainingBurstMs(shutterAt: shutterAt, now: Date())
        let burst: LocationBurstCollector? = remainingMs > 0 ? LocationBurstCollector() : nil
        burst?.start(timeoutMs: remainingMs, accuracyTargetM: nil)
        let readingsTask = Task { @MainActor () -> (readings: [LocationReading], endedAt: Date) in
            var endedAt = shutterAt.addingTimeInterval(DoorPhotoCapture.burstWindowS)
            if let burst {
                _ = await burst.settle(timeoutNs: UInt64(remainingMs) * 1_000_000)
                burst.cancel()
                endedAt = min(endedAt, burst.endedAt ?? endedAt)
            }
            return (DoorPhotoCapture.readings(seen + (burst?.log ?? []), shutterAt: shutterAt), endedAt)
        }
        let (client, token, model, consent) = (client, token, model, consent)
        let send: () -> Void = { [weak item] in
            guard let item else { return }
            item.task = Task { @MainActor in
                var uploaded: (id: String, seen: String?)?
                var failure: UploadState = .failed(message: UploadCopyText.failed(item.noun), retryable: true)
                // The grant is answered before the first upload (Phase 1).
                if await consent.ensure(AddressConsent.doorCapture) {
                    do {
                        uploaded = try await client.frontageUpload(token: token, jpeg: jpeg, captureMethod: "camera", item: item)
                    } catch is CancellationError {
                        return
                    } catch let e as FlowError {
                        if e.serverCode == "consent_required" { consent.forget(AddressConsent.doorCapture) }
                        failure = UploadItem.failureState(for: e, noun: item.noun) { DoorPhotoCapture.visionRefusal($0) ?? AddressDoorWords.uploadWords($0) }
                    } catch {
                        failure = UploadItem.failureState(for: error, noun: item.noun)
                    }
                } else {
                    failure = .failed(message: AddressRunHandler.consentNotSaved, retryable: true)
                }
                let burst = await readingsTask.value
                guard model.group.items.contains(where: { $0 === item }) else { return }
                guard let uploaded else { return item.set(failure) }
                item.markDone(resultId: uploaded.id)
                model.add(DoorPhotoModel.Taken(
                    thumbnail: item.thumbnail ?? UIImage(),
                    photo: DoorPhotoCapture.Photo(documentId: uploaded.id, capturedAt: shutterAt, burstId: burstId, readings: burst.readings, burstEndedAt: burst.endedAt),
                    seen: uploaded.seen,
                    itemId: item.id
                ))
            }
        }
        item.onRetry = { [weak item] in item?.reset(); send() }
        send()
    }

    /// The Phase 1 photo answer to `door-captures`; the answer's words go
    /// back to the progress screen.
    private func submit() {
        guard model.canContinue else { return }
        model.error = nil
        let (client, token, model, consent) = (client, token, model, consent)
        Task { @MainActor in
            // Only Continue waits for photos still sending, and says so.
            if model.group.hasInFlight {
                model.waitingForUploads = true
                await model.group.waitUntilSettled()
                model.waitingForUploads = false
                guard model.canContinue else { return }
            }
            model.isBusy = true
            let inputs = DoorPhotoCapture.buildInputs(model.photos, cameraError: model.photos.isEmpty ? model.cameraError : nil)
            if !model.photos.isEmpty, !(await consent.ensure(AddressConsent.doorCapture)) {
                model.error = AddressRunHandler.consentNotSaved
                model.isBusy = false
                return
            }
            do {
                let answer = try await client.doorCapture(token: token, body: inputs)
                // Shop (DR-19): the photos were set aside; the person takes new ones.
                guard answer["outcome"] as? String != "retake" else {
                    model.clear()
                    model.error = AddressDoorWords.message(answer["message_key"] as? String ?? "door.retake.shop_front")
                    model.isBusy = false
                    return
                }
                close(AddressDoorWords.message(answer["message_key"] as? String))
            } catch let e as FlowError where e.serverCode == "door_not_pending" || e.serverCode == "window_ended" || AddressModule.endsToken(e) {
                close(AddressDoorWords.refusal(e))
            } catch let e as FlowError {
                if e.serverCode == "consent_required" { consent.forget(AddressConsent.doorCapture) }
                model.error = AddressDoorWords.refusal(e)
                model.isBusy = false
            } catch {
                model.error = AddressDoorWords.refusal(FlowError(code: .unknown, message: ""))
                model.isBusy = false
            }
        }
    }
}
#endif
