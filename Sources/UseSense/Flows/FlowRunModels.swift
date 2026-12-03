import Foundation

/// Server-driven Flow Run state. Host apps see only the terminal ones via
/// `FlowRunResult`; intermediate states (pending / in_progress / etc.) drive
/// the runner internally.
public enum FlowRunState: String, Sendable, Codable {
    case pending
    case inProgress = "in_progress"
    case stalled
    case awaitingReview = "awaiting_review"
    case completed
    case errored
    case abandoned
    case cancelled
}

public enum FlowOutcome: String, Sendable, Codable {
    case approve = "APPROVE"
    case reject = "REJECT"
    case manualReview = "MANUAL_REVIEW"
}

/// Per-field type the SDK uses to choose the right native input control.
/// Mirrors modules/flows/types.ts in usesense-watchtower — keep both in sync.
public enum FormFieldType: String, Sendable, Equatable {
    case text, email, tel, number, date, select, checkbox, country
}

/// One typed input on a form-capture step. A plain string `key` on the wire
/// becomes a FormField with type=.text and required=true; an object payload
/// carries the full per-field metadata so the SDK can render the right input,
/// run the validators, and surface inline errors.
public struct FormField: Sendable, Equatable {
    public let key: String
    public let type: FormFieldType
    public let label: String?
    public let hint: String?
    public let placeholder: String?
    public let required: Bool
    public let initial: AnyEquatableSendable?
    public let validators: Validators?
    public let options: [Option]?
    public let allowedCountries: [String]?

    public struct Validators: Sendable, Equatable {
        public let pattern: String?
        public let minLength: Int?
        public let maxLength: Int?
        public let minNumber: Double?
        public let maxNumber: Double?
        public let minString: String?
        public let maxString: String?
        public let errorMessage: String?
    }

    public struct Option: Sendable, Equatable {
        public let value: String
        public let label: String
    }

    static func decode(_ any: Any) -> FormField {
        if let s = any as? String {
            return FormField(key: s, type: .text, label: nil, hint: nil, placeholder: nil,
                             required: true, initial: nil, validators: nil, options: nil, allowedCountries: nil)
        }
        let raw = any as? [String: Any] ?? [:]
        let typeRaw = (raw["type"] as? String) ?? "text"
        let type = FormFieldType(rawValue: typeRaw) ?? .text
        let validators: Validators? = (raw["validators"] as? [String: Any]).map { v in
            let minNum = (v["min"] as? Double) ?? (v["min"] as? Int).map(Double.init)
            let maxNum = (v["max"] as? Double) ?? (v["max"] as? Int).map(Double.init)
            return Validators(
                pattern: v["pattern"] as? String,
                minLength: v["min_length"] as? Int,
                maxLength: v["max_length"] as? Int,
                minNumber: minNum,
                maxNumber: maxNum,
                minString: v["min"] as? String,
                maxString: v["max"] as? String,
                errorMessage: v["error_message"] as? String
            )
        }
        let options = (raw["options"] as? [[String: Any]])?.compactMap { o -> Option? in
            guard let v = o["value"] as? String, let l = o["label"] as? String else { return nil }
            return Option(value: v, label: l)
        }
        return FormField(
            key: (raw["key"] as? String) ?? "",
            type: type,
            label: raw["label"] as? String,
            hint: raw["hint"] as? String,
            placeholder: raw["placeholder"] as? String,
            required: (raw["required"] as? Bool) ?? true,
            initial: raw["initial"].map { AnyEquatableSendable(value: $0) },
            validators: validators,
            options: options,
            allowedCountries: raw["allowed_countries"] as? [String]
        )
    }
}

/// A boxed primitive (String / Bool / Double) carrying just enough Equatable
/// to satisfy FormField's value semantics without exposing JSON internals.
public struct AnyEquatableSendable: @unchecked Sendable, Equatable {
    public let value: Any
    public init(value: Any) { self.value = value }
    public static func == (lhs: AnyEquatableSendable, rhs: AnyEquatableSendable) -> Bool {
        switch (lhs.value, rhs.value) {
        case let (l as String, r as String): return l == r
        case let (l as Bool, r as Bool): return l == r
        case let (l as Int, r as Int): return l == r
        case let (l as Double, r as Double): return l == r
        default: return false
        }
    }
}

public enum InfoBulletIcon: String, Sendable, Equatable {
    case check, shield, camera, warning, info
}

public struct InfoBullet: Sendable, Equatable {
    public let icon: InfoBulletIcon?
    public let text: String
}

public struct InfoCta: Sendable, Equatable {
    public let label: String
    /// When set, the SDK opens this URL in SFSafariViewController and advances
    /// the run after the subject returns.
    public let openURL: URL?
}

public struct InfoSecondaryCta: Sendable, Equatable {
    public let label: String
    /// `advance` continues the run; `cancel` calls cancel() on the run.
    public let action: Action
    public enum Action: String, Sendable, Equatable { case cancel, advance }
}

/// Server-driven info screen. Subsumes `redirect_to_consent` (the server still
/// emits the legacy kind verbatim for downgrade-safe shapes — see
/// action-contract.mdx). Unknown bullet icons render as the default info
/// glyph; never block on them.
public struct InfoAction: Sendable, Equatable {
    public let title: String
    public let body: String?
    public let imageURL: URL?
    public let bullets: [InfoBullet]
    public let primary: InfoCta
    public let secondary: InfoSecondaryCta?
}

/// One ID-type option for the id_number capture step (e.g. NIN / BVN).
public struct IdTypeSpec: Sendable, Equatable {
    public let value: String
    public let label: String
    public let hint: String?
    public let field: String
    public let maxLength: Int?
    public let numeric: Bool

    static func decode(_ raw: [String: Any]) -> IdTypeSpec? {
        guard let value = raw["value"] as? String,
              let label = raw["label"] as? String,
              let field = raw["field"] as? String else { return nil }
        return IdTypeSpec(
            value: value,
            label: label,
            hint: raw["hint"] as? String,
            field: field,
            maxLength: raw["maxLength"] as? Int,
            numeric: (raw["numeric"] as? Bool) ?? false
        )
    }
}

/// Everything a location capture step asks for.
///
/// Every field is optional and decoding never throws: a client that meets an
/// unknown field must ignore it and render sensible defaults, because the
/// alternative on a frozen contract is a crash mid-verification.
public struct LocationCaptureSpec: Sendable, Equatable {
    public let toolId: String?
    /// Which rung the step asks for. A ceiling the server holds; the client
    /// reports only what it performed and never echoes this.
    public let rung: CaptureRung?
    /// Advisory, never a gate. We take the best fix inside the wait budget and
    /// report the accuracy actually achieved. Treating it as a requirement
    /// would hang in exactly the markets this exists for, where positioning
    /// error from wireless and cell sources runs 20 to 50 m.
    public let accuracyTargetM: Double?
    public let maxWaitMs: Int
    /// The step needs a photo of the building front. The surface asks for it
    /// once and still lets the person continue without it.
    public let requireFrontagePhoto: Bool
    /// Decoded and not acted on: this SDK does not attest a position yet, so
    /// every fix goes up with `attested: false` whatever this says.
    public let requireAttestation: Bool
    /// Descriptors collected alongside the position. Same shape as a form
    /// capture's fields.
    public let descriptorFields: [FormField]

    public init(
        toolId: String? = nil,
        rung: CaptureRung? = nil,
        accuracyTargetM: Double? = nil,
        maxWaitMs: Int = 20_000,
        requireFrontagePhoto: Bool = false,
        requireAttestation: Bool = false,
        descriptorFields: [FormField] = []
    ) {
        self.toolId = toolId
        self.rung = rung
        self.accuracyTargetM = accuracyTargetM
        self.maxWaitMs = maxWaitMs
        self.requireFrontagePhoto = requireFrontagePhoto
        self.requireAttestation = requireAttestation
        self.descriptorFields = descriptorFields
    }

    static func decode(_ raw: [String: Any]) -> LocationCaptureSpec {
        let rungRaw = raw["locationRung"] as? String
        let fields = (raw["descriptorFields"] as? [Any] ?? []).map(FormField.decode)
        return LocationCaptureSpec(
            toolId: raw["toolId"] as? String,
            // An unrecognised rung is ignored rather than fatal. The server
            // takes the weaker of its own ceiling and whatever we report, so
            // falling back to nil here costs nothing and cannot overstate.
            rung: rungRaw.flatMap(CaptureRung.init(rawValue:)),
            accuracyTargetM: (raw["locationAccuracyTargetM"] as? NSNumber)?.doubleValue,
            maxWaitMs: (raw["locationMaxWaitMs"] as? NSNumber)?.intValue ?? 20_000,
            requireFrontagePhoto: (raw["requireFrontagePhoto"] as? Bool) ?? false,
            requireAttestation: (raw["requireAttestation"] as? Bool) ?? false,
            descriptorFields: fields
        )
    }
}

/// The action the server parked at. The runner reads it and renders the
/// matching native surface. A kind this SDK version does not know decodes as
/// `.unsupported` (the rest of the view still decodes) and the runner shows a
/// retry screen, reporting FlowError.unsupportedAction.
/// See guides/flows/action-contract.mdx.
public enum PendingAction: Sendable, Equatable {
    case captureFace(toolId: String?)
    case captureDocument(category: String, documentTypes: [String], issuingCountries: [String], camera: String?, captureMethods: [String])
    case captureForm(fields: [FormField])
    /// Location capture (frozen contract: location-capture-contract.md in
    /// usesense-watchtower). The server sends it only to a client that
    /// declared `location_v1`.
    case captureLocation(spec: LocationCaptureSpec)
    case captureIdNumber(idTypes: [IdTypeSpec])
    /// Address capture (HaA spec 7.1): typed entry with region pickers. Sent
    /// only to a client that declared `address_capture_v1`.
    case captureAddress(spec: AddressCaptureSpec)
    /// A check-in (HaA spec 8.9): a location burst and a selfie. Sent only to
    /// a client that declared `check_in_v1`.
    case captureCheckIn(spec: CheckInCaptureSpec)
    /// Door capture by frontage photos (HaA spec 9.6). Sent only to a client
    /// that declared `door_photo_v1`.
    case captureDoorPhoto(spec: DoorPhotoCaptureSpec)
    /// Background observation setup (HaA Phase 2 contract section 1). Sent
    /// only to a client that declared `residency_observation_v1`.
    case captureObservation(spec: ObservationActionSpec)
    /// The agent visit screens (HaA spec 12.2, AV-21). Sent only to a
    /// client that declared `visit_v1`.
    case captureVisit(spec: VisitCaptureSpec)
    /// Device Trust with no camera: post the device's signals with `nonce`.
    case captureDevice(toolId: String?, nonce: String?)
    case info(InfoAction)
    case redirectToConsent(url: URL)
    /// The run is held for a human reviewer (state `awaiting_review`). Nothing
    /// is left for the person to do. `instructions` is the reviewer's note and
    /// is never shown to the person.
    case awaitReview(stepId: String?, instructions: String?)
    /// A pending action this SDK version cannot render. `kind` names it
    /// (`capture:<variant>` for an unknown capture variant).
    case unsupported(kind: String)

    /// Decodes the action for a run view. Never throws: an unknown or
    /// malformed action becomes `.unsupported` so the run's state, outcome and
    /// branding still reach the runner.
    static func decodeLenient(_ raw: [String: Any]) -> PendingAction {
        do {
            return try decode(raw)
        } catch {
            let kind = (raw["kind"] as? String) ?? "unknown"
            if kind == "capture", let capture = raw["capture"] as? String {
                return .unsupported(kind: "capture:\(capture)")
            }
            return .unsupported(kind: kind)
        }
    }

    /// Decodes the wire format the server emits; unknown variants throw the
    /// SDK-side `FlowError.unsupportedAction` so a version-skewed runner
    /// fails loud rather than guessing.
    static func decode(_ raw: [String: Any]) throws -> PendingAction {
        guard let kind = raw["kind"] as? String else {
            throw FlowError(code: .unsupportedAction, message: "pendingAction.kind missing")
        }
        switch kind {
        case "capture":
            guard let capture = raw["capture"] as? String else {
                throw FlowError(code: .unsupportedAction, message: "capture variant missing")
            }
            switch capture {
            case "face":
                return .captureFace(toolId: raw["toolId"] as? String)
            case "document":
                let category = (raw["documentCategory"] as? String) ?? "identity"
                let types = (raw["documentTypes"] as? [String]) ?? []
                let countries = (raw["issuingCountries"] as? [String]) ?? []
                let camera = raw["camera"] as? String
                let methodsRaw = (raw["captureMethods"] as? [String]) ?? []
                let methods = methodsRaw.isEmpty ? ["camera", "upload"] : methodsRaw
                return .captureDocument(category: category, documentTypes: types, issuingCountries: countries, camera: camera, captureMethods: methods)
            case "form":
                let rawFields = raw["fields"] as? [Any] ?? []
                return .captureForm(fields: rawFields.map(FormField.decode))
            case "location":
                return .captureLocation(spec: LocationCaptureSpec.decode(raw))
            case "id_number":
                let rawTypes = raw["idTypes"] as? [[String: Any]] ?? []
                return .captureIdNumber(idTypes: rawTypes.compactMap(IdTypeSpec.decode))
            case "device":
                return .captureDevice(toolId: raw["toolId"] as? String, nonce: raw["nonce"] as? String)
            case "address":
                return .captureAddress(spec: AddressCaptureSpec.decode(raw))
            case "check_in":
                return .captureCheckIn(spec: CheckInCaptureSpec.decode(raw))
            case "door":
                return .captureDoorPhoto(spec: DoorPhotoCaptureSpec.decode(raw))
            case "observation":
                return .captureObservation(spec: ObservationActionSpec.decode(raw))
            case "visit":
                return .captureVisit(spec: VisitCaptureSpec.decode(raw))
            default:
                throw FlowError(code: .unsupportedAction, message: "Unknown capture variant: \(capture)")
            }
        case "observation":
            // The contract's shape: `{kind: "observation", step_id, window_id, observationConfig}`.
            return .captureObservation(spec: ObservationActionSpec.decode(raw))
        case "info":
            return .info(try InfoAction.decode(raw))
        case "redirect_to_consent":
            guard let urlStr = raw["consentUrl"] as? String, let url = URL(string: urlStr) else {
                throw FlowError(code: .unsupportedAction, message: "consentUrl missing or invalid")
            }
            return .redirectToConsent(url: url)
        case "await_review":
            return .awaitReview(stepId: raw["stepId"] as? String, instructions: raw["instructions"] as? String)
        default:
            throw FlowError(code: .unsupportedAction, message: "Unknown pendingAction.kind: \(kind)")
        }
    }
}

extension InfoAction {
    static func decode(_ raw: [String: Any]) throws -> InfoAction {
        guard let title = raw["title"] as? String else {
            throw FlowError(code: .unsupportedAction, message: "info.title missing")
        }
        guard let primaryRaw = raw["primary_cta"] as? [String: Any],
              let primaryLabel = primaryRaw["label"] as? String else {
            throw FlowError(code: .unsupportedAction, message: "info.primary_cta missing")
        }
        let primary = InfoCta(
            label: primaryLabel,
            openURL: (primaryRaw["open_url"] as? String).flatMap { URL(string: $0) }
        )
        let secondary: InfoSecondaryCta? = (raw["secondary_cta"] as? [String: Any]).flatMap { s in
            guard let label = s["label"] as? String,
                  let actionRaw = s["action"] as? String,
                  let action = InfoSecondaryCta.Action(rawValue: actionRaw) else { return nil }
            return InfoSecondaryCta(label: label, action: action)
        }
        let bullets: [InfoBullet] = (raw["bullets"] as? [[String: Any]] ?? []).compactMap { b in
            guard let text = b["text"] as? String else { return nil }
            let icon = (b["icon"] as? String).flatMap { InfoBulletIcon(rawValue: $0) }
            return InfoBullet(icon: icon, text: text)
        }
        return InfoAction(
            title: title,
            body: raw["body"] as? String,
            imageURL: (raw["image_url"] as? String).flatMap { URL(string: $0) },
            bullets: bullets,
            primary: primary,
            secondary: secondary
        )
    }
}

/// Server-shaped view returned by GET / POST advance. Decoded into Swift via
/// JSONSerialization because the wire shape is genuinely heterogeneous
/// (stepRuns vary per tool), and a strict Codable model would brittle on
/// every catalogue addition.
public struct FlowRunView {
    public let id: String
    public let state: FlowRunState
    public let outcome: FlowOutcome?
    public let cursorStepId: String?
    public let environment: String
    public let pendingAction: PendingAction?
    public let branding: Branding?
    /// A check-in's result, at the top level of the advance response
    /// (`check_in: {result, unit_date?, message_key}`).
    var checkIn: CheckInResult? = nil
    /// Phase 2b: a door scan's answer, `door` at the top level.
    public internal(set) var door: [String: Any]? = nil
    /// Phase 4: the claim an address step resolved `review` or `reject` on
    /// (`stepRuns[].signals.address.claim_id`), which the result screen's
    /// "This is wrong" disputes.
    var disputeClaimId: String? = nil
    /// AV-21 Booked screen: an agent visit still open in this run
    /// (`stepRuns[].signals.address.visit.id`), which the person may change
    /// or cancel.
    var openVisitId: String? = nil

    /// The dashboard branding layer for the run. Every field is optional: a
    /// value the operator never configured is nil, never a built-in default
    /// (defaults are applied last, where tokens are read).
    public struct Branding {
        public let displayName: String?
        public let logoURL: URL?
        public let primaryColor: String?
        public let redirectURL: URL?
        /// Operator-configured white-label customization delivered with the run.
        /// Sits below the SDK-init appearance and above the legacy
        /// primaryColor/logo fields in the merge. Optional; absent on legacy
        /// payloads.
        public let appearance: FlowAppearance?
        /// Operator-configured copy/messaging overrides delivered with the run.
        /// Sits below the SDK-init copy in the merge. Optional; absent on legacy
        /// payloads.
        public let copy: FlowCopy?
    }

    static func decode(_ json: Any) throws -> FlowRunView {
        guard let root = json as? [String: Any],
              let run = root["flowRun"] as? [String: Any],
              let id = run["id"] as? String,
              let stateRaw = run["state"] as? String,
              let state = FlowRunState(rawValue: stateRaw),
              let environment = run["environment"] as? String
        else {
            throw FlowError(code: .unknown, message: "Malformed flow run view")
        }
        let outcome = (run["outcome"] as? String).flatMap { FlowOutcome(rawValue: $0) }
        let cursor = run["cursorStepId"] as? String
        let action: PendingAction? = (run["pendingAction"] as? [String: Any]).map(PendingAction.decodeLenient)
        let branding = (root["branding"] as? [String: Any]).map { raw -> FlowRunView.Branding in
            let b = ServerBranding.fromJSONObject(raw)
            return Branding(
                displayName: b.displayName,
                logoURL: b.logoUrl.flatMap { URL(string: $0) },
                primaryColor: b.primaryColor,
                redirectURL: b.redirectUrl.flatMap { URL(string: $0) },
                appearance: b.appearance,
                copy: b.copy
            )
        }
        var view = FlowRunView(id: id, state: state, outcome: outcome, cursorStepId: cursor, environment: environment, pendingAction: action, branding: branding)
        view.checkIn = CheckInResult.decode(root["check_in"])
        view.door = root["door"] as? [String: Any]
        view.disputeClaimId = (root["stepRuns"] as? [[String: Any]])?.lazy.compactMap { step -> String? in
            guard let verdict = step["verdict"] as? String, verdict == "review" || verdict == "reject" else { return nil }
            return CheckInCapture.text(((step["signals"] as? [String: Any])?["address"] as? [String: Any])?["claim_id"])
        }.first
        view.openVisitId = (root["stepRuns"] as? [[String: Any]])?.lazy.compactMap { step -> String? in
            let visit = ((step["signals"] as? [String: Any])?["address"] as? [String: Any])?["visit"] as? [String: Any]
            guard ["awaiting_authorisation", "requested", "accepted", "in_progress"].contains(visit?["status"] as? String ?? "") else { return nil }
            return CheckInCapture.text(visit?["id"])
        }.first
        return view
    }
}

// MARK: - Settled runs

extension FlowRunView {
    /// True when the run is parked for a human reviewer. The server sets the
    /// state to `awaiting_review` and the pending action to `await_review`
    /// together; either one is enough.
    var isAwaitingReview: Bool {
        if state == .awaitingReview { return true }
        if case .awaitReview = pendingAction { return true }
        return false
    }

    /// True when the runner is done driving the run: a terminal state, or a
    /// review hold (the person is done; a reviewer decides later).
    var isSettled: Bool {
        switch state {
        case .completed, .errored, .cancelled, .abandoned: return true
        default: return isAwaitingReview
        }
    }

    /// The result delivered to the host app for a settled run.
    var settledResult: FlowRunResult {
        FlowRunResult(flowRunId: id, state: isAwaitingReview ? .awaitingReview : state, outcome: outcome)
    }

    enum EndScreen: Equatable { case success, review, notVerified }

    /// Which end screen a settled run shows.
    var endScreen: EndScreen {
        switch outcome {
        case .approve: return .success
        case .reject: return .notVerified
        case .manualReview: return .review
        case .none:
            if isAwaitingReview { return .review }
            return state == .errored ? .notVerified : .success
        }
    }
}

/// Terminal result delivered to the host app's completion handler.
public struct FlowRunResult: Sendable, Equatable {
    public let flowRunId: String
    public let state: FlowRunState
    public let outcome: FlowOutcome?
    /// True when the run handed back after background observation setup
    /// (HaA SDK-39): state `pending`, the server's outcome
    /// `awaiting_observation`. The check goes on over the next few nights;
    /// `UseSenseAddress.status()` and `open(from:)` show its progress.
    public var awaitingObservation: Bool = false
}

/// Options for `UseSenseFlows.run(...)`. flowRunId + sdkToken come from the
/// customer backend's `POST /v1/flow-runs` response; apiBaseUrl is the
/// production default unless the host wires a staging gateway.
public struct RunFlowOptions: Sendable {
    public let flowRunId: String
    public let sdkToken: String
    public let apiBaseURL: URL
    /// Developer-supplied white-label appearance (SDK-init layer). Highest
    /// priority in the merge; nil falls through to the server / built-in tokens.
    public let appearance: FlowAppearance?
    /// Developer-supplied copy/messaging overrides (SDK-init layer). Highest
    /// priority in the merge; nil falls through to the server / built-in copy.
    public let copy: FlowCopy?
    public init(
        flowRunId: String,
        sdkToken: String,
        apiBaseURL: URL = URL(string: "https://api.usesense.ai")!,
        appearance: FlowAppearance? = nil,
        copy: FlowCopy? = nil
    ) {
        self.flowRunId = flowRunId
        self.sdkToken = sdkToken
        self.apiBaseURL = apiBaseURL
        self.appearance = appearance
        self.copy = copy
    }
}
