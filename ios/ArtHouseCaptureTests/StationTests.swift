import UIKit
import XCTest
@testable import ArtHouseCapture

@MainActor
private final class FakeCamera: StationCamera {
    var ready = true
    var adjusting = false
    var count = 0
    var onShot: (() -> Void)?
    var fail = false
    var profile: Framing?
    var angle: CGFloat = 90
    func prepare(_ state: StationState) {}
    func framing(for state: StationState) -> Framing? { profile }
    var original = Data([0xff, 0xd8, 0xff, 0xda, 1, 2, 3, 0xff, 0xd9])

    func jpeg(angle: CGFloat) async throws -> Data {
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

    var edits = 0
    func change(_ action: StationAPI.SlotAction, id: String) async throws -> StationState {
        edits += 1
        if case let .select(name) = action { selected = name }
        return try await station()
    }

    func heartbeat() async throws {}

    func upload(_ jpeg: Data, id: String, slot: String, command: Int?, review: String?) async throws -> Int {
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
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Framing-Review"), "check")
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
            let version = try await api.upload(jpeg, id: "station-fixture", slot: "front", command: command, review: "check")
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

extension StationTests {
    func testPicturesAndRaisedLandscape() throws {
        let body = #"""
        {"status":"capturing","id":"station-fixture","sku":"AHA-0001","item_type":"memorabilia",
         "camera_connected":true,"pictures":true,"slots":["picture_1"],"current_slot":"picture_1",
         "slot_info":[{"name":"picture_1","order":0,"label":"Picture 1","required":false,"extra":false}],
         "custom":{"zoom_factor":2,"guide_rect":[0.1,0.2,0.9,0.6],"inset":0.02,"exclusion_edge":"bottom",
         "exclusion_width":0.3,"focus_point":[0.4,0.5],"lock_focus_exposure":false},
         "uploaded_slots":[],"versions":{},"capture_seq":0,"upload_seq":0}
        """#
        let state = try StationState.decode(Data(body.utf8))
        XCTAssertEqual(state.selected?.label, "Picture 1")
        XCTAssertEqual(state.custom?.patch.zoom_factor, 2)
        XCTAssertThrowsError(try StationState.decode(Data(body.replacingOccurrences(of: "picture_1", with: "picture_2").utf8)))
        let preset = Framing.preset(.landscape)
        XCTAssertEqual(preset.edge, .bottom)
        XCTAssertLessThan(preset.bottom, 0.72)
        XCTAssertLessThan(preset.crop.maxY, preset.excluded.minY)
    }

    func testFlexibleStationStateAndSkippedSelection() throws {
        let names = ["front", "back", "corners", "serial", "detail", "detail_2", "page_2"]
        let info: [[String: Any]] = names.enumerated().map { i, name in
            ["name": name, "order": i, "label": name.capitalized, "required": i < 2, "extra": i >= 4]
        }
        var body: [String: Any] = ["status": "capturing", "id": "station-fixture", "sku": "AHA-0001",
            "item_type": "baseball_card", "camera_connected": true, "slots": names, "slot_info": info,
            "uploaded_slots": ["front", "back", "detail_2"], "versions": ["front": 1, "back": 2, "detail_2": 3],
            "skipped_slots": ["serial", "corners", "detail", "page_2"], "capture_seq": 0, "upload_seq": 3]
        func decode() throws -> StationState {
            try StationState.decode(JSONSerialization.data(withJSONObject: body))
        }
        XCTAssertNil(try decode().currentSlot)
        XCTAssertNil(try decode().framingProfile)
        body["framing_profile"] = "memorabilia_landscape"
        XCTAssertEqual(try decode().framingProfile, .landscape)
        XCTAssertEqual(try decode().itemType, "baseball_card")
        body["current_slot"] = "serial"
        XCTAssertThrowsError(try decode())
        body["current_slot"] = "detail_2"
        XCTAssertEqual(try decode().selected?.extra, true)
        body["skipped_slots"] = ["front"]
        XCTAssertThrowsError(try decode())
        body["skipped_slots"] = []
        var unsafe = info
        unsafe[6]["name"] = "../file"
        body["slot_info"] = unsafe
        body["slots"] = Array(names.dropLast()) + ["../file"]
        XCTAssertThrowsError(try decode())
    }

    func testProfileMigrationAndIndependentReset() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let old = Framing(left: 0.15, margin: 0.04, edge: .top, exclusion: 0.06, zoom: 2.8,
                          focus: CGPoint(x: 0.3, y: 0.6), calibratedAngle: 90)
        let bytes = try JSONEncoder().encode(old)
        defaults.set(bytes, forKey: "framing.v1.memorabilia")
        defaults.set(bytes, forKey: "framing.v1.baseball_card")
        XCTAssertEqual(Framing.load(.card, from: defaults), old)
        XCTAssertEqual(Framing.load(.portrait, from: defaults), old)
        XCTAssertEqual(Framing.load(.landscape, from: defaults), .preset(.landscape))
        old.save(.landscape, to: defaults)
        Framing.preset(.portrait).save(.portrait, to: defaults)
        XCTAssertEqual(Framing.load(.portrait, from: defaults), .preset(.portrait))
        XCTAssertEqual(Framing.load(.landscape, from: defaults), old)
        XCTAssertEqual(Framing.load(.card, from: defaults), old)
        XCTAssertEqual(defaults.data(forKey: "framing.v1.memorabilia"), bytes)
        defaults.set(FramingProfile.landscape.rawValue, forKey: "lastMediaProfile")
        XCTAssertEqual(FramingProfile.preferred(for: "memorabilia", defaults: defaults), .landscape)
        XCTAssertEqual(FramingProfile.preferred(for: "baseball_card", defaults: defaults), .card)
    }

    @MainActor func testThreeListingShapesExcludeSyntheticRigBorder() throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 800), format: format).image { c in
            UIColor.red.setFill()
            c.fill(CGRect(x: 0, y: 0, width: 600, height: 800))
            UIColor.white.setFill()
            c.fill(CGRect(x: 60, y: 80, width: 480, height: 640))
            UIColor.black.setFill()
            c.fill(CGRect(x: 200, y: 300, width: 200, height: 200))
        }
        let original = try XCTUnwrap(image.jpegData(compressionQuality: 1))
        for kind in FramingProfile.allCases {
            let p = Framing.preset(kind)
            XCTAssertFalse(p.overlap)
            let crop = try XCTUnwrap(UIImage(data: p.listing(original)))
            XCTAssertEqual(crop.imageOrientation, .up)
            XCTAssertEqual(crop.size, p.pixels(width: 600, height: 800).size)
            XCTAssertEqual(crop.size.width > crop.size.height, kind == .landscape)
            let context = try XCTUnwrap(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8,
                bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(try XCTUnwrap(crop.cgImage), in: CGRect(x: 0, y: 0, width: 32, height: 32))
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            for i in 0..<1024 where i < 32 || i >= 992 || i % 32 == 0 || i % 32 == 31 {
                XCTAssertGreaterThan(pixels[i*4+1], 230)
            }
            XCTAssertLessThan(pixels[(16*32+16)*4+1], 20)
        }
    }

    func testGuideBoundsMarginExclusionZoomAndModePersistence() throws {
        var p = Framing(left: -1, right: 1.5, top: -1, bottom: 2, margin: 0.05, zoom: 6).normalized
        XCTAssertEqual(p.pixels(width: 1000, height: 800), CGRect(x: 50, y: 40, width: 900, height: 720))
        XCTAssertTrue(p.overlap)
        XCTAssertEqual(p.zoom(in: 1...3), 3)
        p.zoom = 0
        XCTAssertEqual(p.zoom(in: 1...3), 1)
        p.zoom = 2
        p.exclusion = 0.02
        XCTAssertFalse(p.overlap)
        p.focus = CGPoint(x: 0.35, y: 0.6)
        p.calibratedAngle = 90
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        p.save(.card, to: defaults)
        XCTAssertEqual(Framing.load(.card, from: defaults), p)
        XCTAssertEqual(Framing.load(.portrait, from: defaults), Framing.preset(.portrait))
        var shot = Shot(id: "station-test", slot: "front", previousUpload: 0, framing: p, angle: 90)
        XCTAssertEqual(shot.review, "check")
        shot.angle = 0
        XCTAssertEqual(shot.review, "uncalibrated")
        shot.framing?.exclusion = 0.25
        XCTAssertEqual(shot.review, "retake")
    }

    @MainActor private func syntheticImage() throws -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 400, height: 200), format: format).image { c in
            UIColor.red.setFill()
            c.fill(CGRect(x: 0, y: 0, width: 200, height: 200))
            UIColor.blue.setFill()
            c.fill(CGRect(x: 200, y: 0, width: 200, height: 200))
        }
    }

    @MainActor func testRotatedCropUsesUprightTopAndRejectsBadInput() throws {
        let source = try XCTUnwrap(syntheticImage().cgImage)
        let original = try XCTUnwrap(UIImage(cgImage: source, scale: 1, orientation: .right).jpegData(compressionQuality: 1))
        let p = Framing(left: 0, right: 1, top: 0, bottom: 0.25, margin: 0)
        let crop = try XCTUnwrap(UIImage(data: p.listing(original)))
        XCTAssertEqual(crop.size, CGSize(width: 200, height: 100))
        let pixel = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
            bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        pixel.draw(try XCTUnwrap(crop.cgImage), in: CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertGreaterThan(try XCTUnwrap(pixel.data).load(as: UInt8.self), 220)
        XCTAssertThrowsError(try p.listing(Data()))
    }

    @MainActor func testCropRetryUsesSavedListingAndKeepsOriginal() async throws {
        let f = Fixture()
        f.camera.original = try XCTUnwrap(syntheticImage().jpegData(compressionQuality: 1))
        f.camera.profile = Framing(left: 0.25, right: 0.75, top: 0, bottom: 1, margin: 0)
        f.mac.pending = 1
        f.mac.failPut = true
        await f.engine.cycle(f.mac)
        let journal = try await f.originals.read(f.mac.id)
        let shot = try XCTUnwrap(journal.pending)
        let uploaded = try XCTUnwrap(f.mac.uploads.first?.data)
        XCTAssertEqual(UIImage(data: uploaded)?.size, CGSize(width: 200, height: 200))
        f.camera.profile = .preset(.portrait)
        f.mac.failPut = false
        await f.launch().cycle(f.mac)
        XCTAssertEqual(f.mac.uploads.map(\.data), [uploaded, uploaded])
        let original = try await f.originals.bytes(shot)
        XCTAssertEqual(original, f.camera.original)
        XCTAssertEqual(f.camera.count, 1)
    }
}

extension StationTests {
    @MainActor func testCalibrationPausesDesktopAndShutterUntilReady() async {
        let f = Fixture()
        f.engine.calibrating = true
        f.mac.pending = 12
        await f.press()
        XCTAssertFalse(f.engine.canPress)
        XCTAssertEqual(f.camera.count, 0)
        f.engine.calibrating = false
        f.camera.adjusting = true
        await f.engine.cycle(f.mac)
        XCTAssertEqual(f.camera.count, 0)
        f.camera.adjusting = false
        await f.engine.cycle(f.mac)
        XCTAssertEqual(f.camera.count, 1)
        XCTAssertEqual(f.mac.confirmations.first?.command, 12)
    }

    @MainActor func testPhoneEditsCheckFreshSelection() async {
        let f = Fixture()
        await f.engine.cycle(f.mac)
        f.engine.change(.select("back"))
        await f.engine.cycle(f.mac)
        XCTAssertEqual(f.engine.state?.currentSlot, "back")
        f.engine.change(.select("front"))
        f.mac.selected = "corners"
        await f.engine.cycle(f.mac)
        XCTAssertEqual(f.mac.edits, 1)
        XCTAssertEqual(f.engine.state?.currentSlot, "corners")
    }

    func testPhoneSlotActions() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [IntakeStub.self]
        let api = StationAPI(settings: try IntakeSettings("http://mac.local:8787", token: UUID().uuidString),
                             session: URLSession(configuration: config))
        defer { IntakeStub.handle = nil; api.session.invalidateAndCancel() }
        let actions: [(StationAPI.SlotAction, String, [String: Any])] = [
            (.add("page", 5), "add-slot", ["label": "page", "expected_count": 5]),
            (.skip("corners"), "skip-slot", ["slot": "corners"]),
            (.select("detail_2"), "select-slot", ["slot": "detail_2"])
        ]
        for (action, route, fields) in actions {
            IntakeStub.handle = { request, bytes in
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.url?.path, "/station/sessions/station-fixture/" + route)
                let body = try? JSONSerialization.jsonObject(with: bytes) as? NSDictionary
                XCTAssertEqual(body, fields as NSDictionary)
                return (200, #"{"status":"idle","id":null,"camera_connected":true}"#)
            }
            _ = try await api.change(action, id: "station-fixture")
        }
    }
}

extension StationTests {
    func testRemoteCalibrationAndFocusMapping() throws {
        let raw = #"{"zoom_factor":3,"guide_rect":[0.2,0.25,0.7,0.8],"inset":0.03,"exclusion_edge":"left","exclusion_width":0.23,"focus_point":[0.2,0.7]}"#
        let patch = try JSONDecoder().decode(CameraPatch.self, from: Data(raw.utf8))
        var card = Framing.preset(.card)
        card.calibratedAngle = 90
        let result = try patch.updated(card, kind: .card, angle: 90, range: 1...2)
        XCTAssertEqual(result.zoom, 2)
        XCTAssertEqual(result.focus.x, 0.7, accuracy: 0.001)
        XCTAssertEqual(result.focus.y, 0.8, accuracy: 0.001)
        XCTAssertTrue(result.overlap)
        XCTAssertNil(result.calibratedAngle)
        XCTAssertEqual(result.margin, 0.03)
        XCTAssertEqual(CameraPatch.sensorPoint(CGPoint(x: 0, y: 1), angle: 270), .zero)
        XCTAssertThrowsError(try CameraPatch(guide_rect: [1]).updated(card, kind: .card,
                                                                   angle: 0, range: 1...2))
        let reset = try CameraPatch(action: "reset").updated(result, kind: .portrait, angle: 0, range: 1...3)
        XCTAssertEqual(reset, .preset(.portrait))
    }

    func testPreviewJPEGSizeAndOrientation() throws {
        let context = CIContext(options: [.useSoftwareRenderer: true])
        let image = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 160, width: 1280, height: 960))
        for angle: CGFloat in [0, 90, 180, 270] {
            let data = try XCTUnwrap(PreviewJPEG.encode(image, angle: angle, context: context))
            let jpeg = try XCTUnwrap(UIImage(data: data))
            XCTAssertLessThan(data.count, 384 * 1024)
            XCTAssertEqual(jpeg.size.width, 640, accuracy: 1)
            XCTAssertEqual(jpeg.size.height, angle == 0 || angle == 180 ? 480 : 853, accuracy: 1)
        }
    }

    func testCameraWireLeaseAndFrameIsolation() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [IntakeStub.self]
        let api = StationAPI(settings: try IntakeSettings("http://127.0.0.1:12345", token: "fixture"),
                             session: URLSession(configuration: config))
        defer { IntakeStub.handle = nil; api.session.invalidateAndCancel() }
        let jpeg = Data([255,216,255,218,255,217])
        IntakeStub.handle = { request, body in
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Intake-Token"), "fixture")
            switch request.url?.path {
            case "/station/camera/report":
                XCTAssertEqual(request.httpMethod, "POST")
                return (200, #"{"enabled":true,"lease":"ticket","calibration_revision":"r","desired_camera_state":{"zoom_factor":3}}"#)
            case "/station/camera/frame":
                XCTAssertEqual(request.httpMethod, "PUT")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Preview-Lease"), "ticket")
                XCTAssertNil(request.value(forHTTPHeaderField: "X-Capture-Seq"))
                XCTAssertEqual(body, jpeg)
                return (200, "{}")
            default: XCTFail("Unexpected photo endpoint"); return (404, "{}")
            }
        }
        let reply = try await api.report(nil, lease: nil, applied: nil)
        XCTAssertEqual(reply.desired_camera_state?.zoom_factor, 3)
        try await api.streamFrame(jpeg, lease: XCTUnwrap(reply.lease))
    }

    @MainActor func testRemoteBusyDuringPendingAndRecovery() async {
        let f = Fixture()
        await f.engine.cycle(f.mac)
        XCTAssertFalse(f.engine.cameraBusy)
        f.mac.pending = 1
        f.mac.failConfirmation = true
        await f.engine.cycle(f.mac)
        XCTAssertTrue(f.engine.cameraBusy)
        f.mac.failConfirmation = false
        await f.engine.cycle(f.mac)
        XCTAssertFalse(f.engine.cameraBusy)
        XCTAssertEqual(f.camera.count, 1)
    }
}
