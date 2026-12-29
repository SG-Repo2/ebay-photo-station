"""Loopback integration tests. All server state and client files are disposable."""
import base64
import http.client
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from unittest.mock import patch

from server import intake


# Synthetic 2x2 gray JPEG. A JPEG comment distinguishes the second upload.
FRONT = base64.b64decode(
    "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8U"
    "HRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAACAAIBAREA"
    "/8QAFAABAAAAAAAAAAAAAAAAAAAAAP/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AP//Z"
)
BACK = FRONT[:2] + b"\xff\xfe\x00\x06back" + FRONT[2:]


class QuietHandler(intake.Handler):
    def log_message(self, fmt, *args):
        pass


class TestServer(intake.ThreadingHTTPServer):
    # Join request threads at close before restoring the module globals.
    daemon_threads = False
    __test__ = False


class IntakeTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.store = self.root / "intake"
        self.store.mkdir()
        settings = patch.multiple(intake, INTAKE=self.store, TOKEN="")
        settings.start()
        self.addCleanup(settings.stop)
        server = TestServer(("127.0.0.1", 0), QuietHandler)
        self.addCleanup(server.server_close)
        self.addr = server.server_address
        thread = threading.Thread(target=server.serve_forever, args=(0.01,))
        thread.start()
        self.addCleanup(thread.join, 5)
        self.addCleanup(server.shutdown)

    def request(self, method, route, status, body=None, **headers):
        conn = http.client.HTTPConnection(*self.addr, timeout=4)
        try:
            conn.request(method, route, body, headers)
            if "Content-Length" in headers:
                # Simulate EOF even if the declared body is longer than the input.
                conn.sock.shutdown(socket.SHUT_WR)
            response = conn.getresponse()
            data = json.loads(response.read())
            self.assertEqual(response.status, status, data)
            if status >= 400:
                self.assertTrue(data["error"])
                self.assertNotIn(str(self.root), str(data))
            return data
        finally:
            conn.close()

    def create(self):
        payload = b'{"source":"mock","item_type":"baseball_card","note":"test"}'
        sid = self.request("POST", "/sessions", 201, payload)["id"]
        self.base = "/sessions/" + sid
        self.folder = self.store / sid
        self.manifest = self.folder / "manifest.json"
        self.assertEqual(self.read()["status"], "capturing")
        return sid

    def read(self):
        return json.loads(self.manifest.read_text())

    def upload(self, slot="front", body=FRONT, status=200, **headers):
        return self.request("PUT", self.base + "/photos/" + slot, status, body, **headers)

    def complete(self, status=200):
        return self.request("POST", self.base + "/complete", status, b"{}")

    def test_health_and_token(self):
        self.assertTrue(self.request("GET", "/health", 200)["ok"])
        intake.TOKEN = "synthetic-test-only"
        for method, route in (("GET", "/health"), ("POST", "/sessions"),
                              ("PUT", "/sessions/missing-id/photos/front")):
            self.request(method, route, 401)
            self.request(method, route, 401, **{"X-Intake-Token": "wrong"})
        self.request("GET", "/health", 200, **{"X-Intake-Token": intake.TOKEN})

    def test_lifecycle_and_retake(self):
        sid = self.create()
        self.complete(400)
        self.assertEqual(self.upload(), {"slot": "front", "bytes": len(FRONT)})
        self.upload("front", BACK)
        self.upload("back", FRONT)
        self.assertEqual((self.folder / "photos/front.jpg").read_bytes(), BACK)
        result = self.complete()
        self.assertEqual(result["id"], sid)
        self.assertEqual(result["status"], "awaiting_muse")
        self.assertCountEqual(result["photos"], ["front", "back"])
        m = self.read()
        self.assertEqual(m["photos"]["front"]["bytes"], len(BACK))
        self.assertEqual((m["item_type"], m["note"]), ("baseball_card", "test"))
        self.assertTrue(m["completed_at"])
        [row] = self.request("GET", "/sessions", 200)["sessions"]
        self.assertEqual((row["id"], row["status"]), (sid, "awaiting_muse"))

    def test_invalid_paths(self):
        self.base = "/sessions/missing-id"
        self.upload(status=404)
        self.complete(404)
        self.create()
        for slot in ("..", "bad.slot", "x" * 33):
            self.upload(slot, status=400)
        self.assertEqual(self.read()["photos"], {})

    def test_invalid_jpeg(self):
        self.create()
        for body in (b"", b"plain", FRONT[:-2], b"\xff\xd8\xff\xd9"):
            with self.subTest(length=len(body)):
                self.upload(body=body, status=400)
        self.assertEqual(self.read()["photos"], {})

    def test_bad_lengths(self):
        self.create()
        for length in ("-1", "abc", "26214401", str(len(FRONT) + 10)):
            with self.subTest(length=length):
                self.upload(status=400, **{"Content-Length": length})
        for length in ("-1", "bad", "99999999", "3"):
            with self.subTest(json_length=length):
                self.request("POST", "/sessions", 400, b"{}", **{"Content-Length": length})
        self.assertEqual(self.read()["photos"], {})

    def test_bad_json(self):
        for body in (b"{", b"[]", b"null", b'{"source":1}', b'{"value":NaN}', b"\xff"):
            with self.subTest(body=body):
                self.request("POST", "/sessions", 400, body)
        self.assertFalse(list(self.store.iterdir()))

    def test_broken_manifests_do_not_hide_healthy_sessions(self):
        good = self.create()
        self.create()
        self.manifest.unlink()
        for content in (None, "{", "{}", "[]"):
            with self.subTest(content=content):
                if content is not None:
                    self.manifest.write_text(content)
                rows = self.request("GET", "/sessions", 200)["sessions"]
                self.assertEqual([r["id"] for r in rows], [good])
                self.complete(500)
                self.upload(status=500)
                self.assertFalse(list((self.folder / "photos").iterdir()))

    def test_concurrent_slots(self):
        self.create()
        slots = ("front", "back", "corners", "serial", "detail", "damage", "extra1")
        barrier = threading.Barrier(len(slots), timeout=5)

        def put(slot):
            barrier.wait()
            return self.upload(slot)["slot"]

        with ThreadPoolExecutor(max_workers=len(slots)) as pool:
            self.assertCountEqual(pool.map(put, slots, timeout=10), slots)
        self.assertCountEqual(self.complete()["photos"], slots)
        self.assertCountEqual(self.read()["photos"], slots)

    def test_completion_is_idempotent(self):
        self.create()
        self.upload()
        result = self.complete()
        snapshot = self.manifest.read_bytes()
        self.assertEqual(self.complete(), result)
        self.assertEqual(self.manifest.read_bytes(), snapshot)

    def test_missing_file_prevents_completion(self):
        self.create()
        self.upload()
        photo = self.folder / "photos/front.jpg"
        photo.write_bytes(FRONT[:-1])
        self.complete(500)
        photo.unlink()
        self.complete(500)
        self.assertEqual(self.read()["status"], "capturing")

    def test_interrupted_retake_blocks_completion(self):
        self.create()
        self.upload()
        photos = self.folder / "photos"
        (photos / ".front.previous").write_bytes(FRONT)
        self.complete(409)
        self.assertEqual(self.read()["status"], "capturing")

    def test_failed_creation_leaves_no_session(self):
        with patch.object(os, "replace", side_effect=OSError("disk full")):
            self.request("POST", "/sessions", 500, b"{}")
        self.assertFalse(list(self.store.iterdir()))

    def test_failed_photo_replace_preserves_retake(self):
        self.create()
        self.upload()
        snapshot = self.manifest.read_bytes()
        with patch.object(os, "replace", side_effect=OSError("disk full")):
            self.upload(body=BACK, status=500)
        self.assertEqual(self.manifest.read_bytes(), snapshot)
        [photo] = (self.folder / "photos").iterdir()
        self.assertEqual(photo.read_bytes(), FRONT)

    def test_downstream_status_is_preserved(self):
        self.create()
        self.upload()
        self.complete()
        m = self.read()
        m["status"] = "awaiting_approval"
        self.manifest.write_text(json.dumps(m))
        self.assertEqual(self.complete()["status"], "awaiting_approval")
        self.assertEqual(self.read(), m)
        self.upload(body=BACK, status=409)

    def test_completed_photo_is_immutable(self):
        self.create()
        self.upload()
        self.complete()
        snapshot = self.manifest.read_bytes()
        self.upload(body=BACK, status=409)
        self.upload("back", BACK, 409)
        self.assertEqual(self.manifest.read_bytes(), snapshot)
        self.assertEqual((self.folder / "photos/front.jpg").read_bytes(), FRONT)
        self.assertFalse((self.folder / "photos/back.jpg").exists())

    def test_failed_manifest_replace_rolls_back_photo(self):
        self.create()
        self.upload()
        snapshot = self.manifest.read_bytes()
        replace = os.replace

        def fail_manifest(src, dst):
            if Path(dst) == self.manifest:
                raise OSError("disk full at " + str(self.root))
            return replace(src, dst)

        with patch.object(os, "replace", side_effect=fail_manifest):
            self.upload(body=BACK, status=500)
            self.upload("back", BACK, 500)
            self.complete(500)
        self.assertEqual(self.manifest.read_bytes(), snapshot)
        self.assertEqual(list((self.folder / "photos").iterdir()), [self.folder / "photos/front.jpg"])
        self.assertEqual((self.folder / "photos/front.jpg").read_bytes(), FRONT)
        self.upload(body=BACK)
        self.complete()

    def test_mock_uploader(self):
        paths = [self.root / "a.jpg", self.root / "b.jpg"]
        for path, content in zip(paths, (FRONT, BACK)):
            path.write_bytes(content)
        url = "http://%s:%d" % self.addr
        subprocess.run(
            [sys.executable, "-B", intake.ROOT / "tools/mock_upload.py", "--server", url, *paths],
            env={"NO_PROXY": "*", "no_proxy": "*", "INTAKE_TOKEN": ""},
            check=True, timeout=10, capture_output=True,
        )
        [folder] = self.store.iterdir()
        m = json.loads((folder / "manifest.json").read_text())
        self.assertEqual(m["status"], "awaiting_muse")
        self.assertEqual(set(m["photos"]), {"front", "back"})
        for slot, expected in (("front", FRONT), ("back", BACK)):
            self.assertEqual((folder / m["photos"][slot]["file"]).read_bytes(), expected)
