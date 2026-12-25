"""Tests for /api/wait, CloudSync long-poll + prefetch + notify, save endpoints, inbox.
Run: python3 -m unittest -v test_cloud. Temp dirs and random ports only; the cloud is a
real `plannerd serve --server` subprocess with its own temp XDG dirs; notify/zenity/xdg are faked."""
import base64
import http.client
import http.server
import json
import os
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from datetime import datetime, timedelta
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest import mock

import plannerd
from cloud_crypto import CloudCrypto, new_key

TOKEN = "c" * 24
HERE = Path(__file__).resolve().parent


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def http_json(port, method, path, body=None, token=None, host=None, timeout=30):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    h = {}
    if token:
        h["Authorization"] = "Bearer " + token
    if host:
        h["Host"] = host
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        h["Content-Type"] = "application/json"
    c.request(method, path, body=data, headers=h)
    r = c.getresponse()
    raw = r.read()
    c.close()
    try:
        return r.status, json.loads(raw)
    except ValueError:
        return r.status, raw


class WaitMixin:
    """Starts an in-process Handler with its own store (no DATA_DIR use needed for wait)."""

    def start_server(self, server_mode):
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.tmp, True)
        handler = type("H", (plannerd.Handler,), {
            "store": plannerd.Store(Path(self.tmp) / "w.db", opaque=server_mode),
            "config": {"token": TOKEN, "name": "t"},
            "trust_loopback": not server_mode, "require_blob": server_mode, "timeout": 60,
            "cloud": None})
        httpd = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        self.addCleanup(httpd.server_close)
        self.addCleanup(httpd.shutdown)
        self.store, self.port = handler.store, httpd.server_address[1]
        self.token = TOKEN if server_mode else None


class WaitTests(WaitMixin):
    server_mode = False

    def setUp(self):
        self.start_server(self.server_mode)

    def put(self, i):
        raw = {"id": "i%d" % i, "kind": "note", "updated_at": plannerd.now_ms(), "device": "phone"}
        if self.server_mode:
            raw["blob"] = "AAAA"
        self.store.upsert(plannerd.Store.normalize(raw, "phone"))

    def wait(self, qs, timeout=30):
        return http_json(self.port, "GET", "/api/wait?" + qs, token=self.token, timeout=timeout)

    def test_immediate_when_already_ahead(self):
        self.put(1)
        st, d = self.wait("since=0&timeout=5")
        self.assertEqual((st, d["changed"]), (200, True))
        self.assertEqual(d["seq"], self.store.current_seq())

    def test_wakes_on_write_from_other_thread(self):
        self.put(1)
        seq = self.store.current_seq()
        threading.Timer(0.3, self.put, (2,)).start()
        t0 = time.monotonic()
        st, d = self.wait("since=%d&timeout=20" % seq)
        self.assertTrue(d["changed"])
        self.assertEqual(d["seq"], seq + 1)
        self.assertLess(time.monotonic() - t0, 3)

    def test_times_out_and_clamps(self):
        seq = self.store.current_seq()
        t0 = time.monotonic()
        st, d = self.wait("since=%d&timeout=1" % seq)
        self.assertEqual((st, d["changed"]), (200, False))
        self.assertTrue(0.8 < time.monotonic() - t0 < 4)
        t0 = time.monotonic()
        self.wait("since=%d&timeout=0" % seq)  # clamped up to 1 s
        self.assertGreater(time.monotonic() - t0, 0.8)

    def test_validation(self):
        for qs in ("", "since=x", "since=-1", "since=0&timeout=abc"):
            self.assertEqual(self.wait(qs)[0], 400, qs)

    def test_delete_wakes(self):
        self.put(1)
        seq = self.store.current_seq()
        item = self.store.get("i1")
        threading.Timer(0.3, lambda: self.store.delete_tree([item], cascade=False)).start()
        self.assertTrue(self.wait("since=%d&timeout=10" % seq)[1]["changed"])


class WaitLan(WaitTests, unittest.TestCase):
    server_mode = False


class WaitServer(WaitTests, unittest.TestCase):
    server_mode = True

    def test_requires_token(self):
        st, _ = http_json(self.port, "GET", "/api/wait?since=0&timeout=1")
        self.assertEqual(st, 401)


class Laptop(unittest.TestCase):
    """A real cloud subprocess + an in-process laptop (store, CloudSync, panel handler)."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp()
        cloud = Path(cls.tmp) / "cloud"
        (cloud / "config" / "planner").mkdir(parents=True)
        (cloud / "config" / "planner" / "config.json").write_text(json.dumps(
            {"token": TOKEN, "port": 1, "local_port": 2, "name": "cloud"}))
        cls.cloud_port = free_port()
        env = dict(os.environ, XDG_DATA_HOME=str(cloud / "data"), XDG_CONFIG_HOME=str(cloud / "config"))
        cls.proc = subprocess.Popen(
            [sys.executable, str(HERE / "plannerd.py"), "serve", "--server", "127.0.0.1:%d" % cls.cloud_port],
            env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for _ in range(100):
            try:
                if http_json(cls.cloud_port, "GET", "/api/ping")[0] == 200:
                    break
            except OSError:
                time.sleep(0.1)
        cls._saved = (plannerd.DATA_DIR, plannerd.CONFIG_DIR)
        plannerd.DATA_DIR = Path(cls.tmp) / "laptop" / "data"
        plannerd.CONFIG_DIR = Path(cls.tmp) / "laptop" / "config"
        cls.key = new_key()
        cls.crypto = CloudCrypto(cls.key)

    @classmethod
    def tearDownClass(cls):
        cls.proc.terminate()
        cls.proc.wait(10)
        plannerd.DATA_DIR, plannerd.CONFIG_DIR = cls._saved
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def setUp(self):
        # fresh laptop per test: own DB, CloudSync (not started), panel server
        self.dir = Path(tempfile.mkdtemp(dir=self.tmp))
        plannerd.DATA_DIR = self.dir / "data"
        self.store = plannerd.Store(plannerd.DATA_DIR / "planner.db")
        self.cfg = {"token": "x", "name": "n", "local_port": 0, "cloud": {
            "enabled": True, "url": "http://127.0.0.1:%d" % self.cloud_port, "token": TOKEN,
            "key": base64.b64encode(self.key).decode(), "interval": 60, "seq": 0}}
        self.cloud = plannerd.CloudSync(self.store, self.cfg)
        self.cloud.wait_timeout = 5
        self.notes = []
        p = mock.patch.object(plannerd, "desktop_notify", lambda t, b: self.notes.append((t, b)))
        p.start()
        self.addCleanup(p.stop)
        handler = type("P", (plannerd.Handler,), {"store": self.store, "config": self.cfg,
                                                   "cloud": self.cloud, "timeout": 20})
        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        self.port = self.httpd.server_address[1]
        self.cfg["local_port"] = self.port
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()
        self.addCleanup(self.httpd.server_close)
        self.addCleanup(self.httpd.shutdown)
        self.addCleanup(self.cloud.stop_event.set)

    def panel(self, method, path, body=None):
        return http_json(self.port, method, path, body if body is not None else ({} if method == "POST" else None),
                         host="127.0.0.1:%d" % self.port)

    def phone_push(self, **kw):
        """Act as another device: push an encrypted record to the cloud."""
        fields = {f: None for f in plannerd.BLOB_FIELDS}
        fields.update(title="", body="", done=0)
        fields.update({k: v for k, v in kw.items() if k in plannerd.BLOB_FIELDS})
        item = {"id": kw["id"], "kind": kw["kind"], "updated_at": plannerd.now_ms(),
                "deleted": False, "device": "phone", "blob": self.crypto.encrypt(fields)}
        st, _ = http_json(self.cloud_port, "POST", "/api/sync", {"since": 0, "changes": [item]}, token=TOKEN)
        self.assertEqual(st, 200)

    def phone_file(self, file_id, name, data, parent="inbox"):
        self.phone_push(id=file_id, kind="file", title=name, parent=parent,
                        meta=json.dumps({"mime": "text/plain", "size": len(data)}))
        c = http.client.HTTPConnection("127.0.0.1", self.cloud_port, timeout=20)
        c.request("PUT", "/api/files/" + file_id, body=self.crypto.encrypt_bytes(data),
                  headers={"Authorization": "Bearer " + TOKEN, "Content-Type": "application/octet-stream"})
        self.assertEqual(c.getresponse().status, 200)
        c.close()

    def until(self, cond, secs=8):
        end = time.monotonic() + secs
        while time.monotonic() < end:
            if cond():
                return True
            time.sleep(0.05)
        return cond()

    # --- CloudSync ---------------------------------------------------------------------

    def test_longpoll_delivers_prefetches_and_notifies_once(self):
        self.assertTrue(self.cloud._sync_now()["ok"])  # first sync (empty): from now on we notify
        self.cloud.start()
        time.sleep(0.5)
        t0 = time.monotonic()
        self.phone_file("f-inbox-1", "отчёт.txt", b"hello cloud")
        self.assertTrue(self.until(lambda: (plannerd.DATA_DIR / "files" / "f-inbox-1").is_file(), 6))
        self.assertLess(time.monotonic() - t0, 3)
        self.assertEqual((plannerd.DATA_DIR / "files" / "f-inbox-1").read_bytes(), b"hello cloud")
        self.assertTrue(self.until(lambda: self.notes))
        time.sleep(0.5)
        self.assertEqual(self.notes, [("Planner: новый файл", "отчёт.txt")])

    def test_first_sync_is_silent_and_attachments_ignored(self):
        self.phone_file("old-1", "old.txt", b"old")
        self.phone_push(id="task-1", kind="task", title="t", date="2026-11-30")
        self.phone_file("att-1", "att.txt", b"attached", parent="task-1")
        self.assertTrue(self.cloud._sync_now()["ok"])
        self.cloud._process_incoming()
        self.assertEqual(self.notes, [])
        self.assertTrue((plannerd.DATA_DIR / "files" / "old-1").is_file())  # still prefetched
        self.assertFalse((plannerd.DATA_DIR / "files" / "att-1").exists())
        self.phone_file("att-2", "att2.txt", b"x", parent="task-1")
        self.assertTrue(self.cloud._sync_now()["ok"])
        self.cloud._process_incoming()
        self.assertEqual(self.notes, [])  # task attachments never notify

    def test_many_files_one_notification(self):
        self.assertTrue(self.cloud._sync_now()["ok"])
        self.phone_file("m1", "a.txt", b"1")
        self.phone_file("m2", "b.txt", b"2")
        self.assertTrue(self.cloud._sync_now()["ok"])
        self.cloud._process_incoming()
        self.assertEqual(self.notes, [("Planner: новые файлы", "2 новых файлов")])

    def test_panel_sync_fast_during_longpoll(self):
        self.assertTrue(self.cloud._sync_now()["ok"])
        self.cloud.wait_timeout = 20
        self.cloud.start()
        time.sleep(1)  # the poll thread is now parked in /api/wait
        t0 = time.monotonic()
        st, d = self.panel("POST", "/api/cloud/sync")
        self.assertEqual((st, d["ok"]), (200, True))
        self.assertLess(time.monotonic() - t0, 1)
        self.assertTrue(self.cloud.lock.acquire(timeout=0.5))  # the lock is not held by the poll
        self.cloud.lock.release()

    def test_local_write_wakes_and_uploads_content(self):
        self.assertTrue(self.cloud._sync_now()["ok"])
        self.cloud.start()
        time.sleep(0.5)
        (plannerd.DATA_DIR / "files").mkdir(parents=True, exist_ok=True)
        item = plannerd.Store.normalize({"id": "loc1", "kind": "file", "title": "l.txt",
                                         "parent": None}, "laptop")
        (plannerd.DATA_DIR / "files" / "loc1").write_bytes(b"local bytes")
        t0 = time.monotonic()
        # a local write through the HTTP API wakes the sync thread; file rows go via store+wake
        self.store.upsert(item, uploaded=0)
        self.cloud.wake.set()

        def uploaded():
            c = http.client.HTTPConnection("127.0.0.1", self.cloud_port, timeout=10)
            c.request("GET", "/api/files/loc1", headers={"Authorization": "Bearer " + TOKEN})
            r = c.getresponse()
            body = r.read()
            c.close()
            return r.status == 200 and self.crypto.decrypt_bytes(body) == b"local bytes"
        self.assertTrue(self.until(uploaded, 5))
        self.assertLess(time.monotonic() - t0, 3)

    def test_post_items_wakes_cloud_thread(self):
        self.cloud.wake.clear()
        st, _ = self.panel("POST", "/api/items", {"kind": "note", "title": "n", "body": "b"})
        self.assertEqual(st, 200)
        self.assertTrue(self.until(self.cloud.wake.is_set, 2))  # set right after the reply

    # --- inbox, tree, save ---------------------------------------------------------------

    def test_inbox_idempotent_and_first(self):
        a = plannerd.ensure_inbox(self.store)
        b = plannerd.ensure_inbox(self.store)
        self.assertEqual((a["id"], a["title"], a["kind"], a["parent"]), ("inbox", "Входящие", "folder", None))
        self.assertEqual(a["updated_at"], b["updated_at"])
        self.assertEqual(len([f for f in self.store.children(None) if f["id"] == "inbox"]), 1)
        self.panel("POST", "/api/folders", {"title": "A"})
        st, d = self.panel("GET", "/api/tree")
        self.assertEqual([f["id"] == "inbox" for f in d["folders"]][0], True)

    def test_pick_into_inbox_creates_it(self):
        src = self.dir / "pick.txt"
        src.write_bytes(b"picked")
        done = mock.Mock(returncode=0, stdout=str(src) + "\n")
        with mock.patch.object(plannerd.subprocess, "run", return_value=done):
            st, d = self.panel("POST", "/api/pick", {"parent": "inbox"})
        self.assertEqual((st, d["parent"], d["title"]), (200, "inbox", "pick.txt"))
        self.assertEqual(self.store.get("inbox")["title"], "Входящие")

    def test_import_paths_and_file_urls(self):
        a = self.dir / "a b.txt"
        a.write_bytes(b"aaa")
        big = self.dir / "big.bin"
        big.write_bytes(b"x" * 10)
        with mock.patch.object(plannerd, "MAX_FILE", plannerd.FILE_CRYPTO_OVERHEAD + 5):
            st, d = self.panel("POST", "/api/import", {
                "paths": [a.as_uri(), str(big), str(self.dir / "missing"), str(self.dir)],
                "parent": "inbox"})
        self.assertEqual(st, 200)
        r = d["results"]
        self.assertTrue(r[0]["ok"])
        self.assertEqual((r[0]["item"]["title"], r[0]["item"]["parent"]), ("a b.txt", "inbox"))
        self.assertEqual(r[1]["status"], 413)
        self.assertFalse(r[2]["ok"])
        self.assertFalse(r[3]["ok"])
        self.assertEqual((plannerd.DATA_DIR / "files" / r[0]["item"]["id"]).read_bytes(), b"aaa")
        self.assertEqual(self.panel("POST", "/api/import", {"paths": []})[0], 400)

    def _import(self, name, data):
        src = self.dir / name
        src.write_bytes(data)
        st, d = self.panel("POST", "/api/import", {"paths": [str(src)]})
        self.assertEqual(st, 200)
        return d["results"][0]["item"]

    def _raw_get(self, path):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        c.request("GET", path, headers={"Host": "127.0.0.1:%d" % self.port})
        r = c.getresponse()
        body = r.read()
        ctype = r.getheader("Content-Type")
        c.close()
        return r.status, ctype, body

    @staticmethod
    def _two_page_pdf():
        objs = ["<</Type/Catalog/Pages 2 0 R>>", "<</Type/Pages/Kids[3 0 R 4 0 R]/Count 2>>",
                "<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]>>",
                "<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]>>"]
        out, offs = b"%PDF-1.4\n", []
        for i, o in enumerate(objs, 1):
            offs.append(len(out))
            out += ("%d 0 obj\n%s\nendobj\n" % (i, o)).encode()
        xref = len(out)
        out += ("xref\n0 %d\n0000000000 65535 f \n" % (len(objs) + 1)).encode()
        for o in offs:
            out += ("%010d 00000 n \n" % o).encode()
        out += ("trailer\n<</Size %d/Root 1 0 R>>\nstartxref\n%d\n%%%%EOF\n" % (len(objs) + 1, xref)).encode()
        return out

    @unittest.skipUnless(shutil.which("pdftoppm") and shutil.which("pdfinfo"), "poppler missing")
    def test_pdf_preview_cache_and_cleanup(self):
        f = self._import("two.pdf", self._two_page_pdf())
        st, d = self.panel("GET", "/api/files/%s/pdfinfo" % f["id"])
        self.assertEqual((st, d), (200, {"pages": 2}))
        st, ctype, body = self._raw_get("/api/files/%s/page?n=2&w=300" % f["id"])
        self.assertEqual((st, ctype), (200, "image/png"))
        self.assertEqual(body[:4], b"\x89PNG")
        cached = plannerd.DATA_DIR / "preview-cache" / f["id"] / "2-300.png"
        self.assertTrue(cached.is_file())
        cached.write_bytes(b"\x89PNGcached")
        self.assertEqual(self._raw_get("/api/files/%s/page?n=2&w=300" % f["id"])[2], b"\x89PNGcached")
        self.assertEqual(self._raw_get("/api/files/%s/page?n=9&w=300" % f["id"])[0], 404)
        self.assertEqual(self._raw_get("/api/files/%s/page?n=0" % f["id"])[0], 400)
        w = self._raw_get("/api/files/%s/page?n=1&w=99999" % f["id"])
        self.assertEqual(w[0], 200)
        self.assertTrue((plannerd.DATA_DIR / "preview-cache" / f["id"] / "1-2000.png").is_file())
        self.panel("POST", "/api/items/%s/delete" % f["id"])
        self.assertFalse((plannerd.DATA_DIR / "preview-cache" / f["id"]).exists())

    def test_raw_image_and_type_checks(self):
        png = b"\x89PNG\r\n\x1a\nfake"
        f = self._import("pic.png", png)
        st, ctype, body = self._raw_get("/api/files/%s/raw" % f["id"])
        self.assertEqual((st, ctype, body), (200, "image/png", png))
        t = self._import("a.txt", b"hi")
        self.assertEqual(self._raw_get("/api/files/%s/raw" % t["id"])[0], 400)
        self.assertEqual(self._raw_get("/api/files/%s/pdfinfo" % t["id"])[0], 400)
        self.assertEqual(self._raw_get("/api/files/nope/raw")[0], 404)

    # --- files edited on the laptop ----------------------------------------------------

    def _cloud_bytes(self, file_id):
        c = http.client.HTTPConnection("127.0.0.1", self.cloud_port, timeout=20)
        c.request("GET", "/api/files/" + file_id, headers={"Authorization": "Bearer " + TOKEN})
        r = c.getresponse()
        self.assertEqual(r.status, 200)
        data = self.crypto.decrypt_bytes(r.read())
        c.close()
        return data

    def _opened(self, name, data):
        """Import, sync, open from the window -> (id, the path the editor gets)."""
        f = self._import(name, data)
        self.assertTrue(self.cloud._sync_now()["ok"])
        with mock.patch.object(plannerd.subprocess, "Popen") as popen, \
                mock.patch.object(plannerd, "gui_env", lambda: {}):
            self.assertEqual(self.panel("POST", "/api/files/%s/open" % f["id"])[0], 200)
        return f["id"], Path(popen.call_args[0][0][1])

    def _age(self, path, by=10):
        t = time.time() - by
        os.utime(path, (t, t))

    def test_edited_file_reaches_the_cloud(self):
        fid, path = self._opened("заметка.md", b"one")
        before = self.store.get(fid)
        self.cloud._sync_now()
        self.assertEqual(self.store.get(fid)["updated_at"], before["updated_at"])  # untouched: no push
        path.write_bytes(b"two!")
        self.cloud._sync_now()
        self.assertEqual(self._cloud_bytes(fid), b"one")  # still being written
        self._age(path)
        self.assertTrue(self.cloud._sync_now()["ok"])
        self.assertEqual(self._cloud_bytes(fid), b"two!")
        item = self.store.get(fid)
        meta = json.loads(item["meta"])
        self.assertEqual((meta["size"], meta["sha"]), (4, plannerd.hashlib.sha256(b"two!").hexdigest()))
        # another device gets the new record
        st, d = http_json(self.cloud_port, "POST", "/api/sync", {"since": 0, "changes": []}, token=TOKEN)
        wire = [w for w in d["changes"] if w["id"] == fid][0]
        self.assertEqual(json.loads(self.crypto.decrypt(wire["blob"])["meta"])["sha"], meta["sha"])
        self.assertEqual(self.cloud.edited_files(), [])

    def test_editor_replacing_the_symlink(self):
        fid, path = self._opened("a.txt", b"one")
        tmp = path.with_name("tmp")
        tmp.write_bytes(b"replaced")
        self._age(tmp)
        os.replace(tmp, path)
        self.assertTrue(self.cloud._sync_now()["ok"])
        self.assertTrue(path.is_symlink())
        self.assertEqual(path.read_bytes(), b"replaced")
        self.assertEqual(self._cloud_bytes(fid), b"replaced")

    def test_edit_survives_offline_and_restart(self):
        fid, path = self._opened("a.txt", b"one")
        path.write_bytes(b"offline")
        self._age(path)
        with mock.patch.object(self.cloud, "_file_request", side_effect=OSError("down")):
            self.assertFalse(self.cloud._sync_now()["ok"])
        again = plannerd.CloudSync(self.store, self.cfg)
        self.assertTrue(again._sync_now()["ok"])
        self.assertEqual(self._cloud_bytes(fid), b"offline")

    def test_loop_notices_an_edit_without_a_nudge(self):
        fid, path = self._opened("a.txt", b"one")
        with mock.patch.object(plannerd, "EDIT_POLL", 0.2), mock.patch.object(plannerd, "EDIT_SETTLE", 0.3):
            self.cloud.start()
            time.sleep(0.5)
            path.write_bytes(b"live")
            self.assertTrue(self.until(lambda: self._cloud_bytes(fid) == b"live", 5))

    def test_file_edited_elsewhere_is_fetched_again(self):
        fid, path = self._opened("a.txt", b"one")
        c = http.client.HTTPConnection("127.0.0.1", self.cloud_port, timeout=20)
        c.request("PUT", "/api/files/" + fid, body=self.crypto.encrypt_bytes(b"theirs"),
                  headers={"Authorization": "Bearer " + TOKEN})
        self.assertEqual(c.getresponse().status, 200)
        c.close()
        time.sleep(0.01)
        self.phone_push(id=fid, kind="file", title="a.txt", meta=json.dumps({"size": 6, "sha": "x"}))
        self.assertTrue(self.cloud._sync_now()["ok"])
        self.assertFalse((plannerd.DATA_DIR / "files" / fid).exists())
        with mock.patch.object(plannerd, "download_dir", return_value=self.dir):
            self.assertEqual(self.panel("POST", "/api/files/%s/save" % fid)[0], 200)
        self.assertEqual((plannerd.DATA_DIR / "files" / fid).read_bytes(), b"theirs")

    def _fake_cloud(self, status):
        seen = []

        class H(http.server.BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_POST(h):
                body = h.rfile.read(int(h.headers.get("Content-Length") or 0))
                seen.append((h.path, h.headers.get("Authorization"), h.headers.get("X-Filename"), body))
                out = b"%PDF-fake" if status == 200 else b'{"error":"convert unavailable"}'
                h.send_response(status)
                h.send_header("Content-Type", "application/pdf" if status == 200 else "application/json")
                h.send_header("Content-Length", str(len(out)))
                h.end_headers()
                h.wfile.write(out)
        srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        self.addCleanup(srv.server_close)
        self.addCleanup(srv.shutdown)
        self.cloud.url = "http://127.0.0.1:%d" % srv.server_address[1]
        return seen

    def test_pdf_goes_through_the_cloud(self):
        seen = self._fake_cloud(200)
        f = self._import("отчёт.docx", b"docbytes")
        with mock.patch.object(plannerd, "convert_pdf", side_effect=AssertionError("local soffice used")):
            st, d = self.panel("POST", "/api/files/%s/pdf" % f["id"])
        self.assertEqual((st, d["title"], d["kind"]), (200, "отчёт.pdf", "file"))
        self.assertEqual(seen, [("/api/convert?to=pdf", "Bearer " + TOKEN, "document.docx", b"docbytes")])
        self.assertEqual((plannerd.DATA_DIR / "files" / d["id"]).read_bytes(), b"%PDF-fake")
        self.assertEqual(self.store.pending_files().count(d["id"]), 1)  # uploaded=0

    def test_pdf_cloud_501_and_unreachable(self):
        self._fake_cloud(501)
        f = self._import("a.docx", b"x")
        st, d = self.panel("POST", "/api/files/%s/pdf" % f["id"])
        self.assertEqual((st, d), (501, {"error": "Перевод в PDF недоступен на сервере"}))
        self.cloud.url = "http://127.0.0.1:1"
        st, d = self.panel("POST", "/api/files/%s/pdf" % f["id"])
        self.assertEqual((st, d), (502, {"error": "Облако недоступно"}))

    def test_pdf_cloud_off_uses_local_soffice(self):
        f = self._import("a.docx", b"x")
        self.cloud = None
        self.httpd.RequestHandlerClass.cloud = None
        with mock.patch.object(plannerd, "convert_pdf", return_value=b"%PDF-local") as conv:
            st, d = self.panel("POST", "/api/files/%s/pdf" % f["id"])
        self.assertEqual((st, d["title"]), (200, "a.pdf"))
        conv.assert_called_once_with(b"x", "docx")

    def test_save_file_and_note_collisions(self):
        dl = self.dir / "dl"
        dl.mkdir()
        src = self.dir / "doc.txt"
        src.write_bytes(b"content")
        done = mock.Mock(returncode=0, stdout=str(src) + "\n")
        with mock.patch.object(plannerd.subprocess, "run", return_value=done):
            _, f = self.panel("POST", "/api/pick", {"parent": None})
        with mock.patch.object(plannerd, "download_dir", return_value=dl):
            paths = [self.panel("POST", "/api/files/%s/save" % f["id"])[1]["path"] for _ in range(3)]
            self.assertEqual([Path(p).name for p in paths], ["doc.txt", "doc (2).txt", "doc (3).txt"])
            self.assertEqual(Path(paths[1]).read_bytes(), b"content")
            _, note = self.panel("POST", "/api/items", {"kind": "note", "title": "План", "body": "один\nдва"})
            n1 = self.panel("POST", "/api/notes/%s/save" % note["id"])[1]["path"]
            n2 = self.panel("POST", "/api/notes/%s/save" % note["id"])[1]["path"]
            self.assertEqual([Path(n1).name, Path(n2).name], ["План.md", "План (2).md"])
            self.assertEqual(Path(n1).read_text(encoding="utf-8"), "# План\n\nодин\nдва")
            self.assertEqual(self.panel("POST", "/api/notes/nope/save")[0], 404)

    def test_tree_notes_have_name_and_size(self):
        self.panel("POST", "/api/items", {"kind": "note", "title": "Т", "body": "ёж"})
        self.panel("POST", "/api/items", {"kind": "note", "title": "", "body": ""})
        _, d = self.panel("GET", "/api/tree")
        got = {n["name"]: n["size"] for n in d["notes"]}
        self.assertEqual(got, {"Т.md": 4, "Без названия.md": 0})

    def test_trash_tree_restore_and_purge(self):
        _, root = self.panel("POST", "/api/folders", {"title": "Папка"})
        _, sub = self.panel("POST", "/api/folders", {"title": "Вложенная", "parent": root["id"]})
        _, note = self.panel("POST", "/api/items", {"kind": "note", "title": "Заметка", "parent": sub["id"]})
        src = self.dir / "saved.txt"
        src.write_bytes(b"keep until purge")
        _, imported = self.panel("POST", "/api/import", {"paths": [str(src)], "parent": sub["id"]})
        file_id = imported["results"][0]["item"]["id"]
        path = plannerd.DATA_DIR / "files" / file_id
        url = "/api/trash/" + root["id"]
        self.assertEqual(self.panel("POST", url + "/move")[0], 200)
        self.assertEqual(self.panel("GET", "/api/tree?parent=" + sub["id"])[0], 404)
        self.assertEqual(self.panel("GET", "/api/notes")[1], [])
        self.assertEqual(self.panel("POST", "/api/files/" + file_id + "/save")[0], 404)
        self.assertEqual(path.read_bytes(), b"keep until purge")
        _, trash = self.panel("GET", "/api/trash")
        self.assertEqual([(i["id"], i["depth"]) for i in trash["items"][:2]], [(root["id"], 0), (sub["id"], 1)])
        self.assertEqual({(i["id"], i["depth"]) for i in trash["items"][2:]}, {(note["id"], 2), (file_id, 2)})
        self.assertEqual(self.store.get(note["id"])["trashed"], 0)
        self.assertEqual(self.panel("POST", url + "/restore")[0], 200)
        self.assertEqual(self.panel("GET", "/api/tree?parent=" + sub["id"])[1]["files"][0]["id"], file_id)
        self.panel("POST", url + "/move")
        self.assertEqual(self.panel("POST", url + "/purge"), (200, {"deleted": 4}))
        self.assertFalse(path.exists())
        self.assertTrue(self.store.get(note["id"])["deleted"])
        self.assertEqual(self.panel("GET", "/api/trash")[1]["items"], [])

    def test_trash_restore_to_root_and_empty(self):
        now = plannerd.now_ms()
        changes = [
            {"id": "removed-parent", "kind": "folder", "deleted": True},
            {"id": "restorable", "kind": "note", "parent": "removed-parent", "trashed": now - 1},
            {"id": "other", "kind": "task", "date": "2026-12-01", "trashed": now},
        ]
        self.panel("POST", "/api/sync", {"changes": changes})
        self.assertEqual(self.panel("GET", "/api/items")[1], [])
        self.assertEqual([i["id"] for i in self.panel("GET", "/api/trash")[1]["items"]], ["other", "restorable"])
        self.assertEqual(self.panel("POST", "/api/trash/restorable/restore")[0], 200)
        self.assertIsNone(self.store.get("restorable")["parent"])
        self.assertEqual(self.panel("POST", "/api/trash/empty"), (200, {"deleted": 1}))
        self.assertEqual(self.panel("POST", "/api/trash/empty"), (200, {"deleted": 0}))

    def test_trash_expiry_at_start_and_next_day(self):
        now = datetime.now().replace(microsecond=0)
        cutoff = int(now.timestamp() * 1000) - plannerd.TRASH_RETENTION_MS
        self.panel("POST", "/api/sync", {"changes": [
            {"id": "old-trash", "kind": "note", "trashed": cutoff - 1},
            {"id": "boundary-trash", "kind": "note", "trashed": cutoff},
        ]})
        reminder = plannerd.Reminder(self.store, notify=False)
        reminder.daily(now)
        self.assertTrue(self.store.get("old-trash")["deleted"])
        self.assertFalse(self.store.get("boundary-trash")["deleted"])
        reminder.daily(now + timedelta(days=1))
        self.assertTrue(self.store.get("boundary-trash")["deleted"])

    def test_hub_sync_trash_inside_blob_and_accepts_old_payload(self):
        st, saved = self.panel("POST", "/api/items", {"kind": "note", "title": "Локальная"})
        self.assertEqual(st, 200)
        self.panel("POST", "/api/trash/" + saved["id"] + "/move")
        stamp = self.store.get(saved["id"])["trashed"]
        self.assertGreater(stamp, 0)
        self.assertTrue(self.cloud.sync_now()["ok"])
        old = {"id": saved["id"] + "-legacy", "kind": "note", "updated_at": plannerd.now_ms(),
               "device": "phone", "blob": self.crypto.encrypt({"title": "Старый клиент"})}
        st, response = http_json(self.cloud_port, "POST", "/api/sync",
                                 {"changes": [old]}, token=TOKEN)
        self.assertEqual(st, 200)
        wire = next(i for i in response["changes"] if i["id"] == saved["id"])
        self.assertNotIn("trashed", wire)
        self.assertEqual(self.crypto.decrypt(wire["blob"])["trashed"], stamp)
        with sqlite3.connect(Path(self.tmp) / "cloud/data/planner/planner.db") as db:
            self.assertNotIn("trashed", {r[1] for r in db.execute("PRAGMA table_info(items)")})
        self.assertEqual(http_json(self.cloud_port, "GET", "/api/trash", token=TOKEN)[0], 403)
        self.assertTrue(self.cloud.sync_now()["ok"])
        self.assertEqual(self.store.get(old["id"])["trashed"], 0)
        self.assertEqual(http_json(self.port, "GET", "/api/trash", host="example.org")[0], 403)

    def test_save_endpoints_local_only(self):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        c.request("POST", "/api/notes/x/save", body=b"{}", headers={
            "Content-Type": "application/json", "Host": "evil.example:%d" % self.port})
        self.assertEqual(c.getresponse().status, 403)


if __name__ == "__main__":
    unittest.main()
