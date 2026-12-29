import Foundation
import Network
import Security

enum StationError: LocalizedError, Equatable {
    case address, token, keychain, denied, offline, invalid, conflict, storage, interrupted, server(Int)

    var errorDescription: String? {
        switch self {
        case .address: return "Enter the Mac’s local base URL, such as http://mac.local:8787, without a path or credentials."
        case .token: return "Check the intake token. Use the same token on the Mac and phone."
        case .keychain: return "Unlock the phone and try saving the token to Keychain again."
        case .denied: return "Allow Art House Capture in Settings → Privacy & Security → Local Network."
        case .offline: return "Mac unreachable. Check Wi-Fi, server address and Local Network permission."
        case .invalid: return "Unexpected response. Check the Mac’s intake server and station state."
        case .conflict: return "Station changed. Checking the Mac again…"
        case .storage: return "Cannot save or read the original. Keep the app open and check free space."
        case .interrupted: return "Shot interrupted. Cancel the pending capture on the Mac and request a new one."
        case .server(let code): return "Intake error (HTTP \(code)). Check the Mac before continuing."
        }
    }

    static func http(_ code: Int) -> Self {
        switch code {
        case 401, 403: return .token
        case 409: return .conflict
        default: return .server(code)
        }
    }
}

struct StationState: Decodable, Equatable {
    struct Command: Decodable, Equatable {
        let seq: Int
        let slot: String
    }

    let id: String?
    let status: String
    let cameraConnected: Bool
    let itemType: String?
    let sku: String?
    let note: String?
    let slots: [String]?
    let uploadedSlots: [String]?
    let versions: [String: Int]?
    let currentSlot: String?
    let pendingCapture: Command?
    let unconfirmed: String?
    let captureSeq: Int?
    let uploadSeq: Int?

    static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let state = try? decoder.decode(Self.self, from: data) else { throw StationError.invalid }
        if state.status == "idle", state.id == nil, state.currentSlot == nil { return state }
        let layouts = ["baseball_card": ["front", "back", "corners", "serial"],
                       "memorabilia": ["front", "back", "detail", "damage"]]
        guard state.status == "capturing",
              let id = state.id, id.wholeMatch(of: #/station-[a-z0-9-]{1,56}/#) != nil,
              let slots = state.slots, slots == layouts[state.itemType ?? ""], state.sku != nil,
              let uploaded = state.uploadedSlots, let versions = state.versions,
              Set(uploaded) == Set(versions.keys), Set(uploaded).isSubset(of: slots),
              let upload = state.uploadSeq, upload >= 0, upload == (versions.values.max() ?? 0),
              let capture = state.captureSeq, capture >= 0,
              state.currentSlot.map(slots.contains) ?? (Set(uploaded) == Set(slots)),
              state.pendingCapture.map({ $0.slot == state.currentSlot && $0.seq == capture && capture > 0 }) ?? true,
              state.unconfirmed.map({ $0 == state.currentSlot && versions[$0] == upload }) ?? true
        else { throw StationError.invalid }
        return state
    }
}

struct IntakeSettings {
    let base: URL
    let token: String

    static func address(_ value: String) throws -> URL {
        guard var parts = URLComponents(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), local(host), parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, ["", "/"].contains(parts.path),
              (1...65535).contains(parts.port ?? 80), parts.string?.hasSuffix(":") == false
        else { throw StationError.address }
        parts.path = ""
        parts.host = host
        parts.scheme = scheme
        guard let url = parts.url else { throw StationError.address }
        return url
    }

    private static func local(_ host: String) -> Bool {
        if host == "localhost" || host.wholeMatch(of: #/[a-z0-9][a-z0-9-]*\.local/#) != nil { return true }
        guard let ip = IPv4Address(host) else { return false }
        let b = Array(ip.rawValue)
        return b[0] == 127 || b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1]))
            || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254)
    }

    init(_ address: String, token: String) throws {
        base = try Self.address(address)
        guard token.utf8.allSatisfy({ (33...126).contains($0) }),
              !token.isEmpty || base.host == "localhost" || base.host == "127.0.0.1"
        else { throw StationError.token }
        self.token = token
    }

    private static func query(_ url: URL) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "ArtHouseCapture.Intake",
         kSecAttrAccount as String: url.absoluteString]
    }

    static func load(_ address: String) throws -> Self {
        var query = query(try Self.address(address))
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw StationError.keychain }
        let token = (item as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return try Self(address, token: token)
    }

    func save() throws {
        let query = Self.query(base)
        let values: [String: Any] = [kSecValueData as String: Data(token.utf8),
                                     kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw StationError.keychain }
        UserDefaults.standard.set(base.absoluteString, forKey: "serverURL")
    }
}

protocol StationService {
    func station() async throws -> StationState
    func heartbeat() async throws
    func upload(_ jpeg: Data, id: String, slot: String, command: Int?) async throws -> Int
    func confirm(id: String, slot: String, version: Int, command: Int?) async throws
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct StationAPI: StationService {
    let settings: IntakeSettings
    var session = StationAPI.local

    private static let local: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = false
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()

    func request(_ method: String, _ path: String, body: Data? = nil,
                 contentType: String = "application/json", command: Int? = nil) async throws -> Data {
        var request = URLRequest(url: settings.base.appendingPathComponent(path))
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = method == "PUT" ? 20 : 4
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        if !settings.token.isEmpty {
            request.setValue(settings.token, forHTTPHeaderField: "X-Intake-Token")
        }
        if let command { request.setValue(String(command), forHTTPHeaderField: "X-Capture-Seq") }
        let result: (Data, URLResponse)
        do {
            result = try await session.data(for: request)
        } catch {
            try Task.checkCancellation()
            if await localNetworkDenied() { throw StationError.denied }
            throw StationError.offline
        }
        guard let response = result.1 as? HTTPURLResponse else { throw StationError.invalid }
        guard (200...299).contains(response.statusCode) else { throw StationError.http(response.statusCode) }
        return result.0
    }

    // URLSession can report a generic offline error for a denied Local Network prompt.
    private func localNetworkDenied() async -> Bool {
        guard let host = settings.base.host,
              let port = NWEndpoint.Port(rawValue: UInt16(settings.base.port ?? (settings.base.scheme == "https" ? 443 : 80)))
        else { return false }
        let probe = NWConnection(host: .init(host), port: port, using: .tcp)
        let (events, sink) = AsyncStream<Bool>.makeStream()
        probe.stateUpdateHandler = { state in
            switch state {
            case .waiting, .failed, .ready, .cancelled:
                sink.yield(probe.currentPath?.unsatisfiedReason == .localNetworkDenied)
            default: break
            }
        }
        probe.start(queue: .main)
        defer {
            probe.stateUpdateHandler = nil
            probe.cancel()
            sink.finish()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { sink.finish() }
        for await denied in events { return denied }
        return false
    }

    private struct Health: Decodable { let ok: Bool }
    func testConnection() async throws -> StationState {
        let data = try await request("GET", "health")
        guard (try? JSONDecoder().decode(Health.self, from: data))?.ok == true else { throw StationError.invalid }
        return try await station()
    }

    func station() async throws -> StationState {
        try await StationState.decode(request("GET", "station"))
    }

    func heartbeat() async throws {
        _ = try await request("POST", "station/camera/heartbeat", body: Data("{}".utf8))
    }

    func upload(_ jpeg: Data, id: String, slot: String, command: Int?) async throws -> Int {
        struct Receipt: Decodable { let slot: String, bytes: Int, upload_seq: Int }
        let data = try await request("PUT", "sessions/\(id)/photos/\(slot)", body: jpeg,
                                     contentType: "image/jpeg", command: command)
        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
              receipt.slot == slot, receipt.bytes == jpeg.count, receipt.upload_seq > 0
        else { throw StationError.invalid }
        return receipt.upload_seq
    }

    func confirm(id: String, slot: String, version: Int, command: Int?) async throws {
        var fields: [String: Any] = ["slot": slot, "upload_seq": version]
        if let command { fields["capture_seq"] = command }
        _ = try await request("POST", "station/sessions/\(id)/photo-complete",
                              body: JSONSerialization.data(withJSONObject: fields))
    }
}
