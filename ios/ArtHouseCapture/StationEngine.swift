import Foundation
import Combine

@MainActor
protocol StationCamera: AnyObject {
    var ready: Bool { get }
    var adjusting: Bool { get }
    func prepare(_ state: StationState)
    func framing(for state: StationState) -> Framing?
    var angle: CGFloat { get }
    func jpeg(angle: CGFloat) async throws -> Data
}

// One journal per server-issued session. The JPEG name is reserved before firing
// the camera, so a crash between saving the bytes and PUT needs no second shot.
struct Shot: Codable, Equatable {
    let id: String
    let slot: String
    let previousUpload: Int
    var command: Int?
    var file = UUID()
    // Missing for pre-upgrade journals. Preserve their original upload contract.
    var framing: Framing?
    var angle: CGFloat?

    var review: String? {
        guard let framing else { return nil }
        if framing.overlap { return "retake" }
        if framing.calibratedAngle == nil || framing.calibratedAngle != angle { return "uncalibrated" }
        return "check"
    }
}

struct Journal: Codable, Equatable {
    var lastCommand = 0
    var pending: Shot?
}

actor Originals {
    private let root: URL
    private var unsaved: (Shot, Data)?

    init(root: URL = URL.applicationSupportDirectory.appending(path: "Station")) {
        self.root = root
    }

    private func folder(_ id: String) throws -> URL {
        var url = root.appending(component: id, directoryHint: .isDirectory)
        if !FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            var flags = URLResourceValues()
            flags.isExcludedFromBackup = true
            try url.setResourceValues(flags)
        }
        return url
    }

    private func jpegURL(_ shot: Shot) throws -> URL {
        try folder(shot.id).appending(component: "\(shot.slot)-\(shot.file.uuidString).jpg")
    }

    func read(_ id: String) throws -> Journal {
        do {
            let path = try folder(id).appending(component: "journal.json")
            if !FileManager.default.fileExists(atPath: path.path) { return Journal() }
            let journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: path))
            if let shot = journal.pending, shot.id != id { throw StationError.storage }
            return journal
        } catch { throw StationError.storage }
    }

    func write(_ journal: Journal, id: String) throws {
        do {
            let path = try folder(id).appending(component: "journal.json")
            try JSONEncoder().encode(journal).write(to: path, options: [.atomic, .completeFileProtection])
        } catch { throw StationError.storage }
    }

    func preserve(_ data: Data, for shot: Shot) throws {
        unsaved = (shot, data)
        try flush()
    }

    func flush() throws {
        guard let (shot, data) = unsaved else { return }
        do {
            try data.write(to: jpegURL(shot), options: [.atomic, .completeFileProtection])
            unsaved = nil
        } catch { throw StationError.storage }
    }

    func listing(_ original: Data, for shot: Shot) throws -> Data {
        guard let framing = shot.framing else { return original }
        let url = try folder(shot.id).appending(component: "\(shot.slot)-\(shot.file.uuidString)-listing.jpg")
        do {
            if FileManager.default.fileExists(atPath: url.path) { return try Data(contentsOf: url) }
            let bytes = try framing.listing(original)
            try bytes.write(to: url, options: [.atomic, .completeFileProtection])
            return bytes
        } catch let error as FramingError { throw error }
        catch { throw StationError.storage }
    }

    func bytes(_ shot: Shot) throws -> Data? {
        do {
            let url = try jpegURL(shot)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return try Data(contentsOf: url)
        } catch { throw StationError.storage }
    }
}

@MainActor
final class StationEngine: ObservableObject {
    enum Phase: String {
        case ready = "Ready"
        case queued = "Capture pending"
        case shooting = "Capturing"
        case saving = "Saving original"
        case uploading = "Uploading"
        case confirming = "Confirming"
        case checking = "Checking Mac"
    }

    @Published private(set) var state: StationState?
    @Published private(set) var phase = Phase.ready
    @Published private(set) var issue: String?
    @Published private(set) var heartbeatFailed = false
    @Published private(set) var connected = false

    private let originals: Originals
    private let camera: StationCamera
    var calibrating = false
    private var requested: StationState?
    private var slotEdit: (StationState, StationAPI.SlotAction)?
    private var wake: AsyncStream<Void>.Continuation?
    private var lastPress = -Double.infinity
    private var processing = false
    private var revision = 0
    private var pendingWork = false

    init(camera: StationCamera, originals: Originals = Originals()) {
        self.camera = camera
        self.originals = originals
    }

    var cameraBusy: Bool { camera.adjusting || previewPaused }

    var previewPaused: Bool {
        calibrating || !connected || !camera.ready || pendingWork ||
            phase != .ready || state?.pendingCapture != nil || state?.unconfirmed != nil
    }

    var canPress: Bool {
        !calibrating && connected && camera.ready && !camera.adjusting && state?.currentSlot != nil && state?.unconfirmed == nil
            && phase == .ready && !pendingWork
    }

    // Hardware and screen share a single, non-buffering gate. Check the Mac
    // again before exposure. A desktop command for this slot takes priority.
    func press(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard canPress, now - lastPress >= 0.65 else { return }
        lastPress = now
        requested = state
        phase = .queued
        wake?.yield()
    }

    // Slot taps share the capture loop so a tap during polling is neither lost
    // nor applied to a different session or a newly advanced slot.
    func change(_ action: StationAPI.SlotAction) {
        guard let state, state.id != nil, connected, phase == .ready, !pendingWork,
              !calibrating, state.pendingCapture == nil, state.unconfirmed == nil else { return }
        slotEdit = (state, action)
        phase = .checking
        wake?.yield()
    }

    func run(address: String) async {
        let api: StationAPI
        do {
            api = StationAPI(settings: try IntakeSettings.load(address))
        } catch {
            issue = error.localizedDescription
            return
        }
        let (ticks, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        wake = continuation
        issue = nil
        heartbeatFailed = false
        defer {
            continuation.finish()
            wake = nil
            connected = false
            requested = nil
            slotEdit = nil
            phase = .ready
        }
        async let heartbeats: Void = beat(api)
        async let timer: Void = tick(api, continuation)
        for await _ in ticks {
            if Task.isCancelled { break }
            await cycle(api)
        }
        _ = await (heartbeats, timer)
    }

    private func beat(_ api: StationService) async {
        while !Task.isCancelled {
            do {
                try await api.heartbeat()
                heartbeatFailed = false
            } catch { heartbeatFailed = true }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func tick(_ api: StationService, _ continuation: AsyncStream<Void>.Continuation) async {
        while !Task.isCancelled {
            if processing && (phase == .shooting || phase == .uploading || phase == .confirming) {
                // Longer exposures/uploads still show live Mac state. Only the
                // serialized cycle may act on it or start a second request.
                let before = revision
                if let latest = try? await api.station(), revision == before, !Task.isCancelled {
                    state = latest
                }
            }
            continuation.yield()
            try? await Task.sleep(for: .milliseconds(750))
        }
    }

    private func refresh(_ api: StationService) async throws -> StationState {
        let latest = try await api.station()
        try Task.checkCancellation()
        revision += 1
        state = latest
        connected = true
        return latest
    }

    func cycle(_ api: StationService) async {
        guard !processing else { return }
        processing = true
        defer {
            processing = false
            if requested == nil && slotEdit == nil { phase = .ready }
        }
        do {
            try await originals.flush()
            let latest = try await refresh(api)
            if let (before, action) = slotEdit {
                slotEdit = nil
                guard let id = latest.id, id == before.id, latest.currentSlot == before.currentSlot,
                      latest.uploadSeq == before.uploadSeq, latest.pendingCapture == nil,
                      latest.unconfirmed == nil else { throw StationError.conflict }
                let changed = try await api.change(action, id: id)
                guard changed.id == id else { throw StationError.invalid }
                state = changed
                issue = nil
                return
            }
            let intent = requested
            requested = nil
            if intent != nil { phase = .queued }
            try await reconcile(latest, intent: intent, api: api)
            issue = nil
        } catch {
            requested = nil
            slotEdit = nil
            if Task.isCancelled { return }
            issue = error.localizedDescription
            if let e = error as? StationError, [.offline, .token, .denied, .invalid].contains(e) {
                connected = false
            }
        }
    }

    private func reconcile(_ latest: StationState, intent: StationState?, api: StationService) async throws {
        pendingWork = false
        if !calibrating { camera.prepare(latest) }
        guard let id = latest.id, let version = latest.uploadSeq else { return }
        var journal = try await originals.read(id)
        try Task.checkCancellation()
        let command = latest.pendingCapture?.seq

        // The Mac already has these bytes, including after a lost PUT response.
        if let slot = latest.unconfirmed {
            pendingWork = true
            try await confirm(api, id: id, slot: slot, version: version, command: command)
            try await retire(&journal, id: id, command: command)
            return
        }

        if var shot = journal.pending {
            pendingWork = true
            if shot.previousUpload != version || shot.slot != latest.currentSlot ||
                (shot.command != nil && shot.command != command) {
                // A cancellation, changed selection or lost confirmation response.
                // Retire the work only. Never repurpose its JPEG for another slot.
                try await retire(&journal, id: id, command: shot.command)
                return
            }
            if let data = try await originals.bytes(shot) {
                try await send(data, shot: &shot, journal: &journal, state: latest, api: api)
                return
            }
            // Killed after reserving the exposure. Never fire this sequence twice.
            if shot.command != nil { throw StationError.interrupted }
            try await retire(&journal, id: id, command: nil)
        }

        guard let slot = latest.currentSlot else { return }
        let manual = intent?.id == id && intent?.currentSlot == slot && intent?.uploadSeq == version
            && (intent?.pendingCapture == nil || intent?.pendingCapture == latest.pendingCapture)
        guard command != nil || manual else { return }
        phase = .queued
        if let command, command <= journal.lastCommand {
            pendingWork = true
            throw StationError.interrupted
        }
        guard !calibrating, camera.ready, !camera.adjusting else { return }
        pendingWork = true
        var shot = Shot(id: id, slot: slot, previousUpload: version, command: command)
        shot.framing = camera.framing(for: latest)
        let angle = camera.angle
        shot.angle = angle
        journal.pending = shot
        if let command { journal.lastCommand = command }
        try await originals.write(journal, id: id)
        try Task.checkCancellation()
        phase = .shooting
        let jpeg = try await camera.jpeg(angle: angle)
        // Even if the view disappeared during capture, finish the local write.
        phase = .saving
        try await originals.preserve(jpeg, for: shot)
        try Task.checkCancellation()
        let fresh = try await refresh(api)
        guard fresh.id == id, fresh.currentSlot == slot, fresh.uploadSeq == version,
              fresh.unconfirmed == nil, command == nil || fresh.pendingCapture?.seq == command else {
            try await retire(&journal, id: id, command: command)
            return
        }
        try await send(jpeg, shot: &shot, journal: &journal, state: fresh, api: api)
    }

    private func send(_ data: Data, shot: inout Shot, journal: inout Journal,
                      state: StationState, api: StationService) async throws {
        // A command queued while the physical shutter was firing consumes this exposure.
        if shot.command == nil, let seq = state.pendingCapture?.seq {
            shot.command = seq
            journal.pending = shot
            journal.lastCommand = seq
            try await originals.write(journal, id: shot.id)
        }
        try Task.checkCancellation()
        let listing = try await originals.listing(data, for: shot)
        try Task.checkCancellation()
        phase = .uploading
        let version: Int
        do {
            version = try await api.upload(listing, id: shot.id, slot: shot.slot, command: shot.command, review: shot.review)
        } catch StationError.conflict {
            let current = try await refresh(api)
            if current.id != shot.id || current.currentSlot != shot.slot ||
                (shot.command != nil && current.pendingCapture?.seq != shot.command) {
                try await retire(&journal, id: shot.id, command: shot.command)
                return
            }
            throw StationError.conflict
        }
        guard version > shot.previousUpload else { throw StationError.invalid }
        try await confirm(api, id: shot.id, slot: shot.slot, version: version, command: shot.command)
        try await retire(&journal, id: shot.id, command: shot.command)
    }

    private func confirm(_ api: StationService, id: String, slot: String,
                         version: Int, command: Int?) async throws {
        try Task.checkCancellation()
        phase = .confirming
        var failure: Error?
        do {
            try await api.confirm(id: id, slot: slot, version: version, command: command)
        } catch { failure = error }
        try Task.checkCancellation()
        phase = .checking
        let current = try await refresh(api)
        guard current.id == id else { return }
        guard (current.versions?[slot] ?? 0) >= version,
              current.unconfirmed != slot || current.uploadSeq != version
        else { throw failure ?? StationError.conflict }
    }

    private func retire(_ journal: inout Journal, id: String, command: Int?) async throws {
        journal.pending = nil
        journal.lastCommand = max(journal.lastCommand, command ?? 0)
        try await originals.write(journal, id: id)
        pendingWork = false
    }
}
