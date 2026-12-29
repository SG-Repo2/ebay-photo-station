import AVFoundation
import UIKit

/// Minimal AVCapture still-photo wrapper for the tripod (camera) phone.
/// Unlike UIImagePickerController, this can be triggered remotely.
final class CameraCapture: NSObject, ObservableObject {
    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private var completion: ((UIImage?) -> Void)?
    @Published var authorized = false

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            DispatchQueue.main.async { self?.authorized = granted }
            guard granted, let self else { return }
            self.session.beginConfiguration()
            self.session.sessionPreset = .photo
            if let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
               let input = try? AVCaptureDeviceInput(device: device),
               self.session.canAddInput(input) {
                self.session.addInput(input)
                // Lock focus/exposure once framed: consistent shots item after item.
                try? device.lockForConfiguration()
                device.focusMode = .continuousAutoFocus
                device.exposureMode = .continuousAutoExposure
                device.unlockForConfiguration()
            }
            if self.session.canAddOutput(self.output) { self.session.addOutput(self.output) }
            self.session.commitConfiguration()
            DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
        }
    }

    func capture(_ done: @escaping (UIImage?) -> Void) {
        completion = done
        let settings = AVCapturePhotoSettings()
        settings.flashMode = .off   // stage lighting does the work; flash = glare
        output.capturePhoto(with: settings, delegate: self)
    }
}

extension CameraCapture: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let image = photo.fileDataRepresentation().flatMap(UIImage.init(data:))
        DispatchQueue.main.async { self.completion?(image); self.completion = nil }
    }
}

import SwiftUI
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(layer)
        DispatchQueue.main.async { layer.frame = view.bounds }
        return view
    }
    func updateUIView(_ view: UIView, context: Context) {
        view.layer.sublayers?.first?.frame = view.bounds
    }
}
