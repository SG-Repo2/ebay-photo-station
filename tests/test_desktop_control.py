"""Station API tests with disposable sessions, loopback HTTP and synthetic JPEGs."""
from concurrent.futures import ThreadPoolExecutor
import http.client
import json
import os
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch

from server import intake
from test_intake import BACK, FRONT, QuietHandler, TestServer


class DesktopTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.store = Path(tmp.name)
        settings = patch.multiple(intake, INTAKE=self.store, TOKEN="")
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

    def test_shell_and_token(self):
        self.create()
        self.shoot("front")
        intake.TOKEN = "test-only"
        page = self.call("GET", "/control").decode()
        for value in (self.sid, self.item["note"], intake.TOKEN, "localStorage"):
            self.assertNotIn(value, page)
        for value in ("sessionStorage", "X-Intake-Token", "/station", "Art House Capture"):
            self.assertIn(value, page)
        for method, path in [("GET", "/station"), ("GET", self.photos + "front"),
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
