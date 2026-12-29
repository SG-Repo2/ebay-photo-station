import SwiftUI

struct StationView: View {
    @Environment(\.scenePhase) private var scene
    @AppStorage("serverURL") private var address = ""
    @Binding var mode: RootView.Mode
    @StateObject private var camera: CameraCapture
    @StateObject private var engine: StationEngine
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
    private var armed: Bool { live && camera.ready && engine.canPress }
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
                        controls.fixedSize(horizontal: false, vertical: true)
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
        .onDisappear {
            camera.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .task(id: active ? address : "") {
            if active && !address.isEmpty { await engine.run(address: address) }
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
            }.disabled(busy)
            Spacer()
            let online = engine.connected && !engine.heartbeatFailed
            Label(online ? "Connected" : address.isEmpty ? "Set up Mac" : "Offline",
                  systemImage: online ? "wifi" : "wifi.slash")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(online ? Color.mint : Color.secondary)
            Button { settings = true } label: {
                Image(systemName: "gearshape").frame(width: 44, height: 44)
            }.accessibilityLabel("Station settings").disabled(busy)
        }.padding(.leading, 18).padding(.trailing, 6)
    }

    private var preview: some View {
        ZStack {
            Color.black
            CameraPreview(session: camera.session, shutter: armed && !volumeTest ? { engine.press() } : nil)
            if let problem = camera.problem {
                VStack(spacing: 8) {
                    Image(systemName: "camera.fill").font(.title)
                    Text(problem.localizedDescription).multilineTextAlignment(.center)
                    Button("Retry camera") { camera.start() }.buttonStyle(.bordered)
                }.padding()
            } else if !camera.ready { ProgressView() }
            if volumeTest && live && camera.ready && engine.state?.currentSlot != nil {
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

    private var controls: some View {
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
            Text(slot?.uppercased() ?? (inSession ? "COMPLETE" : "IDLE"))
                .font(.system(size: 62, weight: .black, design: .rounded))
                .foregroundStyle(slot == nil ? .white : amber)
                .minimumScaleFactor(0.44).lineLimit(1)
            if let slots = station?.slots {
                HStack(alignment: .top, spacing: 4) {
                    ForEach(slots, id: \.self) { name in
                        let saved = station?.uploadedSlots?.contains(name) == true && station?.unconfirmed != name
                        VStack(spacing: 3) {
                            Image(systemName: saved ? "checkmark.circle.fill" : name == slot ? "circle.inset.filled" : "circle")
                            Text(name.capitalized).font(.caption.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
                        }
                        .frame(maxWidth: .infinity)
                        .foregroundStyle(name == slot ? amber : saved ? Color.mint : Color.secondary)
                        .accessibilityElement(children: .combine)
                        .accessibilityValue(saved ? "Uploaded" : "Missing")
                    }
                }
            }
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
