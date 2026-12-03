#if canImport(UIKit) && canImport(SafariServices)
import UIKit
import SwiftUI
import SafariServices
import VisionKit
import AVFoundation

/// Drives a Flow Run end to end. One state machine; one of four surfaces
/// rendered per parked action (face / document / form / consent). Mirrors the
/// web SDK's FlowRunner state machine so the subject UX is identical across
/// platforms.
///
/// Face capture wiring lands in slice 5a-2: the existing UseSenseSession
/// expects token-exchange to mint its credentials, while Flows hands the
/// runner pre-minted session credentials from /init-session. Adding the
/// session-injection seam is the focused follow-up; today the runner
/// surfaces FlowError.unsupportedAction for face steps with a clear hint.
final class FlowsRunnerViewController: UIViewController, UIImagePickerControllerDelegate, UINavigationControllerDelegate, VNDocumentCameraViewControllerDelegate {
    private let client: FlowsClient
    private let options: RunFlowOptions
    private let completion: (Result<FlowRunResult, FlowError>) -> Void

    private var view_: FlowRunView?
    /// Branded loader (FlowLoadingView) hosted over the runner: between steps and
    /// during document upload. Typed so its message can be updated in place.
    private var loadingHost: UIHostingController<FlowLoadingView>?
    private var contentContainer: UIView!
    private var safari: SFSafariViewController?
    /// Per-field server validation errors from the last advance(). Keyed on
    /// FormField.key. Cleared on the next successful advance.
    private var fieldErrors: [String: String] = [:]
    /// Tracks whether we have opened the info action's external URL so the
    /// primary CTA changes copy and the next tap advances.
    private var infoOpenURLPresented = false
    /// The branded form surface, while a captureForm step is on screen. Reused
    /// across server invalid_input re-renders so the subject's input is preserved.
    private var formModel: FormModel?
    /// Location capture state. Held on the controller rather than in the form
    /// model so the position and the descriptors stay separable: they are
    /// different evidence classes and the scorer weighs them apart.
    private var locationSpec: LocationCaptureSpec?
    private var locationFix: LocationFix?
    /// The step's frontage photo upload. One per location step, cancelled when
    /// the step ends, so a late upload cannot write onto the next step.
    private var frontageUpload: FrontagePhotoUpload?
    /// Delegate of the frontage picker while it is up (the picker holds its
    /// delegate weakly). Separate from the document picker's delegate.
    private var frontagePicker: FrontagePickerCoordinator?
    /// Continue has already asked once for a required frontage photo.
    private var frontageAsked = false
    /// Which step the form surface on screen was built for. See `FormSurface`.
    private var formSurfaceKey: FormSurface.Key?
    #if canImport(CoreLocation)
    private var locationFixer: LocationFixer?
    /// The check-in's burst, running while the face capture is up.
    private var checkInCollector: LocationBurstCollector?
    /// The door camera's burst, one per camera session.
    private var doorCollector: LocationBurstCollector?
    #endif
    /// The address capture surface's answers, while it is on screen.
    private var addressModel: AddressCaptureModel?
    /// The visit screens' answers, while they are on screen.
    private var visitModel: FormModel?
    /// The door photo surface's photos, while it is on screen.
    private var doorModel: DoorPhotoModel?
    /// Delegate of the door camera while it is up.
    private var doorPicker: DoorPickerCoordinator?
    private weak var formHost: UIViewController?
    /// Guards re-presenting the id_number surface on a re-render.
    private var idNumberPresented = false
    /// Guards re-presenting the terminal result surface on a re-render.
    private var resultPresented = false
    /// The nonce of the Device Trust step already submitted, so a re-render
    /// never posts the same step twice.
    private var submittedDeviceNonce: String?
    /// One re-read for a device step that arrived without a nonce.
    private var reloadedForDeviceNonce = false
    /// Bounded re-read while the run is live but has nothing for the device to
    /// do. Before this the runner showed its spinner forever.
    private var pollTask: Task<Void, Never>?
    static var stepPollInterval: TimeInterval = 2
    static var stepPollBudget: TimeInterval = 90
    /// Guards re-presenting the terminal error surface.
    private var terminalErrorPresented = false
    /// Set once the host's completion has been called; later calls are no-ops.
    private var didFinish = false
    /// Unsupported action kinds already reported, so a retry that lands on the
    /// same kind does not report it again.
    private var reportedUnsupportedKinds: Set<String> = []

    init(options: RunFlowOptions, completion: @escaping (Result<FlowRunResult, FlowError>) -> Void) {
        self.options = options
        self.client = FlowsClient(flowRunId: options.flowRunId, sdkToken: options.sdkToken, apiBaseURL: options.apiBaseURL)
        self.completion = completion
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    deinit { CaptureBrandSeed.flowRunActive = false }

    /// The face step's init-session `branding` (the layer under the run view's).
    private var initSessionBranding: ServerBranding?

    override func viewDidLoad() {
        super.viewDidLoad()
        // Seed the appearance + copy resolvers with the SDK-init layer immediately
        // so the first loading surface is already themed and worded; the server
        // layer is merged in once the run loads (see applyResolved*).
        CaptureBrandSeed.flowRunActive = true
        applyResolvedAppearance(server: nil)
        applyResolvedCopy(server: nil)
        view.backgroundColor = .systemBackground
        installScaffold()
        Task { await refreshAndDrive() }
    }

    /// Merge the SDK-init appearance (options.appearance, highest priority) over
    /// the server-delivered branding.appearance, with the server's flat
    /// `branding.primary_color` folded in as the lowest-priority colour, and
    /// publish the result to the resolver, which re-themes USColors / the brand
    /// font ramp / button shape for every surface. Also forces the runner's
    /// interface style when the appearance pins `mode` to light or dark.
    ///
    /// Precedence (mirrors web FlowRunner.tsx + Android FlowsActivity.mergedAppearance):
    ///   SDK-init appearance
    ///     > server appearance (branding.appearance)
    ///       > server flat primary_color (branding.primary_color)
    ///         > built-in default
    /// The flat colour is GUARDED: it only folds in when neither the SDK-init
    /// layer nor the server appearance already set `colors.primary`, so an
    /// operator who configures a full appearance keeps that exact palette.
    private func applyResolvedAppearance(server: FlowAppearance?) {
        // Lowest-priority colour layer from the server's flat primary_color.
        // Web guards on `branding.primary_color` being truthy; on iOS the field
        // is non-optional and defaults to the built-in `#4F7CFF`, so folding the
        // default is a no-op anyway. The load-bearing guard is the one matching
        // web/Android: only apply when no higher layer pinned `colors.primary`.
        let legacyServerColor: FlowAppearance? = {
            guard options.appearance?.colors?.primary == nil,
                  server?.colors?.primary == nil,
                  let flat = view_?.branding?.primaryColor,
                  !flat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            return FlowAppearance(colors: AppearanceColors(primary: flat))
        }()
        // BRAND-v1 6: the face step's init-session `branding` is a fallback
        // layer below the run view's branding.
        let runLayer = FlowAppearance.merge(high: server, low: legacyServerColor)
        let serverLayer = FlowAppearance.merge(high: runLayer, low: initSessionBranding?.resolvedAppearance)
        let merged = FlowAppearance.merge(high: options.appearance, low: serverLayer)
        USTrace.log(BrandingResolver.describeSources(code: options.appearance, dashboard: serverLayer, dashboardLabel: "flow"))
        FlowAppearanceResolver.set(merged)
        FlowCopyResolver.setDisplayName(view_?.branding?.displayName ?? initSessionBranding?.displayName)
        switch merged?.mode ?? .auto {
        case .light: overrideUserInterfaceStyle = .light
        case .dark:  overrideUserInterfaceStyle = .dark
        case .auto:  overrideUserInterfaceStyle = .unspecified
        }
    }

    /// Merge the SDK-init copy (options.copy, highest priority) over the
    /// server-delivered branding.copy and publish it to the resolver, which the
    /// parity screens read for every subject-facing string. Mirrors
    /// applyResolvedAppearance; presentation only.
    private func applyResolvedCopy(server: FlowCopy?) {
        let serverLayer = FlowCopy.merge(high: server, low: initSessionBranding?.copy)
        let merged = FlowCopy.merge(high: options.copy, low: serverLayer)
        FlowCopyResolver.set(merged)
    }

    // MARK: - Driver

    private func refreshAndDrive() async {
        await load()
        guard let view = view_ else { return }
        // Auto-advance freshly created runs to the first interactive step.
        if view.state == .pending && view.pendingAction == nil {
            await advance(inputs: [:])
        }
    }

    private func load() async {
        showSpinner()
        do {
            let next = try await client.get()
            view_ = next
            applyResolvedAppearance(server: next.branding?.appearance)
            applyResolvedCopy(server: next.branding?.copy)
            render()
        } catch let e as FlowError {
            presentTerminalError(e)
        } catch {
            presentTerminalError(FlowError(code: .unknown, message: error.localizedDescription))
        }
    }

    /// `beforeRender`, when given, sees the new run view first and calls
    /// `proceed` to render it (the check-in shows its result in between).
    private func advance(
        inputs: [String: Any],
        refusable: AddressConsent.Purpose? = nil,
        beforeRender: ((FlowRunView, @escaping () -> Void) -> Void)? = nil
    ) async {
        USTrace.log("flows advance inputs=\(inputs.keys.sorted())")
        showSpinner()
        do {
            let next = try await client.advance(inputs: inputs)
            view_ = next
            applyResolvedAppearance(server: next.branding?.appearance)
            applyResolvedCopy(server: next.branding?.copy)
            fieldErrors = [:]
            if let beforeRender {
                beforeRender(next) { [weak self] in self?.render() }
            } else {
                render()
            }
        } catch let e as FlowError where refusable != nil && CheckInRefusal.notice(for: e) != nil {
            // A check-in or door try the server refused (consent_required,
            // session_invalid, session_used, window_ended): nothing was
            // recorded. Read the run again and stay on the step with a notice;
            // a check-in takes a new face session.
            if e.serverCode == CheckInRefusal.consentRequired, let purpose = refusable { consentGate.forget(purpose) }
            await recoverFromRefusal(notice: CheckInRefusal.notice(for: e) ?? "")
        } catch let e as FlowError where e.code == .invalidInput {
            // Inline per-field errors; do not terminate the run.
            fieldErrors = e.details
            render()
        } catch let e as FlowError {
            presentTerminalError(e)
        } catch {
            presentTerminalError(FlowError(code: .unknown, message: error.localizedDescription))
        }
    }

    /// The notice for the check-in step after a refused try, shown once.
    private var refusalNotice: String?

    private func recoverFromRefusal(notice: String) async {
        refusalNotice = notice
        fieldErrors = ["refusal": notice]
        UIAccessibility.post(notification: .announcement, argument: notice)
        if let next = try? await client.get() { view_ = next }
        hideSpinner()
        if presentedViewController != nil, doorModel == nil {
            dismiss(animated: false) { [weak self] in self?.render() }
        } else {
            render()
        }
    }

    private func cancelRun() async {
        do {
            let next = try await client.cancel()
            view_ = next
            render()
        } catch let e as FlowError {
            finish(.failure(e))
        } catch {
            finish(.failure(FlowError(code: .unknown, message: error.localizedDescription)))
        }
    }

    // MARK: - Render

    private func render() {
        USTrace.log("flows render: state=\(String(describing: view_?.state)) pendingAction=\(String(describing: view_?.pendingAction))")
        guard let view = view_ else { return }
        if terminalErrorPresented { return }
        hideSpinner()
        // Terminal: show the branded result screen, then deliver the result when
        // the subject taps Continue. Subject-initiated exits (cancel / abandon)
        // close immediately with no result screen.
        switch view.state {
        case .cancelled, .abandoned:
            stopPolling()
            finish(.success(FlowRunResult(flowRunId: view.id, state: view.state, outcome: view.outcome)))
            return
        default: break
        }
        // A form or location surface that is up belongs to one step. If the
        // run is no longer on that step, take the surface down before anything
        // else is presented, then render again.
        let nextKey = view.isSettled ? nil : FormSurface.key(for: view.pendingAction, stepId: view.cursorStepId)
        switch FormSurface.decide(current: surfaceIsUp ? formSurfaceKey : nil, next: nextKey) {
        case .replace, .dismiss:
            tearDownFormSurface { [weak self] in self?.render() }
            return
        case .none, .present, .reuse:
            break
        }
        // Completed / errored, or held for a human reviewer. The server sends a
        // review hold as state `awaiting_review` WITH pending action
        // `await_review`; either one ends the person's part, so show "under
        // review" rather than waiting on a reviewer behind a spinner.
        if view.isSettled {
            stopPolling()
            presentResult(for: view)
            return
        }
        guard let action = view.pendingAction else {
            showSpinner()
            startPollingForAction()
            return
        }
        stopPolling()
        switch action {
        case .captureFace(let toolId):
            presentFaceCapture(toolId: toolId)
        case .captureDocument(let category, let documentTypes, let issuingCountries, let camera, let captureMethods):
            presentDocumentFlow(
                category: category,
                documentTypes: documentTypes,
                issuingCountries: issuingCountries,
                camera: camera,
                methods: captureMethods
            )
        case .captureForm(let fields):
            presentForm(fields: fields)
        case .captureLocation(let spec):
            presentLocation(spec: spec)
        case .captureIdNumber(let idTypes):
            presentIdNumber(idTypes: idTypes)
        case .captureAddress(let spec):
            presentAddress(spec: spec)
        case .captureCheckIn(let spec):
            presentCheckIn(spec: spec)
        case .captureDoorPhoto(let spec):
            presentDoorPhoto(spec: spec)
        case .captureObservation(let spec):
            presentObservation(spec: spec)
        case .captureVisit(let spec):
            presentVisit(spec: spec)
        case .captureDevice(_, let nonce):
            runDeviceStep(nonce: nonce)
        case .info(let info):
            installInfo(info)
        case .redirectToConsent(let url):
            presentConsent(url: url)
        case .awaitReview:
            // Covered by isSettled above; kept so the switch stays exhaustive.
            stopPolling()
            presentResult(for: view)
        case .unsupported(let kind):
            presentUnsupported(kind: kind)
        }
    }

    /// A pending action this SDK version cannot render. Show the error screen
    /// with Try again (a re-read of the run) instead of nothing. The failure
    /// reaches the host once, as `unsupported_action`, when the person closes.
    private func presentUnsupported(kind: String) {
        if reportedUnsupportedKinds.insert(kind).inserted {
            USTrace.log("flows unsupported pendingAction.kind=\(kind)")
        }
        presentTerminalError(FlowError(code: .unsupportedAction, message: "Unsupported pendingAction.kind: \(kind)"))
    }

    /// Presents the branded terminal result screen (success / under review /
    /// not verified) mapped from the run outcome, and reports the result only
    /// once the subject taps Continue — mirroring the hosted run page.
    private func presentResult(for view: FlowRunView) {
        if resultPresented { return }
        resultPresented = true
        let kind: FlowResultView.Kind
        switch view.endScreen {
        case .success:     kind = .success
        case .review:      kind = .review
        case .notVerified: kind = .notVerified
        }
        let result = view.settledResult
        let doneTitle = FlowCopyResolver.text(\.buttons?.continue, default: "Done")
        var screen = FlowResultView(kind: kind, continueTitle: doneTitle, onContinue: { [weak self] in
            guard let self else { return }
            // Tear down the result surface, then the runner, then report.
            self.dismiss(animated: true) { self.finish(.success(result)) }
        }, branding: brandingHeader)
        let host = UIHostingController(rootView: screen)
        // Phase 4: "This is wrong" on an address step's review or reject.
        if let claimId = view.disputeClaimId {
            let client = self.client
            let name = view.branding?.displayName
            screen.onWrong = { [weak host] in
                guard let host else { return }
                AddressModule.presentDispute(over: host, operatorName: name) { body in
                    var b = body
                    b["claim_id"] = claimId
                    return try await client.openDispute(b)
                }
            }
            host.rootView = screen
        }
        if let visitId = view.openVisitId {
            screen.onVisit = { [weak self, weak host] in
                guard let self, let host else { return }
                self.presentVisitChange(visitId, over: host)
            }
            host.rootView = screen
        }
        host.modalPresentationStyle = .fullScreen
        present(host, animated: true)
    }

    private func finish(_ result: Result<FlowRunResult, FlowError>) {
        // Guard against double-callback if a network error and a terminal
        // state both fire — the first wins, subsequent calls are no-ops.
        if didFinish { return }
        didFinish = true
        endLocationCapture()
        let cb = completion
        // Clear the per-run appearance + copy so a subsequent run (or any other
        // SDK surface) starts from the built-in tokens / copy rather than this
        // run's theme.
        FlowAppearanceResolver.reset()
        FlowCopyResolver.reset()
        CaptureBrandSeed.flowRunActive = false
        dismiss(animated: true) {
            cb(result)
        }
    }

    /// The org lockup shown at the top of each surface, honouring the resolved
    /// appearance: the logo URL (appearance.logo.url, else server branding) and
    /// placement (`none` suppresses the header). Returns nil when there is no
    /// branding to show or placement is `none`.
    private var brandingHeader: USBrandingHeader? {
        let placement = FlowAppearanceResolver.logoPlacement
        if placement == AppearanceLogo.Placement.none { return nil }
        let logoURL = FlowAppearanceResolver.logoURL ?? view_?.branding?.logoURL
        let displayName = view_?.branding?.displayName
        if logoURL == nil && displayName == nil { return nil }
        return USBrandingHeader(displayName: displayName, logoURL: logoURL)
    }

    // MARK: - Fail-safe

    /// The run is live but parked on nothing the device can act on (a server
    /// step still settling). Re-read it on an interval; if nothing changes
    /// within the budget, end in a retryable error instead of a spinner.
    private func startPollingForAction() {
        guard pollTask == nil else { return }
        let interval = Self.stepPollInterval
        let budget = Self.stepPollBudget
        pollTask = Task { [weak self] in
            let deadline = Date().addingTimeInterval(budget)
            while Date() < deadline {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { return }
                guard let self else { return }
                guard let next = try? await self.client.get() else { continue }
                if Task.isCancelled { return }
                self.view_ = next
                if next.pendingAction != nil || next.isSettled {
                    self.pollTask = nil
                    self.applyResolvedAppearance(server: next.branding?.appearance)
                    self.applyResolvedCopy(server: next.branding?.copy)
                    self.render()
                    return
                }
            }
            guard let self, !Task.isCancelled else { return }
            self.pollTask = nil
            self.presentTerminalError(FlowError(
                code: .runTimeout,
                message: "The run did not move on within \(Int(budget))s."
            ))
        }
    }

    private func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// The face capture's error, carried into the Flow taxonomy with the SDK's
    /// own code kept as the displayed reference.
    static func flowError(fromCapture err: UseSenseError) -> FlowError {
        let code: FlowError.Code
        switch err.code {
        case .captureTimeout: code = .captureTimeout
        case .uploadTimeout: code = .uploadTimeout
        default: code = .providerUnavailable
        }
        return FlowError(code: code, message: err.message, serverCode: err.code.rawValue)
    }

    /// Subject-facing copy for a terminal error. Never the raw message, which
    /// can be a decoder or transport string.
    static func subjectMessage(for error: FlowError) -> String {
        switch error.code {
        case .networkUnavailable:
            return "We couldn't reach the verification service. Check your connection and try again."
        case .tokenExpired, .tokenInvalid:
            return "This verification link is no longer valid. Please start again from the app."
        case .captureTimeout:
            return UseSenseErrorCode.captureTimeout.userMessage
        case .uploadTimeout:
            return UseSenseErrorCode.uploadTimeout.userMessage
        case .runTimeout:
            return "This step is taking longer than expected. Please try again."
        case .permissionDenied:
            return "Camera access is needed to continue. Allow it in Settings, then try again."
        case .unsupportedAction:
            return FlowCopyResolver.text(\.errors?.unsupportedStep, default: "This step could not be shown here. Try again, or come back later.")
        default:
            return FlowCopyResolver.text(\.errors?.providerUnavailable, default: "Verification is temporarily unavailable. Please try again.")
        }
    }

    /// A system failure ends here: a branded screen with the reason, a stable
    /// code, "Try again" (a clean re-read of the run, which re-presents the
    /// parked step) when it can help, and "Close", which reports the failure to
    /// the host. It replaces the old behaviour of closing the runner at once,
    /// which to the subject looked like the SDK ejecting them.
    private func presentTerminalError(_ error: FlowError) {
        guard !terminalErrorPresented else { return }
        terminalErrorPresented = true
        stopPolling()
        hideSpinner()
        let retry: (() -> Void)? = error.isRetryable ? { [weak self] in self?.retryAfterTerminalError() } : nil
        let host = UIHostingController(rootView: FlowErrorView(
            title: FlowCopyResolver.text(\.errors?.generic, default: "Something went wrong"),
            message: Self.subjectMessage(for: error),
            retryTitle: retry == nil ? nil : FlowCopyResolver.text(\.buttons?.tryAgain, default: "Try again"),
            onRetry: retry,
            branding: brandingHeader,
            code: error.displayCode,
            secondaryTitle: "Close",
            onSecondary: { [weak self] in
                guard let self else { return }
                self.dismiss(animated: false) { self.finish(.failure(error)) }
            }
        ))
        host.modalPresentationStyle = .fullScreen
        // Whatever surface is up (primer, form, id entry) goes first: UIKit
        // drops a present issued over a controller that is presenting.
        formModel = nil
        addressModel = nil
        doorModel = nil
        visitModel = nil
        formHost = nil
        formSurfaceKey = nil
        endLocationCapture()
        idNumberPresented = false
        if presentedViewController != nil {
            dismiss(animated: false) { [weak self] in self?.present(host, animated: true) }
        } else {
            present(host, animated: true)
        }
    }

    private func retryAfterTerminalError() {
        dismiss(animated: true) { [weak self] in
            guard let self else { return }
            self.terminalErrorPresented = false
            self.submittedDeviceNonce = nil
            self.reloadedForDeviceNonce = false
            self.infoOpenURLPresented = false
            Task { await self.refreshAndDrive() }
        }
    }

    // MARK: - Surfaces

    // MARK: - ID number surface (branded)

    private func presentIdNumber(idTypes: [IdTypeSpec]) {
        // Avoid re-presenting on a re-render; the modal stays until submit.
        if idNumberPresented { return }
        idNumberPresented = true
        let options = idTypes.map {
            IdTypeOption(value: $0.value, label: $0.label, hint: $0.hint, field: $0.field, maxLength: $0.maxLength, numeric: $0.numeric)
        }
        let host = UIHostingController(rootView: IdNumberView(idTypes: options, brandColor: USColors.primary, branding: brandingHeader) { [weak self] idType, field, value in
            guard let self else { return }
            self.idNumberPresented = false
            // Mirror the hosted page: advance({ id_type, [field]: value }).
            self.dismiss(animated: false) {
                Task { await self.advance(inputs: ["id_type": idType, field: value]) }
            }
        })
        host.modalPresentationStyle = .fullScreen
        present(host, animated: true)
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
    private func presentLocation(spec: LocationCaptureSpec) {
        // render() has already taken down any surface that is not this step's,
        // so a model here is this step's own: a re-render after invalid_input.
        if let model = formModel {
            model.errors = fieldErrors
            model.isBusy = false
            return
        }
        endLocationCapture()
        locationSpec = spec

        let model = FormModel(fields: spec.descriptorFields, serverErrors: fieldErrors)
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
                    model.secondaryStatus = "Adding your photo..."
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
        formSurfaceKey = FormSurface.key(for: .captureLocation(spec: spec), stepId: view_?.cursorStepId)

        let host = UIHostingController(rootView: FormScreen(model: model, brandColor: USColors.primary, branding: brandingHeader) { [weak self] in
            self?.submitLocation()
        })
        host.modalPresentationStyle = .fullScreen
        formHost = host
        present(host, animated: true)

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

    private func submitLocation() {
        guard let model = formModel, let spec = locationSpec, !model.isBusy else { return }
        var clientErrors: [String: String] = [:]
        var descriptors: [String: Any] = [:]
        for field in model.fields {
            let raw = model.rawValue(for: field)
            if let err = validate(field: field, raw: raw) {
                clientErrors[field.key] = err
            } else {
                descriptors[field.key] = coerce(field: field, raw: raw)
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
            // busy, so tapping Continue early does not drop it.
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
            await advance(inputs: inputs)
            // Still this step's surface: the server rejected the input and
            // render() refreshed the errors. Otherwise render() has already
            // taken it down.
            if formModel === model { model.isBusy = false }
        }
    }

    /// Stops the burst and the photo upload and forgets the step's location
    /// state. Called when the run moves on, when an error screen replaces the
    /// surface, and when the runner finishes.
    private func endLocationCapture() {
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

    /// Takes the form or location surface down (and anything presented over
    /// it), then calls `completion`. A new surface can only be presented once
    /// the old one is gone: UIKit drops a present from a controller that is
    /// already presenting.
    private func tearDownFormSurface(_ completion: @escaping () -> Void) {
        endLocationCapture()
        formModel = nil
        addressModel = nil
        doorModel = nil
        visitModel = nil
        formHost = nil
        formSurfaceKey = nil
        if presentedViewController != nil {
            dismiss(animated: false, completion: completion)
        } else {
            completion()
        }
    }

    /// True while a surface that holds the customer's answers is presented
    /// (form, location, address, door photos). See `FormSurface`.
    private var surfaceIsUp: Bool {
        formModel != nil || addressModel != nil || doorModel != nil || visitModel != nil
    }

    /// Records a consent grant made on our own screen (PR-1). Never blocks
    /// the step: a failure is logged and the capture goes on, because the
    /// explanation was shown either way and the server keeps its own gate.
    private func recordConsent(_ purpose: AddressConsent.Purpose) {
        consentGate.start(purpose)
    }

    /// Grants in flight, awaited before a check-in or door advance.
    private lazy var consentGate: ConsentGate = { [client] in
        ConsentGate { purpose in try await client.recordAddressConsent(purpose) }
    }()

    static let consentNotSaved = "We couldn't save your consent. Check your connection and try again."

    // MARK: - Address surface (address_capture_v1)

    private func presentAddress(spec: AddressCaptureSpec) {
        // render() has already taken down any surface that is not this step's,
        // so a model here is this step's own: a re-render after invalid_input.
        if let model = addressModel {
            model.applyServerErrors(fieldErrors)
            return
        }
        // Map search is not built (AC-13). A step that offers nothing else
        // cannot be completed here.
        guard spec.offersTypedEntry else {
            presentUnsupported(kind: "capture:address")
            return
        }
        let client = self.client
        let model = AddressCaptureModel(
            spec: spec,
            asksHereNow: client.capabilities.contains(FlowRunnerCapability.locationV1),
            sdkVersion: UseSenseAPIClient.sdkVersion,
            dependencies: AddressCaptureModel.Dependencies(
                loadProfile: { try await client.addressProfile(country: $0) },
                loadRegions: { country, parent, query in
                    try await client.addressRegions(country: country, parent: parent, query: query)
                },
                recordConsent: { [weak self] in self?.recordConsent(AddressConsent.claim) },
                submit: { [weak self] inputs in self?.submitAddress(inputs) },
                cancel: { [weak self] in
                    self?.tearDownFormSurface { Task { await self?.cancelRun() } }
                }
            )
        )
        if !fieldErrors.isEmpty { model.errors = fieldErrors }
        addressModel = model
        formSurfaceKey = FormSurface.key(for: .captureAddress(spec: spec), stepId: view_?.cursorStepId)
        let host = UIHostingController(rootView: AddressCaptureScreen(model: model, brandColor: USColors.primary, branding: brandingHeader))
        host.modalPresentationStyle = .fullScreen
        formHost = host
        present(host, animated: true)
    }

    private func submitAddress(_ inputs: [String: Any]) {
        guard let model = addressModel else { return }
        Task {
            // A yes to "Are you there now?" is answered by the server with the
            // frozen `location` capture, which presentLocation renders.
            await advance(inputs: inputs)
            if addressModel === model { model.isBusy = false }
        }
    }

    // MARK: - Check-in (check_in_v1)

    /// Our explanation first (PR-3), then the burst, then the existing face
    /// capture. No system prompt appears during the capture: the location
    /// prompt, if any, is answered before the face primer opens.
    private func presentCheckIn(spec: CheckInCaptureSpec) {
        let host = UIHostingController(rootView: CaptureExplanationView(
            title: "Check in at your address",
            message: "This takes about 10 seconds: a quick location reading, then a selfie.",
            // Whose address this is, from the action, before the selfie.
            bullets: CheckInCapture.explanationBullets(area: spec.subjectArea, region: spec.subjectRegion, operatorName: spec.operatorName),
            primaryTitle: "Start check-in",
            secondaryTitle: "Cancel",
            brandColor: USColors.primary,
            branding: brandingHeader,
            note: takeRefusalNotice(),
            onPrimary: { [weak self] in self?.startCheckIn(spec: spec) },
            onSecondary: { [weak self] in
                self?.dismiss(animated: false) { Task { await self?.cancelRun() } }
            }
        ))
        host.modalPresentationStyle = .fullScreen
        present(host, animated: true)
    }

    private func takeRefusalNotice() -> String? {
        defer { refusalNotice = nil; fieldErrors = [:] }
        return refusalNotice
    }

    private func startCheckIn(spec: CheckInCaptureSpec) {
        recordConsent(AddressConsent.checkIn)
        let burstId = CheckInCapture.newBurstId()
        #if canImport(CoreLocation)
        checkInCollector?.cancel()
        let collector = LocationBurstCollector()
        checkInCollector = collector
        collector.start(timeoutMs: spec.maxWaitMs, accuracyTargetM: nil)
        #endif
        dismiss(animated: false) { [weak self] in
            guard let self else { return }
            self.showSpinner(message: "Checking your location")
            Task {
                #if canImport(CoreLocation)
                await self.waitForLocationAnswer(collector)
                // Location refused or off: no selfie for a check-in that
                // cannot count. Settings first, then the person tries again.
                if let block = CheckInCapture.locationBlock(state: collector.lastUpdate?.state, sampled: collector.sampled) {
                    collector.cancel()
                    if self.checkInCollector === collector { self.checkInCollector = nil }
                    self.hideSpinner()
                    self.presentCheckInLocationBlocked(block, spec: spec)
                    return
                }
                #endif
                self.hideSpinner()
                self.presentFaceCapture(toolId: spec.toolId, purpose: CheckInCapture.purpose) { [weak self] sessionId in
                    self?.submitCheckIn(sessionId: sessionId, burstId: burstId, spec: spec)
                }
            }
        }
    }

    private func presentCheckInLocationBlocked(_ block: CheckInCapture.LocationBlock, spec: CheckInCaptureSpec) {
        UIAccessibility.post(notification: .announcement, argument: block.message)
        let host = UIHostingController(rootView: CaptureExplanationView.checkInLocationBlocked(block, branding: brandingHeader) { [weak self] in
            self?.dismiss(animated: false) { self?.presentCheckIn(spec: spec) }
        })
        host.modalPresentationStyle = .fullScreen
        present(host, animated: true)
    }

    #if canImport(CoreLocation)
    /// Waits until the location permission prompt (if one is up) has been
    /// answered, so the face primer never opens under it. Bounded: a prompt
    /// left unanswered does not hold the check-in.
    private func waitForLocationAnswer(_ collector: LocationBurstCollector, timeoutS: TimeInterval = 30) async {
        let deadline = Date().addingTimeInterval(timeoutS)
        while Date() < deadline {
            if collector.finished { return }
            if let state = collector.lastUpdate?.state, state != .awaitingPermission, state != .idle { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
    #endif

    private func submitCheckIn(sessionId: String, burstId: String, spec: CheckInCaptureSpec) {
        let waitMs = spec.maxWaitMs
        showSpinner(message: "Sending your check-in")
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
            let client = self.client
            // The assertion and the request it signs under the attestor's
            // gate, so a batch never overtakes it (counter order).
            await CheckInAttestor.shared.beginSend()
            let inputs = await CheckInAttestor.shared.attach(
                to: CheckInCapture.buildInputs(sessionId: sessionId, burstId: burstId, readings: readings, burstEndedAt: burstEndedAt),
                nonce: {
                    await CheckInAttestation.runNonce(spec, now: Date()) {
                        guard let view = try? await client.get(), case .captureCheckIn(let fresh)? = view.pendingAction else { return nil }
                        return fresh
                    }
                },
                scope: "window:\(spec.windowId ?? "run")",
                register: { keyId, attestation in try await client.registerAppAttestKey(keyId: keyId, attestation: attestation) }
            )
            // The grant's POST must be answered before the check-in is sent.
            guard await self.consentGate.ensure(AddressConsent.checkIn) else {
                self.hideSpinner()
                self.refusalNotice = Self.consentNotSaved
                self.presentCheckIn(spec: spec)
                await CheckInAttestor.shared.endSend()
                return
            }
            await advance(
                inputs: inputs,
                refusable: AddressConsent.checkIn,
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
    private func presentCheckInResult(_ result: CheckInResult, then proceed: @escaping () -> Void) {
        hideSpinner()
        UIAccessibility.post(notification: .announcement, argument: result.message)
        let host = UIHostingController(rootView: CaptureExplanationView(
            title: "Check-in",
            message: result.message,
            bullets: [],
            primaryTitle: FlowCopyResolver.text(\.buttons?.continue, default: "Continue"),
            secondaryTitle: nil,
            brandColor: USColors.primary,
            branding: brandingHeader,
            onPrimary: { [weak self] in self?.dismiss(animated: false) { proceed() } },
            onSecondary: nil
        ))
        host.modalPresentationStyle = .fullScreen
        if presentedViewController != nil {
            dismiss(animated: false) { [weak self] in self?.present(host, animated: true) }
        } else {
            present(host, animated: true)
        }
    }

    // MARK: - Background observation setup (residency_observation_v1)

    /// Set while the observation setup is on screen, so a re-render never
    /// starts it twice.
    private var observationSetupUp = false

    /// Spec 8.6: setup in stages on our own screens, then the setup call;
    /// then the run hands back with state pending and outcome
    /// awaiting_observation (SDK-39).
    private func presentObservation(spec: ObservationActionSpec) {
        #if canImport(CoreLocation) && canImport(UserNotifications)
        guard !observationSetupUp else { return }
        observationSetupUp = true
        let runtime = ObservationRuntime.shared
        let screens = ObservationSetupScreenModel(profile: spec.profile, branding: brandingHeader)
        let host = UIHostingController(rootView: ObservationSetupView(model: screens))
        host.modalPresentationStyle = .fullScreen
        let client = self.client
        let base = options.apiBaseURL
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
        hideSpinner()
        present(host, animated: true)
        Task { @MainActor in
            let outcome = await flow.run()
            self.observationSetupUp = false
            switch outcome {
            case .awaitingObservation:
                guard let view = self.view_ else { return }
                var result = FlowRunResult(flowRunId: view.id, state: .pending, outcome: nil)
                result.awaitingObservation = true
                self.dismiss(animated: false) { self.finish(.success(result)) }
            case .ended:
                self.dismiss(animated: false) { Task { await self.load() } }
            case .abandoned:
                self.dismiss(animated: false) {
                    self.presentTerminalError(FlowError(code: .networkUnavailable, message: "Observation setup did not finish"))
                }
            }
        }
        #else
        presentUnsupported(kind: "capture:observation")
        #endif
    }

    // MARK: - Agent visit (visit_v1)

    /// One screen (AV-21): when you're usually there, what to expect and
    /// what booking shares, on the form screen. Booking records the
    /// `address.agent_visit` grant through the run's consents route before
    /// the answer; "Another way" sends the choice alone.
    private func presentVisit(spec: VisitCaptureSpec) {
        if let model = visitModel {
            model.errors = fieldErrors
            model.isBusy = false
            return
        }
        let model = FormModel(fields: spec.fields, serverErrors: fieldErrors)
        model.title = spec.title
        model.subtitle = spec.subtitle
        visitModel = model
        formSurfaceKey = FormSurface.key(for: .captureVisit(spec: spec), stepId: view_?.cursorStepId)
        let host = FormScreen.host(model, branding: brandingHeader) { [weak self, weak model] in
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
                await self.advance(inputs: inputs)
                if self.visitModel === model { model.isBusy = false }
            }
        }
        host.modalPresentationStyle = .fullScreen
        formHost = host
        present(host, animated: true)
    }

    /// AV-21 "Change or cancel": new days and a band on the visit form, or
    /// cancel, on the run's visit routes. The answer is said on the screen;
    /// Continue then closes it, and the run is read again.
    private func presentVisitChange(_ visitId: String, over presenter: UIViewController) {
        let spec = VisitCaptureSpec.change()
        let model = FormModel(fields: spec.fields)
        model.title = FlowCopyResolver.text(help: "address.visit.change", "Change or cancel the visit")
        model.subtitle = FlowCopyResolver.text(help: "address.visit.change_body", "Tick the days you're usually there, or cancel the visit.")
        let client = self.client
        let send = { [weak self, weak model] (suffix: String, body: [String: Any]) in
            guard let model, !model.isBusy else { return }
            model.isBusy = true
            Task { @MainActor in
                var failure: Error?
                do { _ = try await client.visitPost(visitId, suffix, body: body) } catch { failure = error }
                model.statusLine = VisitCaptureSpec.changeAnswer(failure, cancelled: suffix == "cancel")
                model.statusIsGood = failure == nil
                model.isBusy = false
                AccessibilityAnnouncer.announce(model.statusLine ?? "")
                if failure == nil { await self?.load() }
            }
        }
        model.secondaryAction = FormModel.SecondaryAction(title: FlowCopyResolver.text(help: "address.visit.cancel", "Cancel the visit")) { send("cancel", [:]) }
        let host = FormScreen.host(model) { [weak model, weak presenter] in
            guard let model, !model.isBusy else { return }
            if model.statusIsGood { return presenter?.dismiss(animated: true) ?? () }
            let read = spec.read(values: model.values, booleans: model.booleans)
            model.errors = read.errors
            if let inputs = read.inputs { send("availability", VisitCaptureSpec.availability(inputs)) }
        }
        presenter.present(host, animated: true)
    }

    // MARK: - Door photos (door_photo_v1)

    private func presentDoorPhoto(spec: DoorPhotoCaptureSpec) {
        if let model = doorModel {
            model.isBusy = false
            model.error = fieldErrors.isEmpty ? nil : fieldErrors.values.sorted().joined(separator: " ")
            return
        }
        // Phase 2b: the scan first when offered, once per step; whatever
        // it ends with, the step is read again and photos follow if needed.
        let step = view_?.cursorStepId ?? ""
        if doorScanStep != step, UseSenseDoorScan.offers(spec.scan), let provider = UseSenseDoorScan.provider {
            doorScanStep = step
            hideSpinner()
            provider.scan(from: self, scan: spec.scan ?? Data(), run: client, window: nil) { [weak self] _ in Task { await self?.load() } }
            return
        }
        let model = DoorPhotoModel(spec: spec)
        doorModel = model
        formSurfaceKey = FormSurface.key(for: .captureDoorPhoto(spec: spec), stepId: view_?.cursorStepId)
        let host = UIHostingController(rootView: DoorPhotoScreen(
            model: model,
            brandColor: USColors.primary,
            branding: brandingHeader,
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
                self?.tearDownFormSurface { Task { await self?.cancelRun() } }
            },
            onTakePhoto: { [weak self] in self?.presentDoorCamera() },
            onContinue: { [weak self] in self?.submitDoorPhotos() }
        ))
        host.modalPresentationStyle = .fullScreen
        formHost = host
        present(host, animated: true)
    }

    /// The step the door scan already ran for.
    private var doorScanStep: String?

    /// The camera, if it can be used now; otherwise the reason it cannot,
    /// which the door step's intro then offers to continue without.
    private func doorCameraError() -> DoorPhotoCapture.CameraError? {
        DoorPhotoCapture.cameraError(
            sourceAvailable: UIImagePickerController.isSourceTypeAvailable(.camera),
            authorization: AVCaptureDevice.authorizationStatus(for: .video)
        )
    }

    /// The in-app camera only (DR-15: no gallery), with the framing guidance
    /// and the location accuracy over it (DR-16).
    private func presentDoorCamera() {
        guard let model = doorModel, model.canTakeMore else { return }
        if let error = doorCameraError() {
            noDoorCamera(error, model: model)
            return
        }
        let presenter = Self.topPresenter(from: self)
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

    private func noDoorCamera(_ error: DoorPhotoCapture.CameraError, model: DoorPhotoModel) {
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
    /// small preview are kept; nothing is written to disk.
    private func takeDoorPhoto(_ image: UIImage, shutterAt: Date, into model: DoorPhotoModel) {
        let thumbnail = DoorPhotoCapture.thumbnail(image)
        guard let data = DoorPhotoCapture.encode(image) else {
            model.setStatus("That photo could not be used. Please take it again.", good: false)
            return
        }
        let base64 = data.base64EncodedString()
        model.uploading = true
        model.setStatus("Adding your photo...", good: false)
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
        let client = self.client
        Task { [weak self, weak model] in
            let result: FlowsClient.UploadDocumentResponse?
            do {
                result = try await client.uploadDocument(
                    data: base64, mimeType: "image/jpeg", side: "single",
                    documentType: DoorPhotoCapture.documentType, captureMethod: "camera"
                )
            } catch {
                result = nil
            }
            var readings: [LocationReading] = []
            var burstEndedAt = shutterAt.addingTimeInterval(DoorPhotoCapture.burstWindowS)
            #if canImport(CoreLocation)
            if let burst {
                _ = await burst.settle(timeoutNs: UInt64(remainingMs) * 1_000_000)
                burst.cancel()
                burstEndedAt = min(burstEndedAt, burst.endedAt ?? burstEndedAt)
            }
            readings = DoorPhotoCapture.readings(seenInCamera + (burst?.log ?? []), shutterAt: shutterAt)
            #endif
            guard let self, let model, self.doorModel === model else { return }
            model.uploading = false
            guard let result, result.status != "failed" else {
                model.setStatus(result?.message ?? "That photo did not upload. Please take it again.", good: false)
                return
            }
            model.add(DoorPhotoModel.Taken(
                thumbnail: thumbnail,
                photo: DoorPhotoCapture.Photo(documentId: result.documentId, capturedAt: shutterAt, burstId: burstId, readings: readings, burstEndedAt: burstEndedAt)
            ))
        }
    }

    private func submitDoorPhotos() {
        guard let model = doorModel, model.canContinue else { return }
        model.isBusy = true
        model.error = nil
        let inputs = DoorPhotoCapture.buildInputs(model.photos, cameraError: model.photos.isEmpty ? model.cameraError : nil)
        Task {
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
            await advance(inputs: inputs, refusable: AddressConsent.doorCapture)
            if doorModel === model { model.isBusy = false }
        }
    }

    // MARK: - Form surface (branded)

    private func presentForm(fields: [FormField]) {
        // Re-render after a server invalid_input: refresh the existing form's
        // errors instead of re-presenting (keeps the subject's input). render()
        // has already taken down any surface that is not this step's.
        if let model = formModel {
            model.errors = fieldErrors
            model.isBusy = false
            return
        }
        let model = FormModel(fields: fields, serverErrors: fieldErrors)
        formModel = model
        formSurfaceKey = FormSurface.key(for: .captureForm(fields: fields), stepId: view_?.cursorStepId)
        let host = FormScreen.host(model, branding: brandingHeader) { [weak self] in
            self?.submitForm()
        }
        host.modalPresentationStyle = .fullScreen
        formHost = host
        present(host, animated: true)
    }

    private func submitForm() {
        guard let model = formModel else { return }
        // Client-side echo of the server validation; the server stays authoritative.
        var clientErrors: [String: String] = [:]
        var values: [String: Any] = [:]
        for field in model.fields {
            let raw = model.rawValue(for: field)
            if let err = validate(field: field, raw: raw) {
                clientErrors[field.key] = err
            } else {
                values[field.key] = coerce(field: field, raw: raw)
            }
        }
        if !clientErrors.isEmpty {
            model.errors = clientErrors
            return
        }
        model.errors = [:]
        model.isBusy = true
        Task {
            await advance(inputs: values)
            // Still this step's form: the server rejected the input and
            // render() refreshed the errors. If the run moved on (to anything,
            // another form included), render() has already taken this form
            // down before presenting what is next.
            if formModel === model { model.isBusy = false }
        }
    }

    private func validate(field: FormField, raw: Any) -> String? {
        let v = field.validators
        let isBlank: Bool = {
            if let s = raw as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return false
        }()
        if isBlank {
            return field.required ? "\(field.label ?? humanise(field.key)) is required" : nil
        }
        if let s = raw as? String, let v {
            if let pattern = v.pattern,
               let _ = try? NSRegularExpression(pattern: pattern, options: []),
               s.range(of: pattern, options: .regularExpression) == nil {
                return v.errorMessage ?? "\(field.label ?? humanise(field.key)) is not in the expected format"
            }
            if let min = v.minLength, s.count < min { return v.errorMessage ?? "Must be at least \(min) characters" }
            if let max = v.maxLength, s.count > max { return v.errorMessage ?? "Must be at most \(max) characters" }
        }
        if field.type == .number, let s = raw as? String {
            guard let n = Double(s) else { return field.validators?.errorMessage ?? "\(field.label ?? humanise(field.key)) must be a number" }
            if let min = field.validators?.minNumber, n < min { return field.validators?.errorMessage ?? "Must be at least \(min)" }
            if let max = field.validators?.maxNumber, n > max { return field.validators?.errorMessage ?? "Must be at most \(max)" }
        }
        if field.type == .date, let s = raw as? String {
            if let min = field.validators?.minString, s < min { return field.validators?.errorMessage ?? "Must be on or after \(min)" }
            if let max = field.validators?.maxString, s > max { return field.validators?.errorMessage ?? "Must be on or before \(max)" }
        }
        return nil
    }

    private func coerce(field: FormField, raw: Any) -> Any {
        switch field.type {
        case .checkbox: return raw as? Bool ?? false
        case .number:
            if let s = raw as? String, let n = Double(s) { return n }
            return raw
        default: return raw
        }
    }

    private func installInfo(_ info: InfoAction) {
        contentContainer.subviews.forEach { $0.removeFromSuperview() }
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false

        let title = UILabel()
        title.text = info.title
        title.font = .preferredFont(forTextStyle: .title1)
        title.numberOfLines = 0
        stack.addArrangedSubview(title)

        if let body = info.body, !body.isEmpty {
            let label = UILabel()
            label.text = body
            label.font = .preferredFont(forTextStyle: .body)
            label.textColor = .secondaryLabel
            label.numberOfLines = 0
            stack.addArrangedSubview(label)
        }

        for bullet in info.bullets {
            stack.addArrangedSubview(bulletRow(bullet))
        }

        let primary = UIButton(type: .system)
        let primaryTitle: String = {
            if infoOpenURLPresented && info.primary.openURL != nil { return "I'm back, continue" }
            return info.primary.label
        }()
        var primaryConfig = UIButton.Configuration.filled()
        primaryConfig.title = primaryTitle
        primaryConfig.baseBackgroundColor = UIColor(red: 0.31, green: 0.49, blue: 1.0, alpha: 1.0)
        primaryConfig.baseForegroundColor = .white
        primaryConfig.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16)
        primaryConfig.background.cornerRadius = 8
        primary.configuration = primaryConfig
        primary.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            // Open the external URL in SFSafariViewController first; advance
            // only after the subject returns (delegate dismiss → advance via
            // safariViewControllerDidFinish, which already calls advance(:)).
            if let url = info.primary.openURL, !self.infoOpenURLPresented {
                self.infoOpenURLPresented = true
                self.presentConsent(url: url)
                return
            }
            self.infoOpenURLPresented = false
            Task { await self.advance(inputs: [:]) }
        }, for: .touchUpInside)
        stack.addArrangedSubview(primary)

        if let secondary = info.secondary {
            let s = UIButton(type: .system)
            var sConfig = UIButton.Configuration.filled()
            sConfig.title = secondary.label
            sConfig.baseBackgroundColor = .secondarySystemBackground
            sConfig.baseForegroundColor = .label
            sConfig.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16)
            sConfig.background.cornerRadius = 8
            s.configuration = sConfig
            s.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                switch secondary.action {
                case .cancel:  Task { await self.cancelRun() }
                case .advance: Task { await self.advance(inputs: [:]) }
                }
            }, for: .touchUpInside)
            stack.addArrangedSubview(s)
        }

        // AV-21 Booked screen: change or cancel an open agent visit.
        if let visitId = view_?.openVisitId {
            let change = UIButton(type: .system)
            change.setTitle(FlowCopyResolver.text(help: "address.visit.change", "Change or cancel the visit"), for: .normal)
            change.titleLabel?.font = .preferredFont(forTextStyle: .body)
            change.titleLabel?.adjustsFontForContentSizeCategory = true
            change.addAction(UIAction { [weak self] _ in
                guard let self else { return }
                self.presentVisitChange(visitId, over: Self.topPresenter(from: self))
            }, for: .touchUpInside)
            stack.addArrangedSubview(change)
        }

        contentContainer.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: contentContainer.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor, constant: -24),
        ])
    }

    private func bulletRow(_ bullet: InfoBullet) -> UIView {
        let icon = UILabel()
        icon.text = Self.bulletGlyph(bullet.icon)
        icon.font = .preferredFont(forTextStyle: .body)
        icon.textAlignment = .center
        icon.widthAnchor.constraint(equalToConstant: 24).isActive = true

        let text = UILabel()
        text.text = bullet.text
        text.font = .preferredFont(forTextStyle: .callout)
        text.textColor = .label
        text.numberOfLines = 0

        let row = UIStackView(arrangedSubviews: [icon, text])
        row.axis = .horizontal
        row.spacing = 10
        row.alignment = .top
        return row
    }

    private static func bulletGlyph(_ icon: InfoBulletIcon?) -> String {
        // Single-char glyphs keep the SDK icon-library-free; unknown icons
        // render as the info dot per the contract (never block).
        switch icon {
        case .check: return "✓"
        case .shield: return "⛨"
        case .camera: return "📷"
        case .warning: return "!"
        case .info, .none: return "i"
        }
    }

    /// Device Trust: no camera, no prompt, nothing to ask the subject. Collect
    /// the device's signals and post them with the step's nonce, once per
    /// nonce. A stale nonce or an already-settled step re-reads the run.
    private func runDeviceStep(nonce: String?) {
        showSpinner(message: "Checking your device")
        guard let nonce else {
            // The server mints the nonce when the client declares the
            // capability: re-read once to pick it up, then fail clearly
            // instead of leaving the spinner up.
            switch DeviceSignalsCapability.onMissingNonce(alreadyReloaded: reloadedForDeviceNonce) {
            case .reload:
                reloadedForDeviceNonce = true
                Task { await load() }
            case .fail:
                presentTerminalError(FlowError(code: .unknown, message: DeviceSignalsCapability.missingNonceMessage))
            }
            return
        }
        guard submittedDeviceNonce != nonce else { return }
        submittedDeviceNonce = nonce
        Task {
            let signals = await DeviceTrustSignals.collect(nonce: nonce)
            do {
                let next = try await client.submitDeviceSignals(nonce: nonce, channelIntegrity: signals)
                view_ = next
                applyResolvedAppearance(server: next.branding?.appearance)
                applyResolvedCopy(server: next.branding?.copy)
                render()
            } catch let e as FlowError where DeviceSignalsCapability.needsReload(serverCode: e.serverCode) {
                await load()
            } catch let e as FlowError {
                presentTerminalError(e)
            } catch {
                presentTerminalError(FlowError(code: .unknown, message: error.localizedDescription))
            }
        }
    }

    /// `onCaptured` replaces the face step's own advance with the caller's,
    /// given the capture's session id (the check-in). Without it the face
    /// step behaves exactly as before.
    private func presentFaceCapture(toolId: String?, purpose: String? = nil, onCaptured: ((String) -> Void)? = nil) {
        USTrace.log("flows presentFaceCapture tool=\(toolId ?? "nil")")
        // Hosted parity: show the face primer first ("Take a selfie" + the do's),
        // then mint the capture session on the CTA and hand off to the existing
        // capture UI. The CTA shows progress while init-session is in flight.
        let model = FacePrimerModel()
        let primer = UIHostingController(
            rootView: FacePrimerContainer(model: model, brandColor: USColors.primary, branding: brandingHeader) { [weak self] in
                guard let self else { return }
                model.isBusy = true
                Task {
                    do {
                        // Same-device proof for a Device Trust check earlier in the run (never blocks).
                        let binding = await DeviceBinding.collect()
                        let response = try await self.client.initSession(toolId: toolId, deviceBinding: binding, purpose: purpose)
                        self.dismiss(animated: false) { self.presentCaptureViewController(with: response, onCaptured: onCaptured) }
                    } catch let e as FlowError {
                        // A failed init-session (including a response the
                        // decoder rejects) used to close the runner outright:
                        // the subject saw the SDK vanish. Show why, and offer
                        // a clean retry of the step instead.
                        self.presentTerminalError(e)
                    } catch {
                        self.presentTerminalError(FlowError(code: .unknown, message: error.localizedDescription))
                    }
                }
            }
        )
        primer.modalPresentationStyle = .fullScreen
        present(primer, animated: true)
    }

    /// Build a UseSenseSession from the /init-session response, inject the
    /// pre-minted credentials, and present the existing capture UI. The api
    /// key is a placeholder ("flow_runner") because every downstream API call
    /// the capture engine makes authenticates with the session_token set by
    /// injectHostedSessionData(...); the session-create / exchange-token paths
    /// that would need a real api key are skipped because sessionData is
    /// already populated. Environment is inherited from the flow run.
    private func presentCaptureViewController(with response: CreateSessionResponse, onCaptured: ((String) -> Void)? = nil) {
        guard let view = view_ else { return }
        // The init-session branding fills whatever the run view left unset.
        initSessionBranding = response.branding
        applyResolvedAppearance(server: view.branding?.appearance)
        applyResolvedCopy(server: view.branding?.copy)
        let endpoint = options.apiBaseURL.appendingPathComponent("v1").absoluteString
        let environment: Environment = view.environment == "sandbox" ? .sandbox : .production
        // Hand the resolved white-label down with the config. The runner's own
        // surfaces read FlowAppearanceResolver, which applyResolvedAppearance
        // has already seeded -- but the capture screens are a separate
        // presentation that colours from the flat `branding.primaryColor`
        // (EnrollmentIntroductionView and friends), and it was being handed
        // none. The subject saw the org's colour on the step primer and the
        // built-in default on the consent/loading/capture screens either side.
        // Android had the identical gap; keep the two in step.
        let resolved = FlowAppearanceResolver.current
        let config = UseSenseConfig(
            apiEndpoint: endpoint,
            apiKey: "flow_runner",
            environment: environment,
            branding: BrandingConfig(
                primaryColor: resolved?.colors?.primary,
                appearance: resolved,
                copy: FlowCopyResolver.current
            ),
            // Inside a Flow the step's own verdict is not the person's result:
            // the Flow routes on it and ends on its own screen. Showing the
            // capture's end page first told people "We couldn't verify you"
            // and then "Under review" (device test, 2026-11-21). Web already
            // skips it; the Flow's end screen is the only one.
            options: SDKOptions(showsResultScreen: false)
        )
        let session = UseSenseSession(config: config, sessionType: .enrollment)
        session.injectHostedSessionData(response)
        let captureVC = UseSenseViewController(session: session) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let decision):
                let sessionId = decision.sessionId
                if let onCaptured {
                    onCaptured(sessionId)
                    return
                }
                let identityId = decision.identityId
                var inputs: [String: Any] = ["sessionId": sessionId]
                if let id = identityId { inputs["identityId"] = id }
                Task { await self.advance(inputs: inputs) }
            case .failure(let err):
                if err.code == .userCancelled {
                    Task { await self.cancelRun() }
                } else {
                    // The step is still parked server-side: "Try again"
                    // re-reads the run and mints a fresh capture session.
                    self.presentTerminalError(Self.flowError(fromCapture: err))
                }
            }
        }
        // Report after the capture screen is gone, so the next present (the
        // result, the next step or an error) is never dropped by UIKit.
        captureVC.dismissesBeforeCallback = true
        captureVC.modalPresentationStyle = .fullScreen
        present(captureVC, animated: true)
    }

    /// Hosted parity: the operator-allowed methods are offered through the
    /// branded document primer (and a type chooser when there are multiple types),
    /// then the existing VisionKit scan / file upload. The primer's CTAs are the
    /// method choice ("Take a photo" / "Upload a file instead"), replacing the
    /// plain action sheet.
    private func presentDocumentFlow(
        category: String,
        documentTypes: [String],
        issuingCountries: [String],
        camera: String?,
        methods: [String]
    ) {
        let canScan = methods.isEmpty || methods.contains("camera")
        let canUpload = methods.isEmpty || methods.contains("upload")

        func showPrimer(docType: String?) {
            let host = UIHostingController(rootView: DocumentPrimerView(
                documentType: docType,
                categoryLabel: Self.documentCategoryLabel(category),
                issuingCountries: issuingCountries,
                allowCamera: canScan,
                allowUpload: canUpload,
                brandColor: USColors.primary,
                branding: brandingHeader,
                onPrimary: { [weak self] in
                    self?.dismiss(animated: true) {
                        if canScan { self?.launchDocumentScanner() } else { self?.presentUploadPicker() }
                    }
                },
                onSecondary: (canScan && canUpload) ? { [weak self] in
                    self?.dismiss(animated: true) { self?.presentUploadPicker() }
                } : nil
            ))
            host.modalPresentationStyle = .fullScreen
            present(host, animated: true)
        }

        if !documentTypes.isEmpty {
            let typeHost = UIHostingController(rootView: DocumentTypeSelectView(
                documentTypes: documentTypes,
                brandColor: USColors.primary,
                branding: brandingHeader,
                onContinue: { [weak self] selected in
                    self?.dismiss(animated: false) { showPrimer(docType: selected) }
                }
            ))
            typeHost.modalPresentationStyle = .fullScreen
            present(typeHost, animated: true)
        } else {
            showPrimer(docType: nil)
        }
    }

    /// Friendly category label matching the hosted page's map.
    private static func documentCategoryLabel(_ category: String) -> String {
        switch category {
        case "identity": return "identity document"
        case "proof_of_address": return "proof of address"
        case "organisation_doc": return "organisation document"
        case "tax_doc": return "tax document"
        case "invoice": return "invoice"
        default: return "document"
        }
    }

    /// Rear-camera document scan via VisionKit (edge detect, deskew). Falls back
    /// to the upload picker when scanning is unsupported.
    private func launchDocumentScanner() {
        guard VNDocumentCameraViewController.isSupported else { presentUploadPicker(); return }
        let scanner = VNDocumentCameraViewController()
        scanner.delegate = self
        present(scanner, animated: true)
    }

    /// Photo-library / file upload.
    private func presentUploadPicker() {
        let picker = UIImagePickerController()
        picker.sourceType = .photoLibrary
        picker.delegate = self
        present(picker, animated: true)
    }

    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        let image = info[.originalImage] as? UIImage
        picker.dismiss(animated: true) { [weak self] in
            guard let self, let image else { return }
            self.presentDocumentConfirm(image: image, captureMethod: "upload") { [weak self] in self?.presentUploadPicker() }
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
    private func presentFrontagePicker() {
        guard locationSpec != nil, let upload = frontageUpload, formModel?.isBusy != true else { return }
        let presenter = Self.topPresenter(from: self)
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
    private func uploadFrontagePhoto(_ image: UIImage, captureMethod: String, into upload: FrontagePhotoUpload) {
        guard let encoded = Self.encodeDocumentForUpload(image) else {
            upload.markFailed()
            return
        }
        let client = self.client
        upload.start {
            try await client.uploadDocument(
                data: encoded, mimeType: "image/jpeg", side: "single",
                documentType: "frontage", captureMethod: captureMethod
            )
        }
    }

    // MARK: - VisionKit document scanner

    func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
        let image = scan.pageCount > 0 ? scan.imageOfPage(at: 0) : nil
        controller.dismiss(animated: true) { [weak self] in
            guard let self, let image else { return }
            self.presentDocumentConfirm(image: image, captureMethod: "camera") { [weak self] in self?.launchDocumentScanner() }
        }
    }

    /// Largest decoded upload the documents endpoint accepts (5MB). Encoding
    /// targets a margin below it so the multipart/JSON envelope cannot tip a
    /// borderline capture over the edge.
    private static let documentUploadByteLimit = 5 * 1024 * 1024
    private static let documentUploadByteTarget = 4 * 1024 * 1024

    /// Longest edge kept for an uploaded document. Modern iPhone captures run
    /// 4000px+, which costs upload seconds on a mobile network without helping
    /// OCR: 2000px comfortably resolves MRZ and licence text.
    private static let documentMaxEdge: CGFloat = 2000

    /// JPEG-encode a captured document small enough for the endpoint to accept.
    ///
    /// A full-resolution VisionKit scan at quality 0.85 can exceed 5MB and be
    /// rejected outright (`payload_too_large`), which the subject experiences as
    /// an unexplained failure after they have already done the work. Downscale
    /// first, then step quality down until it fits.
    static func encodeDocumentForUpload(_ image: UIImage) -> String? {
        let scaled = downscale(image, maxEdge: documentMaxEdge)
        for quality in [CGFloat(0.85), 0.7, 0.55, 0.4] {
            guard let data = scaled.jpegData(compressionQuality: quality) else { continue }
            if data.count <= documentUploadByteTarget {
                return data.base64EncodedString()
            }
        }
        // Last resort: accept anything under the hard limit rather than fail.
        guard let fallback = scaled.jpegData(compressionQuality: 0.3),
              fallback.count <= documentUploadByteLimit else { return nil }
        return fallback.base64EncodedString()
    }

    /// Aspect-preserving downscale. Returns the original when already smaller,
    /// so an upload picked from a low-resolution file is never upscaled.
    private static func downscale(_ image: UIImage, maxEdge: CGFloat) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > maxEdge, longest > 0 else { return image }
        let ratio = maxEdge / longest
        let target = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    /// Hosted parity: confirm the captured document (preview + Use / Retake)
    /// before uploading.
    private func presentDocumentConfirm(image: UIImage, captureMethod: String, retake: @escaping () -> Void) {
        let host = UIHostingController(rootView: DocumentConfirmView(
            image: image,
            brandColor: USColors.primary,
            branding: brandingHeader,
            onUse: { [weak self] in
                self?.dismiss(animated: false) {
                    guard let base64 = Self.encodeDocumentForUpload(image) else {
                        // Encoding cannot fail for a real capture, but uploading
                        // "" would have the server reject an empty document and
                        // read to the subject as a mysterious rejection.
                        self?.presentDocumentRetry(
                            message: FlowCopyResolver.text(
                                \.errors?.documentUnreadable,
                                default: "We couldn't read that document. Please retake it."
                            )
                        )
                        return
                    }
                    self?.uploadDocument(base64: base64, captureMethod: captureMethod)
                }
            },
            onRetake: { [weak self] in self?.dismiss(animated: true) { retake() } },
            onUploadInstead: { [weak self] in self?.dismiss(animated: true) { self?.presentUploadPicker() } }
        ))
        host.modalPresentationStyle = .fullScreen
        present(host, animated: true)
    }

    func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
        // As with the photo picker: dismissing the scanner means "not this way",
        // not "abandon the verification". Fall back to the document primer so
        // the subject can pick the other capture method or try the scan again.
        controller.dismiss(animated: true) { [weak self] in self?.restartDocumentCapture() }
    }

    func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
        controller.dismiss(animated: true) { [weak self] in self?.presentUploadPicker() }
    }

    /// Upload a document (scanned or picked) and advance the run.
    private func uploadDocument(base64: String, captureMethod: String) {
        let category: String = {
            if case .captureDocument(let cat, _, _, _, _) = view_?.pendingAction { return cat }
            return "identity"
        }()
        // The confirm sheet has been dismissed; show the branded loader so the
        // subject sees upload progress instead of a blank runner (mirrors the
        // hosted page's "Submitting your document…").
        showSpinner(message: FlowCopyResolver.text(\.loading?.submittingDocument, default: "Submitting your document…"))
        Task {
            do {
                let response = try await client.uploadDocument(data: base64, mimeType: "image/jpeg", side: "single", documentType: category, captureMethod: captureMethod)
                if response.status == "failed" {
                    // Recoverable by definition: the subject still holds the
                    // document. Tearing the runner down here (as this used to)
                    // ejected them mid-flow with a half-finished run, and the
                    // host app's only move was to cancel and start over, which
                    // is what turned an upstream OCR timeout into an abandoned
                    // verification. Offer a retake inside the flow instead.
                    // 'incomplete' is neither branch: the bytes arrived cut
                    // short, so nothing upstream is wrong and the photo was
                    // never the problem. Sending the same file again is the
                    // remedy; a retake is not. Before this existed the case
                    // arrived as 'provider' and told the subject to wait out an
                    // outage that was not happening.
                    let message: String
                    switch response.reason {
                    case "provider":
                        message = FlowCopyResolver.text(\.errors?.providerUnavailable, default: "Verification is temporarily unavailable.")
                    case "incomplete":
                        message = response.message ?? FlowCopyResolver.text(
                            \.errors?.documentIncomplete,
                            default: "That image did not upload completely. Check your connection and send it again."
                        )
                    case "too_large":
                        message = response.message ?? FlowCopyResolver.text(
                            \.errors?.documentUnreadable,
                            default: "That image is too large. Please use a smaller file."
                        )
                    default:
                        message = FlowCopyResolver.text(\.errors?.documentUnreadable, default: "We couldn't read that document. Please retake it.")
                    }
                    presentDocumentRetry(message: message)
                    return
                }
                await advance(inputs: ["document_id": response.documentId])
            } catch let e as FlowError {
                presentTerminalError(e)
            } catch {
                presentTerminalError(FlowError(code: .unknown, message: error.localizedDescription))
            }
        }
    }

    func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        // Backing out of the OS photo picker is a change of mind about *how* to
        // supply the document, not about the verification. Returning to the
        // document primer keeps the run alive; cancelling it here used to make
        // a single mis-tap unrecoverable, and the restart then risked being
        // rejected as a duplicate of the subject's own abandoned attempt.
        picker.dismiss(animated: true) { [weak self] in
            self?.restartDocumentCapture()
        }
    }

    /// Re-present the document step from its current pending action. Used when
    /// a capture surface is dismissed or an upload fails: the step is still
    /// parked server-side, so the subject can simply try again.
    private func restartDocumentCapture() {
        guard case .captureDocument(let category, let documentTypes, let issuingCountries, let camera, let methods) = view_?.pendingAction else {
            // The step moved on underneath us (or the run ended); re-render
            // against whatever the server now says rather than guessing.
            render()
            return
        }
        presentDocumentFlow(
            category: category,
            documentTypes: documentTypes,
            issuingCountries: issuingCountries,
            camera: camera,
            methods: methods
        )
    }

    /// Branded, in-flow document failure with a retake CTA. Keeps the run open
    /// so an upstream extraction failure costs the subject one retry rather
    /// than the whole verification.
    private func presentDocumentRetry(message: String) {
        let host = UIHostingController(rootView: FlowErrorView(
            title: FlowCopyResolver.text(\.errors?.generic, default: "Try that again"),
            message: message,
            retryTitle: FlowCopyResolver.text(\.buttons?.retake, default: "Retake"),
            onRetry: { [weak self] in
                self?.dismiss(animated: true) { self?.restartDocumentCapture() }
            },
            branding: brandingHeader
        ))
        host.modalPresentationStyle = .fullScreen
        present(host, animated: true)
    }

    private func presentConsent(url: URL) {
        let vc = SFSafariViewController(url: url)
        vc.delegate = self
        safari = vc
        present(vc, animated: true)
    }

    // MARK: - Scaffold

    private func installScaffold() {
        contentContainer = UIView()
        contentContainer.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(contentContainer)
        NSLayoutConstraint.activate([
            contentContainer.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            contentContainer.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            contentContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            contentContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        let cancelTitle = FlowCopyResolver.text(\.buttons?.cancel, default: "Cancel")
        let cancel = UIBarButtonItem(title: cancelTitle, style: .plain, target: self, action: #selector(onCancelTapped))
        navigationItem.leftBarButtonItem = cancel
    }

    @objc private func onCancelTapped() {
        Task { await cancelRun() }
    }

    private func showSpinner(message: String? = nil) {
        let message = message ?? FlowCopyResolver.text(\.loading?.default, default: "Loading")
        // Already showing: just update the message (e.g. "Loading" -> "Submitting
        // your document…") instead of stacking a second loader.
        if let host = loadingHost {
            host.rootView = FlowLoadingView(title: message)
            return
        }
        let host = UIHostingController(rootView: FlowLoadingView(title: message))
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        host.didMove(toParent: self)
        loadingHost = host
    }

    private func hideSpinner() {
        guard let host = loadingHost else { return }
        host.willMove(toParent: nil)
        host.view.removeFromSuperview()
        host.removeFromParent()
        loadingHost = nil
    }
}

extension FlowsRunnerViewController: SFSafariViewControllerDelegate {
    func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        safari = nil
        Task { await advance(inputs: [:]) }
    }
}

private func humanise(_ s: String) -> String {
    s.replacingOccurrences(of: "_", with: " ")
        .split(separator: " ")
        .map { $0.prefix(1).uppercased() + $0.dropFirst() }
        .joined(separator: " ")
}

#endif
