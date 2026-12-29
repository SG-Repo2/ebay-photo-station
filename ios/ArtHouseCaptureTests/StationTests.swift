import XCTest
@testable import ArtHouseCapture

@MainActor
private final class FakeCamera: StationCamera {
    var ready = true
    var count = 0
    var onShot: (() -> Void)?
    var fail = false
    let original = Data([0xff, 0xd8, 0xff, 0xda, 1, 2, 3, 0xff, 0xd9])

    func jpeg() async throws -> Data {
        count += 1
        onShot?()
        if fail { throw CameraProblem.capture }
        return original
    }
}

private final class Mac: StationService {
    var id = "station-fixture"
    var idle = false
    var selected: String? = "front"
    var slots = ["front", "back", "corners", "serial"]
    var versions = [String: Int]()
    var seq = 0
    var pending: Int? { didSet { seq = max(pending ?? 0, seq) } }
    var unconfirmed: String?
    var failPut = false
    var lostPutResponse = false
    var cancelOnPut = false
    var lostConfirmation = false
    var failConfirmation = false
    var offline = false
    var uploads: [(data: Data, slot: String, command: Int?)] = []
    var confirmations: [(slot: String, version: Int, command: Int?)] = []

    func station() async throws -> StationState {
        if offline { throw StationError.offline }
        if idle {
            return try StationState.decode(Data(#"{"status":"idle","id":null,"camera_connected":true}"#.utf8))
        }
        return StationState(id: id, status: "capturing", cameraConnected: true,
                            itemType: "baseball_card", sku: "AHA-0001", note: "", slots: slots,
                            uploadedSlots: slots.filter { versions[$0] != nil }, versions: versions,
                            currentSlot: selected, pendingCapture: pending.map { .init(seq: $0, slot: selected!) },
                            unconfirmed: unconfirmed, captureSeq: seq, uploadSeq: versions.values.max() ?? 0)
    }

    func heartbeat() async throws {}

    func upload(_ jpeg: Data, id: String, slot: String, command: Int?) async throws -> Int {
        XCTAssertEqual(id, self.id)
        XCTAssertEqual(slot, selected)
        uploads.append((jpeg, slot, command))
        if failPut { throw StationError.offline }
        if cancelOnPut {
            pending = nil
            throw StationError.conflict
        }
        XCTAssertNil(unconfirmed)
        XCTAssertEqual(command, pending)
        let next = (versions.values.max() ?? 0) + 1
        versions[slot] = next
        unconfirmed = slot
        if lostPutResponse { throw StationError.offline }
        return next
    }

    func confirm(id: String, slot: String, version: Int, command: Int?) async throws {
        XCTAssertEqual(id, self.id)
        XCTAssertEqual(command, pending)
        XCTAssertEqual(slot, unconfirmed)
        XCTAssertEqual(version, versions[slot])
        confirmations.append((slot, version, command))
        if failConfirmation { throw StationError.offline }
        unconfirmed = nil
        pending = nil
        selected = slots.first { versions[$0] == nil }
        if lostConfirmation { throw StationError.offline }
    }
}

@MainActor
private final class Fixture {
    let mac = Mac()
    let camera = FakeCamera()
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    var originals: Originals { Originals(root: root) }
    func launch() -> StationEngine { StationEngine(camera: camera, originals: originals) }
    lazy var engine = launch()

    func press() async {
        await engine.cycle(mac)
        engine.press()
        await engine.cycle(mac)
    }
}

final class StationTests: XCTestCase {
    func testDecodeBothLayoutsAndRejectUnsafeState() throws {
        let body = """
        {"id":"station-fixture","status":"capturing","sku":"AHA-0001","item_type":"baseball_card",
         "camera_connected":true,"note":"","slots":["front","back","corners","serial"],
         "current_slot":"front","uploaded_slots":["front"],"versions":{"front":3},"capture_seq":2,
         "pending_capture":{"seq":2,"slot":"front"},"upload_seq":3,"unconfirmed":"front"}
        """
        let active = try StationState.decode(Data(body.utf8))
        XCTAssertTrue(active.cameraConnected)
        XCTAssertEqual(active.pendingCapture?.seq, 2)
        XCTAssertEqual(active.uploadSeq, 3)
        XCTAssertEqual(active.unconfirmed, "front")
        let other = body.replacingOccurrences(of: "baseball_card", with: "memorabilia")
            .replacingOccurrences(of: "corners", with: "detail").replacingOccurrences(of: "serial", with: "damage")
        XCTAssertEqual(try StationState.decode(Data(other.utf8)).slots?.last, "damage")
        for bad in ["station-../path", "station-secret?query", "invalid"] {
            XCTAssertThrowsError(try StationState.decode(Data(body.replacingOccurrences(of: "station-fixture", with: bad).utf8)))
        }
        XCTAssertThrowsError(try StationState.decode(Data(body.replacingOccurrences(of: "corners", with: "other").utf8)))
    }

    @MainActor func testIdleThenCompleteAndDisconnectedIgnorePresses() async {
        let f = Fixture()
        f.mac.idle = true
        await f.press()
        f.mac.idle = false
        f.mac.selected = nil
        f.mac.versions = ["front": 1, "back": 2, "corners": 3, "serial": 4]
        await f.press()
        f.mac.offline = true
        await f.press()
        XCTAssertFalse(f.engine.connected)
        XCTAssertEqual(f.camera.count, 0)
    }

    @MainActor func testManualUsesFreshSlotAndNoSequence() async throws {
        let f = Fixture()
        await f.press()
        XCTAssertEqual(f.camera.count, 1)
        XCTAssertEqual(f.mac.uploads.first?.data, f.camera.original)
        XCTAssertNil(f.mac.uploads.first?.command)
        XCTAssertEqual(f.mac.confirmations.count, 1)
        XCTAssertNil(f.mac.confirmations[0].command)
        XCTAssertEqual(f.engine.state?.currentSlot, "back")
        let folder = f.root.appending(component: f.mac.id)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let original = try XCTUnwrap(files.first { $0.pathExtension == "jpg" })
        XCTAssertEqual(try Data(contentsOf: original), f.camera.original)
    }

    @MainActor func testNoShotAfterDesktopChangesSelectionBeforePressArrives() async {
        let f = Fixture()
        await f.engine.cycle(f.mac)
        f.engine.press()
        f.mac.selected = "serial"
        await f.engine.cycle(f.mac)
        XCTAssertEqual(f.camera.count, 0)
    }

    @MainActor func testQueuedDesktopWinsOverPressAndRepeatAcrossLaunch() async {
        let f = Fixture()
        await f.engine.cycle(f.mac)
        f.mac.pending = 1
        f.engine.press()
        f.engine.press()
        f.camera.onShot = { [weak f] in f?.engine.press(now: .infinity) }
        await f.engine.cycle(f.mac)
        XCTAssertEqual(f.mac.uploads.first?.command, 1)
        XCTAssertEqual(f.mac.confirmations.first?.command, 1)
        f.mac.selected = "front"
        f.mac.versions = [:]
        f.mac.pending = 1
        await f.engine.cycle(f.mac)
        await f.launch().cycle(f.mac)
        XCTAssertEqual(f.camera.count, 1)
        XCTAssertEqual(f.mac.uploads.count, 1)
        f.mac.id = "station-second"
        await f.engine.cycle(f.mac)
        XCTAssertEqual(f.camera.count, 2)
    }

    @MainActor func testCommandArrivingDuringExposureUsesExistingJPEG() async {
        let f = Fixture()
        f.camera.onShot = { [weak f] in f?.mac.pending = 9 }
        await f.press()
        XCTAssertEqual(f.mac.uploads.first?.command, 9)
        XCTAssertEqual(f.mac.confirmations.first?.command, 9)
        XCTAssertEqual(f.camera.count, 1)
    }

    @MainActor func testDesktopInterruptedBeforeBytesRequiresFreshCommand() async {
        let f = Fixture()
        f.camera.fail = true
        f.mac.pending = 1
        await f.engine.cycle(f.mac)
        f.camera.fail = false
        let restarted = f.launch()
        await restarted.cycle(f.mac)
        XCTAssertEqual(restarted.issue, StationError.interrupted.localizedDescription)
        XCTAssertEqual(f.camera.count, 1)
        f.mac.pending = 2
        await restarted.cycle(f.mac)
        await restarted.cycle(f.mac)
        XCTAssertEqual(f.mac.uploads.map(\.command), [2])
        XCTAssertEqual(f.camera.count, 2)
    }

    @MainActor func testRetryReusesOriginalAcrossRelaunch() async throws {
        let f = Fixture()
        f.mac.pending = 7
        f.mac.failPut = true
        await f.engine.cycle(f.mac)
        let journal = try await f.originals.read(f.mac.id)
        let shot = try XCTUnwrap(journal.pending)
        let bytes = try await f.originals.bytes(shot)
        XCTAssertEqual(bytes, f.camera.original)
        f.mac.failPut = false
        await f.launch().cycle(f.mac)
        XCTAssertEqual(f.mac.uploads.map(\.data), [f.camera.original, f.camera.original])
        XCTAssertEqual(f.mac.uploads.map(\.command), [7, 7])
        XCTAssertEqual(f.camera.count, 1)
        let after = try await f.originals.read(f.mac.id)
        XCTAssertNil(after.pending)
        let kept = try await f.originals.bytes(shot)
        XCTAssertEqual(kept, bytes)
    }

    @MainActor func testLostPutResponseAndConfirmationOutageNeverReshoot() async {
        let f = Fixture()
        f.mac.lostPutResponse = true
        await f.press()
        f.mac.failConfirmation = true
        await f.launch().cycle(f.mac)
        f.mac.failConfirmation = false
        let restarted = f.launch()
        await restarted.cycle(f.mac)
        XCTAssertEqual(f.mac.confirmations.map(\.version), [1, 1])
        XCTAssertNil(f.mac.confirmations.last?.command)
        XCTAssertEqual(f.mac.uploads.count, 1)
        XCTAssertEqual(f.camera.count, 1)
        XCTAssertEqual(restarted.state?.currentSlot, "back")
    }

    @MainActor func testResumeServerOnlyUploadWithLostConfirmationReply() async {
        let f = Fixture()
        f.mac.pending = 4
        f.mac.versions = ["front": 8]
        f.mac.unconfirmed = "front"
        f.mac.lostConfirmation = true
        await f.engine.cycle(f.mac)
        XCTAssertEqual(f.mac.confirmations.first?.command, 4)
        XCTAssertEqual(f.mac.confirmations.first?.version, 8)
        XCTAssertEqual(f.engine.state?.currentSlot, "back")
        XCTAssertNil(f.engine.issue)
        XCTAssertEqual(f.camera.count, 0)
        XCTAssertTrue(f.mac.uploads.isEmpty)
    }

    @MainActor func testCancelledDesktopIsNeverRetriedAsShutter() async throws {
        let f = Fixture()
        f.mac.pending = 3
        f.mac.cancelOnPut = true
        await f.engine.cycle(f.mac)
        await f.launch().cycle(f.mac)
        let journal = try await f.originals.read(f.mac.id)
        XCTAssertNil(journal.pending)
        XCTAssertEqual(f.camera.count, 1)
        XCTAssertEqual(f.mac.uploads.map(\.command), [3])
        XCTAssertTrue(f.mac.confirmations.isEmpty)
        XCTAssertEqual(f.engine.state?.currentSlot, "front")
    }

    @MainActor func testRetakeKeepsOtherSlotsAndWaitsForMac() async {
        let f = Fixture()
        f.mac.versions = ["front": 1, "back": 2]
        f.mac.failPut = true
        await f.press()
        XCTAssertEqual(f.mac.versions["front"], 1)
        f.mac.failPut = false
        f.mac.failConfirmation = true
        await f.engine.cycle(f.mac)
        XCTAssertEqual(f.engine.state?.currentSlot, "front")
        XCTAssertFalse(f.engine.canPress)
        f.mac.failConfirmation = false
        await f.engine.cycle(f.mac)
        XCTAssertEqual(f.engine.state?.currentSlot, "corners")
        XCTAssertEqual(f.mac.versions, ["front": 3, "back": 2])
        XCTAssertEqual(f.camera.count, 1)
    }

    func testVolumeGateIgnoresDownResetBounceAndBusy() {
        var gate = VolumeGate(initial: 1)
        XCTAssertFalse(gate.observe(gate.baseline, now: 0, enabled: true).fire)
        XCTAssertTrue(gate.observe(0.94, now: 1, enabled: true).fire)
        XCTAssertFalse(gate.observe(1, now: 1.1, enabled: true).fire)
        XCTAssertFalse(gate.observe(gate.baseline, now: 1.2, enabled: true).fire)
        XCTAssertFalse(gate.observe(0.94, now: 1.3, enabled: true).fire)
        XCTAssertFalse(gate.observe(gate.baseline, now: 1.4, enabled: true).fire)
        XCTAssertFalse(gate.observe(0.8, now: 2, enabled: true).fire)
        XCTAssertFalse(gate.observe(gate.baseline, now: 3, enabled: true).fire)
        XCTAssertFalse(gate.observe(0.94, now: 4, enabled: false).fire)
    }

    func testConnectionValidationAndErrors() throws {
        for address in ["", "not a URL", "file:///path", "http://example.org", "http://user@mac.local",
                        "http://mac.local:99999", "http://mac.local/control", "http://mac.local?secret"] {
            XCTAssertThrowsError(try IntakeSettings.address(address))
        }
        XCTAssertThrowsError(try IntakeSettings("http://mac.local", token: ""))
        XCTAssertThrowsError(try IntakeSettings("http://mac.local", token: "a\nb"))
        XCTAssertEqual(try IntakeSettings.address("http://mac.local:8787/").absoluteString, "http://mac.local:8787")
        XCTAssertEqual(StationError.http(401), .token)
        XCTAssertEqual(StationError.http(409), .conflict)
        XCTAssertEqual(StationError.http(503), .server(503))
        XCTAssertNotEqual(StationError.denied.localizedDescription, StationError.offline.localizedDescription)
    }
}

private final class IntakeStub: URLProtocol {
    static var handle: ((URLRequest, Data) -> (Int, String))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(contentsOf: buffer.prefix(count))
            }
        }
        guard let url = request.url, let response = Self.handle?(request, body),
              let http = HTTPURLResponse(url: url, statusCode: response.0, httpVersion: nil, headerFields: nil)
        else { XCTFail("Unexpected HTTP request"); return }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(response.1.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension StationTests {
    func testHTTPContractHeadersConfirmationAndConnectionTest() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [IntakeStub.self]
        let token = UUID().uuidString
        let api = StationAPI(settings: try IntakeSettings("http://mac.local:8787", token: token),
                             session: URLSession(configuration: config))
        defer { IntakeStub.handle = nil; api.session.invalidateAndCancel() }
        let jpeg = Data([0xff, 0xd8, 0xff, 0xda, 0xff, 0xd9])
        var paths = [String]()
        var expected: Int?
        IntakeStub.handle = { request, body in
            let path = (request.httpMethod ?? "") + " " + (request.url?.path ?? "")
            paths.append(path)
            XCTAssertTrue(request.value(forHTTPHeaderField: "X-Intake-Token") == token)
            XCTAssertNil(request.url?.query)
            switch path {
            case "GET /health": return (200, #"{"ok":true}"#)
            case "GET /station": return (200, #"{"status":"idle","id":null,"camera_connected":false}"#)
            case "POST /station/camera/heartbeat":
                XCTAssertEqual(body, Data("{}".utf8))
            case "PUT /sessions/station-fixture/photos/front":
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Capture-Seq"), expected.map(String.init))
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "image/jpeg")
                XCTAssertEqual(body, jpeg)
                return (200, #"{"slot":"front","bytes":6,"upload_seq":12}"#)
            case "POST /station/sessions/station-fixture/photo-complete":
                let fields = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
                XCTAssertEqual(fields?["slot"] as? String, "front")
                XCTAssertEqual(fields?["upload_seq"] as? Int, 12)
                XCTAssertEqual(fields?["capture_seq"] as? Int, expected)
                XCTAssertEqual(fields?.count, expected == nil ? 2 : 3)
            default: XCTFail("Unexpected path")
            }
            return (200, "{}")
        }
        let state = try await api.testConnection()
        XCTAssertNil(state.id)
        try await api.heartbeat()
        XCTAssertEqual(paths, ["GET /health", "GET /station", "POST /station/camera/heartbeat"])
        for command: Int? in [nil, 8] {
            expected = command
            let version = try await api.upload(jpeg, id: "station-fixture", slot: "front", command: command)
            try await api.confirm(id: "station-fixture", slot: "front", version: version, command: command)
        }
        XCTAssertEqual(paths.count, 7)
        IntakeStub.handle = { _,_ in (401, "{}") }
        do {
            _ = try await api.testConnection()
            XCTFail("Bad token accepted")
        } catch { XCTAssertEqual(error as? StationError, .token) }
    }
}
