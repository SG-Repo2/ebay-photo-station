import SwiftUI

/// Root: pick this phone's role. Same app on both phones.
/// - Camera: spare iPhone on the tripod, fixed overhead. Shoots on command,
///   uploads the session to the intake server.
/// - Remote: phone in hand. Big capture button, slot picker, thumbnails,
///   Send to Muse. Replaces the lost tripod button.
struct RootView: View {
    @State private var role: String?
    var body: some View {
        if let role {
            if role == "camera" { CameraPhoneView() }
            else if role == "remote" { RemotePhoneView() }
            else { ContentView() }   // solo mode (original single-phone flow)
        } else {
            VStack(spacing: 16) {
                Text("Art House Capture").font(.title.bold())
                Text("What is this phone?").foregroundStyle(.secondary)
                Button("Camera — on the tripod") { role = "camera" }
                    .buttonStyle(.borderedProminent)
                Button("Remote — in my hand") { role = "remote" }
                    .buttonStyle(.borderedProminent)
                Button("Solo — just this phone") { role = "solo" }
                    .buttonStyle(.bordered)
            }.padding()
        }
    }
}

struct CameraPhoneView: View {
    @StateObject private var peer = PeerSession(role: .camera)
    @StateObject private var camera = CameraCapture()
    @State private var photos: [String: UIImage] = [:]
    @AppStorage("serverURL") private var serverURL = "http://192.168.1.20:8787"
    @State private var log = "Mount me overhead, frame the stage, leave me."

    var body: some View {
        ZStack(alignment: .bottom) {
            CameraPreview(session: camera.session).ignoresSafeArea()
            VStack(spacing: 6) {
                Text(peer.status).font(.headline)
                Text(log).font(.footnote)
                Text("Shots: \(photos.keys.sorted().joined(separator: ", "))")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding().background(.ultraThinMaterial).cornerRadius(12).padding()
        }
        .onAppear {
            camera.start(); peer.start()
            peer.onCaptureCommand = { slot in
                camera.capture { image in
                    guard let image else { peer.sendError("capture failed"); return }
                    photos[slot] = image
                    peer.sendThumbnail(slot: slot, image: image)
                    log = "Shot \(slot) ✓"
                }
            }
        }
            peer.onUploadCommand = { itemType, note in
                Task { await upload(itemType: itemType, note: note) }
            }
            peer.onReset = { photos = [:] }
        }
        .onDisappear { peer.stop() }
    }

    // Upload triggered from the remote's "Send to Muse" button:
    func upload(itemType: String, note: String) async {
        guard let url = URL(string: serverURL) else { return }
        do {
            let id = try await Uploader(baseURL: url)
                .uploadSession(photos: photos, note: note, itemType: itemType)
            peer.sendSent(sessionId: id); photos = [:]; log = "Sent ✓ \(id)"
        } catch { peer.sendError(error.localizedDescription) }
    }
}

struct RemotePhoneView: View {
    @StateObject private var peer = PeerSession(role: .remote)
    @State private var itemType = "baseball_card"
    @State private var slot = "front"
    @State private var thumbs: [String: UIImage] = [:]
    @State private var note = ""
    @State private var sentId = ""

    var slots: [String] {
        itemType == "baseball_card" ? ["front", "back", "corners", "serial"]
                                    : ["front", "back", "detail", "damage"]
    }

    var body: some View {
        NavigationStack {
            Form {
                Section { Text(peer.status) }
                Section("Item") {
                    Picker("Type", selection: $itemType) {
                        Text("Baseball card").tag("baseball_card")
                        Text("Memorabilia").tag("memorabilia")
                    }.pickerStyle(.segmented)
                    Picker("Shot", selection: $slot) {
                        ForEach(slots, id: \.self) { Text($0.capitalized).tag($0) }
                    }.pickerStyle(.segmented)
                }
                Section {
                    Button {
                        peer.sendCapture(slot: slot)
                        // auto-advance to next slot
                        if let i = slots.firstIndex(of: slot), i + 1 < slots.count {
                            slot = slots[i + 1]
                        }
                    } label: {
                        Text("●  CAPTURE \(slot.uppercased())")
                            .font(.title2.bold()).frame(maxWidth: .infinity)
                    }
                    .disabled(!peer.connected)
                    HStack {
                        ForEach(slots, id: \.self) { s in
                            VStack {
                                if let img = thumbs[s] {
                                    Image(uiImage: img).resizable().scaledToFill()
                                        .frame(width: 64, height: 64).clipped().cornerRadius(8)
                                } else {
                                    RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                                        .frame(width: 64, height: 64)
                                }
                                Text(s).font(.caption2)
                            }
                        }
                    }
                }
                Section {
                    TextField("Note for Muse (optional)", text: $note)
                    Button("Send to Muse") {
                        peer.sendUpload(itemType: itemType, note: note)
                    }.disabled(thumbs.isEmpty || !peer.connected)
                    if !sentId.isEmpty { Text("Sent ✓ session \(sentId)").font(.footnote) }
                }
            }
            .navigationTitle("Remote")
            .onAppear {
                peer.start()
                peer.onThumbnail = { s, img in thumbs[s] = img }
                peer.onSessionSent = { id in sentId = id; thumbs = [:]; slot = "front" }
            }
            .onDisappear { peer.stop() }
        }
    }
}
