#if canImport(UIKit) && canImport(SafariServices)
import UIKit
import SwiftUI
import SafariServices
import VisionKit
import UniformTypeIdentifiers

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
    fileprivate let client: FlowsClient
    fileprivate let options: RunFlowOptions
    private let completion: (Result<FlowRunResult, FlowError>) -> Void

    fileprivate var view_: FlowRunView?
    /// Branded loader (FlowLoadingView) hosted over the runner: between steps and
    /// during document upload. Typed so its message can be updated in place.
    private var loadingHost: UIHostingController<FlowLoadingView>?
    /// The document on its way (UPLOAD-v1 inline card) and its screen.
    private var documentItem: UploadItem?
    private weak var documentCardHost: UIViewController?
    private var contentContainer: UIView!
    private var safari: SFSafariViewController?
    /// Per-field server validation errors from the last advance(). Keyed on
    /// FormField.key. Cleared on the next successful advance.
    fileprivate var fieldErrors: [String: String] = [:]
    /// Tracks whether we have opened the info action's external URL so the
    /// primary CTA changes copy and the next tap advances.
    private var infoOpenURLPresented = false
    /// The branded form surface, while a captureForm step is on screen. Reused
    /// across server invalid_input re-renders so the subject's input is preserved.
    private var formModel: FormModel?
    /// Which step the form surface on screen was built for. See `FormSurface`.
    fileprivate var formSurfaceKey: FormSurface.Key?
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

    fileprivate func load() async {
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
    fileprivate func advance(
        inputs: [String: Any],
        intercept: ((FlowError) async -> Bool)? = nil,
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
        } catch let e as FlowError where intercept != nil {
            // An extension's step sees the error first (a check-in the server
            // refused stays on the step with a notice).
            if await intercept?(e) == true { return }
            failAdvance(e)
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

    /// An advance's error, when no extension took it.
    private func failAdvance(_ e: FlowError) {
        if e.code == .invalidInput {
            // Inline per-field errors; do not terminate the run.
            fieldErrors = e.details
            render()
        } else {
            presentTerminalError(e)
        }
    }

    fileprivate func cancelRun() async {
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

    fileprivate func render() {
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
        // A form or extension surface that is up belongs to one step. If the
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
        case .captureDocument(let category, let documentTypes, let issuingCountries, let camera, let captureMethods, let retake):
            presentDocumentFlow(
                category: category,
                documentTypes: documentTypes,
                issuingCountries: issuingCountries,
                camera: camera,
                methods: captureMethods,
                retake: retake
            )
        case .captureForm(let fields):
            presentForm(fields: fields)
        case .captureIdNumber(let idTypes):
            presentIdNumber(idTypes: idTypes)
        case .extended(let kind, let data):
            if let handler = stepHandler(for: kind) {
                handler.present(kind: kind, action: data)
            } else {
                presentUnsupported(kind: kind)
            }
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
    fileprivate func presentUnsupported(kind: String) {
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
        // An extension's own actions (the address module's "This is wrong"
        // and "Change or cancel the visit").
        for handler in FlowStepExtensions.all.map(stepHandler(for:)) {
            if handler.configureResult(&screen, view: view, presenter: { [weak host] in host }) {
                host.rootView = screen
            }
        }
        host.modalPresentationStyle = .fullScreen
        present(host, animated: true)
    }

    fileprivate func finish(_ result: Result<FlowRunResult, FlowError>) {
        // Guard against double-callback if a network error and a terminal
        // state both fire — the first wins, subsequent calls are no-ops.
        if didFinish { return }
        didFinish = true
        tearDownStepHandlers()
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
    fileprivate var brandingHeader: USBrandingHeader? {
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
    fileprivate func presentTerminalError(_ error: FlowError) {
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
        formHost = nil
        formSurfaceKey = nil
        tearDownStepHandlers()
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

    // MARK: - Extension steps

    /// The registered extensions' run handlers, made the first time one of
    /// their kinds is rendered.
    private var stepHandlers: [ObjectIdentifier: FlowStepRunHandler] = [:]
    private lazy var stepHost = FlowsRunnerStepHost(runner: self)

    private func stepHandler(for kind: String) -> FlowStepRunHandler? {
        FlowStepExtensions.handler(for: kind).map(stepHandler(for:))
    }

    private func stepHandler(for ext: FlowStepExtension) -> FlowStepRunHandler {
        let id = ObjectIdentifier(ext)
        if let handler = stepHandlers[id] { return handler }
        let handler = ext.makeRunHandler(host: stepHost)
        stepHandlers[id] = handler
        return handler
    }

    private func tearDownStepHandlers() {
        for handler in stepHandlers.values { handler.tearDown() }
    }

    /// Takes the form surface (or an extension's held surface) down, and
    /// anything presented over it, then calls `completion`. A new surface can
    /// only be presented once the old one is gone: UIKit drops a present from
    /// a controller that is already presenting.
    fileprivate func tearDownFormSurface(_ completion: @escaping () -> Void) {
        tearDownStepHandlers()
        formModel = nil
        formHost = nil
        formSurfaceKey = nil
        if presentedViewController != nil {
            dismiss(animated: false, completion: completion)
        } else {
            completion()
        }
    }

    /// True while a surface that holds the customer's answers is presented
    /// (a form, or an extension's held surface). See `FormSurface`.
    private var surfaceIsUp: Bool {
        formModel != nil || stepHandlers.values.contains { $0.holdsSurface }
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
        field.validationError(for: raw)
    }

    private func coerce(field: FormField, raw: Any) -> Any {
        field.coerced(raw)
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

        // An extension's controls (the address module's "Change or cancel
        // the visit" on its Booked screen).
        if let view = view_ {
            for handler in FlowStepExtensions.all.map(stepHandler(for:)) {
                handler.infoAccessories(for: view).forEach(stack.addArrangedSubview)
            }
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
    fileprivate func presentFaceCapture(toolId: String?, purpose: String? = nil, onCaptured: ((String) -> Void)? = nil) {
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
        methods: [String],
        retake: DocumentRetake? = nil
    ) {
        let canScan = methods.isEmpty || methods.contains("camera")
        let canUpload = methods.isEmpty || methods.contains("upload")

        // Asked again: say what happened, why and what to do, then straight to
        // the camera (or the file picker), not the primer a second time.
        if let retake {
            let host = UIHostingController(rootView: FlowErrorView(
                title: retake.title,
                message: retake.message,
                retryTitle: canScan
                    ? FlowCopyResolver.text(\.buttons?.retake, default: "Take the photo again")
                    : "Upload another file",
                onRetry: { [weak self] in
                    self?.dismiss(animated: true) {
                        if canScan { self?.launchDocumentScanner() } else { self?.presentUploadPicker() }
                    }
                },
                branding: brandingHeader,
                secondaryTitle: (canScan && canUpload) ? "Upload a file instead" : nil,
                onSecondary: (canScan && canUpload) ? { [weak self] in
                    self?.dismiss(animated: true) { self?.presentUploadPicker() }
                } : nil
            ))
            host.modalPresentationStyle = .fullScreen
            present(host, animated: true)
            return
        }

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

        // One type is a type already chosen (proof of address picks it on its
        // Choose screen): straight to its primer, no one-item picker.
        if documentTypes.count == 1 {
            showPrimer(docType: documentTypes[0])
        } else if !documentTypes.isEmpty {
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

    /// Upload: a photo from the library, or a file (PDF or image) from
    /// Files (UPLOAD-v1 decision 3).
    private func presentUploadPicker() {
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "Choose a photo", style: .default) { [weak self] _ in self?.presentPhotoLibrary() })
        sheet.addAction(UIAlertAction(title: "Choose a file (PDF or image)", style: .default) { [weak self] _ in self?.presentFilePicker() })
        sheet.addAction(UIAlertAction(title: FlowCopyResolver.text(\.buttons?.cancel, default: "Cancel"), style: .cancel) { [weak self] _ in
            self?.restartDocumentCapture()
        })
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.maxY - 80, width: 1, height: 1)
        }
        present(sheet, animated: true)
    }

    private func presentPhotoLibrary() {
        let picker = UIImagePickerController()
        picker.sourceType = .photoLibrary
        picker.delegate = self
        present(picker, animated: true)
    }

    private func presentFilePicker() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.pdf, .image], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = self
        present(picker, animated: true)
    }

    /// The upload kind of the pending document step.
    private var pendingDocumentKind: UploadKind {
        if case .captureDocument(let cat, _, _, _, _, _) = view_?.pendingAction, cat == "proof_of_address" { return .proofOfAddress }
        return .document
    }

    /// A file chosen in Files: a PDF is sent as it is (12 MB cap); an
    /// image gets the confirm step like a picked photo.
    fileprivate func useFile(at url: URL) {
        let isPDF = (try? url.resourceValues(forKeys: [.contentTypeKey]).contentType)?.conforms(to: .pdf) ?? (url.pathExtension.lowercased() == "pdf")
        guard let data = try? Data(contentsOf: url) else { return restartDocumentCapture() }
        if isPDF {
            guard UploadImagePrep.acceptsPDF(data) else {
                return presentDocumentRetry(message: FlowCopyResolver.text(\.errors?.documentUnreadable, default: "That file is too large. Please use one under 12 MB."))
            }
            let item = UploadItem(kind: pendingDocumentKind, fileName: url.lastPathComponent)
            item.isPDF = true
            item.totalBytes = Int64(data.count)
            presentDocumentCard(item)
            sendDocument(base64: data.base64EncodedString(), mimeType: "application/pdf", captureMethod: "upload", item: item)
        } else if let image = UIImage(data: data) {
            presentDocumentConfirm(image: image, captureMethod: "upload") { [weak self] in self?.presentUploadPicker() }
        } else {
            presentDocumentRetry(message: FlowCopyResolver.text(\.errors?.documentUnreadable, default: "We couldn't read that document. Please retake it."))
        }
    }

    func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        let image = info[.originalImage] as? UIImage
        picker.dismiss(animated: true) { [weak self] in
            guard let self, let image else { return }
            self.presentDocumentConfirm(image: image, captureMethod: "upload") { [weak self] in self?.presentUploadPicker() }
        }
    }

    // MARK: - VisionKit document scanner

    func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
        let image = scan.pageCount > 0 ? scan.imageOfPage(at: 0) : nil
        controller.dismiss(animated: true) { [weak self] in
            guard let self, let image else { return }
            // VisionKit already showed the scan with Retake and Keep Scan, so a
            // second "Use this photo?" screen was a tap for nothing: upload it.
            // A picked photo still gets the confirm (a wrong pick is easy).
            self.useDocument(image, captureMethod: "camera")
        }
    }

    /// JPEG-encode a captured document small enough for the endpoint to accept.
    ///
    /// A full-resolution VisionKit scan at quality 0.85 can exceed 5MB and be
    /// rejected outright (`payload_too_large`), which the subject experiences as
    /// an unexplained failure after they have already done the work. Downscale
    /// first, then step quality down until it fits.
    static func encodeDocumentForUpload(_ image: UIImage) -> String? {
        // One image prep for every upload (UPLOAD-v1 section 6).
        UploadImagePrep.prepare(image, kind: .document)?.data.base64EncodedString()
    }

    /// Hosted parity: confirm the captured document (preview + Use / Retake)
    /// before uploading.
    private func presentDocumentConfirm(image: UIImage, captureMethod: String, retake: @escaping () -> Void) {
        let host = UIHostingController(rootView: DocumentConfirmView(
            image: image,
            brandColor: USColors.primary,
            branding: brandingHeader,
            onUse: { [weak self] in
                self?.dismiss(animated: false) { self?.useDocument(image, captureMethod: captureMethod) }
            },
            onRetake: { [weak self] in self?.dismiss(animated: true) { retake() } },
            onUploadInstead: { [weak self] in self?.dismiss(animated: true) { self?.presentUploadPicker() } }
        ))
        host.modalPresentationStyle = .fullScreen
        present(host, animated: true)
    }

    /// Prepare and upload a capture behind the inline card. Preparing
    /// cannot fail for a real capture, but uploading "" would have the
    /// server reject an empty document and read to the subject as a
    /// mysterious rejection.
    private func useDocument(_ image: UIImage, captureMethod: String) {
        let kind = pendingDocumentKind
        let item = UploadItem(kind: kind)
        item.thumbnail = UploadImagePrep.thumbnail(image, maxEdge: 480)
        item.set(.preparing)
        presentDocumentCard(item)
        Task { [weak self] in
            let prepared = await Task.detached(priority: .userInitiated) { UploadImagePrep.prepare(image, kind: kind) }.value
            guard let self, self.documentItem === item else { return }
            guard let prepared else {
                item.set(.needsRetake(reason: "unreadable", message: FlowCopyResolver.text(
                    \.errors?.documentUnreadable, default: "We couldn't read that document. Please retake it.")))
                return
            }
            item.totalBytes = Int64(prepared.data.count)
            self.sendDocument(base64: prepared.data.base64EncodedString(), mimeType: prepared.mimeType, captureMethod: captureMethod, item: item)
        }
    }

    /// The step's screen while the document sends: the inline card in place
    /// of the full-screen "Submitting your document..." loader.
    private func presentDocumentCard(_ item: UploadItem) {
        documentItem?.cancel()
        documentItem = item
        item.onCancel = { [weak self, weak item] in
            item?.cancel()
            self?.closeDocumentCard { self?.restartDocumentCapture() }
        }
        item.onRetake = { [weak self] in
            self?.closeDocumentCard { self?.restartDocumentCapture() }
        }
        hideSpinner()
        let host = UIHostingController(rootView: UploadCardScreen(item: item, branding: brandingHeader))
        host.modalPresentationStyle = .fullScreen
        documentCardHost = host
        usTopPresenter.present(host, animated: true)
    }

    private func closeDocumentCard(animated: Bool = true, then: (() -> Void)? = nil) {
        documentItem = nil
        guard let host = documentCardHost, host.presentingViewController != nil else { then?(); return }
        documentCardHost = nil
        host.dismiss(animated: animated) { then?() }
    }

    /// Upload a document (scanned, picked or a PDF) and advance the run. A
    /// network or server error never ends the run: the card says so and
    /// offers Try again, with the document kept.
    private func sendDocument(base64: String, mimeType: String, captureMethod: String, item: UploadItem) {
        let category: String = {
            if case .captureDocument(let cat, _, _, _, _, _) = view_?.pendingAction { return cat }
            return "identity"
        }()
        item.onRetry = { [weak self, weak item] in
            guard let self, let item else { return }
            item.reset()
            self.sendDocument(base64: base64, mimeType: mimeType, captureMethod: captureMethod, item: item)
        }
        let client = self.client
        item.task = Task { [weak self] in
            do {
                let response = try await client.uploadDocument(data: base64, mimeType: mimeType, side: "single", documentType: category, captureMethod: captureMethod, item: item)
                guard let self, self.documentItem === item else { return }
                if response.status == "failed" {
                    // Recoverable by definition: the subject still holds the
                    // document, so the card offers a retake inside the flow.
                    // 'incomplete' is the bytes arriving cut short: sending
                    // again is the remedy. 'provider' is an outage upstream:
                    // nothing is wrong with the document, so Try again.
                    let message = Self.documentFailureWords(reason: response.reason, serverMessage: response.message)
                    if response.reason == "provider" {
                        item.set(.failed(message: message, retryable: true))
                    } else {
                        item.set(.needsRetake(reason: response.reason ?? "unreadable", message: message))
                    }
                    return
                }
                item.markDone(resultId: response.documentId)
                // A beat on the tick, then on with the run.
                try? await Task.sleep(nanoseconds: 450_000_000)
                guard self.documentItem === item else { return }
                self.closeDocumentCard(animated: false) {
                    Task { await self.advance(inputs: ["document_id": response.documentId]) }
                }
            } catch is CancellationError {
                return
            } catch let e as FlowError {
                guard let self, self.documentItem === item else { return }
                switch e.code {
                case _ where e.serverCode == FlowsClient.runStateChanged:
                    // A retry met a run that had moved on: read it again.
                    self.closeDocumentCard(animated: false) { Task { await self.load() } }
                case .tokenExpired, .tokenInvalid:
                    self.closeDocumentCard(animated: false) { self.presentTerminalError(e) }
                case .networkUnavailable, .providerUnavailable:
                    item.set(.failed(message: UploadCopyText.failed(item.noun), retryable: true))
                default:
                    item.set(.needsRetake(reason: e.serverCode ?? "invalid", message: Self.documentFailureWords(reason: e.serverCode, serverMessage: nil)))
                }
            } catch {
                guard let self, self.documentItem === item else { return }
                item.set(.failed(message: UploadCopyText.failed(item.noun), retryable: true))
            }
        }
    }

    /// The words for a refused document, by the server's reason.
    static func documentFailureWords(reason: String?, serverMessage: String?) -> String {
        switch reason {
        case "provider":
            return FlowCopyResolver.text(\.errors?.providerUnavailable, default: "Verification is temporarily unavailable.")
        case "incomplete":
            return serverMessage ?? FlowCopyResolver.text(
                \.errors?.documentIncomplete,
                default: "That image did not upload completely. Check your connection and send it again."
            )
        case "too_large":
            return serverMessage ?? FlowCopyResolver.text(
                \.errors?.documentUnreadable,
                default: "That image is too large. Please use a smaller file."
            )
        default:
            return FlowCopyResolver.text(\.errors?.documentUnreadable, default: "We couldn't read that document. Please retake it.")
        }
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
        guard case .captureDocument(let category, let documentTypes, let issuingCountries, let camera, let methods, _) = view_?.pendingAction else {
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

    fileprivate func showSpinner(message: String? = nil) {
        let message = message ?? FlowCopyResolver.text(\.loading?.default, default: "Loading")
        // Already showing: just update the message (e.g. "Loading" -> "Submitting
        // your document…") instead of stacking a second loader.
        if let host = loadingHost {
            host.rootView = FlowLoadingView(title: message, branding: brandingHeader)
            return
        }
        let host = UIHostingController(rootView: FlowLoadingView(title: message, branding: brandingHeader))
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

    fileprivate func hideSpinner() {
        guard let host = loadingHost else { return }
        host.willMove(toParent: nil)
        host.view.removeFromSuperview()
        host.removeFromParent()
        loadingHost = nil
    }
}

extension FlowsRunnerViewController: UIDocumentPickerDelegate {
    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let url = urls.first else { return restartDocumentCapture() }
        useFile(at: url)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        // As with the photo picker: a change of mind about how, not whether.
        restartDocumentCapture()
    }
}

extension FlowsRunnerViewController: SFSafariViewControllerDelegate {
    func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
        safari = nil
        Task { await advance(inputs: [:]) }
    }
}


extension FormField {
    /// The client-side echo of the server's validation for one answer; nil
    /// when it passes. The server stays authoritative.
    @_spi(UseSenseAddress) public func validationError(for raw: Any) -> String? {
        let field = self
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

    /// An answer as the server takes it (a checkbox as a Bool, a number as
    /// a Double).
    @_spi(UseSenseAddress) public func coerced(_ raw: Any) -> Any {
        let field = self
        switch field.type {
        case .checkbox: return raw as? Bool ?? false
        case .number:
            if let s = raw as? String, let n = Double(s) { return n }
            return raw
        default: return raw
        }
    }
}

private func humanise(_ s: String) -> String {
    s.replacingOccurrences(of: "_", with: " ")
        .split(separator: " ")
        .map { $0.prefix(1).uppercased() + $0.dropFirst() }
        .joined(separator: " ")
}

/// What the runner lends an extension's run handler (`FlowStepHost`).
@MainActor
private final class FlowsRunnerStepHost: FlowStepHost {
    private unowned let runner: FlowsRunnerViewController

    init(runner: FlowsRunnerViewController) { self.runner = runner }

    var presenter: UIViewController { runner }
    var client: FlowsClient { runner.client }
    var options: RunFlowOptions { runner.options }
    var currentView: FlowRunView? { runner.view_ }
    var brandingHeader: USBrandingHeader? { runner.brandingHeader }
    var fieldErrors: [String: String] {
        get { runner.fieldErrors }
        set { runner.fieldErrors = newValue }
    }

    func advance(
        inputs: [String: Any],
        intercept: ((FlowError) async -> Bool)?,
        beforeRender: ((FlowRunView, @escaping () -> Void) -> Void)?
    ) async {
        await runner.advance(inputs: inputs, intercept: intercept, beforeRender: beforeRender)
    }

    func load() async { await runner.load() }

    @discardableResult func reload() async -> Bool {
        guard let next = try? await runner.client.get() else { return false }
        runner.view_ = next
        return true
    }

    func render() { runner.render() }
    func cancelRun() async { await runner.cancelRun() }
    func finish(_ result: Result<FlowRunResult, FlowError>) { runner.finish(result) }
    func presentTerminalError(_ error: FlowError) { runner.presentTerminalError(error) }
    func presentUnsupported(kind: String) { runner.presentUnsupported(kind: kind) }
    func showSpinner(message: String?) { runner.showSpinner(message: message) }
    func hideSpinner() { runner.hideSpinner() }

    func surfacePresented(kind: String, action: Data) {
        runner.formSurfaceKey = FormSurface.key(for: .extended(kind: kind, action: action), stepId: runner.view_?.cursorStepId)
    }

    func tearDownSurface(_ completion: @escaping () -> Void) { runner.tearDownFormSurface(completion) }

    func presentFaceCapture(toolId: String?, purpose: String?, onCaptured: @escaping (String) -> Void) {
        runner.presentFaceCapture(toolId: toolId, purpose: purpose, onCaptured: onCaptured)
    }
}

#endif
