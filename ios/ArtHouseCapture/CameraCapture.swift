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
    @Published private(set) var kind = "baseball_card"
    @Published private(set) var profile = Framing.load("baseball_card")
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
        guard sessionID != state.id || !stationMode else { return }
        sessionID = state.id
        loadMode(state.itemType ?? kind)
    }

    func loadMode(_ type: String) {
        stationMode = true
        kind = type
        apply(Framing.load(type))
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
            let result = await driver.apply(snapshot, lock: lock)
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

    func readControls() async -> (zoom: CGFloat, safe: CGFloat, locked: Bool) {
        await withCheckedContinuation { reply in
            queue.async {
                guard let device = (self.session.inputs.first as? AVCaptureDeviceInput)?.device else {
                    reply.resume(returning: (1, 1, false))
                    return
                }
                let safe = min(device.maxAvailableVideoZoomFactor,
                               max(device.minAvailableVideoZoomFactor, device.activeFormat.videoZoomFactorUpscaleThreshold))
                reply.resume(returning: (device.videoZoomFactor, safe,
                                         device.focusMode == .locked && device.exposureMode == .locked))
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
                reply.resume(returning: device.minAvailableVideoZoomFactor...device.maxAvailableVideoZoomFactor)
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
                device.videoZoomFactor = profile.zoom(in: device.minAvailableVideoZoomFactor...device.maxAvailableVideoZoomFactor)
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
    private var request: (id: UUID, angle: CGFloat, reply: CheckedContinuation<Data?, Never>)?

    func sample(angle: CGFloat) async -> Data? {
        await withCheckedContinuation { reply in
            queue.async {
                let id = UUID()
                self.request?.reply.resume(returning: nil)
                self.request = (id, angle, reply)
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
        let jpeg = PreviewJPEG.encode(CIImage(cvPixelBuffer: buffer), angle: sample.angle, context: context)
        sample.reply.resume(returning: jpeg)
    }
}

enum PreviewJPEG {
    static func encode(_ source: CIImage, angle: CGFloat, context: CIContext) -> Data? {
        let orientation: CGImagePropertyOrientation
        switch angle {
        case 90: orientation = .right
        case 180: orientation = .down
        case 270: orientation = .left
        default: orientation = .up
        }
        let upright = source.oriented(orientation)
        let scale = min(1, 640 / upright.extent.width)
        let image = upright.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return context.jpegRepresentation(of: image, colorSpace: CGColorSpaceCreateDeviceRGB(),
            options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.5])
    }
}

extension CameraCapture {
    private func applyRemote(_ patch: CameraPatch, engine: StationEngine) async throws {
        let type = patch.mode ?? kind
        guard !engine.cameraBusy, ["baseball_card", "memorabilia"].contains(type),
              engine.state?.itemType == nil || engine.state?.itemType == type,
              engine.state?.id == sessionID else { throw StationError.conflict }
        let base = type == kind ? profile : Framing.load(type)
        let next = try patch.updated(base, kind: type, angle: angle, range: zoomRange)
        let lock = patch.lock_focus_exposure ?? (type == kind && patch.action != "reset" && locked)
        let orientation = angle
        if type != kind || next.zoom != profile.zoom || patch.focus_point != nil ||
            next.focus != profile.focus || lock != locked || controlIssue != nil {
            kind = type
            apply(next, lock: lock)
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

    func remote(address: String, engine: StationEngine) async {
        guard let settings = try? IntakeSettings.load(address), !settings.token.isEmpty else { return }
        let api = StationAPI(settings: settings)
        var lease: String?, applied: String?, issue: String?
        var frames = 0, bytes = 0, fps = 0.0, kbps = 0.0
        var start = ProcessInfo.processInfo.systemUptime
        defer { streaming = false; driver.endPreview() }
        while !Task.isCancelled {
            let cycle = ProcessInfo.processInfo.systemUptime
            do {
                var report: CameraReport?
                if lease != nil, ready {
                    let hardware = await driver.readControls()
                    let p = profile
                    report = CameraReport(mode: kind, zoom_factor: hardware.zoom, min_zoom: zoomRange.lowerBound,
                        max_zoom: zoomRange.upperBound, safe_zoom: hardware.safe,
                        lock_focus_exposure: hardware.locked, guide_rect: [p.left,p.top,p.right,p.bottom],
                        inset: p.margin, exclusion_edge: p.edge, exclusion_width: p.exclusion,
                        needs_calibration: p.calibratedAngle != angle, overlap: p.overlap, busy: engine.cameraBusy,
                        preview_fps: fps, kbps: kbps, error: issue ?? controlIssue)
                }
                let response = try await api.report(report, lease: lease, applied: applied)
                try Task.checkCancellation()
                if response.enabled, let ticket = response.lease, ready {
                    if ticket != lease {
                        lease = ticket
                        applied = nil
                        issue = nil
                        start = cycle
                        frames = 0; bytes = 0; fps = 0; kbps = 0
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
                    if !engine.cameraBusy {
                        guard await driver.enablePreview() else {
                            issue = "Video preview unavailable. Still captures remain available."
                            try await Task.sleep(for: .seconds(1))
                            continue
                        }
                        if let jpeg = await driver.sampler.sample(angle: angle), !engine.cameraBusy {
                            try Task.checkCancellation()
                            try await api.streamFrame(jpeg, lease: ticket)
                            frames += 1
                            bytes += jpeg.count
                        }
                    }
                    if cycle-start >= 2 {
                        fps = Double(frames)/(cycle-start)
                        kbps = Double(bytes)*0.008/(cycle-start)
                        start = cycle; frames = 0; bytes = 0
                    }
                } else if lease != nil {
                    streaming = false
                    driver.endPreview()
                    lease = nil
                }
            } catch {
                if lease != nil { streaming = false; driver.endPreview(); lease = nil }
                if let error = error as? StationError, error == .server(404) { return }
            }
            let thermal = ProcessInfo.processInfo.thermalState
            let period = lease == nil ? 1.5 : thermal == .nominal && !ProcessInfo.processInfo.isLowPowerModeEnabled ? 0.32 : 0.75
            let elapsed = ProcessInfo.processInfo.systemUptime - cycle
            try? await Task.sleep(for: .seconds(max(0.05, period - elapsed)))
        }
    }
}
