//
//  FlowStepExtension.swift
//  UseSense
//
//  The Flow runner's extension point. An optional module (today
//  UseSenseAddress, the Human at Address steps) registers one extension at
//  launch; it declares the capabilities it adds and the pending-action kinds
//  it renders, and renders them through the host the runner lends it. The
//  core links none of the module's frameworks and announces none of its
//  capabilities unless it is registered, so the server sends such an app its
//  fallbacks (a plain form for an address) instead.
//
//  The same pattern as the door scan's provider: a protocol and a registry,
//  set by the module's `register()`.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Implemented by an optional module. Register it with
/// `FlowStepExtensions.register(_:)`.
@_spi(UseSenseAddress) public protocol FlowStepExtension: AnyObject {
    /// The pending-action kinds this extension renders: `capture:<variant>`
    /// for a capture variant (for example `capture:address`), or a
    /// top-level kind (for example `observation`).
    var actionKinds: Set<String> { get }

    /// The capability strings this install announces for the extension, in
    /// order, read when a run's client is made. Only what can work here.
    func capabilities() -> [String]

    /// The identity of the held surface (a screen with the person's
    /// answers) `action` is shown on, or nil when it is not shown on one.
    /// Two actions with the same identity on the same step reuse the
    /// surface across an `invalid_input` re-render.
    func surface(kind: String, action: Data) -> FlowStepSurface?

    #if canImport(UIKit)
    /// The per-run part, made once when the runner starts.
    @MainActor func makeRunHandler(host: FlowStepHost) -> FlowStepRunHandler
    #endif
}

/// What a held surface is, for `FormSurface`.
@_spi(UseSenseAddress) public struct FlowStepSurface: Equatable {
    public let kind: String
    public let fieldKeys: [String]

    public init(kind: String, fieldKeys: [String] = []) {
        self.kind = kind
        self.fieldKeys = fieldKeys
    }
}

/// The registered extensions.
@_spi(UseSenseAddress) public enum FlowStepExtensions {
    private static let lock = NSLock()
    private static var _all: [FlowStepExtension] = []

    /// Registers `ext`. Registering the same object again does nothing.
    public static func register(_ ext: FlowStepExtension) {
        lock.lock(); defer { lock.unlock() }
        if !_all.contains(where: { $0 === ext }) { _all.append(ext) }
    }

    /// Removes `ext` (tests).
    public static func unregister(_ ext: FlowStepExtension) {
        lock.lock(); defer { lock.unlock() }
        _all.removeAll { $0 === ext }
    }

    public static var all: [FlowStepExtension] {
        lock.lock(); defer { lock.unlock() }
        return _all
    }

    /// The extension that renders `kind`, if one is registered.
    public static func handler(for kind: String) -> FlowStepExtension? {
        all.first { $0.actionKinds.contains(kind) }
    }

    static func renders(_ kind: String) -> Bool { handler(for: kind) != nil }

    /// Every registered extension's capabilities, in registration order.
    static var capabilities: [String] {
        var seen = Set<String>()
        return all.flatMap { $0.capabilities() }.filter { seen.insert($0).inserted }
    }
}

#if canImport(UIKit)
/// The per-run part of an extension. Every call is on the main thread.
@_spi(UseSenseAddress) @MainActor public protocol FlowStepRunHandler: AnyObject {
    /// Renders a pending action of one of the extension's kinds. Called on
    /// every render while the run is parked on it, including the re-render
    /// after an `invalid_input`, which must refresh the surface already up
    /// (with `host.fieldErrors`) rather than present a second one.
    func present(kind: String, action: Data)

    /// True while a surface this handler presented holds the person's
    /// answers (see `FlowStepHost.surfacePresented`).
    var holdsSurface: Bool { get }

    /// Ends whatever the step started (sensors, uploads) and forgets its
    /// surface state. Called when the surface is taken down, when an error
    /// screen replaces it and when the run finishes. Must not dismiss.
    func tearDown()

    /// Extra actions on the run's result screen (`FlowResultView`). Returns
    /// true when it changed `screen`. `presenter` is the result screen's
    /// host, once it is up.
    func configureResult(_ screen: inout FlowResultView, view: FlowRunView, presenter: @escaping () -> UIViewController?) -> Bool

    /// Extra controls under an info screen's buttons.
    func infoAccessories(for view: FlowRunView) -> [UIView]
}

/// What the Flow runner lends an extension's run handler.
@_spi(UseSenseAddress) @MainActor public protocol FlowStepHost: AnyObject {
    /// The runner itself, to present from.
    var presenter: UIViewController { get }
    /// The run's client.
    var client: FlowsClient { get }
    var options: RunFlowOptions { get }
    /// The run view last read.
    var currentView: FlowRunView? { get }
    /// The org lockup for the top of each surface.
    var brandingHeader: USBrandingHeader? { get }
    /// Per-field errors from the last `invalid_input` (cleared on the next
    /// good advance).
    var fieldErrors: [String: String] { get set }

    /// Posts `inputs` and renders what comes back. `intercept` sees a
    /// `FlowError` first and returns true when it handled it (the runner
    /// then does nothing more); `beforeRender` sees the new view first and
    /// calls `proceed` to render it.
    func advance(
        inputs: [String: Any],
        intercept: ((FlowError) async -> Bool)?,
        beforeRender: ((FlowRunView, @escaping () -> Void) -> Void)?
    ) async
    /// Reads the run and renders it.
    func load() async
    /// Reads the run without rendering; true when it was read.
    @discardableResult func reload() async -> Bool
    func render()
    /// Cancels the run (the person declined).
    func cancelRun() async
    /// Ends the runner with `result`.
    func finish(_ result: Result<FlowRunResult, FlowError>)
    func presentTerminalError(_ error: FlowError)
    func presentUnsupported(kind: String)
    func showSpinner(message: String?)
    func hideSpinner()
    /// Records that `kind`/`action`'s held surface is now up.
    func surfacePresented(kind: String, action: Data)
    /// Takes the held surface down (and anything over it), then calls
    /// `completion`.
    func tearDownSurface(_ completion: @escaping () -> Void)
    /// The run's face capture (primer, then the capture), with `purpose` on
    /// its init-session; `onCaptured` gets the capture's session id in place
    /// of the face step's own advance.
    func presentFaceCapture(toolId: String?, purpose: String?, onCaptured: @escaping (String) -> Void)
}

/// Photos the address steps upload, encoded as the runner's document upload
/// encodes them (downscaled, then JPEG quality stepped down until it fits).
@_spi(UseSenseAddress) public enum FlowUploadImage {
    @MainActor public static func encode(_ image: UIImage) -> String? {
        FlowsRunnerViewController.encodeDocumentForUpload(image)
    }
}

@_spi(UseSenseAddress) public extension UIViewController {
    /// The controller a new modal can be presented from: the last one in
    /// this one's presentation chain that is not on its way out.
    var usTopPresenter: UIViewController {
        var top = self
        while let next = top.presentedViewController, !next.isBeingDismissed {
            top = next
        }
        return top
    }
}
#endif
