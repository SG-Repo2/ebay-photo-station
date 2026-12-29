import AVKit
import MediaPlayer
import SwiftUI

// Attach only to the live preview. Removing or disabling this interaction
// returns volume keys to iOS in settings, idle, busy and all fallback modes.
extension PreviewSurface {
    func setShutter(_ fire: (() -> Void)?) {
        self.fire = fire
        if let interaction = interactions.compactMap({ $0 as? AVCaptureEventInteraction }).first {
            interaction.isEnabled = fire != nil
        } else if fire != nil {
            let interaction = AVCaptureEventInteraction { [weak self] event in
                if event.phase == .ended { self?.fire?() }
            }
            addInteraction(interaction)
        }
    }
}

struct VolumeGate {
    let baseline: Float
    private var last = -Double.infinity
    private var resetting = false

    init(initial: Float) {
        baseline = min(initial, 0.875)
        resetting = initial > baseline
    }

    mutating func observe(_ volume: Float, now: Double, enabled: Bool) -> (reset: Bool, fire: Bool) {
        if abs(volume - baseline) < 0.005 {
            resetting = false
            return (false, false)
        }
        guard !resetting else { return (false, false) }
        resetting = true
        guard volume > baseline, enabled, now - last >= 0.65 else { return (true, false) }
        last = now
        return (true, true)
    }
}

// Physical-device test only. MPVolumeView's control hierarchy and suppression
// of the system HUD are best effort. Never run both shutter mechanisms at once.
struct VolumeShutter: UIViewRepresentable {
    let enabled: Bool
    let fire: () -> Void
    let unavailable: () -> Void

    func makeCoordinator() -> Listener { Listener() }

    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView()
        view.alpha = 0.02
        view.accessibilityElementsHidden = true
        let listener = context.coordinator
        DispatchQueue.main.async { listener.start(view, unavailable: unavailable) }
        return view
    }

    func updateUIView(_ view: MPVolumeView, context: Context) {
        context.coordinator.fire = enabled ? fire : nil
    }

    static func dismantleUIView(_ view: MPVolumeView, coordinator: Listener) {
        coordinator.stop()
    }

    @MainActor
    final class Listener {
        private let audio = AVAudioSession.sharedInstance()
        private var observation: NSKeyValueObservation?
        private weak var slider: UISlider?
        private var original: Float?
        private var gate: VolumeGate?
        private var stopped = false
        var fire: (() -> Void)?

        func start(_ view: MPVolumeView, unavailable: () -> Void) {
            guard !stopped else { return }
            guard let slider = view.subviews.compactMap({ $0 as? UISlider }).first else {
                unavailable()
                return
            }
            do { try audio.setActive(true) }
            catch { unavailable(); return }
            self.slider = slider
            original = audio.outputVolume
            let gate = VolumeGate(initial: audio.outputVolume)
            self.gate = gate
            observation = audio.observe(\.outputVolume, options: [.new]) { [weak self] _, change in
                guard let volume = change.newValue else { return }
                DispatchQueue.main.async { self?.changed(volume) }
            }
            if audio.outputVolume > gate.baseline { set(gate.baseline) }
        }

        private func changed(_ volume: Float) {
            guard !stopped, let action = gate?.observe(volume, now: ProcessInfo.processInfo.systemUptime,
                                                       enabled: fire != nil) else { return }
            if action.reset, let gate { set(gate.baseline) }
            if action.fire { fire?() }
        }

        private func set(_ value: Float) {
            slider?.setValue(value, animated: false)
            slider?.sendActions(for: .touchUpInside)
        }

        func stop() {
            stopped = true
            fire = nil
            observation?.invalidate()
            observation = nil
            if let original {
                set(original)
                try? audio.setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }
}
