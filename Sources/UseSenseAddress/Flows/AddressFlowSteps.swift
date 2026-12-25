//
//  AddressFlowSteps.swift
//  UseSenseAddress
//
//  The Human at Address steps in a Flow run, through the core runner's
//  extension point (`FlowStepExtension`): location, address capture,
//  check-in, door photos (and the AR door scan when UseSenseAR is
//  registered), background observation setup and the agent visit. The
//  runner lends a `FlowStepHost`; everything the steps hold lives here.
//

#if canImport(UIKit) && canImport(SwiftUI)
import UIKit
import SwiftUI
import AVFoundation
@_spi(UseSenseAddress) import UseSenseSDK

/// The address module's Flow runner extension. `AddressCheck.register()`
/// registers it.
final class AddressFlowSteps: FlowStepExtension {
    static let shared = AddressFlowSteps()

    /// The kinds the module renders.
    static let kinds: Set<String> = [
        "capture:location", "capture:address", "capture:check_in", "capture:door",
        "capture:observation", "capture:visit", "observation",
    ]

    var actionKinds: Set<String> { Self.kinds }

    func capabilities() -> [String] { AddressCapability.addressCapabilities }

    func surface(kind: String, action: Data) -> FlowStepSurface? {
        switch kind {
        case "capture:location":
            let spec = LocationCaptureSpec.decode(AddressFlowSteps.json(action))
            return FlowStepSurface(kind: "location", fieldKeys: spec.descriptorFields.map(\.key))
        case "capture:address":
            return FlowStepSurface(kind: "address")
        case "capture:door":
            return FlowStepSurface(kind: "door")
        case "capture:visit":
            // A rebooking is another screen from the first booking.
            let spec = VisitCaptureSpec.decode(AddressFlowSteps.json(action))
            return FlowStepSurface(kind: "visit", fieldKeys: spec.rebooking ? ["rebooking"] : [])
        default:
            return nil
        }
    }

    @MainActor func makeRunHandler(host: FlowStepHost) -> FlowStepRunHandler {
        AddressRunHandler(runner: host)
    }

    /// An action's JSON as the decoders take it.
    static func json(_ data: Data) -> [String: Any] {
        ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any]) ?? [:]
    }
}

extension FlowRunView {
    /// A check-in's result, at the top level of the advance response
    /// (`check_in: {result, unit_date?, message_key}`).
    var checkIn: CheckInResult? { CheckInResult.decode(json["check_in"]) }

    /// Phase 2b: a door scan's answer, `door` at the top level.
    public var door: [String: Any]? { json["door"] as? [String: Any] }

    /// Phase 4: the claim an address step resolved `review` or `reject` on
    /// (`stepRuns[].signals.address.claim_id`), which the result screen's
    /// "This is wrong" disputes.
    var disputeClaimId: String? {
        (json["stepRuns"] as? [[String: Any]])?.lazy.compactMap { step -> String? in
            guard let verdict = step["verdict"] as? String, verdict == "review" || verdict == "reject" else { return nil }
            return CheckInCapture.text(((step["signals"] as? [String: Any])?["address"] as? [String: Any])?["claim_id"])
        }.first
    }

    /// AV-21 Booked screen: an agent visit still open in this run
    /// (`stepRuns[].signals.address.visit.id`), which the person may change
    /// or cancel.
    var openVisitId: String? {
        (json["stepRuns"] as? [[String: Any]])?.lazy.compactMap { step -> String? in
            let visit = ((step["signals"] as? [String: Any])?["address"] as? [String: Any])?["visit"] as? [String: Any]
            guard ["awaiting_authorisation", "requested", "accepted", "in_progress"].contains(visit?["status"] as? String ?? "") else { return nil }
            return CheckInCapture.text(visit?["id"])
        }.first
    }

    /// The pending check-in, when the run is parked on one.
    var pendingCheckIn: CheckInCaptureSpec? {
        guard case .extended("capture:check_in", let data)? = pendingAction else { return nil }
        return CheckInCaptureSpec.decode(AddressFlowSteps.json(data))
    }
}

/// One run's address steps.
@MainActor
final class AddressRunHandler: FlowStepRunHandler {
    let runner: FlowStepHost

    init(runner: FlowStepHost) { self.runner = runner }

    /// The kind and action being presented.
    private var currentKind = ""
    private var currentAction = Data()

    /// The location and visit forms (one form surface at a time).
    var formModel: FormModel?
    /// Location capture state. Held apart from the form model so the
    /// position and the descriptors stay separable: they are different
    /// evidence classes and the scorer weighs them apart.
    var locationSpec: LocationCaptureSpec?
    var locationFix: LocationFix?
    /// The step's frontage photo upload. One per location step, cancelled when
    /// the step ends, so a late upload cannot write onto the next step.
    var frontageUpload: FrontagePhotoUpload?
    /// Delegate of the frontage picker while it is up (the picker holds its
    /// delegate weakly).
    var frontagePicker: FrontagePickerCoordinator?
    /// Continue has already asked once for a required frontage photo.
    var frontageAsked = false
    #if canImport(CoreLocation)
    var locationFixer: LocationFixer?
    /// The check-in's burst, running while the face capture is up.
    var checkInCollector: LocationBurstCollector?
    /// The door camera's burst, one per camera session.
    var doorCollector: LocationBurstCollector?
    #endif
    /// The address capture surface's answers, while it is on screen.
    var addressModel: AddressCaptureModel?
    /// The door photo surface's photos, while it is on screen.
    var doorModel: DoorPhotoModel?
    /// Delegate of the door camera while it is up.
    var doorPicker: DoorPickerCoordinator?

    // MARK: - FlowStepRunHandler

    func present(kind: String, action: Data) {
        currentKind = kind
        currentAction = action
        let raw = AddressFlowSteps.json(action)
        switch kind {
        case "capture:location": presentLocation(spec: LocationCaptureSpec.decode(raw))
        case "capture:address": presentAddress(spec: AddressCaptureSpec.decode(raw))
        case "capture:check_in": presentCheckIn(spec: CheckInCaptureSpec.decode(raw))
        case "capture:door": presentDoorPhoto(spec: DoorPhotoCaptureSpec.decode(raw))
        // The contract's top-level shape too: `{kind: "observation", step_id,
        // window_id, observationConfig}`.
        case "capture:observation", "observation": presentObservation(spec: ObservationActionSpec.decode(raw))
        case "capture:visit": presentVisit(spec: VisitCaptureSpec.decode(raw))
        default: runner.presentUnsupported(kind: kind)
        }
    }

    var holdsSurface: Bool { formModel != nil || addressModel != nil || doorModel != nil }

    func tearDown() {
        endLocationCapture()
        formModel = nil
        addressModel = nil
        doorModel = nil
    }

    func configureResult(_ screen: inout FlowResultView, view: FlowRunView, presenter: @escaping () -> UIViewController?) -> Bool {
        var changed = false
        // Phase 4: "This is wrong" on an address step's review or reject.
        if let claimId = view.disputeClaimId {
            let client = runner.client
            let name = view.branding?.displayName
            screen.onWrong = {
                guard let host = presenter() else { return }
                AddressModule.presentDispute(over: host, operatorName: name) { body in
                    var b = body
                    b["claim_id"] = claimId
                    return try await client.openDispute(b)
                }
            }
            changed = true
        }
        if let visitId = view.openVisitId {
            screen.onVisit = { [weak self] in
                guard let self, let host = presenter() else { return }
                self.presentVisitChange(visitId, over: host)
            }
            changed = true
        }
        return changed
    }

    func infoAccessories(for view: FlowRunView) -> [UIView] {
        // AV-21 Booked screen: change or cancel an open agent visit.
        guard let visitId = view.openVisitId else { return [] }
        let change = UIButton(type: .system)
        change.setTitle(FlowCopyResolver.text(help: "address.visit.change", "Change or cancel the visit"), for: .normal)
        change.titleLabel?.font = .preferredFont(forTextStyle: .body)
        change.titleLabel?.adjustsFontForContentSizeCategory = true
        change.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.presentVisitChange(visitId, over: self.runner.presenter.usTopPresenter)
        }, for: .touchUpInside)
        return [change]
    }

    // MARK: - Refused tries

    /// A check-in or door try the server refused (consent_required,
    /// session_invalid, session_used, window_ended): nothing was recorded.
    /// Read the run again and stay on the step with a notice; a check-in
    /// takes a new face session.
    func refusal(_ purpose: AddressConsent.Purpose) -> (FlowError) async -> Bool {
        { [weak self] e in
            guard let self, let notice = CheckInRefusal.notice(for: e) else { return false }
            if e.serverCode == CheckInRefusal.consentRequired { self.consentGate.forget(purpose) }
            await self.recoverFromRefusal(notice: notice)
            return true
        }
    }

    /// The notice for the check-in step after a refused try, shown once.
    var refusalNotice: String?

    func recoverFromRefusal(notice: String) async {
        refusalNotice = notice
        runner.fieldErrors = ["refusal": notice]
        UIAccessibility.post(notification: .announcement, argument: notice)
        await runner.reload()
        runner.hideSpinner()
        if runner.presenter.presentedViewController != nil, doorModel == nil {
            runner.presenter.dismiss(animated: false) { [weak self] in self?.runner.render() }
        } else {
            runner.render()
        }
    }

    // MARK: - Location surface (the here-now burst)

    /// Presents the descriptor form and acquires a position alongside it.
    ///
    /// The two run concurrently on purpose. Making the subject watch a spinner
    /// while CoreLocation settles wastes the time they could spend typing, and
    /// the position is not required to continue: this surface never terminates
    /// the step in failure. A denied permission, Location Services switched
    /// off, a prompt that is never answered, or a fix that never arrives all
    /// still submit the descriptors and advance, at a lower rung, because a
    /// low-confidence record that can be upgraded is worth more than an
    /// abandoned onboarding.
    func presentLocation(spec: LocationCaptureSpec) {
        // runner.render() has already taken down any surface that is not this step's,
        // so a model here is this step's own: a re-render after invalid_input.
        if let model = formModel {
            model.errors = runner.fieldErrors
            model.isBusy = false
            return
        }
        endLocationCapture()
        locationSpec = spec

        let model = FormModel(fields: spec.descriptorFields, serverErrors: runner.fieldErrors)
        // `copy.location`, the same keys the web SDK reads. With no title set
        // the form's own title shows, and with no subtitle none is shown.
        let formTitle = FlowCopyResolver.text(\.form?.title, default: "A few details")
        model.title = FlowCopyResolver.text(\.location?.title, default: formTitle)
        let subtitle = FlowCopyResolver.text(\.location?.subtitle, default: "")
        model.subtitle = subtitle.isEmpty ? nil : subtitle
        model.statusLine = LocationCapture.statusText(for: .acquiring)
        if spec.requireFrontagePhoto {
            // The step needs the photo, and the hint says so. Continue asks
            // for it once (submitLocation) and then lets the person go on.
            model.secondaryAction = FormModel.SecondaryAction(
                title: FlowCopyResolver.text(\.location?.frontageLabel, default: "Add a photo of the building"),
                hint: FlowCopyResolver.text(\.location?.frontageHint, default: "We need a photo of the front of the building.")
            ) { [weak self] in self?.presentFrontagePicker() }
            frontageUpload = FrontagePhotoUpload { [weak model] status in
                // Bound to this step's model, not to whatever form is current.
                guard let model else { return }
                switch status {
                case .idle:
                    model.secondaryStatus = nil
                case .uploading:
                    // The inline card shows the upload (UPLOAD-v1).
                    model.secondaryStatus = nil
                    model.secondaryStatusIsGood = false
                case .done:
                    model.secondaryStatus = FlowCopyResolver.text(\.location?.frontageDone, default: "Photo added.")
                    model.secondaryStatusIsGood = true
                case .failed:
                    model.secondaryStatus = FlowCopyResolver.text(\.location?.frontageFailed, default: "That photo did not upload. You can continue without it.")
                    model.secondaryStatusIsGood = false
                }
            }
        }
        formModel = model
        runner.surfacePresented(kind: currentKind, action: currentAction)

        let host = UIHostingController(rootView: FormScreen(model: model, brandColor: USColors.primary, branding: runner.brandingHeader) { [weak self] in
            self?.submitLocation()
        })
        host.modalPresentationStyle = .fullScreen
        runner.presenter.present(host, animated: true)

        #if canImport(CoreLocation)
        // One burst per step, from a fresh fixer. It reports the best fix so
        // far each time it improves, so submitting early still sends a
        // position. The updates are bound to this step's model.
        let fixer = LocationFixer()
        locationFixer = fixer
        fixer.start(timeoutMs: spec.maxWaitMs, accuracyTargetM: spec.accuracyTargetM) { [weak self, weak model] update in
            guard let self, let model, self.formModel === model else { return }
            self.locationFix = update.fix
            model.statusLine = LocationCapture.statusText(
                for: update.state, accuracyM: update.fix?.accuracyM, approximate: update.approximate
            )
            model.statusIsGood = (update.state == .ready)
        }
        #else
        model.statusLine = LocationCapture.statusText(for: .unavailable)
        #endif
    }

    func submitLocation() {
        guard let model = formModel, let spec = locationSpec, !model.isBusy else { return }
        var clientErrors: [String: String] = [:]
        var descriptors: [String: Any] = [:]
        for field in model.fields {
            let raw = model.rawValue(for: field)
            if let err = field.validationError(for: raw) {
                clientErrors[field.key] = err
            } else {
                descriptors[field.key] = field.coerced(raw)
            }
        }
        if !clientErrors.isEmpty {
            model.errors = clientErrors
            return
        }
        model.errors = [:]

        let upload = frontageUpload
        if LocationCapture.shouldAskForFrontage(
            required: spec.requireFrontagePhoto,
            hasPhoto: upload?.documentId != nil,
            uploading: upload?.isUploading ?? false,
            alreadyAsked: frontageAsked
        ) {
            // Ask once. The next Continue goes through without the photo.
            frontageAsked = true
            model.secondaryStatus = "Please add a photo of the building. To go on without it, tap Continue again."
            model.secondaryStatusIsGood = false
            return
        }
        model.isBusy = true

        Task {
            // A photo still uploading is waited for (bounded), with the form
            // busy, so tapping Continue early does not drop it, and the form
            // says what it is waiting for.
            if upload?.isUploading == true {
                model.secondaryStatus = UploadCopyText.waiting
                model.secondaryStatusIsGood = false
            }
            let frontageDocumentId = await upload?.settle()
            // An error screen or the end of the run took the surface away
            // while we waited.
            guard formModel === model else { return }

            // Whatever the burst holds at this moment is what we send: the
            // best fix so far, or none. We do not wait for it to finish: the
            // subject has decided they are ready, and holding them for
            // CoreLocation would be the blocking behaviour this surface
            // exists to avoid.
            let inputs = LocationCapture.buildInputs(
                fix: locationFix,
                descriptors: descriptors,
                frontageDocumentId: frontageDocumentId
            )
            await runner.advance(inputs: inputs, intercept: nil, beforeRender: nil)
            // Still this step's surface: the server rejected the input and
            // runner.render() refreshed the errors. Otherwise runner.render() has already
            // taken it down.
            if formModel === model { model.isBusy = false }
        }
    }

    /// Stops the burst and the photo upload and forgets the step's location
    /// state. Called when the run moves on, when an error screen replaces the
    /// surface, and when the runner finishes.
    func endLocationCapture() {
        #if canImport(CoreLocation)
        locationFixer?.cancel()
        locationFixer = nil
        checkInCollector?.cancel()
        checkInCollector = nil
        doorCollector?.cancel()
        doorCollector = nil
        #endif
        doorPicker = nil
        frontageUpload?.cancel()
        frontageUpload = nil
        frontagePicker = nil
        frontageAsked = false
        locationSpec = nil
        locationFix = nil
    }

    /// Records a consent grant made on our own screen (PR-1). Never blocks
    /// the step: a failure is logged and the capture goes on, because the
    /// explanation was shown either way and the server keeps its own gate.
    func recordConsent(_ purpose: AddressConsent.Purpose) {
        consentGate.start(purpose)
    }

    /// Grants in flight, awaited before a check-in or door advance.
    lazy var consentGate: ConsentGate = { [client = runner.client] in
        ConsentGate { purpose in try await client.recordAddressConsent(purpose) }
    }()

    nonisolated static let consentNotSaved = "We couldn't save your consent. Check your connection and try again."

    // MARK: - Address surface (address_capture_v1)

    func presentAddress(spec: AddressCaptureSpec) {
        // runner.render() has already taken down any surface that is not this step's,
        // so a model here is this step's own: a re-render after invalid_input.
        if let model = addressModel {
            model.applyServerErrors(runner.fieldErrors)
            return
        }
        // Typed entry, map search (MapKit, AC-13), or both.
        guard spec.offersTypedEntry || spec.offersMapSearch else {
            runner.presentUnsupported(kind: "capture:address")
            return
        }
        let client = runner.client
        let model = AddressCaptureModel(
            spec: spec,
            asksHereNow: runner.client.capabilities.contains(AddressCapability.locationV1),
            sdkVersion: UseSense.version,
            dependencies: AddressCaptureModel.Dependencies(
                loadProfile: { try await client.addressProfile(country: $0) },
                loadRegions: { country, parent, query in
                    try await client.addressRegions(country: country, parent: parent, query: query)
                },
                recordConsent: { [weak self] in self?.recordConsent(AddressConsent.claim) },
                submit: { [weak self] inputs in self?.submitAddress(inputs) },
                cancel: { [weak self] in
                    self?.runner.tearDownSurface { Task { await self?.runner.cancelRun() } }
                },
                mapSearch: spec.offersMapSearch ? MapKitAddressSearch() : nil
            )
        )
        if !runner.fieldErrors.isEmpty { model.errors = runner.fieldErrors }
        addressModel = model
        runner.surfacePresented(kind: currentKind, action: currentAction)
        let host = UIHostingController(rootView: AddressCaptureScreen(model: model, brandColor: USColors.primary, branding: runner.brandingHeader))
        host.modalPresentationStyle = .fullScreen
        runner.presenter.present(host, animated: true)
    }

    func submitAddress(_ inputs: [String: Any]) {
        guard let model = addressModel else { return }
        Task {
            // A yes to "Are you there now?" is answered by the server with the
            // frozen `location` capture, which presentLocation renders.
            await runner.advance(inputs: inputs, intercept: nil, beforeRender: nil)
            if addressModel === model { model.isBusy = false }
        }
    }

    // MARK: - Check-in (check_in_v1)

    /// Our explanation first (PR-3), then the burst, then the existing face
    /// capture. No system prompt appears during the capture: the location
    /// prompt, if any, is answered before the face primer opens.
    func presentCheckIn(spec: CheckInCaptureSpec) {
        let host = UIHostingController(rootView: CaptureExplanationView(
            title: "Check in at your address",
            message: "This takes about 10 seconds: a quick location reading, then a selfie.",
            // Whose address this is, from the action, before the selfie.
            bullets: CheckInCapture.explanationBullets(area: spec.subjectArea, region: spec.subjectRegion, operatorName: spec.operatorName),
            primaryTitle: "Start check-in",
            secondaryTitle: "Cancel",
            brandColor: USColors.primary,
            branding: runner.brandingHeader,
            illustration: CaptureExplanationView.checkInArt,
            note: takeRefusalNotice(),
            onPrimary: { [weak self] in self?.startCheckIn(spec: spec) },
            onSecondary: { [weak self] in
                self?.runner.presenter.dismiss(animated: false) { Task { await self?.runner.cancelRun() } }
            }
        ))
        host.modalPresentationStyle = .fullScreen
        runner.presenter.present(host, animated: true)
    }

    func takeRefusalNotice() -> String? {
        defer { refusalNotice = nil; runner.fieldErrors = [:] }
        return refusalNotice
    }

    func startCheckIn(spec: CheckInCaptureSpec) {
        recordConsent(AddressConsent.checkIn)
        let burstId = CheckInCapture.newBurstId()
        #if canImport(CoreLocation)
        checkInCollector?.cancel()
        let collector = LocationBurstCollector()
        checkInCollector = collector
        collector.start(timeoutMs: spec.maxWaitMs, accuracyTargetM: nil)
        #endif
        runner.presenter.dismiss(animated: false) { [weak self] in
            guard let self else { return }
            runner.showSpinner(message: "Checking your location")
            Task {
                #if canImport(CoreLocation)
                await self.waitForLocationAnswer(collector)
                // Location refused or off: no selfie for a check-in that
                // cannot count. Settings first, then the person tries again.
                if let block = CheckInCapture.locationBlock(state: collector.lastUpdate?.state, sampled: collector.sampled) {
                    collector.cancel()
                    if self.checkInCollector === collector { self.checkInCollector = nil }
                    self.runner.hideSpinner()
                    self.presentCheckInLocationBlocked(block, spec: spec)
                    return
                }
                #endif
                self.runner.hideSpinner()
                self.runner.presentFaceCapture(toolId: spec.toolId, purpose: CheckInCapture.purpose) { [weak self] sessionId in
                    self?.submitCheckIn(sessionId: sessionId, burstId: burstId, spec: spec)
                }
            }
        }
    }

    func presentCheckInLocationBlocked(_ block: CheckInCapture.LocationBlock, spec: CheckInCaptureSpec) {
        UIAccessibility.post(notification: .announcement, argument: block.message)
        let host = UIHostingController(rootView: CaptureExplanationView.checkInLocationBlocked(block, branding: runner.brandingHeader) { [weak self] in
            self?.runner.presenter.dismiss(animated: false) { self?.presentCheckIn(spec: spec) }
        })
        host.modalPresentationStyle = .fullScreen
        runner.presenter.present(host, animated: true)
    }

    #if canImport(CoreLocation)
    /// Waits until the location permission prompt (if one is up) has been
    /// answered, so the face primer never opens under it. Bounded: a prompt
    /// left unanswered does not hold the check-in.
    func waitForLocationAnswer(_ collector: LocationBurstCollector, timeoutS: TimeInterval = 30) async {
        let deadline = Date().addingTimeInterval(timeoutS)
        while Date() < deadline {
            if collector.finished { return }
            if let state = collector.lastUpdate?.state, state != .awaitingPermission, state != .idle { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
    #endif

    func submitCheckIn(sessionId: String, burstId: String, spec: CheckInCaptureSpec) {
        let waitMs = spec.maxWaitMs
        runner.showSpinner(message: "Sending your check-in")
        Task {
            var readings: [LocationReading] = []
            var burstEndedAt = Date()
            #if canImport(CoreLocation)
            if let collector = checkInCollector {
                // The burst has been running through the selfie, so this is
                // usually immediate; it never waits past the burst's budget.
                readings = await collector.settle(timeoutNs: UInt64(waitMs) * 1_000_000)
                collector.cancel()
                // Aged against the burst's own end, not this submit: a
                // selfie can take longer than the contract's 60 seconds.
                burstEndedAt = collector.endedAt ?? burstEndedAt
            }
            checkInCollector = nil
            #endif
            // The server decides the result (SDK-34) and answers with the run,
            // the result at the top level as `check_in`. Its words are shown
            // before the run moves on.
            // D1: an App Attest assertion over this burst and this selfie,
            // with the action's nonce, or the newest one if it expired while
            // the person was busy. Without one the check-in still goes.
            // Finding the nonce (a re-read of the run if it expired) runs
            // inside the attestation's deadline.
            let client = runner.client
            // The assertion and the request it signs under the attestor's
            // gate, so a batch never overtakes it (counter order).
            await CheckInAttestor.shared.beginSend()
            let inputs = await CheckInAttestor.shared.attach(
                to: CheckInCapture.buildInputs(sessionId: sessionId, burstId: burstId, readings: readings, burstEndedAt: burstEndedAt),
                nonce: {
                    await CheckInAttestation.runNonce(spec, now: Date()) {
                        (try? await client.get())?.pendingCheckIn
                    }
                },
                scope: "window:\(spec.windowId ?? "run")",
                register: { keyId, attestation in try await client.registerAppAttestKey(keyId: keyId, attestation: attestation) }
            )
            // The grant's POST must be answered before the check-in is sent.
            guard await self.consentGate.ensure(AddressConsent.checkIn) else {
                runner.hideSpinner()
                self.refusalNotice = Self.consentNotSaved
                self.presentCheckIn(spec: spec)
                await CheckInAttestor.shared.endSend()
                return
            }
            await runner.advance(
                inputs: inputs,
                intercept: refusal(AddressConsent.checkIn),
                beforeRender: { [weak self] next, proceed in
                    guard let self, let result = next.checkIn else { return proceed() }
                    self.presentCheckInResult(result, then: proceed)
                }
            )
            await CheckInAttestor.shared.endSend()
        }
    }

    /// The server's words for the check-in, then the run moves on. Never a
    /// verdict of the client's own (SDK-34).
    func presentCheckInResult(_ result: CheckInResult, then proceed: @escaping () -> Void) {
        runner.hideSpinner()
        UIAccessibility.post(notification: .announcement, argument: result.message)
        let host = UIHostingController(rootView: CaptureExplanationView(
            title: "Check-in",
            message: result.message,
            bullets: [],
            primaryTitle: FlowCopyResolver.text(\.buttons?.continue, default: "Continue"),
            secondaryTitle: nil,
            brandColor: USColors.primary,
            branding: runner.brandingHeader,
            onPrimary: { [weak self] in self?.runner.presenter.dismiss(animated: false) { proceed() } },
            onSecondary: nil
        ))
        host.modalPresentationStyle = .fullScreen
        if runner.presenter.presentedViewController != nil {
            runner.presenter.dismiss(animated: false) { [weak self] in self?.runner.presenter.present(host, animated: true) }
        } else {
            runner.presenter.present(host, animated: true)
        }
    }

    // MARK: - Background observation setup (residency_observation_v1)

    /// Set while the observation setup is on screen, so a re-render never
    /// starts it twice.
    var observationSetupUp = false

    /// Spec 8.6: setup in stages on our own screens, then the setup call;
    /// then the run hands back with state pending and outcome
    /// awaiting_observation (SDK-39).
    func presentObservation(spec: ObservationActionSpec) {
        #if canImport(CoreLocation) && canImport(UserNotifications)
        guard !observationSetupUp else { return }
        observationSetupUp = true
        let runtime = ObservationRuntime.shared
        let screens = ObservationSetupScreenModel(profile: spec.profile, branding: runner.brandingHeader)
        let host = UIHostingController(rootView: ObservationSetupView(model: screens))
        host.modalPresentationStyle = .fullScreen
        let client = runner.client
        let base = runner.options.apiBaseURL
        let gate = consentGate
        let flow = ObservationSetupFlow(
            spec: spec,
            source: SystemObservationPermissions(motion: runtime.motion, device: runtime.device),
            present: { await screens.show($0) },
            recordConsent: { purpose in
                gate.start(purpose)
                return await gate.ensure(purpose)
            },
            callSetup: { try await client.observationSetup(body: $0) },
            startMonitoring: { runtime.startForSetup() },
            adopt: { answer, activity in
                runtime.adopt(answer, apiBaseURL: base)
                runtime.setActivityConsent(activity, windowId: answer.window.windowId)
            },
            device: ObservationSetupFlow.deviceInfo(),
            capabilities: ObservationCapability.announced(
                motionAvailable: runtime.motion?.isAvailable ?? false, wifiEntitled: ObservationRuntime.wifiEntitled
            )
        )
        // Section 2: the run's attested app, before the setup call.
        flow.registerKey = { await CheckInAttestor.shared.registerForRun { try await client.registerAppAttestKey(keyId: $0, attestation: $1) } }
        flow.showWorking = { screens.showWorking() }
        runner.hideSpinner()
        runner.presenter.present(host, animated: true)
        Task { @MainActor in
            let outcome = await flow.run()
            self.observationSetupUp = false
            switch outcome {
            case .awaitingObservation:
                guard let view = self.runner.currentView else { return }
                let result = FlowRunResult(flowRunId: view.id, state: .pending, outcome: nil, awaitingObservation: true)
                self.runner.presenter.dismiss(animated: false) { self.runner.finish(.success(result)) }
            case .ended:
                self.runner.presenter.dismiss(animated: false) { Task { await self.runner.load() } }
            case .abandoned:
                self.runner.presenter.dismiss(animated: false) {
                    self.runner.presentTerminalError(FlowError(code: .networkUnavailable, message: "Observation setup did not finish"))
                }
            }
        }
        #else
        runner.presentUnsupported(kind: "capture:observation")
        #endif
    }

    // MARK: - Agent visit (visit_v1)

    /// One screen (AV-21): when you're usually there, what to expect and
    /// what booking shares, on the form screen. Booking records the
    /// `address.agent_visit` grant through the run's consents route before
    /// the answer; "Another way" sends the choice alone.
    func presentVisit(spec: VisitCaptureSpec) {
        // The visit form is held as `formModel` (one form surface at a time).
        if let model = formModel {
            model.errors = runner.fieldErrors
            model.isBusy = false
            return
        }
        let model = FormModel(fields: spec.fields, serverErrors: runner.fieldErrors)
        model.title = spec.title
        model.subtitle = spec.subtitle
        formModel = model
        runner.surfacePresented(kind: currentKind, action: currentAction)
        let host = FormScreen.host(model, branding: runner.brandingHeader) { [weak self, weak model] in
            guard let self, let model, !model.isBusy else { return }
            let read = spec.read(values: model.values, booleans: model.booleans)
            model.errors = read.errors
            guard let inputs = read.inputs else { return }
            model.isBusy = true
            model.statusLine = nil
            Task { @MainActor in
                if inputs["visit_choice"] as? String != "other" {
                    self.consentGate.start(spec.consent)
                    guard await self.consentGate.ensure(spec.consent) else {
                        model.isBusy = false
                        model.statusLine = Self.consentNotSaved
                        return
                    }
                }
                await self.runner.advance(inputs: inputs, intercept: nil, beforeRender: nil)
                if self.formModel === model { model.isBusy = false }
            }
        }
        host.modalPresentationStyle = .fullScreen
        runner.presenter.present(host, animated: true)
    }

    /// AV-21 "Change or cancel" on the run's visit routes; the run is read
    /// again after a change.
    func presentVisitChange(_ visitId: String, over presenter: UIViewController) {
        let client = runner.client
        let sheet = VisitChangeSheet.make(canChange: true, send: { try await client.visitPost(visitId, $0, body: $1) },
                                          done: { [weak self] _, failure in
                                              if failure == nil { Task { await self?.runner.load() } }
                                              return false
                                          }, dismiss: { [weak presenter] in presenter?.dismiss(animated: true) })
        presenter.present(FormScreen.host(sheet.model, onContinue: sheet.onContinue), animated: true)
    }

    // MARK: - Door photos (door_photo_v1)

    func presentDoorPhoto(spec: DoorPhotoCaptureSpec) {
        if let model = doorModel {
            model.isBusy = false
            model.error = runner.fieldErrors.isEmpty ? nil : runner.fieldErrors.values.sorted().joined(separator: " ")
            return
        }
        // Phase 2b: the scan first when offered, once per step; whatever
        // it ends with, the step is read again and photos follow if needed.
        let step = runner.currentView?.cursorStepId ?? ""
        if doorScanStep != step, UseSenseDoorScan.offers(spec.scan), let provider = UseSenseDoorScan.provider {
            doorScanStep = step
            runner.hideSpinner()
            provider.scan(from: runner.presenter, scan: spec.scan ?? Data(), run: runner.client, window: nil) { [weak self] _ in Task { await self?.runner.load() } }
            return
        }
        let model = DoorPhotoModel(spec: spec)
        doorModel = model
        runner.surfacePresented(kind: currentKind, action: currentAction)
        let host = UIHostingController(rootView: DoorPhotoScreen(
            model: model,
            brandColor: USColors.primary,
            branding: runner.brandingHeader,
            onExplained: { [weak self, weak model] in
                guard let self, let model else { return }
                // `address.door_capture` is asked before the camera opens.
                self.recordConsent(AddressConsent.doorCapture)
                if let error = self.doorCameraError() {
                    self.noDoorCamera(error, model: model)
                    return
                }
                model.showsExplanation = false
                self.presentDoorCamera()
            },
            onDecline: { [weak self] in
                self?.runner.tearDownSurface { Task { await self?.runner.cancelRun() } }
            },
            onTakePhoto: { [weak self] in self?.presentDoorCamera() },
            onContinue: { [weak self] in self?.submitDoorPhotos() }
        ))
        host.modalPresentationStyle = .fullScreen
        runner.presenter.present(host, animated: true)
    }

    /// The step the door scan already ran for.
    var doorScanStep: String?

    /// The camera, if it can be used now; otherwise the reason it cannot,
    /// which the door step's intro then offers to continue without.
    func doorCameraError() -> DoorPhotoCapture.CameraError? {
        DoorPhotoCapture.cameraError(
            sourceAvailable: UIImagePickerController.isSourceTypeAvailable(.camera),
            authorization: AVCaptureDevice.authorizationStatus(for: .video)
        )
    }

    /// The in-app camera only (DR-15: no gallery), with the framing guidance
    /// and the location accuracy over it (DR-16).
    func presentDoorCamera() {
        guard let model = doorModel, model.canTakeMore else { return }
        if let error = doorCameraError() {
            noDoorCamera(error, model: model)
            return
        }
        let presenter = runner.presenter.usTopPresenter
        if presenter is UIImagePickerController { return }

        let overlay = DoorCameraOverlay(frame: presenter.view.bounds)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        #if canImport(CoreLocation)
        // Display only: the accuracy shown in the camera. Each photo's own
        // burst starts at the shutter (below).
        doorCollector?.cancel()
        let display = LocationBurstCollector()
        doorCollector = display
        display.onUpdate = { [weak overlay] update in overlay?.setAccuracy(update) }
        display.start(timeoutMs: DoorPhotoCapture.cameraBurstMs, accuracyTargetM: nil)
        #endif

        let coordinator = DoorPickerCoordinator()
        coordinator.onPick = { [weak self, weak model] image, shutterAt in
            guard let self, let model, self.doorModel === model else { return }
            self.takeDoorPhoto(image, shutterAt: shutterAt, into: model)
        }
        coordinator.onEnd = { [weak self, weak coordinator, weak model] in
            guard let self else { return }
            if self.doorPicker === coordinator { self.doorPicker = nil }
            #if canImport(CoreLocation)
            display.cancel()
            #endif
            // The camera was refused in the system prompt: no photo can be
            // taken, so the intro offers to go on without one.
            if let model, self.doorModel === model, let error = self.doorCameraError() {
                self.noDoorCamera(error, model: model)
            }
        }
        doorPicker = coordinator

        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraDevice = UIImagePickerController.isCameraDeviceAvailable(.rear) ? .rear : .front
        picker.cameraOverlayView = overlay
        picker.delegate = coordinator
        picker.presentationController?.delegate = coordinator
        presenter.present(picker, animated: true)
    }

    func noDoorCamera(_ error: DoorPhotoCapture.CameraError, model: DoorPhotoModel) {
        model.cameraError = error
        if model.taken.isEmpty { model.showsExplanation = true }
        model.setStatus(
            error == .denied
                ? "Camera access is off for this app. You can continue without photos, or allow the camera in Settings."
                : "The camera is not available on this device. You can continue without photos.",
            good: false
        )
    }

    /// One photo: its own burst from the shutter (up to 10 s) while it
    /// uploads, at 960 px, quality 80, no EXIF. Only the document id and a
    /// small preview are kept; nothing is written to disk. The photo goes in
    /// the thumbnail tray at once and uploads in the background (UPLOAD-v1):
    /// the person can take the next one while it sends.
    func takeDoorPhoto(_ image: UIImage, shutterAt: Date, into model: DoorPhotoModel) {
        let item = UploadItem(kind: .doorPhoto)
        item.thumbnail = DoorPhotoCapture.thumbnail(image)
        model.group.append(item)
        item.onRetake = { [weak self, weak model, weak item] in
            if let item { model?.removeItem(item) }
            self?.presentDoorCamera()
        }
        guard let data = DoorPhotoCapture.encode(image) else {
            item.set(.needsRetake(reason: "unreadable", message: "That photo could not be used. Please take it again."))
            return
        }
        item.totalBytes = Int64(data.count)
        let base64 = data.base64EncodedString()
        let burstId = CheckInCapture.newBurstId()
        #if canImport(CoreLocation)
        // The burst starts at the shutter, not at "Use Photo": what the
        // camera's own burst saw since the shutter counts, and a fresh burst
        // covers whatever is left of the 10 seconds.
        let seenInCamera = doorCollector?.log ?? []
        let remainingMs = DoorPhotoCapture.remainingBurstMs(shutterAt: shutterAt, now: Date())
        let burst: LocationBurstCollector? = remainingMs > 0 ? LocationBurstCollector() : nil
        burst?.start(timeoutMs: remainingMs, accuracyTargetM: nil)
        #endif
        // The photo's readings, once its burst ends (awaited by every try).
        let readingsTask = Task { @MainActor () -> (readings: [LocationReading], endedAt: Date) in
            var endedAt = shutterAt.addingTimeInterval(DoorPhotoCapture.burstWindowS)
            var readings: [LocationReading] = []
            #if canImport(CoreLocation)
            if let burst {
                _ = await burst.settle(timeoutNs: UInt64(remainingMs) * 1_000_000)
                burst.cancel()
                endedAt = min(endedAt, burst.endedAt ?? endedAt)
            }
            readings = DoorPhotoCapture.readings(seenInCamera + (burst?.log ?? []), shutterAt: shutterAt)
            #endif
            return (readings, endedAt)
        }
        let client = runner.client
        let send: () -> Void = { [weak self, weak model, weak item] in
            guard let item else { return }
            item.task = Task { @MainActor [weak self, weak model] in
                var result: FlowsClient.UploadDocumentResponse?
                var failure: Error?
                do {
                    result = try await client.uploadDocument(
                        data: base64, mimeType: "image/jpeg", side: "single",
                        documentType: DoorPhotoCapture.documentType, captureMethod: "camera", item: item
                    )
                } catch is CancellationError {
                    return
                } catch {
                    failure = error
                }
                let burst = await readingsTask.value
                guard let self, let model, self.doorModel === model, model.group.items.contains(where: { $0 === item }) else { return }
                if let result, result.status != "failed" {
                    item.markDone(resultId: result.documentId)
                    model.add(DoorPhotoModel.Taken(
                        thumbnail: item.thumbnail ?? UIImage(),
                        photo: DoorPhotoCapture.Photo(documentId: result.documentId, capturedAt: shutterAt, burstId: burstId,
                                                      readings: burst.readings, burstEndedAt: burst.endedAt),
                        seen: DoorPhotoCapture.seen(result.vision),
                        itemId: item.id
                    ))
                } else if let result {
                    item.set(.needsRetake(reason: result.reason ?? "unreadable",
                                          message: result.message ?? "That photo did not upload. Please take it again."))
                } else if let failure {
                    item.set(UploadItem.failureState(for: failure, noun: item.noun, words: DoorPhotoCapture.visionRefusal))
                }
            }
        }
        item.onRetry = { [weak item] in item?.reset(); send() }
        send()
    }

    func submitDoorPhotos() {
        guard let model = doorModel, model.canContinue else { return }
        model.error = nil
        Task {
            // Only Continue waits for photos still sending, and says so.
            if model.group.hasInFlight {
                model.waitingForUploads = true
                await model.group.waitUntilSettled()
                model.waitingForUploads = false
                guard doorModel === model, model.canContinue else { return }
            }
            model.isBusy = true
            let inputs = DoorPhotoCapture.buildInputs(model.photos, cameraError: model.photos.isEmpty ? model.cameraError : nil)
            // Photos need the grant recorded first (an answer with
            // camera_error and no photos does not).
            if !model.photos.isEmpty, !(await consentGate.ensure(AddressConsent.doorCapture)) {
                model.error = Self.consentNotSaved
                model.isBusy = false
                return
            }
            // The server may add `door: {...}` at the top level once its
            // vision service exists; until then there is none and the run
            // simply moves on.
            await runner.advance(inputs: inputs, intercept: refusal(AddressConsent.doorCapture), beforeRender: nil)
            if doorModel === model { model.isBusy = false }
        }
    }

    /// Presents the picker for a frontage photo and uploads whatever comes back.
    ///
    /// The location form is already presented by the runner, and UIKit drops a
    /// `present` issued by a controller that is presenting something else
    /// ("Attempt to present ... which is already presenting"). So the picker
    /// goes up from the top of the presentation chain: the form.
    ///
    /// The picker has its own delegate object, so a frontage pick can never be
    /// handled as a document upload and no flag can be left set when the
    /// picker is cancelled, swiped away, or never appears.
    func presentFrontagePicker() {
        guard locationSpec != nil, let upload = frontageUpload, formModel?.isBusy != true else { return }
        let presenter = runner.presenter.usTopPresenter
        // Already up (a double tap).
        if presenter is UIImagePickerController { return }

        let coordinator = FrontagePickerCoordinator()
        coordinator.onPick = { [weak self, weak upload] image, captureMethod in
            // `upload` belongs to the step the picker was opened on. If that
            // step has ended it is cancelled and ignores this.
            guard let self, let upload else { return }
            self.uploadFrontagePhoto(image, captureMethod: captureMethod, into: upload)
        }
        coordinator.onEnd = { [weak self, weak coordinator] in
            if let self, self.frontagePicker === coordinator { self.frontagePicker = nil }
        }
        frontagePicker = coordinator

        let picker = UIImagePickerController()
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        // The dwelling, not the subject.
        if picker.sourceType == .camera { picker.cameraDevice = .rear }
        picker.delegate = coordinator
        picker.presentationController?.delegate = coordinator
        presenter.present(picker, animated: true)
    }

    /// The controller a new modal can be presented from: the last one in
    /// `root`'s presentation chain that is not on its way out.
    static func topPresenter(from root: UIViewController) -> UIViewController {
        var top = root
        while let next = top.presentedViewController, !next.isBeingDismissed {
            top = next
        }
        return top
    }

    /// Uploads a frontage photo into the step's `FrontagePhotoUpload`, which
    /// holds the id for the pending submit.
    ///
    /// Every failure path leaves the subject able to continue. A photo that
    /// will not upload is one piece of evidence lighter, never a failed step:
    /// failing here would throw away a completed position capture to protect a
    /// supporting artefact. The server stores a `frontage` upload and nothing
    /// more: it is never read as an ID document and never drives the run.
    func uploadFrontagePhoto(_ image: UIImage, captureMethod: String, into upload: FrontagePhotoUpload) {
        // The inline card (UPLOAD-v1): the photo, its bytes, then checking.
        let item = UploadItem(kind: .frontagePhoto)
        item.thumbnail = UploadImagePrep.thumbnail(image)
        item.set(.preparing)
        formModel?.secondaryUpload = item
        item.onRetake = { [weak self] in self?.presentFrontagePicker() }
        guard let prepared = UploadImagePrep.prepare(image, kind: .frontagePhoto) else {
            item.set(.needsRetake(reason: "unreadable", message: "That photo could not be used. Please take it again."))
            upload.markFailed()
            return
        }
        item.totalBytes = Int64(prepared.data.count)
        let encoded = prepared.data.base64EncodedString()
        let client = runner.client
        let send: () -> Void = { [weak upload, weak item] in
            guard let upload, let item else { return }
            upload.start {
                try await Self.sendFrontage(client: client, encoded: encoded, captureMethod: captureMethod, item: item)
            }
        }
        item.onRetry = { [weak item] in item?.reset(); send() }
        send()
    }

    /// One frontage upload, with the item's last state set from the answer.
    static func sendFrontage(client: FlowsClient, encoded: String, captureMethod: String, item: UploadItem) async throws -> FlowsClient.UploadDocumentResponse {
        do {
            let response = try await client.uploadDocument(
                data: encoded, mimeType: "image/jpeg", side: "single",
                documentType: "frontage", captureMethod: captureMethod, item: item
            )
            if response.status == "failed" {
                await MainActor.run {
                    item.set(.needsRetake(reason: response.reason ?? "unreadable",
                                          message: response.message ?? "That photo did not upload. Please take it again."))
                }
            } else {
                await MainActor.run { item.markDone(resultId: response.documentId) }
            }
            return response
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            await MainActor.run { item.set(UploadItem.failureState(for: error, noun: item.noun, words: DoorPhotoCapture.visionRefusal)) }
            throw error
        }
    }
}
#endif
