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
            problem = failure
            ready = failure == nil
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

    func jpeg() async throws -> Data {
        guard ready, active else { throw CameraProblem.unavailable }
        return try await driver.capture(angle: PreviewSurface.angle(in: UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }))
    }

    // The Dual camera still delivers a UIImage to the peer thumbnail path.
    func capture(_ done: @escaping (UIImage?) -> Void) {
        Task {
            do { done(UIImage(data: try await jpeg())) }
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
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    var shutter: (() -> Void)? = nil

    func makeUIView(context: Context) -> PreviewSurface {
        let view = PreviewSurface()
        view.preview.session = session
        view.preview.videoGravity = .resizeAspect
        return view
    }

    static func dismantleUIView(_ view: PreviewSurface, coordinator: ()) {
        view.setShutter(nil)
        view.preview.session = nil
    }

    func updateUIView(_ view: PreviewSurface, context: Context) {
        view.setShutter(shutter)
        view.setNeedsLayout()
    }
}
