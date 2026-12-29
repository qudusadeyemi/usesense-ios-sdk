//
//  DoorScanViewController.swift
//  UseSenseAR
//
//  The scan session (spec 9.3, Phase 2b contract section 3): intro, start,
//  walking, guidance, door, review, then the answer. ARKit, Core Location and
//  Core Motion live here only; everything they feed is recorded by
//  DoorScanRecorder and sent by DoorScanSubmission, which are tested
//  without a phone.
//

#if canImport(UIKit) && canImport(ARKit)
import ARKit
import AVFoundation
import CoreLocation
import CoreMotion
import SwiftUI
import UIKit
@_spi(UseSenseAddress) import UseSenseSDK

final class DoorScanViewController: UIViewController, ARSCNViewDelegate, ARSessionDelegate, CLLocationManagerDelegate {
    enum Stage { case intro, start, walking, review, sending, answer, stopped }

    /// DR-10: leaving the app stops the scan. A permission alert only
    /// resigns the app, so that stops a walk under way, never the start.
    static func stops(_ notification: Notification.Name, at stage: Stage) -> Bool {
        switch notification {
        case UIApplication.willResignActiveNotification: return stage == .walking
        case UIApplication.didEnterBackgroundNotification: return stage == .start || stage == .walking
        default: return false
        }
    }

    private let core: DoorScanCore
    private var limits: DoorScanLimits
    private let capability: String
    private let done: (Bool) -> Void
    /// Scans this phone sent for the step (the payload's `retry`).
    private var sentHere = 0
    /// The server took a scan as the door capture (accepted, received or
    /// with no checks): no photos are needed.
    private var answered = false
    private var finished = false

    private var stage: Stage = .intro
    private var sceneView: ARSCNView?
    private var recorder: DoorScanRecorder?
    private var mids = MidKeyframes<KeyframeBox>()
    private var startKeyframe: KeyframeBox?
    private var doorKeyframe: KeyframeBox?
    private var midKeyframe: KeyframeBox?
    private var door: DoorScanDoor?
    private var depth: DoorScanDepth = .none
    private var worldAlignment = "gravity"
    private var frameCount = 0
    /// Keyframes are rendered and encoded here, never on the main thread.
    private let encodeQueue = DispatchQueue(label: "ai.usesense.ar.keyframes", qos: .userInitiated)
    /// Keyframes being encoded. A mid candidate is skipped while two are,
    /// so ARKit's camera buffers are never held back.
    private var encoding = 0
    /// The finished scan on its way; kept so "Try again" resends it.
    private var outbox: DoorScanOutbox?
    private var locationAsked: CheckedContinuation<Void, Never>?

    private let location = CLLocationManager()
    private let altimeter = CMAltimeter()
    private var idleTimerWas = false

    // Overlay
    private let titleLabel = UILabel()
    private let bodyLabel = UILabel()
    private let guidanceLabel = UILabel()
    private let progress = UIProgressView(progressViewStyle: .default)
    private let thumbnails = UIStackView()
    private let primary = UIButton(type: .system)
    private let secondary = UIButton(type: .system)
    private var primaryAction: (() -> Void)?
    private var secondaryAction: (() -> Void)?

    init(core: DoorScanCore, limits: DoorScanLimits, capability: String, done: @escaping (Bool) -> Void) {
        self.core = core
        self.limits = limits
        self.capability = capability
        self.done = done
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // Portrait only; keyframes turn by the interface orientation.
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .portrait }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation { .portrait }
    override var shouldAutorotate: Bool { false }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(USColors.background)
        buildOverlay()
        let center = NotificationCenter.default
        // DR-10: foreground only; leaving the app stops the scan.
        center.addObserver(self, selector: #selector(leftApp(_:)), name: UIApplication.willResignActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(leftApp(_:)), name: UIApplication.didEnterBackgroundNotification, object: nil)
        showIntro()
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    // MARK: Stages

    private func showIntro() {
        stage = .intro
        show(title: "Scan your door",
             body: [
                 "1. Start at the street or gate.",
                 "2. Walk slowly to your door with the camera pointing ahead.",
                 "3. Three photos are taken on the way. No video leaves your phone.",
                 "We record your location, compass and the phone's movement while you scan. Next, your phone may ask to use the camera and your location.",
             ].joined(separator: "\n\n"),
             primary: ("Continue", { [weak self] in self?.consentThenCamera() }),
             secondary: ("Take photos instead", { [weak self] in self?.finish() }))
    }

    /// The consent is recorded (204) before the camera prompt.
    private func consentThenCamera() {
        setBusy("Saving your consent...")
        Task { @MainActor in
            do {
                try await core.recordConsent(textVersion: DoorScanSubmission.consentTextVersion, screenId: DoorScanSubmission.consentScreenId)
            } catch {
                show(title: "Scan your door", body: "We couldn't save your consent. Check your connection and try again.",
                     primary: ("Try again", { [weak self] in self?.consentThenCamera() }),
                     secondary: ("Take photos instead", { [weak self] in self?.finish() }))
                return
            }
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            guard granted else {
                show(title: "Camera is off", body: "The scan needs the camera. You can take photos of your door instead, or allow the camera in Settings.",
                     primary: ("Take photos instead", { [weak self] in self?.finish() }), secondary: nil)
                return
            }
            // Location is asked here, during the intro, so its alert never
            // lands on a scan that has started.
            await askLocation()
            startSensors()
            showStart()
        }
    }

    private func showStart() {
        stage = .start
        resetScan()
        runSession(reset: true)
        show(title: "Stand at the street or gate", body: "Hold the phone at chest height, camera pointing ahead, and tap Start.",
             primary: ("Start", { [weak self] in self?.beginWalking() }),
             secondary: ("Take photos instead", { [weak self] in self?.finish() }))
    }

    private func beginWalking() {
        resetScan()
        runSession(reset: true)
        recorder = DoorScanRecorder(limits: limits)
        outbox = nil
        stage = .walking
        idleTimerWas = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        show(title: "Walk slowly to your door", body: "", primary: ("This is my door", { [weak self] in self?.atDoor() }),
             secondary: ("Take photos instead", { [weak self] in self?.finish() }))
        primary.isEnabled = false
        progress.isHidden = false
        progress.progress = 0
    }

    private func resetScan() {
        recorder = nil
        mids = MidKeyframes<KeyframeBox>()
        startKeyframe = nil
        midKeyframe = nil
        doorKeyframe = nil
        door = nil
        depth = .none
        frameCount = 0
        outbox = nil
    }

    /// Discards the scan on the phone (DR-8, DR-10, 10 s lost).
    private func stopScan(_ message: String) {
        sceneView?.session.pause()
        UIApplication.shared.isIdleTimerDisabled = idleTimerWas
        resetScan()
        stage = .stopped
        show(title: "The scan stopped", body: message,
             primary: ("Start again", { [weak self] in self?.showStart() }),
             secondary: ("Take photos instead", { [weak self] in self?.finish() }))
    }

    @objc private func leftApp(_ note: Notification) {
        guard Self.stops(note.name, at: stage) else { return }
        stopScan("The scan stops when you leave the app. Nothing was sent.")
    }

    // MARK: AR

    private func runSession(reset: Bool) {
        if sceneView == nil {
            let v = ARSCNView(frame: view.bounds)
            v.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            v.session.delegate = self
            v.automaticallyUpdatesLighting = false
            view.insertSubview(v, at: 0)
            sceneView = v
        }
        let config = ARWorldTrackingConfiguration()
        config.planeDetection = [.horizontal, .vertical]
        worldAlignment = CLLocationManager.headingAvailable() ? "gravity_and_heading" : "gravity"
        config.worldAlignment = worldAlignment == "gravity_and_heading" ? .gravityAndHeading : .gravity
        if capability == "scan_depth", ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
        }
        sceneView?.session.run(config, options: reset ? [.resetTracking, .removeExistingAnchors] : [])
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard stage == .walking, let recorder else { return }
        let camera = frame.camera
        let m = camera.transform
        let q = simd_quatf(m).vector
        let tracking: DoorScanTracking
        var initializing = false
        switch camera.trackingState {
        case .normal: tracking = .normal
        case .limited(let reason):
            tracking = .limited
            initializing = reason == .initializing
        case .notAvailable: tracking = .lost
        }
        let wasStarted = recorder.started
        let guidance = recorder.frame(
            boot: frame.timestamp, wallClock: Date(),
            p: [Double(m.columns.3.x), Double(m.columns.3.y), Double(m.columns.3.z)],
            q: [Double(q.x), Double(q.y), Double(q.z), Double(q.w)],
            tracking: tracking, initializing: initializing, features: frame.rawFeaturePoints?.points.count ?? 0
        )
        if guidance == .starting {
            guidanceLabel.text = "Hold the phone steady, pointed ahead."
            return
        }
        frameCount += 1
        let t = recorder.durationMs
        // Keyframe 1 is the scan's first frame (t 0, started_at).
        if !wasStarted { startKeyframe = capture(frame, t: t) }
        if tracking == .normal, encoding < 2, mids.due(path: recorder.pathLengthM) {
            mids.add(path: recorder.pathLengthM, capture(frame, t: t))
        }
        if frameCount % 10 == 0 { countPlanes(frame) }
        switch guidance {
        case .overLimit:
            return stopScan("The scan went past \(Int(limits.maxPathM)) m or \(Int(limits.maxDurationS)) seconds. Nothing was sent.")
        case .lostTooLong:
            return stopScan("The camera lost track for 10 seconds. Nothing was sent.")
        case .starting: break
        case .lost: guidanceLabel.text = "Tracking lost. Point the camera at the path ahead."
        case .moveSlowly: guidanceLabel.text = "Move the phone slowly."
        case .slowDown: guidanceLabel.text = "Slow down."
        case .good: guidanceLabel.text = "Tracking good"
        }
        // The bar pauses while tracking is lost.
        if guidance != .lost { progress.setProgress(Float(recorder.progress), animated: false) }
        bodyLabel.text = "Walked \(Int(recorder.pathLengthM.rounded())) m"
        primary.isEnabled = recorder.reachedMinimum && startKeyframe != nil
    }

    private func countPlanes(_ frame: ARFrame) {
        guard let recorder else { return }
        let planes = frame.anchors.compactMap { $0 as? ARPlaneAnchor }
        recorder.planesHorizontal = planes.filter { $0.alignment == .horizontal }.count
        recorder.planesVertical = planes.filter { $0.alignment == .vertical }.count
        let cameraY = frame.camera.transform.columns.3.y
        // The ground: the lowest horizontal plane at least 0.5 m below the camera.
        recorder.groundY = planes.filter { $0.alignment == .horizontal }
            .map { $0.transform.columns.3.y }
            .filter { $0 < cameraY - 0.5 }
            .min().map(Double.init)
    }

    /// A keyframe from the camera image. Only the pixel buffer goes to the
    /// encode queue (never the ARFrame), where it is rendered straight to
    /// 960 px, turned to the interface orientation and encoded (JPEG, q80,
    /// no EXIF). Only the JPEG is kept.
    private func capture(_ frame: ARFrame, t: Int) -> KeyframeBox {
        let buffer = frame.capturedImage
        let orientation = DoorScanKeyframeEncoder.orientation(for: view.window?.windowScene?.interfaceOrientation ?? .portrait)
        let box = KeyframeBox(t: t)
        encoding += 1
        encodeQueue.async { [weak self] in
            let jpeg = autoreleasepool { DoorScanKeyframeEncoder.jpeg(CIImage(cvPixelBuffer: buffer), orientation: orientation) }
            DispatchQueue.main.async {
                box.jpeg = jpeg
                self?.encoding -= 1
            }
        }
        return box
    }

    // MARK: Door

    private func atDoor() {
        guard stage == .walking, let recorder, recorder.reachedMinimum, startKeyframe != nil, let sceneView,
              let frame = sceneView.session.currentFrame else { return }
        let camera = frame.camera.transform
        let center = CGPoint(x: sceneView.bounds.midX, y: sceneView.bounds.midY)
        if let query = sceneView.raycastQuery(from: center, allowing: .existingPlaneGeometry, alignment: .vertical),
           let hit = sceneView.session.raycast(query).first {
            let p = hit.worldTransform.columns.3
            let n = (hit.anchor as? ARPlaneAnchor)?.transform.columns.1
            door = DoorScanDoor(p: [Double(p.x), Double(p.y), Double(p.z)],
                                planeNormal: n.map { [Double($0.x), Double($0.y), Double($0.z)] }, source: "hit_test")
        } else {
            // No vertical plane: the door point 1.5 m ahead of the camera.
            let forward = -camera.columns.2
            let p = camera.columns.3 + forward * 1.5
            door = DoorScanDoor(p: [Double(p.x), Double(p.y), Double(p.z)], planeNormal: nil, source: "fallback")
        }
        depth = depthSummary(frame)
        countPlanes(frame)
        let t = recorder.durationMs
        doorKeyframe = capture(frame, t: t)
        midKeyframe = mids.pick(pathLength: recorder.pathLengthM) ?? capture(frame, t: t)
        sceneView.session.pause()
        UIApplication.shared.isIdleTimerDisabled = idleTimerWas
        guard limits.accepts(pathM: recorder.pathLengthM, durationMs: recorder.durationMs) else {
            return stopScan("The walk to your door must be \(Int(limits.minPathM)) to \(Int(limits.maxPathM)) m and \(Int(limits.minDurationS)) to \(Int(limits.maxDurationS)) seconds. Nothing was sent.")
        }
        // The encodes run in order on the encode queue, so every JPEG is in
        // place before the review shows.
        encodeQueue.async { [weak self] in DispatchQueue.main.async { self?.showReview() } }
    }

    private func depthSummary(_ frame: ARFrame) -> DoorScanDepth {
        let cameraPosition = frame.camera.transform.columns.3
        guard let sceneDepth = frame.sceneDepth else {
            // No depth source: the spread of what tracking saw (contract section 4).
            var distances = (frame.rawFeaturePoints?.points ?? []).map { Double(simd_distance($0, simd_make_float3(cameraPosition))) }
            distances += frame.anchors.compactMap { $0 as? ARPlaneAnchor }.map {
                Double(simd_distance(simd_make_float3($0.transform.columns.3), simd_make_float3(cameraPosition)))
            }
            return DoorScanDepth(mode: "none", doorDistanceM: nil, rangeM: DoorScanDepthSummary.trackedRange(distances: distances), planarity: nil)
        }
        let map = sceneDepth.depthMap
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
        let rowFloats = CVPixelBufferGetBytesPerRow(map) / MemoryLayout<Float32>.size
        guard let base = CVPixelBufferGetBaseAddress(map)?.assumingMemoryBound(to: Float32.self) else { return .none }
        var depths = [Float](repeating: 0, count: w * h)
        for y in 0..<h { for x in 0..<w { depths[y * w + x] = base[y * rowFloats + x] } }
        var confidence: [UInt8]?
        if let c = sceneDepth.confidenceMap {
            CVPixelBufferLockBaseAddress(c, .readOnly)
            if let cb = CVPixelBufferGetBaseAddress(c)?.assumingMemoryBound(to: UInt8.self) {
                let row = CVPixelBufferGetBytesPerRow(c)
                var out = [UInt8](repeating: 0, count: w * h)
                for y in 0..<h { for x in 0..<w { out[y * w + x] = cb[y * row + x] } }
                confidence = out
            }
            CVPixelBufferUnlockBaseAddress(c, .readOnly)
        }
        let k = frame.camera.intrinsics
        let sx = Float(w) / Float(frame.camera.imageResolution.width)
        let sy = Float(h) / Float(frame.camera.imageResolution.height)
        return DoorScanDepthSummary.compute(depths: depths, confidence: confidence, width: w, height: h,
                                            fx: k[0][0] * sx, fy: k[1][1] * sy, cx: k[2][0] * sx, cy: k[2][1] * sy)
    }

    // MARK: Review and send

    private func showReview() {
        guard let recorder, let door, let s = startKeyframe?.jpeg, let m = midKeyframe?.jpeg, let d = doorKeyframe?.jpeg,
              let ts = startKeyframe?.t, let tm = midKeyframe?.t, let td = doorKeyframe?.t else {
            return stopScan("The photos on the way could not be taken. Nothing was sent.")
        }
        // The scan is finished: one outbox for it, its keyframes uploading
        // now. The other mid candidates are let go.
        mids = MidKeyframes<KeyframeBox>()
        let capability = capability, worldAlignment = worldAlignment, depth = depth
        let retry = limits.retryIndex(sentHere: sentHere)
        let box = DoorScanOutbox(core: core, capability: capability, keyframes: [(ts, s), (tm, m), (td, d)]) { scanId, keyframes in
            recorder.payload(scanId: scanId, capability: capability, worldAlignment: worldAlignment, door: door,
                             depth: depth, keyframes: keyframes, retry: retry, device: .current).text()
        }
        outbox = box
        Task { @MainActor in try? await box.upload() }
        stage = .review
        sceneView?.isHidden = true
        progress.isHidden = true
        guidanceLabel.text = nil
        thumbnails.arrangedSubviews.forEach { $0.removeFromSuperview() }
        // The thumbnail tray (UPLOAD-v1): each keyframe draws its upload state.
        for (item, jpeg) in zip(box.items, [s, m, d]) {
            item.thumbnail = DoorScanKeyframeEncoder.thumbnail(jpeg).map { UIImage(cgImage: $0) }
        }
        let tray = UIHostingController(rootView: UploadThumbnailStrip(group: box.group, size: 88))
        tray.view.backgroundColor = .clear
        addChild(tray)
        thumbnails.addArrangedSubview(tray.view)
        tray.didMove(toParent: self)
        thumbnails.isHidden = false
        show(title: "Your scan", body: "These three photos and the path you walked will be sent.",
             primary: ("Use this scan", { [weak self] in self?.send() }),
             secondary: ("Scan again", { [weak self] in self?.again() }))
    }

    private func again() {
        thumbnails.isHidden = true
        children.filter { $0 is UIHostingController<UploadThumbnailStrip> }.forEach { $0.willMove(toParent: nil); $0.removeFromParent() }
        sceneView?.isHidden = false
        showStart()
    }

    /// Sends the scan in the outbox. "Try again" calls this again: the same
    /// scan_id, keyframe ids and text, with a fresh assertion.
    private func send() {
        guard let outbox else { return }
        stage = .sending
        // The tray stays up: the person sees the keyframes finish sending.
        setBusy(outbox.group.hasInFlight ? UploadCopyText.waiting : UploadCopyText.sending(UploadCopyText.noun(.scan)))
        Task { @MainActor in
            do {
                let answer = try await outbox.send()
                sentHere += 1
                self.outbox = nil
                handle(answer)
            } catch DoorScanOutbox.Failure.tooLarge {
                stopScan("This scan is too large to send. Nothing was sent.")
            } catch {
                showNotSent(error)
            }
        }
    }

    private func showNotSent(_ error: Error) {
        var retry: (String, () -> Void)?
        switch DoorScanAnswer.retry(error) {
        case .sameScan: retry = ("Try again", { [weak self] in self?.send() })
        case .newScan:
            // A refused keyframe: a new scan with new photos.
            outbox = nil
            retry = ("Scan again", { [weak self] in self?.again() })
        case .none: break
        }
        show(title: "Not sent", body: DoorScanAnswer.failureMessage(error),
             primary: ("Take photos instead", { [weak self] in self?.finish() }), secondary: retry)
    }

    private func handle(_ answer: DoorScanAnswer) {
        stage = .answer
        thumbnails.isHidden = true
        switch answer.next {
        case .done:
            answered = true
            show(title: "Thank you", body: answer.message, primary: ("Continue", { [weak self] in self?.finish() }), secondary: nil)
        case .offerRescan:
            limits.retriesLeft = answer.retriesLeft
            show(title: "Scan again?", body: answer.message,
                 primary: ("Scan again", { [weak self] in self?.again() }),
                 secondary: ("Take photos instead", { [weak self] in self?.finish() }))
        case .photos:
            show(title: "Photos of your door", body: answer.message, primary: ("Continue", { [weak self] in self?.finish() }), secondary: nil)
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        sceneView?.session.pause()
        location.stopUpdatingLocation()
        location.stopUpdatingHeading()
        altimeter.stopRelativeAltitudeUpdates()
        if stage == .walking { UIApplication.shared.isIdleTimerDisabled = idleTimerWas }
        let answered = self.answered
        let done = self.done
        dismiss(animated: true) { done(answered) }
    }

    // MARK: Sensors

    /// Asks for location while the intro shows, and waits for the answer.
    private func askLocation() async {
        guard Bundle.main.object(forInfoDictionaryKey: "NSLocationWhenInUseUsageDescription") != nil,
              location.authorizationStatus == .notDetermined else { return }
        location.delegate = self
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            locationAsked = c
            location.requestWhenInUseAuthorization()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager.authorizationStatus != .notDetermined, let c = locationAsked else { return }
        locationAsked = nil
        c.resume()
    }

    private func startSensors() {
        location.delegate = self
        location.desiredAccuracy = kCLLocationAccuracyBest
        location.distanceFilter = kCLDistanceFilterNone
        location.headingFilter = kCLHeadingFilterNone
        if Bundle.main.object(forInfoDictionaryKey: "NSLocationWhenInUseUsageDescription") != nil {
            location.startUpdatingLocation()
        }
        if CLLocationManager.headingAvailable() { location.startUpdatingHeading() }
        // CMAltimeter needs NSMotionUsageDescription; without it there is no pressure.
        if CMAltimeter.isRelativeAltitudeAvailable(), Bundle.main.object(forInfoDictionaryKey: "NSMotionUsageDescription") != nil {
            altimeter.startRelativeAltitudeUpdates(to: .main) { [weak self] data, _ in
                guard let data, self?.stage == .walking else { return }
                self?.recorder?.pressure(boot: data.timestamp, hpa: data.pressure.doubleValue * 10)
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard stage == .walking, let recorder else { return }
        for l in locations {
            recorder.fix(at: l.timestamp, lat: l.coordinate.latitude, lng: l.coordinate.longitude, accM: l.horizontalAccuracy,
                         mock: l.sourceInformation?.isSimulatedBySoftware ?? false)
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        guard stage == .walking, let recorder else { return }
        let deg = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
        recorder.heading(at: newHeading.timestamp, deg: deg, accDeg: newHeading.headingAccuracy)
    }

    // MARK: Overlay

    private func buildOverlay() {
        // Theme tokens (FlowAppearance), not system fonts and colours.
        titleLabel.font = USUIKitTheme.displayFont(22, textStyle: .title2)
        titleLabel.textColor = USUIKitTheme.foreground
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        titleLabel.accessibilityTraits = .header
        for l in [bodyLabel, guidanceLabel] {
            l.font = USUIKitTheme.bodyFont(16)
            l.textColor = USUIKitTheme.foreground
            l.adjustsFontForContentSizeCategory = true
            l.numberOfLines = 0
        }
        guidanceLabel.font = USUIKitTheme.bodyFont(17, semibold: true, textStyle: .headline)
        bodyLabel.textColor = USUIKitTheme.mutedForeground
        progress.isHidden = true
        thumbnails.axis = .vertical
        thumbnails.spacing = 8
        thumbnails.isHidden = true
        thumbnails.heightAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        primary.titleLabel?.font = USUIKitTheme.bodyFont(17, semibold: true, textStyle: .headline)
        primary.titleLabel?.adjustsFontForContentSizeCategory = true
        primary.backgroundColor = USUIKitTheme.primary
        primary.setTitleColor(USUIKitTheme.primaryForeground, for: .normal)
        primary.setTitleColor(USUIKitTheme.primaryForeground.withAlphaComponent(0.5), for: .disabled)
        primary.layer.cornerRadius = USUIKitTheme.buttonRadius
        secondary.titleLabel?.font = USUIKitTheme.bodyFont(16, semibold: true)
        secondary.titleLabel?.adjustsFontForContentSizeCategory = true
        secondary.setTitleColor(USUIKitTheme.primary, for: .normal)
        secondary.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        primary.heightAnchor.constraint(greaterThanOrEqualToConstant: 50).isActive = true
        primary.addTarget(self, action: #selector(tapPrimary), for: .touchUpInside)
        secondary.addTarget(self, action: #selector(tapSecondary), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [titleLabel, guidanceLabel, bodyLabel, progress, thumbnails, primary, secondary])
        stack.axis = .vertical
        stack.spacing = 12
        let card = UIView()
        card.backgroundColor = USUIKitTheme.card.withAlphaComponent(0.95)
        card.layer.cornerRadius = USUIKitTheme.cardRadius + 4
        card.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        view.addSubview(card)
        let g = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: g.leadingAnchor, constant: 16),
            card.trailingAnchor.constraint(equalTo: g.trailingAnchor, constant: -16),
            card.bottomAnchor.constraint(equalTo: g.bottomAnchor, constant: -16),
            card.topAnchor.constraint(greaterThanOrEqualTo: g.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 16),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -16),
        ])
    }

    private func show(title: String, body: String, primary p: (String, () -> Void), secondary s: (String, () -> Void)?) {
        titleLabel.text = title
        bodyLabel.text = body
        if stage != .walking { guidanceLabel.text = nil }
        primary.setTitle(p.0, for: .normal)
        primary.isEnabled = true
        primary.isHidden = false
        primaryAction = p.1
        secondary.setTitle(s?.0, for: .normal)
        secondary.isHidden = s == nil
        secondaryAction = s?.1
        UIAccessibility.post(notification: .screenChanged, argument: titleLabel)
    }

    private func setBusy(_ text: String) {
        bodyLabel.text = text
        primary.isHidden = true
        secondary.isHidden = true
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    @objc private func tapPrimary() { primaryAction?() }
    @objc private func tapSecondary() { secondaryAction?() }
}

/// A keyframe being encoded: its time, and the JPEG once ready (the only
/// image kept).
final class KeyframeBox {
    let t: Int
    var jpeg: Data?

    init(t: Int) { self.t = t }
}
#endif
