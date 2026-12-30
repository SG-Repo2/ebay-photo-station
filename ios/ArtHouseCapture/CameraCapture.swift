import AVFoundation
import CoreImage
import ImageIO
import SwiftUI
import UIKit

enum CameraProblem: LocalizedError {
    case denied, unavailable, configuration, interrupted, capture

    var errorDescription: String? {
        switch self {
        case .denied: return "Enable Camera for Art House Capture in Settings → Privacy & Security."
        case .unavailable: return "Rear camera unavailable. Check the phone and retry."
        case .configuration: return "Cannot set focus or exposure. Check the stage lighting and retry."
        case .interrupted: return "Camera interrupted. Close other camera apps or wait for the phone to cool."
        case .capture: return "No JPEG captured. Check focus and lighting, then retry."
        }
    }
}

@MainActor
final class CameraCapture: ObservableObject, StationCamera {
    private let driver = PhotoDriver()
    private var observers: [NSObjectProtocol] = []
    private var active = false
    private var epoch = 0
    @Published private(set) var ready = false
    @Published private(set) var problem: CameraProblem?
    var session: AVCaptureSession { driver.session }
    @Published private(set) var kind = FramingProfile.card {
        didSet {
            if kind != .card { UserDefaults.standard.set(kind.rawValue, forKey: "lastMediaProfile") }
        }
    }
    private var previewLease: String?
    private var previewReason = "Normal"
    private var fps = 0.0, kbps = 0.0
    private var videoIssue: String?
    @Published private(set) var profile = Framing.load(.card)
    @Published private(set) var zoomRange: ClosedRange<CGFloat> = 1...1
    @Published private(set) var locked = false
    @Published private(set) var streaming = false
    @Published private(set) var adjusting = false
    @Published private(set) var controlIssue: String?
    private var sessionID: String?
    private var adjustment = 0
    private var stationMode = false
    var angle: CGFloat { PreviewSurface.angle(in: UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }) }

    func prepare(_ state: StationState) {
        let selected = state.framingProfile ?? state.itemType.map { FramingProfile.preferred(for: $0) } ?? kind
        guard sessionID != state.id || !stationMode || (state.id != nil && selected != kind) else { return }
        sessionID = state.id
        if let custom = state.custom,
           let next = try? custom.patch.updated(Framing.load(selected), kind: selected, angle: angle, range: zoomRange) {
            stationMode = true
            kind = selected
            apply(next, lock: custom.lockFocusExposure)
        } else {
            loadMode(selected)
        }
    }

    func loadMode(_ type: FramingProfile) {
        stationMode = true
        kind = type
        let next = Framing.load(type)
        apply(next, lock: locked && next.focus == profile.focus)
    }

    func framing(for state: StationState) -> Framing? { profile }

    func apply(_ value: Framing, lock: Bool = false) {
        profile = value.normalized
        if ready {
            let zoom = value.zoom(in: zoomRange)
            if zoom != value.zoom { profile.calibratedAngle = nil }
            profile.zoom = zoom
        }
        locked = lock
        adjustment += 1
        let token = adjustment
        guard ready else { return }
        adjusting = true
        let snapshot = profile
        Task {
            guard token == adjustment else { return }
            var result = await driver.apply(snapshot, lock: lock)
            if result == nil {
                result = "Zoom did not settle. Check framing."
                for _ in 0..<60 {
                    guard token == adjustment else { return }
                    let hardware = await driver.readControls()
                    if !hardware.ramping && abs(hardware.zoom - snapshot.zoom) < 0.01 {
                        result = nil
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(35))
                }
            }
            guard token == adjustment else { return }
            adjusting = false
            controlIssue = result
            if result != nil { locked = false; profile.calibratedAngle = nil }
        }
    }

    func start() {
        active = true
        epoch += 1
        let token = epoch
        ready = false
        problem = nil
        if observers.isEmpty {
            observe(AVCaptureSession.wasInterruptedNotification) { camera in
                camera.ready = false
                camera.problem = .interrupted
            }
            observe(AVCaptureSession.interruptionEndedNotification) { $0.start() }
            observe(AVCaptureSession.runtimeErrorNotification) { camera in
                camera.ready = false
                camera.problem = .unavailable
                camera.driver.stop()
            }
        }
        Task {
            var granted = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                granted = await AVCaptureDevice.requestAccess(for: .video)
            }
            guard active, epoch == token else { return }
            guard granted else { problem = .denied; return }
            let failure = await driver.start()
            guard active, epoch == token else { return }
            let range = await driver.zoomRange()
            guard active, epoch == token else { return }
            zoomRange = range
            problem = failure
            ready = failure == nil
            if ready && stationMode { apply(profile) }
        }
    }

    private func observe(_ name: Notification.Name, action: @escaping @MainActor (CameraCapture) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: session, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.active else { return }
                action(self)
            }
        })
    }

    func stop() {
        active = false
        epoch += 1
        ready = false
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        driver.stop()
    }

    func jpeg(angle: CGFloat) async throws -> Data {
        guard ready, active else { throw CameraProblem.unavailable }
        return try await driver.capture(angle: angle)
    }

    // The Dual camera still delivers a UIImage to the peer thumbnail path.
    func capture(_ done: @escaping (UIImage?) -> Void) {
        Task {
            do { done(UIImage(data: try await jpeg(angle: angle))) }
            catch { done(nil) }
        }
    }
}

// All session mutations and delegate bookkeeping run on this queue, including
// shutdown. UIKit owns only the preview layer.
private final class PhotoDriver: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "ArtHouseCapture.camera", qos: .userInitiated)
    private let output = AVCapturePhotoOutput()
    private var captureID: Int64?
    private var completion: CheckedContinuation<Data, Error>?
    private var jpeg: Data?

    func start() async -> CameraProblem? {
        await withCheckedContinuation { continuation in
            queue.async {
                if let issue = self.configure() {
                    continuation.resume(returning: issue)
                    return
                }
                if !self.session.isRunning { self.session.startRunning() }
                let available = self.session.isRunning && !self.session.isInterrupted
                continuation.resume(returning: available ? nil : .interrupted)
            }
        }
    }

    private func configure() -> CameraProblem? {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        else { return .unavailable }
        if session.inputs.isEmpty {
            guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input)
            else { return .unavailable }
            session.beginConfiguration()
            session.sessionPreset = .photo
            session.addInput(input)
            guard session.canAddOutput(output) else {
                session.removeInput(input)
                session.commitConfiguration()
                return .unavailable
            }
            session.addOutput(output)
            session.commitConfiguration()
        }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            guard device.isFocusModeSupported(.continuousAutoFocus),
                  device.isExposureModeSupported(.continuousAutoExposure) else { return .configuration }
            device.focusMode = .continuousAutoFocus
            device.exposureMode = .continuousAutoExposure
            if device.hasTorch && device.isTorchModeSupported(.off) { device.torchMode = .off }
        } catch { return .configuration }
        return output.availablePhotoCodecTypes.contains(.jpeg) ? nil : .unavailable
    }

    let sampler = StageSampler()
    private let video = AVCaptureVideoDataOutput()
    private var detachAfterPhoto = false

    func readControls() async -> (zoom: CGFloat, safe: CGFloat, locked: Bool, ramping: Bool) {
        await withCheckedContinuation { reply in
            queue.async {
                guard let device = (self.session.inputs.first as? AVCaptureDeviceInput)?.device else {
                    reply.resume(returning: (1, 1, false, false))
                    return
                }
                let safe = min(device.maxAvailableVideoZoomFactor,
                               max(device.minAvailableVideoZoomFactor, device.activeFormat.videoZoomFactorUpscaleThreshold))
                reply.resume(returning: (device.videoZoomFactor, safe,
                                         device.focusMode == .locked && device.exposureMode == .locked, device.isRampingVideoZoom))
            }
        }
    }

    func enablePreview() async -> Bool {
        await withCheckedContinuation { reply in
            queue.async {
                self.detachAfterPhoto = false
                if self.session.outputs.contains(self.video) { reply.resume(returning: true); return }
                guard self.completion == nil, self.session.isRunning, self.session.canAddOutput(self.video)
                else { reply.resume(returning: false); return }
                self.video.alwaysDiscardsLateVideoFrames = true
                self.session.beginConfiguration()
                self.session.addOutput(self.video)
                if let connection = self.video.connection(with: .video), connection.isVideoRotationAngleSupported(0) {
                    connection.videoRotationAngle = 0
                }
                self.video.setSampleBufferDelegate(self.sampler, queue: self.sampler.queue)
                self.session.commitConfiguration()
                reply.resume(returning: true)
            }
        }
    }

    func endPreview() {
        queue.async {
            self.sampler.cancel()
            guard self.session.outputs.contains(self.video) else { return }
            // Avoid changing session outputs mid-exposure.
            if self.completion != nil { self.detachAfterPhoto = true }
            else { self.detachVideo() }
        }
    }

    private func detachVideo() {
        video.setSampleBufferDelegate(nil, queue: nil)
        session.removeOutput(video)
        detachAfterPhoto = false
    }

    func zoomRange() async -> ClosedRange<CGFloat> {
        await withCheckedContinuation { reply in
            queue.async {
                guard let device = (self.session.inputs.first as? AVCaptureDeviceInput)?.device
                else { reply.resume(returning: 1...1); return }
                let minimum = device.minAvailableVideoZoomFactor
                let safe = max(minimum, device.activeFormat.videoZoomFactorUpscaleThreshold)
                reply.resume(returning: minimum...min(safe, device.maxAvailableVideoZoomFactor))
            }
        }
    }

    func apply(_ profile: Framing, lock: Bool) async -> String? {
        await withCheckedContinuation { reply in
            queue.async {
                guard let device = (self.session.inputs.first as? AVCaptureDeviceInput)?.device,
                      (try? device.lockForConfiguration()) != nil else {
                    reply.resume(returning: "Camera controls unavailable. Retry calibration.")
                    return
                }
                defer { device.unlockForConfiguration() }
                if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
                if abs(device.videoZoomFactor - profile.zoom) > 0.001 {
                    device.ramp(toVideoZoomFactor: profile.zoom, withRate: 4)
                }
                if lock {
                    guard device.isFocusModeSupported(.locked), device.isExposureModeSupported(.locked)
                    else { reply.resume(returning: "Focus or exposure lock unavailable."); return }
                    device.focusMode = .locked
                    device.exposureMode = .locked
                } else {
                    if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = profile.focus }
                    if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = profile.focus }
                    device.focusMode = .continuousAutoFocus
                    device.exposureMode = .continuousAutoExposure
                }
                reply.resume(returning: nil)
            }
        }
    }

    func stop() {
        queue.async {
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    func capture(angle: CGFloat) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard self.completion == nil, self.session.isRunning, !self.session.isInterrupted,
                      let connection = self.output.connection(with: .video), connection.isActive,
                      connection.isVideoRotationAngleSupported(angle) else {
                    continuation.resume(throwing: CameraProblem.interrupted)
                    return
                }
                connection.videoRotationAngle = angle
                let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
                settings.flashMode = .off
                self.completion = continuation
                self.captureID = settings.uniqueID
                self.output.capturePhoto(with: settings, delegate: self)
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        let id = photo.resolvedSettings.uniqueID
        let data = error == nil ? photo.fileDataRepresentation() : nil
        queue.async {
            if self.captureID == id { self.jpeg = data }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        let id = resolvedSettings.uniqueID
        queue.async {
            guard self.captureID == id else { return }
            if let data = self.jpeg {
                self.completion?.resume(returning: data)
            } else {
                self.completion?.resume(throwing: CameraProblem.capture)
            }
            self.completion = nil
            self.captureID = nil
            self.jpeg = nil
            if self.detachAfterPhoto { self.detachVideo() }
        }
    }
}

final class PreviewSurface: UIView {
    var fire: (() -> Void)?
    var framing: Framing?
    var focus: ((CGPoint) -> Void)?
    private let shade = CAShapeLayer()
    private let tape = CAShapeLayer()
    private let safe = CAShapeLayer()
    private let centerGuide = CAShapeLayer()
    private let danger = CAShapeLayer()

    @objc func tapped(_ gesture: UITapGestureRecognizer) {
        let location = gesture.location(in: self)
        if videoRect.contains(location) { focus?(preview.captureDevicePointConverted(fromLayerPoint: location)) }
    }

    private var videoRect: CGRect {
        preview.layerRectConverted(fromMetadataOutputRect: CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    private func drawGuide() {
        guard let framing else { return }
        let video = videoRect
        guard !video.isEmpty, !video.isInfinite else { return }
        func rect(_ r: CGRect) -> CGRect {
            CGRect(x: video.minX + r.minX * video.width, y: video.minY + r.minY * video.height,
                   width: r.width * video.width, height: r.height * video.height)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for shape in [shade, danger, tape, centerGuide, safe] where shape.superlayer == nil { layer.addSublayer(shape) }
        let path = UIBezierPath(rect: video)
        path.append(UIBezierPath(rect: rect(framing.crop)))
        shade.path = path.cgPath
        shade.fillRule = .evenOdd
        shade.fillColor = UIColor.black.withAlphaComponent(0.55).cgColor
        danger.path = UIBezierPath(rect: rect(framing.excluded)).cgPath
        danger.fillColor = UIColor.systemRed.withAlphaComponent(0.42).cgColor
        tape.path = UIBezierPath(rect: rect(framing.guide)).cgPath
        tape.strokeColor = UIColor.white.cgColor
        tape.fillColor = nil
        tape.lineDashPattern = [5, 4]
        let crop = rect(framing.crop)
        let axes = UIBezierPath()
        axes.move(to: CGPoint(x: crop.minX, y: crop.midY))
        axes.addLine(to: CGPoint(x: crop.maxX, y: crop.midY))
        axes.move(to: CGPoint(x: crop.midX, y: crop.minY))
        axes.addLine(to: CGPoint(x: crop.midX, y: crop.maxY))
        centerGuide.path = axes.cgPath
        centerGuide.strokeColor = UIColor.white.withAlphaComponent(0.44).cgColor
        centerGuide.fillColor = nil
        centerGuide.lineWidth = 0.75
        safe.path = UIBezierPath(rect: crop).cgPath
        safe.fillColor = nil
        safe.lineWidth = 2
        safe.strokeColor = (framing.overlap ? UIColor.systemRed : UIColor.systemMint).cgColor
    }
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    static func angle(in scene: UIWindowScene?) -> CGFloat {
        let orientation: UIInterfaceOrientation?
        if #available(iOS 26.0, *) { orientation = scene?.effectiveGeometry.interfaceOrientation }
        else { orientation = scene?.interfaceOrientation }
        switch orientation {
        case .landscapeLeft: return 180
        case .landscapeRight: return 0
        case .portraitUpsideDown: return 270
        default: return 90
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let angle = Self.angle(in: window?.windowScene)
        if let connection = preview.connection, connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
        drawGuide()
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    var shutter: (() -> Void)? = nil
    var framing: Framing? = nil
    var focus: ((CGPoint) -> Void)? = nil

    func makeUIView(context: Context) -> PreviewSurface {
        let view = PreviewSurface()
        view.preview.session = session
        view.preview.videoGravity = .resizeAspect
        if framing != nil {
            view.addGestureRecognizer(UITapGestureRecognizer(target: view, action: #selector(PreviewSurface.tapped)))
        }
        return view
    }

    static func dismantleUIView(_ view: PreviewSurface, coordinator: ()) {
        view.setShutter(nil)
        view.preview.session = nil
    }

    func updateUIView(_ view: PreviewSurface, context: Context) {
        view.framing = framing
        view.focus = focus
        view.setShutter(shutter)
        view.setNeedsLayout()
    }
}

// One outstanding sample request. No video buffers cross into the photo queue.
private final class StageSampler: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "ArtHouseCapture.preview", qos: .utility)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var request: (id: UUID, angle: CGFloat, reduced: Bool, reply: CheckedContinuation<(Data, Int64)?, Never>)?

    func sample(angle: CGFloat, reduced: Bool) async -> (Data, Int64)? {
        await withCheckedContinuation { reply in
            queue.async {
                let id = UUID()
                self.request?.reply.resume(returning: nil)
                self.request = (id, angle, reduced, reply)
                self.queue.asyncAfter(deadline: .now() + .milliseconds(180)) {
                    guard self.request?.id == id else { return }
                    self.request?.reply.resume(returning: nil)
                    self.request = nil
                }
            }
        }
    }

    func cancel() {
        queue.async {
            self.request?.reply.resume(returning: nil)
            self.request = nil
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let sample = request, let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        request = nil
        let sampled = Int64(Date().timeIntervalSince1970 * 1000)
        let jpeg = PreviewJPEG.encode(CIImage(cvPixelBuffer: buffer), angle: sample.angle, context: context, reduced: sample.reduced)
        sample.reply.resume(returning: jpeg.map { ($0, sampled) })
    }
}

enum PreviewJPEG {
    static func encode(_ source: CIImage, angle: CGFloat, context: CIContext, reduced: Bool = false) -> Data? {
        let orientation: CGImagePropertyOrientation
        switch angle {
        case 90: orientation = .right
        case 180: orientation = .down
        case 270: orientation = .left
        default: orientation = .up
        }
        let upright = source.oriented(orientation)
        let scale = min(1, (reduced ? 480 : 640) / upright.extent.width)
        let image = upright.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return context.jpegRepresentation(of: image, colorSpace: CGColorSpaceCreateDeviceRGB(),
            options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): reduced ? 0.38 : 0.5])
    }
}

extension CameraCapture {
    private func applyRemote(_ patch: CameraPatch, engine: StationEngine) async throws {
        let type = patch.framing_profile ?? patch.mode.map { FramingProfile.preferred(for: $0) } ?? kind
        guard !engine.cameraBusy,
              engine.state?.id == sessionID else { throw StationError.conflict }
        if patch.framing_profile == kind && patch.guide_rect == nil {
            loadMode(kind)
            return
        }
        let base = type == kind ? profile : Framing.load(type)
        let next = try patch.updated(base, kind: type, angle: angle, range: zoomRange)
        let lock = patch.lock_focus_exposure ?? (next.focus == profile.focus && patch.action != "reset" && locked)
        let orientation = angle
        if type != kind || next.zoom != profile.zoom || patch.focus_point != nil ||
            next.focus != profile.focus || lock != locked || controlIssue != nil {
            kind = type
            apply(next, lock: lock)
            // Keep reporting live hardware zoom and the new guide during a ramp.
            if patch.action != "save" { return }
            let token = adjustment
            while adjusting && token == adjustment { try await Task.sleep(for: .milliseconds(10)) }
            try Task.checkCancellation()
            guard token == adjustment, controlIssue == nil, ready else { throw StationError.conflict }
        } else {
            // Guide edits must not restart autofocus or disturb a settled exposure.
            profile = next
        }
        if patch.action == "save" {
            guard !profile.overlap, orientation == angle else { throw StationError.conflict }
            profile.calibratedAngle = orientation
            profile.save(type)
        }
    }

    // A single in-flight upload. Sample only when ready to send again.
    private func sendFrames(_ api: StationAPI, engine: StationEngine) async {
        var frames = 0, bytes = 0
        var start = ProcessInfo.processInfo.systemUptime
        var slowUntil = 0.0, networkUntil = 0.0
        while !Task.isCancelled {
            let cycle = ProcessInfo.processInfo.systemUptime
            let system = ProcessInfo.processInfo
            previewReason = system.thermalState != .nominal ? "Phone thermal" :
                system.isLowPowerModeEnabled ? "Low power" :
                cycle < networkUntil ? "Slow upload" : cycle < slowUntil ? "Slow frame cycle" : "Normal"
            let reduced = previewReason != "Normal"
            if let ticket = previewLease, ready, !engine.previewPaused {
                if await driver.enablePreview() {
                    videoIssue = nil
                    if let (jpeg, sampled) = await driver.sampler.sample(angle: angle, reduced: reduced),
                       !engine.previewPaused, ticket == previewLease, !Task.isCancelled {
                        do {
                            let sent = system.systemUptime
                            try await api.streamFrame(jpeg, lease: ticket, sampled: sampled)
                            if system.systemUptime - sent > 0.15 { networkUntil = system.systemUptime + 4 }
                            frames += 1
                            bytes += jpeg.count
                        } catch { networkUntil = system.systemUptime + 4 }
                    }
                } else { videoIssue = "Video preview unavailable. Still captures remain available." }
            }
            let now = ProcessInfo.processInfo.systemUptime
            if now - cycle > 0.15 { slowUntil = now + 4 }
            if now - start >= 2 {
                fps = Double(frames)/(now-start)
                kbps = Double(bytes)*0.008/(now-start)
                start = now; frames = 0; bytes = 0
            }
            let period = previewLease == nil || videoIssue != nil ? 0.5 : reduced ? 0.35 : 0.1
            try? await Task.sleep(for: .seconds(max(0.005, period - (now-cycle))))
        }
    }

    func remote(address: String, engine: StationEngine) async {
        guard let settings = try? IntakeSettings.load(address), !settings.token.isEmpty else { return }
        let api = StationAPI(settings: settings)
        var lease: String?, applied: String?, issue: String?
        async let sender: Void = sendFrames(api, engine: engine)
        defer { previewLease = nil; streaming = false; driver.endPreview() }
        while !Task.isCancelled {
            let cycle = ProcessInfo.processInfo.systemUptime
            do {
                var report: CameraReport?
                if lease != nil, ready {
                    let hardware = await driver.readControls()
                    let p = profile
                    let focus = CameraPatch.sensorPoint(p.focus, angle: 360 - angle)
                    report = CameraReport(framing_profile: kind, focus_point: [focus.x, focus.y],
                        mode: engine.state?.itemType ?? (kind == .card ? "baseball_card" : "memorabilia"), zoom_factor: hardware.zoom, min_zoom: zoomRange.lowerBound,
                        max_zoom: zoomRange.upperBound, safe_zoom: hardware.safe,
                        lock_focus_exposure: hardware.locked, guide_rect: [p.left,p.top,p.right,p.bottom],
                        inset: p.margin, exclusion_edge: p.edge, exclusion_width: p.exclusion,
                        needs_calibration: p.calibratedAngle != angle, overlap: p.overlap, busy: engine.cameraBusy,
                        preview_fps: fps, kbps: kbps, preview_reason: previewReason, error: issue ?? controlIssue ?? videoIssue)
                }
                let response = try await api.report(report, lease: lease, applied: applied)
                try Task.checkCancellation()
                if response.enabled, let ticket = response.lease, ready {
                    if ticket != lease {
                        lease = ticket
                        applied = nil
                        issue = nil
                        previewLease = ticket
                        streaming = true
                    }
                    if let patch = response.desired_camera_state, let revision = response.calibration_revision,
                       applied != revision {
                        do {
                            try await applyRemote(patch, engine: engine)
                            issue = nil
                        } catch { issue = "Camera busy or changed. Check framing and retry." }
                        applied = revision
                    }
                    try Task.checkCancellation()
                } else if lease != nil {
                    previewLease = nil
                    streaming = false
                    driver.endPreview()
                    lease = nil
                }
            } catch {
                if lease != nil { previewLease = nil; streaming = false; driver.endPreview(); lease = nil }
                if let error = error as? StationError, error == .server(404) { return }
            }
            let period = lease == nil ? 1.5 : 0.14
            let elapsed = ProcessInfo.processInfo.systemUptime - cycle
            try? await Task.sleep(for: .seconds(max(0.05, period - elapsed)))
        }
        _ = await sender
    }
}
