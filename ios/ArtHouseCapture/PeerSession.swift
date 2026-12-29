import Foundation
import MultipeerConnectivity
import UIKit

/// Phone-to-phone link over local WiFi/Bluetooth (MultipeerConnectivity).
/// No server, no internet, no account. One phone advertises as CAMERA
/// (tripod phone), the other browses as REMOTE (button/review phone).
/// Same app binary on both; role picked at launch.
///
/// Messages are JSON: {"type":"capture","slot":"front"} etc.
/// Thumbnails come back as raw JPEG data prefixed with slot name + "\n".
final class PeerSession: NSObject, ObservableObject {
    enum Role { case camera, remote }
    let role: Role
    @Published var connected = false
    @Published var status = "Not connected"
    var onCaptureCommand: ((String) -> Void)?          // camera side
    var onThumbnail: ((String, UIImage) -> Void)?      // remote side
    var onSessionSent: ((String) -> Void)?             // remote side
    var onUploadCommand: ((String, String) -> Void)?   // camera side (itemType, note)
    var onReset: (() -> Void)?                         // camera side

    private let service = "arthouse-cap"               // <=15 chars, lowercase
    private let myPeer = MCPeerID(displayName: UIDevice.current.name)
    private lazy var session: MCSession = {
        let s = MCSession(peer: myPeer, securityIdentity: nil, encryptionPreference: .required)
        s.delegate = self
        return s
    }()
    private var advertiser: MCNearbyServiceAdvertiser?
    private var browser: MCNearbyServiceBrowser?

    init(role: Role) { self.role = role; super.init() }

    func start() {
        switch role {
        case .camera:
            advertiser = MCNearbyServiceAdvertiser(peer: myPeer, discoveryInfo: ["role": "camera"], serviceType: service)
            advertiser?.delegate = self
            advertiser?.startAdvertisingPeer()
            status = "Camera ready — waiting for remote…"
        case .remote:
            browser = MCNearbyServiceBrowser(peer: myPeer, serviceType: service)
            browser?.delegate = self
            browser?.startBrowsingForPeers()
            status = "Searching for camera phone…"
        }
    }

    func stop() {
        advertiser?.stopAdvertisingPeer(); browser?.stopBrowsingForPeers()
        session.disconnect()
    }

    private func send(_ obj: [String: String]) {
        guard connected, let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        try? session.send(data, toPeers: session.connectedPeers, with: .reliable)
    }

    // Remote -> Camera
    func sendCapture(slot: String) { send(["type": "capture", "slot": slot]) }
    func sendUpload(itemType: String, note: String) {
        send(["type": "upload", "item_type": itemType, "note": note])
    }
    func sendReset() { send(["type": "reset"]) }

    // Camera -> Remote
    func sendThumbnail(slot: String, image: UIImage) {
        guard connected, let jpeg = image.resized(maxDimension: 400).jpegData(compressionQuality: 0.6) else { return }
        var data = Data("thumb:\(slot)\n".utf8); data.append(jpeg)
        try? session.send(data, toPeers: session.connectedPeers, with: .reliable)
    }
    func sendSent(sessionId: String) { send(["type": "sent", "session": sessionId]) }
    func sendError(_ message: String) { send(["type": "error", "message": message]) }
}

extension PeerSession: MCSessionDelegate {
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        DispatchQueue.main.async {
            self.connected = state == .connected
            self.status = state == .connected ? "Connected to \(peerID.displayName)"
                        : state == .connecting ? "Connecting…" : "Not connected"
        }
    }
    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        if data.starts(with: Data("thumb:".utf8)),
           let nl = data.firstIndex(of: 0x0A) {
            let slot = String(decoding: data[6..<nl], as: UTF8.self)
            if let img = UIImage(data: data[(nl + 1)...]) {
                DispatchQueue.main.async { self.onThumbnail?(slot, img) }
            }
            return
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              let type = obj["type"] else { return }
        DispatchQueue.main.async {
            switch type {
            case "capture": self.onCaptureCommand?(obj["slot"] ?? "front")
            case "upload": self.onUploadCommand?(obj["item_type"] ?? "memorabilia", obj["note"] ?? "")
            case "reset": self.onReset?()
            case "sent": self.onSessionSent?(obj["session"] ?? "")
            case "error": self.status = "Camera error: \(obj["message"] ?? "")"
            default: break
            }
        }
    }
    func session(_ session: MCSession, didReceive stream: InputStream, withName: String, fromPeer: MCPeerID) {}
    func session(_ session: MCSession, didStartReceivingResourceWithName: String, fromPeer: MCPeerID, with progress: Progress) {}
    func session(_ session: MCSession, didFinishReceivingResourceWithName: String, fromPeer: MCPeerID, at localURL: URL?, withError error: Error?) {}
}

extension PeerSession: MCNearbyServiceAdvertiserDelegate {
    func advertiser(_ advertiser: MCNearbyServiceAdvertiser,
                    didReceiveInvitationFromPeer peerID: MCPeerID,
                    withContext context: Data?,
                    invitationHandler: @escaping (Bool, MCSession?) -> Void) {
        invitationHandler(true, session)  // auto-accept: your two phones only, local range
    }
}

extension PeerSession: MCNearbyServiceBrowserDelegate {
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID,
                 withDiscoveryInfo info: [String: String]?) {
        guard info?["role"] == "camera" else { return }
        browser.invitePeer(peerID, to: session, withContext: nil, timeout: 15)
    }
    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {}
}
