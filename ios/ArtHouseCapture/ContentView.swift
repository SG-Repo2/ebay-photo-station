import SwiftUI
import PhotosUI

/// One item = one session: front / back / detail / damage, then Send.
/// Muse identifies, comps, and drafts from there; nothing posts without approval.
struct ContentView: View {
    @State private var itemType = "memorabilia"
    var slots: [String] {
        itemType == "baseball_card"
            ? ["front", "back", "corners", "serial"]
            : ["front", "back", "detail", "damage"]
    }
    @State private var photos: [String: UIImage] = [:]
    @State private var activeSlot: String?
    @State private var showCamera = false
    @State private var pickerItem: PhotosPickerItem?
    @State private var note = ""
    @State private var serverURL = UserDefaults.standard.string(forKey: "serverURL")
        ?? "http://192.168.1.20:8787"
    @State private var status = ""
    @State private var sending = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Item type") {
                    Picker("Type", selection: $itemType) {
                        Text("Memorabilia").tag("memorabilia")
                        Text("Baseball card").tag("baseball_card")
                    }.pickerStyle(.segmented)
                }
                Section("Item photos") {
                    ForEach(slots, id: \.self) { slot in
                        HStack {
                            if let img = photos[slot] {
                                Image(uiImage: img).resizable().scaledToFill()
                                    .frame(width: 56, height: 56).clipped().cornerRadius(8)
                            } else {
                                RoundedRectangle(cornerRadius: 8).fill(.quaternary)
                                    .frame(width: 56, height: 56)
                                    .overlay(Image(systemName: "camera"))
                            }
                            Text(slot.capitalized)
                            Spacer()
                            Button(photos[slot] == nil ? "Shoot" : "Retake") {
                                activeSlot = slot; showCamera = true
                            }
                        }
                    }
                    TextField("Note for Muse (optional, e.g. 'complete set, box worn')", text: $note)
                }
                Section("Intake server") {
                    TextField("http://<macbook-ip>:8787", text: $serverURL)
                        .autocapitalization(.none).keyboardType(.URL)
                        .onChange(of: serverURL) {
                            UserDefaults.standard.set(serverURL, forKey: "serverURL")
                        }
                }
                Section {
                    Button(sending ? "Sending…" : "Send to Muse") { Task { await send() } }
                        .disabled(photos["front"] == nil || sending)
                    if !status.isEmpty { Text(status).font(.footnote) }
                }
            }
            .navigationTitle("Art House Capture")
            .sheet(isPresented: $showCamera) {
                CameraPicker { image in
                    if let slot = activeSlot, let image { photos[slot] = image }
                    showCamera = false
                }
            }
        }
    }

    func send() async {
        guard let url = URL(string: serverURL) else { status = "Bad server URL"; return }
        sending = true; status = ""
        do {
            let id = try await Uploader(baseURL: url).uploadSession(photos: photos, note: note, itemType: itemType)
            status = "Sent ✓ session \(id). Muse will draft it for your approval."
            photos = [:]; note = ""
        } catch {
            status = "Failed: \(error.localizedDescription). Is intake.py running on that IP?"
        }
        sending = false
    }
}

/// UIImagePickerController wrapper — simplest reliable camera capture.
/// (Swap for AVFoundation later if you want a custom viewfinder/overlay guides.)
struct CameraPicker: UIViewControllerRepresentable {
    var onDone: (UIImage?) -> Void
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }
    class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onDone: (UIImage?) -> Void
        init(onDone: @escaping (UIImage?) -> Void) { self.onDone = onDone }
        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            onDone(info[.originalImage] as? UIImage)
        }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { onDone(nil) }
    }
}
