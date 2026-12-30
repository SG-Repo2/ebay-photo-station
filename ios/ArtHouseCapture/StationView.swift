import SwiftUI

struct StationView: View {
    @Environment(\.scenePhase) private var scene
    @AppStorage("serverURL") private var address = ""
    @Binding var mode: RootView.Mode
    @StateObject private var camera: CameraCapture
    @StateObject private var engine: StationEngine
    @State private var editing = false
    @State private var settings = false
    @State private var volumeTest = false
    @State private var volumeFailed = false
    private let amber = Color(red: 1, green: 0.74, blue: 0.31)
    private let ink = Color(red: 0.045, green: 0.095, blue: 0.09)

    init(mode: Binding<RootView.Mode>) {
        _mode = mode
        let camera = CameraCapture()
        _camera = StateObject(wrappedValue: camera)
        _engine = StateObject(wrappedValue: StationEngine(camera: camera))
    }

    private var active: Bool { scene == .active && !settings }
    private var live: Bool { active && engine.connected && engine.state?.id != nil }
    private var armed: Bool { !editing && live && camera.ready && engine.canPress }
    private var busy: Bool { engine.phase != .ready }

    var body: some View {
        VStack(spacing: 0) {
            header
            GeometryReader { area in
                if area.size.width > area.size.height {
                    HStack(spacing: 0) {
                        preview
                        controls.frame(width: area.size.width * 0.45)
                    }
                } else {
                    VStack(spacing: 0) {
                        preview
                        controls.frame(height: min(editing ? 350 : engine.state?.id == nil ? 225 : 365, area.size.height * 0.52))
                    }
                }
            }
        }
        .background(ink.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .tint(amber)
        .sheet(isPresented: $settings) {
            StationSettings(address: address, volumeTest: $volumeTest)
        }
        .onChange(of: active, initial: true) {
            if active { camera.start() } else { camera.stop() }
        }
        .onChange(of: active && engine.state?.id != nil, initial: true) { _, awake in
            UIApplication.shared.isIdleTimerDisabled = awake
        }
        .onAppear { camera.loadMode(camera.kind) }
        .onDisappear {
            camera.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .task(id: active ? address : "") {
            if active && !address.isEmpty {
                async let preview: Void = camera.remote(address: address, engine: engine)
                await engine.run(address: address)
                _ = await preview
            }
        }
    }

    private var header: some View {
        HStack {
            Menu {
                Picker("Capture mode", selection: $mode) {
                    ForEach(RootView.Mode.allCases, id: \.self) { Text($0.rawValue) }
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: "camera.aperture")
                    Text("Station").bold()
                    Image(systemName: "chevron.down").font(.caption.bold())
                }.frame(minHeight: 44)
            }.disabled(busy || editing)
            Spacer()
            Button {
                engine.calibrating = true
                editing = true
            } label: {
                Image(systemName: "viewfinder").frame(width: 44, height: 44)
            }.accessibilityLabel("Calibrate framing").disabled(busy || editing || engine.state?.pendingCapture != nil)
            let online = engine.connected && !engine.heartbeatFailed
            Label(online ? (camera.streaming ? "Live on Mac" : "Connected") : address.isEmpty ? "Set up Mac" : "Offline",
                  systemImage: online ? "wifi" : "wifi.slash")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(online ? Color.mint : Color.secondary)
            Button { settings = true } label: {
                Image(systemName: "gearshape").frame(width: 44, height: 44)
            }.accessibilityLabel("Station settings").disabled(busy || editing)
        }.padding(.leading, 18).padding(.trailing, 6)
    }

    private var preview: some View {
        ZStack {
            Color.black
            CameraPreview(session: camera.session, shutter: armed && !volumeTest ? { engine.press() } : nil,
                          framing: camera.profile, focus: { point in
                guard !busy && !camera.locked else { return }
                var profile = camera.profile
                profile.focus = point
                camera.apply(profile)
            })
            if let problem = camera.problem {
                VStack(spacing: 8) {
                    Image(systemName: "camera.fill").font(.title)
                    Text(problem.localizedDescription).multilineTextAlignment(.center)
                    Button("Retry camera") { camera.start() }.buttonStyle(.bordered)
                }.padding()
            } else if !camera.ready { ProgressView() }
            if !editing && volumeTest && live && camera.ready && engine.state?.currentSlot != nil {
                VolumeShutter(enabled: armed, fire: { engine.press() }, unavailable: {
                    volumeTest = false
                    volumeFailed = true
                }).frame(width: 90, height: 20).allowsHitTesting(false)
            }
        }
        .alert("Volume control unavailable", isPresented: $volumeFailed) {
            Button("OK") {}
        } message: {
            Text("System capture buttons restored. Use the on-screen button or desktop Capture.")
        }
    }

    @ViewBuilder private var controls: some View {
        if editing {
            Calibration(camera: camera, inSession: engine.state?.id != nil) {
                editing = false
                engine.calibrating = false
            }
        } else {
            capturePanel
        }
    }

    private var capturePanel: some View {
        ViewThatFits(in: .vertical) {
            panel
            ScrollView { panel }
        }
    }

    private var panel: some View {
        let station = engine.state
        let slot = station?.currentSlot
        let inSession = station?.id != nil
        let retake = slot.map { station?.uploadedSlots?.contains($0) == true } ?? false
        return VStack(spacing: 9) {
            if let sku = station?.sku, let type = station?.itemType {
                Text("\(sku)  ·  \(type == "baseball_card" ? "Baseball card" : "Memorabilia")")
                    .font(.headline.monospacedDigit())
            }
            if inSession {
                Text(camera.kind.title).font(.caption)
            } else {
                ProfilePicker(camera: camera)
            }
            Text((station?.selected?.label ?? slot)?.uppercased() ?? (inSession ? "COMPLETE" : "IDLE"))
                .font(.system(size: 62, weight: .black, design: .rounded))
                .foregroundStyle(slot == nil ? .white : amber)
                .minimumScaleFactor(0.44).lineLimit(1)
            if let station, let slots = station.slots {
                slotBar(station, slots)
                HStack {
                    if station.pictures != true, let selected = station.selected {
                        Text(selected.required ? "Required" : selected.extra ? "Extra" : "Optional")
                            .font(.caption.bold())
                    }
                    Spacer()
                    if station.pictures == true {
                        Button("Add Picture") { change(.add("picture", slots.count)) }
                    } else if station.slotInfo != nil {
                        if let selected = station.selected, !selected.required, !retake {
                            Button("Skip") { change(.skip(selected.name)) }
                        }
                        Menu("Add Photo") {
                            Button("Detail") { change(.add("detail", slots.count)) }
                            Button("Page") { change(.add("page", slots.count)) }
                        }
                    }
                    Button { camera.apply(camera.profile, lock: !camera.locked) } label: {
                        Image(systemName: camera.locked ? "lock.fill" : "lock.open")
                        Text("\(camera.profile.zoom, specifier: "%.1f")×")
                    }.accessibilityLabel(camera.locked ? "Unlock focus and exposure" : "Lock focus and exposure")
                }.buttonStyle(.bordered).disabled(!live || busy || camera.adjusting || station.pendingCapture != nil || station.unconfirmed != nil)
                Text(camera.profile.overlap ? "Retake · Rig zone inside crop" :
                     camera.profile.calibratedAngle != camera.angle ? "Calibrate this orientation · Check crop" :
                     "Check item edges and rig on Mac")
                    .font(.caption).foregroundStyle(camera.profile.overlap ? Color.red : amber)
            }
            if let message = camera.controlIssue { Text(message).foregroundStyle(.orange) }
            if let issue = engine.issue {
                Text(issue).font(.callout).foregroundStyle(.orange).multilineTextAlignment(.center)
            } else if engine.heartbeatFailed {
                Text("Heartbeat failed. Reconnecting…").foregroundStyle(.orange)
            } else if !inSession {
                Text(address.isEmpty ? "Connect to the Mac to begin." : "Start a session on the Mac.")
                    .foregroundStyle(.secondary)
            } else if slot == nil {
                Text("Review photos on the Mac.").foregroundStyle(.secondary)
            }
            if address.isEmpty {
                action("Connect to Mac", icon: "desktopcomputer") { settings = true }
            } else if slot != nil || busy {
                let waiting = station?.pendingCapture != nil && !busy
                let title = busy ? engine.phase.rawValue : waiting ? "Desktop pending" : retake ? "Retake" : "Capture"
                action(title, icon: busy ? "hourglass" : "camera.fill") { engine.press() }
                    .disabled(!armed).opacity(armed || busy ? 1 : 0.5)
            }
        }.padding(.horizontal, 18).padding(.vertical, 12).frame(maxWidth: .infinity)
    }

    private func change(_ action: StationAPI.SlotAction) {
        engine.change(action)
    }

    private func slotBar(_ station: StationState, _ slots: [String]) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: true) {
                HStack(spacing: 8) {
                    ForEach(slots, id: \.self) { name in
                        let saved = station.uploadedSlots?.contains(name) == true && station.unconfirmed != name
                        let skipped = station.skippedSlots?.contains(name) == true
                        let current = name == station.currentSlot
                        Button { change(.select(name)) } label: {
                            VStack(spacing: 3) {
                                Image(systemName: saved ? "checkmark.circle.fill" : skipped ? "minus.circle" : current ? "circle.inset.filled" : "circle")
                                Text(station.slotInfo?.first { $0.name == name }?.label ??
                                     name.replacingOccurrences(of: "_", with: " ").capitalized)
                                    .font(.caption.bold()).lineLimit(1)
                            }.frame(minWidth: 62, minHeight: 44)
                        }.foregroundStyle(current ? amber : saved ? Color.mint : Color.secondary)
                            .accessibilityValue(saved ? "Retake" : skipped ? "Skipped" : "Missing")
                            .id(name)
                    }
                }
            }.onChange(of: station.currentSlot, initial: true) { _, slot in
                if let slot { proxy.scrollTo(slot, anchor: .center) }
            }
        }.frame(height: 50).disabled(!live || busy || station.pendingCapture != nil || station.unconfirmed != nil)
    }

    private func action(_ title: String, icon: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Label(title, systemImage: icon)
                .font(.title2.bold()).lineLimit(1).minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, minHeight: 62)
                .foregroundStyle(ink).background(amber, in: RoundedRectangle(cornerRadius: 17))
        }.buttonStyle(.plain)
    }
}

struct StationSettings: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address: String
    @State private var token = ""
    @Binding var volumeTest: Bool
    let station: Bool
    @State private var testing = false
    @State private var result: String?
    @State private var success = false

    init(address: String, volumeTest: Binding<Bool>, station: Bool = true) {
        _address = State(initialValue: address)
        _volumeTest = volumeTest
        self.station = station
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("http://mac.local:8787", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never)
                        .autocorrectionDisabled().accessibilityLabel("Mac base URL")
                        .onChange(of: address) {
                            token = ""
                            result = nil
                        }
                    SecureField("Intake token", text: $token)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .onChange(of: token) { result = nil }
                } header: { Text("Intake Mac") } footer: {
                    Text("Use the Mac’s private IPv4 or .local address on trusted Wi-Fi. The token is saved in Keychain for this address.")
                }.disabled(testing)
                Section {
                    Button("Test Connection") { Task { await test() } }.disabled(testing)
                    if testing { ProgressView() }
                    if let result {
                        Label(result, systemImage: success ? "checkmark.circle.fill" : "exclamationmark.triangle")
                            .foregroundStyle(success ? Color.mint : Color.orange)
                    }
                }
                if station {
                    Section {
                        Toggle("Test volume-up fallback", isOn: $volumeTest)
                    } header: { Text("Bluetooth shutter") } footer: {
                        Text("Try system capture buttons first. Only enable for a physical test if the paired shutter fails. This temporarily adjusts volume during a shot sequence and resets on relaunch.")
                    }
                }
            }
            .navigationTitle("Mac connection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do {
                            try IntakeSettings(address, token: token).save()
                            dismiss()
                        } catch {
                            success = false
                            result = error.localizedDescription
                        }
                    }.disabled(testing)
                }
            }
            .onAppear {
                if let saved = try? IntakeSettings.load(address) { token = saved.token }
            }
        }
    }

    private func test() async {
        testing = true
        result = nil
        defer { testing = false }
        do {
            let api = StationAPI(settings: try IntakeSettings(address, token: token))
            let state = try await api.testConnection()
            success = true
            result = state.id == nil ? "Mac connected. Station idle." : "Mac connected. Session active."
        } catch {
            success = false
            result = error.localizedDescription
        }
    }
}

private struct Calibration: View {
    @ObservedObject var camera: CameraCapture
    let inSession: Bool
    let close: () -> Void

    private func binding<T>(_ key: WritableKeyPath<Framing, T>) -> Binding<T> {
        Binding(get: { camera.profile[keyPath: key] }, set: { value in
            var next = camera.profile
            next[keyPath: key] = value
            next.calibratedAngle = nil
            camera.apply(next)
        })
    }

    private func slider(_ label: String, _ key: WritableKeyPath<Framing, CGFloat>,
                        _ range: ClosedRange<CGFloat>) -> some View {
        HStack {
            Text(label).frame(width: 66, alignment: .leading)
            Slider(value: binding(key), in: range)
            Text(camera.profile[keyPath: key], format: .percent.precision(.fractionLength(1)))
                .monospacedDigit().frame(width: 64, alignment: .trailing)
        }.font(.footnote)
    }

    var body: some View {
        let p = camera.profile
        VStack(spacing: 8) {
            HStack {
                Button("Cancel") { camera.loadMode(camera.kind); close() }
                Spacer()
                Text("Calibrate").bold()
                Spacer()
                Button("Save") {
                    var value = camera.profile
                    value.calibratedAngle = camera.angle
                    value.save(camera.kind)
                    camera.apply(value)
                    close()
                }.disabled(!camera.ready || camera.adjusting || camera.controlIssue != nil || p.overlap)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if inSession { Text(camera.kind.title) } else { ProfilePicker(camera: camera) }
                    Text("Align the dashed guide. Keep the item inside mint with space on all sides. Red marks the rig or wall. Tap preview for focus and exposure.")
                        .font(.footnote)
                    if p.overlap { Text("Move the crop clear of red before saving.").foregroundStyle(.red) }
                    if let issue = camera.controlIssue { Text(issue).foregroundStyle(.orange) }
                    HStack {
                        Text("Zoom")
                        if camera.zoomRange.lowerBound < camera.zoomRange.upperBound {
                            Slider(value: binding(\.zoom), in: camera.zoomRange)
                        }
                        Text("\(p.zoom, specifier: "%.2f")× / max \(camera.zoomRange.upperBound, specifier: "%.1f")×").monospacedDigit()
                    }
                    HStack {
                        ForEach([1.0, 1.5, 2, 3], id: \.self) { zoom in
                            Button("\(zoom, specifier: "%.1f")×") { binding(\.zoom).wrappedValue = CGFloat(zoom) }
                                .disabled(!camera.zoomRange.contains(CGFloat(zoom)))
                        }
                    }.buttonStyle(.bordered)
                    slider("Left", \.left, 0...max(0.001, p.right - 0.15))
                    slider("Right", \.right, min(0.999, p.left + 0.15)...1)
                    slider("Top", \.top, 0...max(0.001, p.bottom - 0.15))
                    slider("Bottom", \.bottom, min(0.999, p.top + 0.15)...1)
                    slider("Inset", \.margin, 0...0.1)
                    Picker("Exclude edge", selection: binding(\.edge)) {
                        ForEach(Framing.Edge.allCases, id: \.self) { Text($0.rawValue.capitalized) }
                    }.pickerStyle(.segmented)
                    slider("Rig", \.exclusion, 0...0.85)
                    Button("Reset this profile to defaults") { camera.apply(.preset(camera.kind)) }
                }
            }
        }.padding().frame(maxHeight: 350)
    }
}

private struct ProfilePicker: View {
    @ObservedObject var camera: CameraCapture

    var body: some View {
        Picker("Framing profile", selection: Binding(get: { camera.kind }, set: { camera.loadMode($0) })) {
            ForEach(FramingProfile.allCases, id: \.self) { profile in
                Text(profile == .card ? "Card" : profile == .portrait ? "Portrait" : "Landscape")
                    .accessibilityLabel(profile.title).tag(profile)
            }
        }.pickerStyle(.segmented)
    }
}
