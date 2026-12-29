import AVFoundation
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
        for shape in [shade, danger, tape, safe] where shape.superlayer == nil { layer.addSublayer(shape) }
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
        safe.path = UIBezierPath(rect: rect(framing.crop)).cgPath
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
