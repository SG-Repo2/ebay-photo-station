"""Station API tests with disposable sessions, loopback HTTP and synthetic JPEGs."""
from concurrent.futures import ThreadPoolExecutor
import http.client
import json
import os
from pathlib import Path
import tempfile
import threading
import unittest
import zipfile
from unittest.mock import patch

from server import intake
from test_intake import BACK, FRONT, QuietHandler, TestServer


class DesktopTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.store = Path(tmp.name)
        settings = patch.multiple(intake, INTAKE=self.store, TOKEN="",
                                  TRACKER=self.store / "fixture.xlsx", SKU_PREFIX="AHA-")
        settings.start()
        self.addCleanup(settings.stop)
        self.start_server()
        self.addCleanup(self.stop_server)
        self.item = dict(item_type="baseball_card", sku="AHA-0001",
                         note="fixture", client_request_id="create-1")

    def start_server(self):
        self.server = TestServer(("127.0.0.1", 0), QuietHandler)
        self.thread = threading.Thread(target=self.server.serve_forever, args=(0.01,))
        self.thread.start()

    def stop_server(self):
        self.server.shutdown()
        self.thread.join(5)
        self.server.server_close()

    def call(self, method, route, data=None, status=200, **headers):
        if isinstance(data, dict):
            data = json.dumps(data).encode()
            headers["Content-Type"] = "application/json"
        conn = http.client.HTTPConnection(*self.server.server_address, timeout=4)
        try:
            conn.request(method, route, data, headers)
            response = conn.getresponse()
            raw = response.read()
            self.assertEqual(response.status, status, raw[:180])
            self.assertEqual(response.getheader("Cache-Control"), "no-store")
            if response.getheader("Content-Type") == "application/json":
                result = json.loads(raw)
                if status >= 400:
                    self.assertTrue(result["error"])
                return result
            mime = "text/html" if route == "/control" else "image/jpeg"
            self.assertEqual(response.headers.get_content_type(), mime)
            return raw
        finally:
            conn.close()

    def create(self, status=201, **fields):
        result = self.call("POST", "/station/sessions", {**self.item, **fields}, status)
        if status == 201:
            self.sid = result["id"]
            self.base = "/station/sessions/" + self.sid
            self.photos = f"/sessions/{self.sid}/photos/"
            self.folder = self.store / self.sid
        return result

    def state(self):
        return self.call("GET", "/station")

    def action(self, name, status=200, **data):
        return self.call("POST", self.base + "/" + name, data, status)

    def shoot(self, slot, image=FRONT):
        result = self.call("PUT", self.photos + slot, image)
        return self.action("photo-complete", slot=slot, upload_seq=result["upload_seq"])

    def test_open_pictures_restart_order_and_retake(self):
        state = self.create(pictures=True)
        self.assertEqual(state["slots"], ["picture_1"])
        self.create(409)
        self.action("finish", 400)
        self.action("skip-slot", 409, slot="picture_1")
        self.action("add-slot", expected_count=1)
        self.action("add-slot", 409, expected_count=1)
        self.assertEqual(self.shoot("picture_2")["current_slot"], "picture_1")
        self.action("capture", slot="picture_1")
        self.assertEqual(self.shoot("picture_1")["current_slot"], "picture_3")
        self.stop_server()
        self.start_server()
        for i in range(3, 8):
            self.assertEqual(self.shoot(f"picture_{i}")["current_slot"], f"picture_{i+1}")
        self.action("label", 409, slot="picture_2", label="Signature", version=99)
        self.action("label", slot="picture_2", label="Signature", version=1)
        self.action("select-slot", slot="picture_2")
        self.assertEqual(self.shoot("picture_2", BACK)["current_slot"], "picture_8")
        self.action("finish")
        photos = json.loads((self.folder / "manifest.json").read_text())["photos"]
        self.assertEqual(list(photos), [f"picture_{i}" for i in range(1, 8)])
        self.assertEqual(photos["picture_2"]["label"], "Signature")
        self.assertEqual(photos["picture_1"]["label"], "Picture 1")
        self.assertEqual(photos["picture_2"]["version"], 8)

    def test_custom_picture_profile_and_single_finish(self):
        patch = dict(guide_rect=[.1,.1,.9,.7], zoom_factor=2, inset=.02, focus_point=[.5,.4],
                     lock_focus_exposure=False, exclusion_edge="bottom", exclusion_width=.2)
        self.create(400, pictures=True, custom={**patch, "inset": 2})
        state = self.create(pictures=True, custom=patch, framing_profile="card")
        self.assertEqual(state["custom"], patch)
        self.assertEqual(self.create(200, pictures=True, custom=patch, framing_profile="card"), state)
        self.shoot("picture_1")
        self.assertEqual(self.action("finish")["uploaded_slots"], ["picture_1"])

    def test_listing_source_revision_and_recovery(self):
        self.create(pictures=True)
        self.shoot("picture_1")
        path = self.base + "/listing/picture_1"
        recipe = {"rect": [.1, .2, .9, .8], "rotation": 90}
        headers = {"If-Match": '"1-0"', "X-Crop": json.dumps(recipe)}
        self.call("PUT", path, BACK, 400, **{**headers, "X-Crop": "{}"})
        with patch.object(intake, "write_manifest", side_effect=OSError):
            self.call("PUT", path, BACK, 500, **headers)
        self.assertEqual(self.call("GET", path), FRONT)
        self.call("PUT", path, BACK, **headers)
        self.call("PUT", path, FRONT, 409, **headers)
        self.stop_server()
        self.start_server()
        self.assertEqual(self.state()["edits"]["picture_1"], {"version": 1, "crop": recipe})
        self.assertEqual(self.state()["upload_seq"], 1)
        self.assertEqual(self.call("GET", path), FRONT)
        self.assertEqual(self.call("GET", self.photos + "picture_1"), BACK)
        self.action("finish")
        self.call("PUT", path, FRONT, 409, **{**headers, "If-Match": '"1-1"'})
        photo = json.loads((self.folder / "manifest.json").read_text())["photos"]["picture_1"]
        self.assertEqual((self.folder / photo["source"]).read_bytes(), FRONT)
        self.assertEqual((self.folder / photo["file"]).read_bytes(), BACK)

    def test_crop_cannot_cross_capture_or_retake(self):
        self.create(pictures=True)
        self.shoot("picture_1")
        self.action("select-slot", slot="picture_1")
        self.action("capture")
        path = self.base + "/listing/picture_1"
        headers = {"If-Match": '"1-0"', "X-Crop": '{"rect":[0,0,1,1],"rotation":0}'}
        self.call("PUT", path, BACK, 409, **headers)
        self.shoot("picture_1", BACK)
        self.call("PUT", path, FRONT, 409, **headers)
        self.assertEqual(self.call("GET", path), BACK)

    def test_framing_review_follows_current_retake(self):
        self.create()
        for version, flag in enumerate(("retake", "uncalibrated", "check"), 1):
            self.action("select-slot", slot="front")
            self.call("PUT", self.photos + "front", FRONT, **{"X-Framing-Review": flag})
            self.action("photo-complete", slot="front", upload_seq=version)
            self.assertEqual(self.state()["framing_review"], {"front": flag})
        self.shoot("back")
        self.action("finish")
        m = json.loads((self.folder / "manifest.json").read_text())
        self.assertEqual(m["photos"]["front"]["framing_review"], "check")
        self.assertNotIn("framing_review", m["photos"]["back"])

    def test_two_photo_card_and_watcher_contract(self):
        state = self.create()
        self.assertEqual([x["name"] for x in state["slot_info"] if x["required"]],
                         ["front", "back"])
        self.action("select-slot", slot="back")
        self.shoot("back")
        self.action("finish", 409)
        self.shoot("front")
        self.assertEqual(self.action("finish")["uploaded_slots"], ["front", "back"])
        m = json.loads((self.folder / "manifest.json").read_text())
        self.assertEqual((m["id"], m["sku"], m["item_type"], m["status"]),
                         (self.sid, "AHA-0001", "baseball_card", "awaiting_muse"))
        self.assertEqual(list(m["photos"]), ["front", "back"])
        for k, photo in m["photos"].items():
            self.assertEqual(photo["file"], f"photos/{k}.jpg")
            self.assertEqual((self.folder / photo["file"]).read_bytes(), FRONT)

    def test_skip_resume_and_card_detail(self):
        self.create()
        self.action("skip-slot", 409, slot="front")
        self.shoot("front")
        self.shoot("back")
        self.action("capture")
        self.action("skip-slot", 409, slot="corners")
        self.action("add-slot", 409)
        self.action("cancel-capture", capture_seq=1)
        self.assertEqual(self.action("skip-slot", slot="corners")["current_slot"], "serial")
        self.assertIsNone(self.action("skip-slot", slot="serial")["current_slot"])
        self.assertEqual(self.action("add-slot")["current_slot"], "detail")
        self.stop_server()
        self.start_server()
        self.assertIsNone(self.shoot("detail")["current_slot"])
        self.action("skip-slot", 409, slot="detail")
        self.action("select-slot", slot="serial")
        self.shoot("serial")
        self.assertEqual(self.action("finish")["uploaded_slots"], ["front", "back", "serial", "detail"])

    def test_six_memorabilia_photos_and_extra_retake(self):
        slots = self.create(item_type="memorabilia")["slots"]
        for slot in slots:
            self.shoot(slot)
        self.action("add-slot", 400, label="../bad")
        for n in (2, 3):
            result = self.action("add-slot", label="detail", expected_count=len(slots))
            self.action("add-slot", 409, expected_count=len(slots))
            slots.append(f"detail_{n}")
            self.assertEqual(result["current_slot"], slots[-1])
            self.shoot(slots[-1])
        self.action("select-slot", slot="detail_2")
        self.shoot("detail_2", BACK)
        self.assertEqual(self.call("GET", self.photos + "detail_2"), BACK)
        self.assertEqual(self.action("add-slot", label="page")["current_slot"], "page_2")
        self.assertEqual(self.action("finish")["uploaded_slots"], slots)
        m = json.loads((self.folder / "manifest.json").read_text())
        self.assertEqual(list(m["photos"]), slots)
        self.assertEqual(m["photos"]["detail_2"]["version"], 7)

    def test_legacy_four_slot_manifest(self):
        self.create()
        path = self.folder / "manifest.json"
        m = json.loads(path.read_text())
        m["station"].pop("slot_info")
        m["station"].pop("skipped_slots")
        path.write_text(json.dumps(m))
        self.stop_server()
        self.start_server()
        self.assertEqual(self.state()["slots"], m["station"]["slots"])
        self.shoot("front")
        self.shoot("back")
        self.action("finish")

    def test_sku_suggestion_restart_override_and_release(self):
        route = "/station/next-sku"
        self.assertEqual(self.call("GET", route)["next_sku"], "AHA-0001")
        self.create(sku="AHA-0099")
        self.action("abandon", confirm=True)
        self.assertEqual(self.call("GET", route)["next_sku"], "AHA-0001")
        self.create(sku="AHA-0099", client_request_id="retry")
        self.shoot("front")
        self.shoot("back")
        self.action("finish")
        self.stop_server()
        self.start_server()
        info = self.call("POST", route, {"sku": "AHA-0099"})
        self.assertEqual((info["last_used"], info["next_sku"], info["duplicate"]),
                         ("AHA-0099", "AHA-0100", True))
        self.create(409, sku="AHA-0099", client_request_id="duplicate")
        intake.SKU_PREFIX = "ART-"
        self.assertEqual(self.call("GET", route)["next_sku"], "ART-0001")
        self.create(sku="ART-0001", client_request_id="custom")

    def test_read_only_tracker_and_nonstation_skus(self):
        route = "/station/next-sku"
        with zipfile.ZipFile(intake.TRACKER, "w") as book:
            book.writestr("xl/workbook.xml",
                          '<workbook xmlns:r="urn:rel"><sheets><sheet name="Inventory" '
                          'r:id="rId2"/></sheets></workbook>')
            book.writestr("xl/_rels/workbook.xml.rels",
                          '<Relationships><Relationship Id="rId2" '
                          'Target="/xl/worksheets/sheet2.xml"/></Relationships>')
            book.writestr("xl/sharedStrings.xml", "<sst><si><t>AHA-0048</t></si></sst>")
            book.writestr("xl/worksheets/sheet2.xml", """
                <worksheet xmlns="urn:test"><sheetData>
                <row><c r="B1" t="inlineStr"><is><t>sku</t></is></c></row>
                <row><c r="B2" t="s"><v>0</v></c></row>
                <row><c r="B3" t="inlineStr"><is><t>aha-0050</t></is></c></row>
                </sheetData></worksheet>""")
        before = intake.TRACKER.read_bytes()
        self.assertEqual(self.call("GET", route)["next_sku"], "AHA-0051")
        self.create(409, sku="AHA-0048")
        self.create(409, sku="AHA-0050")
        old = intake.create_session("mock", "memorabilia", "", sku="AHA-0100")
        self.assertEqual(self.call("GET", route)["next_sku"], "AHA-0101")
        self.create(409, sku=old["sku"])
        self.assertEqual(intake.TRACKER.read_bytes(), before)

    def test_unreadable_tracker_blocks_start(self):
        intake.TRACKER.write_bytes(b"invalid workbook")
        self.call("GET", "/station/next-sku", status=503)
        self.create(503)
        self.assertIsNone(self.state()["id"])

    def test_preview_requires_configured_token(self):
        for token, status in [("", 403), ("fixture", 401)]:
            intake.TOKEN = token
            for name in ("watch", "report", "adjust"):
                self.call("POST", "/station/camera/" + name, {}, status)
            self.call("GET", "/station/camera/frame", status=status)
            self.call("PUT", "/station/camera/frame", FRONT, status)

    def test_last_media_survives_card_and_restart(self):
        self.create(item_type="memorabilia", framing_profile="memorabilia_landscape")
        self.action("abandon", confirm=True)
        self.create(client_request_id="second", framing_profile="card")
        self.action("abandon", confirm=True)
        self.stop_server()
        self.start_server()
        self.assertEqual(self.state()["last_media_profile"], "memorabilia_landscape")

    def test_profile_switch_preserves_session_and_replay(self):
        self.create(400, framing_profile="unknown")
        initial = self.create(framing_profile="card")
        intake.TOKEN = "fixture"
        auth = {"X-Intake-Token": intake.TOKEN}
        root = "/station/camera/"
        watch = self.call("POST", root+"watch", {"enabled": True}, **auth)
        lease = watch["lease"]
        report = dict(lease=lease, actual_camera_state=dict(mode="baseball_card", framing_profile="card"))
        self.call("POST", root+"report", report, **auth)
        cmd = dict(lease=lease, calibration_revision=watch["calibration_revision"],
                   changes={"framing_profile": "memorabilia_landscape"})
        result = self.call("POST", root+"adjust", cmd, **auth)
        self.assertEqual(result["desired_camera_state"], cmd["changes"])
        expected = {**initial, **cmd["changes"]}
        self.assertEqual(self.call("GET", "/station", **auth), expected)
        self.call("POST", root+"report", {**report, "applied": result["calibration_revision"]}, **auth)
        self.call("POST", self.base+"/capture", {}, **auth)
        self.call("POST", root+"adjust", dict(lease=lease, calibration_revision=result["calibration_revision"],
                                             changes={"framing_profile": "card"}), 409, **auth)
        self.stop_server()
        self.start_server()
        intake.TOKEN = ""
        self.assertEqual(self.state()["framing_profile"], "memorabilia_landscape")
        self.assertEqual(self.create(200, framing_profile="card"), self.state())
        self.create(409, framing_profile="memorabilia_portrait")

    def test_preview_long_poll_latest_and_timestamp(self):
        intake.TOKEN = "fixture"
        auth = {"X-Intake-Token": intake.TOKEN}
        root = "/station/camera/"
        watch = self.call("POST", root+"watch", {"enabled": True}, **auth)
        headers = {**auth, "X-Preview-Lease": watch["lease"]}
        self.call("PUT", root+"frame", FRONT, 400, **headers, **{"X-Sampled-Ms": "bad"})
        self.call("PUT", root+"frame", FRONT, **headers)
        conn = http.client.HTTPConnection(*self.server.server_address, timeout=2)
        self.addCleanup(conn.close)
        conn.request("GET", root+"frame", headers={**headers, "X-After-Frame": "1"})
        self.call("PUT", root+"frame", BACK, **headers, **{"X-Sampled-Ms": "1798000000000"})
        response = conn.getresponse()
        self.assertEqual(response.getheader("X-Sampled-Ms"), "1798000000000")
        self.assertEqual(response.getheader("X-Frame-ID"), "2")
        self.assertEqual(response.read(), BACK)
        self.assertEqual(self.call("GET", root+"frame", status=204, **headers, **{"X-After-Frame": "2"}), b"")

    def test_preview_relay_and_capture(self):
        self.create()
        intake.TOKEN = "fixture"
        auth = {"X-Intake-Token": intake.TOKEN}
        root = "/station/camera/"

        def post(name, data, status=200):
            return self.call("POST", root + name, data, status, **auth)

        self.assertFalse(post("report", {})["enabled"])
        watch = post("watch", {"enabled": True})
        lease = watch["lease"]
        headers = {**auth, "X-Preview-Lease": lease}
        report = {"lease": lease, "actual_camera_state": {"mode": "baseball_card", "zoom_factor": 1}}
        post("report", report)
        for frame in (FRONT, BACK):
            self.call("PUT", root + "frame", frame, **headers)
        self.assertEqual(self.call("GET", root + "frame", **headers), BACK)
        self.assertFalse(list((self.folder / "photos").iterdir()))
        cmd = dict(lease=lease, calibration_revision=watch["calibration_revision"], changes={"zoom_factor": 3})
        post("adjust", {**cmd, "changes": {"inset": 9}}, 400)
        new = post("adjust", cmd)
        self.assertEqual(post("report", report)["desired_camera_state"], cmd["changes"])
        post("report", {**report, "applied": new["calibration_revision"]})
        post("adjust", cmd, 409)
        cmd["calibration_revision"] = new["calibration_revision"]
        self.call("POST", self.base + "/capture", {}, **auth)
        post("adjust", cmd, 409)
        self.call("PUT", root + "frame", BACK, **headers)
        self.call("PUT", self.photos + "front", FRONT, **auth)
        post("adjust", cmd, 409)
        self.call("POST", self.base + "/photo-complete", {"slot": "front"}, **auth)
        self.assertEqual(self.call("GET", self.photos + "front", **auth), FRONT)
        self.assertNotIn("preview", (self.folder / "manifest.json").read_text())
        self.server.station.camera.frame_until = 0
        self.call("GET", root + "frame", status=404, **headers)
        post("watch", {"enabled": False, "lease": lease})
        self.call("PUT", root + "frame", BACK, 409, **headers)
        post("watch", {"enabled": True})
        self.server.station.camera.deadline = 0
        self.assertFalse(post("report", report)["enabled"])
        post("watch", {"enabled": True})
        self.call("POST", self.base + "/abandon", {"confirm": True}, **auth)
        self.assertFalse(post("report", report)["enabled"])

    def test_shell_and_token(self):
        self.create()
        self.shoot("front")
        intake.TOKEN = "test-only"
        page = self.call("GET", "/control").decode()
        for value in (self.sid, self.item["note"], intake.TOKEN, 'localStorage.setItem("intakeToken"'):
            self.assertNotIn(value, page)
        for value in ("sessionStorage", "X-Intake-Token", "/station", "Art House Capture"):
            self.assertIn(value, page)
        for method, path in [("GET", "/station/next-sku"), ("POST", "/station/next-sku"),
                             ("GET", "/station"), ("GET", self.photos + "front"),
                             ("POST", "/station/sessions"), ("POST", self.base + "/capture"),
                             ("POST", "/station/camera/heartbeat")]:
            self.call(method, path, status=401)
            self.call(method, path, status=401, **{"X-Intake-Token": "wrong"})
        auth = {"X-Intake-Token": intake.TOKEN}
        self.assertEqual(self.call("GET", "/station", **auth)["id"], self.sid)
        self.assertEqual(self.call("GET", self.photos + "front", **auth), FRONT)

    def test_create_and_conflict(self):
        self.assertEqual(self.state()["status"], "idle")
        self.create(400, client_request_id="")
        self.create(400, sku=" ")
        self.create(400, item_type="unknown")
        first = self.create()
        self.assertEqual(first, self.create(200))
        self.assertEqual(first["slots"], ["front", "back", "corners", "serial"])
        self.create(409, note="changed")
        self.create(409, client_request_id="second", sku="AHA-0002")
        self.assertEqual(self.state(), first)
        self.assertEqual(len(list(self.store.iterdir())), 1)

    def test_concurrent_create(self):
        barrier = threading.Barrier(2, timeout=5)

        def start(i):
            barrier.wait()
            conn = http.client.HTTPConnection(*self.server.server_address, timeout=4)
            try:
                data = dict(self.item, client_request_id=str(i))
                conn.request("POST", "/station/sessions", json.dumps(data))
                return conn.getresponse().status
            finally:
                conn.close()

        with ThreadPoolExecutor(max_workers=2) as pool:
            self.assertCountEqual(pool.map(start, (1, 2)), [201, 409])
        self.assertEqual(len(list(self.store.iterdir())), 1)

    def test_selection_and_desktop_capture(self):
        m = self.create(item_type="memorabilia")
        self.assertEqual(m["slots"], ["front", "back", "detail", "damage"])
        self.action("select-slot", 400, slot="serial")
        self.action("select-slot", slot="detail")
        first = self.action("capture")
        self.assertEqual(first["pending_capture"], {"slot": "detail", "seq": 1})
        self.assertEqual(self.action("capture"), first)
        self.action("select-slot", 409, slot="back")
        self.action("photo-complete", 409, slot="detail")
        self.call("PUT", self.photos + "back", FRONT, 409)
        self.call("PUT", self.photos + "detail", FRONT, **{"X-Capture-Seq": "1"})
        self.action("photo-complete", 409, slot="detail", capture_seq=2)
        self.action("photo-complete", 409, slot="back")
        self.action("finish", 409, allow_missing=True)
        state = self.action("photo-complete", slot="detail", capture_seq=1)
        self.assertEqual(state["current_slot"], "front")
        self.assertIsNone(state["pending_capture"])
        self.assertEqual(self.action("capture")["capture_seq"], 2)

    def test_cancel_and_abandon(self):
        self.create()
        self.shoot("front")
        self.action("capture")
        self.action("cancel-capture", 409, capture_seq=100)
        self.action("cancel-capture", capture_seq=1)
        self.call("PUT", self.photos + "back", FRONT, 409, **{"X-Capture-Seq": "1"})
        self.action("abandon", 400)
        self.action("abandon", confirm=True)
        self.assertIsNone(self.state()["id"])
        self.assertEqual(self.call("GET", self.photos + "front"), FRONT)
        self.action("finish", 409, allow_missing=True)
        self.create(client_request_id="replacement")

    def test_shutter_and_retake(self):
        self.create()
        self.assertEqual(self.shoot("front")["current_slot"], "back")
        self.action("select-slot", slot="front")
        self.action("capture")
        self.action("photo-complete", 409, slot="front")  # old photo cannot acknowledge a retake
        self.call("PUT", self.photos + "front", BACK)
        self.assertEqual(self.call("PUT", self.photos + "front", BACK)["upload_seq"], 2)
        self.call("PUT", self.photos + "front", FRONT, 409)
        self.action("photo-complete", 409, slot="front", upload_seq=1)
        result = self.action("photo-complete", slot="front", upload_seq=2)
        self.assertEqual(result["versions"], {"front": 2})
        self.assertEqual(result["current_slot"], "back")
        self.assertEqual(self.call("GET", self.photos + "front"), BACK)

    def test_failed_retake_and_finish_keep_state(self):
        self.create()
        self.shoot("front")
        before = self.action("select-slot", slot="front")
        replace = os.replace

        def fail(src, dst):
            if Path(dst).name == "manifest.json":
                raise OSError("disk full")
            return replace(src, dst)

        with patch.object(os, "replace", side_effect=fail):
            self.call("PUT", self.photos + "front", BACK, 500)
            self.action("finish", 500, allow_missing=True)
        self.assertEqual(self.state(), before)
        self.assertEqual(self.call("GET", self.photos + "front"), FRONT)

    def test_explicit_partial_finish_and_replay(self):
        self.create()
        self.action("finish", 400, allow_missing=True)
        self.shoot("front")
        self.action("finish", 409)
        self.action("finish", 409, allow_missing="true")
        self.call("POST", f"/sessions/{self.sid}/complete", {}, 409)
        result = self.action("finish", allow_missing=True)
        self.assertEqual(result["status"], "awaiting_muse")
        self.assertIsNone(self.state()["id"])
        self.assertEqual(self.create(200), result)
        self.create(409, client_request_id="duplicate-sku")
        old = self.base
        self.create(client_request_id="item2", sku="AHA-0002")
        self.assertEqual(self.call("POST", old + "/finish", {}), result)
        self.assertEqual(self.state()["id"], self.sid)

    def test_complete_all_slots(self):
        slots = self.create()["slots"]
        for slot in slots:
            self.assertEqual(self.state()["current_slot"], slot)
            self.shoot(slot)
        self.assertIsNone(self.state()["current_slot"])
        self.assertEqual(self.action("finish")["uploaded_slots"], slots)
        manifest = json.loads((self.folder / "manifest.json").read_text())
        self.assertEqual(manifest["status"], "awaiting_muse")
        self.call("PUT", self.photos + "front", BACK, 409)

    def test_restart_and_heartbeat(self):
        self.create()
        self.shoot("front")
        expected = self.action("capture")
        self.call("POST", "/station/camera/heartbeat", {})
        self.assertTrue(self.state()["camera_connected"])
        self.stop_server()
        self.start_server()
        self.assertEqual(self.state(), expected)
        self.assertEqual(self.create(200), expected)
        self.assertEqual(self.shoot("back")["current_slot"], "corners")

    def test_restart_between_upload_and_confirmation(self):
        self.create()
        self.action("capture")
        self.call("PUT", self.photos + "front", FRONT)
        self.stop_server()
        self.start_server()
        self.assertEqual(self.state()["unconfirmed"], "front")
        self.action("photo-complete", slot="front", capture_seq=1, upload_seq=1)
        self.action("finish", allow_missing=True)
        self.stop_server()
        self.start_server()
        self.assertEqual(self.state()["status"], "idle")
        self.assertEqual(self.create(200)["status"], "awaiting_muse")
        self.create(409, client_request_id="duplicate-sku")

    def test_corrupt_station_state_cannot_create_a_second_session(self):
        self.create()
        manifest = self.folder / "manifest.json"
        m = json.loads(manifest.read_text())
        del m["station"]["capture_seq"]
        manifest.write_text(json.dumps(m))
        self.stop_server()
        self.start_server()
        self.call("GET", "/station", status=500)
        self.create(500, client_request_id="second", sku="AHA-0002")
        self.assertEqual(list(self.store.iterdir()), [self.folder])

    def test_camera_freshness_expires(self):
        with patch.object(intake, "time") as timer:
            timer.monotonic.return_value = 100
            self.call("POST", "/station/camera/heartbeat", {})
            self.assertTrue(self.state()["camera_connected"])
            timer.monotonic.return_value = 106
            self.assertFalse(self.state()["camera_connected"])

    def test_photo_paths(self):
        self.create()
        self.call("GET", self.photos + "front", status=404)
        self.shoot("front")
        for route, status in [("/sessions/../photos/front", 404), (self.photos + "..", 400),
                              (self.photos + "%2Fetc", 400), (self.photos + "back/file", 404),
                              (self.photos + "front?token=x", 400)]:
            self.call("GET", route, status=status)
        (self.folder / "photos/back.jpg").write_bytes(BACK)
        self.call("GET", self.photos + "back", status=404)
        photo = self.folder / "photos/front.jpg"
        photo.rename(self.folder / "other")
        photo.symlink_to(self.folder / "other")
        self.call("GET", self.photos + "front", status=500)
