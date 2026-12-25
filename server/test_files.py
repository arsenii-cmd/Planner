"""Tests for file attachments, folders and /api/convert. Run: python3 -m unittest -v test_files"""
import glob
import http.client
import io
import json
import os
import shutil
import sqlite3
import tempfile
import threading
import unittest
import zipfile
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest import mock

import plannerd

TOKEN = "t" * 20


def make_docx():
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        z.writestr("[Content_Types].xml",
                   '<?xml version="1.0"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
                   '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
                   '<Default Extension="xml" ContentType="application/xml"/>'
                   '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/></Types>')
        z.writestr("_rels/.rels",
                   '<?xml version="1.0"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
                   '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>')
        z.writestr("word/document.xml",
                   '<?xml version="1.0"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">'
                   '<w:body><w:p><w:r><w:t>Hello</w:t></w:r></w:p></w:body></w:document>')
    return buf.getvalue()


class Base:
    server_mode = False

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.mkdtemp()
        cls._saved = (plannerd.DATA_DIR, plannerd.CONFIG_DIR, plannerd.Handler.store, plannerd.Handler.config,
                      plannerd.Handler.trust_loopback, plannerd.Handler.require_blob)
        plannerd.DATA_DIR = Path(cls.tmp) / "data" / "planner"
        plannerd.CONFIG_DIR = Path(cls.tmp) / "config" / "planner"
        plannerd.Handler.config = {"token": TOKEN, "name": "test"}
        plannerd.Handler.store = plannerd.Store(plannerd.DATA_DIR / "planner.db", opaque=cls.server_mode)
        plannerd.Handler.trust_loopback = not cls.server_mode
        plannerd.Handler.require_blob = cls.server_mode
        plannerd.Handler.timeout = 20
        cls.httpd = ThreadingHTTPServer(("127.0.0.1", 0), plannerd.Handler)
        cls.port = cls.httpd.server_address[1]
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()
        (plannerd.DATA_DIR, plannerd.CONFIG_DIR, plannerd.Handler.store, plannerd.Handler.config,
         plannerd.Handler.trust_loopback, plannerd.Handler.require_blob) = cls._saved
        shutil.rmtree(cls.tmp, ignore_errors=True)

    def req(self, method, path, body=None, headers=None, auth=True, raw_len=True):
        h = dict(headers or {})
        if auth and self.server_mode:
            h["Authorization"] = "Bearer " + TOKEN
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
            h["Content-Type"] = "application/json"
        c.request(method, path, body=body, headers=h)
        r = c.getresponse()
        data = r.read()
        c.close()
        return r.status, dict(r.getheaders()), data

    def sync(self, changes, since=0):
        st, _, d = self.req("POST", "/api/sync", {"since": since, "changes": changes})
        self.assertEqual(st, 200, d)
        return json.loads(d)

    def item(self, **kw):
        base = {"updated_at": plannerd.now_ms(), "device": "phone"}
        if self.server_mode:
            base["blob"] = "AAAA"
        base.update(kw)
        return base

    def test_sync_roundtrip_parent_meta(self):
        meta = '{"mime":"text/plain","size":3}'
        kw = {} if self.server_mode else {"title": "a.txt", "parent": "folder1", "meta": meta}
        out = self.sync([self.item(id="f-rt", kind="file", **kw),
                         self.item(id="d-rt", kind="folder", **({} if self.server_mode else {"title": "Docs"}))])
        got = {c["id"]: c for c in out["changes"]}
        self.assertEqual(got["f-rt"]["kind"], "file")
        self.assertEqual(got["d-rt"]["kind"], "folder")
        if self.server_mode:
            self.assertIsNone(got["f-rt"]["parent"])
            self.assertIsNone(got["f-rt"]["meta"])
        else:
            self.assertEqual(got["f-rt"]["parent"], "folder1")
            self.assertEqual(got["f-rt"]["meta"], meta)
            self.assertEqual(got["f-rt"]["trashed"], 0)
            # dict meta is serialised
            out = self.sync([self.item(id="f-rt2", kind="file", title="b", meta={"size": 1})])
            self.assertEqual(json.loads([c for c in out["changes"] if c["id"] == "f-rt2"][0]["meta"]), {"size": 1})

    def test_items_default_excludes_files(self):
        kw = {} if self.server_mode else {"date": "2026-11-18", "title": "x"}
        self.sync([self.item(id="f-ex", kind="file", **{k: v for k, v in kw.items() if k != "date"}),
                   self.item(id="n-ex", kind="note", **kw)])
        if self.server_mode:
            return  # server mode has no plaintext dates to filter on
        self.sync([self.item(id="f-ex2", kind="file", title="f", date="2026-11-18")])
        st, _, d = self.req("GET", "/api/items")
        self.assertEqual(st, 200)
        kinds = {i["kind"] for i in json.loads(d)}
        self.assertNotIn("file", kinds)
        self.assertNotIn("folder", kinds)
        st, _, d = self.req("GET", "/api/items?kind=file")
        self.assertIn("f-ex2", [i["id"] for i in json.loads(d)])
        st, _, d = self.req("GET", "/api/notes")
        self.assertEqual({i["kind"] for i in json.loads(d)}, {"note"})

    def test_put_get_head(self):
        data = os.urandom(2_500_000)
        st, _, d = self.req("PUT", "/api/files/abc_1-X", data)
        self.assertEqual((st, json.loads(d)), (200, {"ok": True, "size": len(data)}))
        st, h, d = self.req("GET", "/api/files/abc_1-X")
        self.assertEqual((st, d), (200, data))
        st, h, d = self.req("HEAD", "/api/files/abc_1-X")
        self.assertEqual((st, h["Content-Length"], d), (200, str(len(data)), b""))
        st, _, _ = self.req("PUT", "/api/files/abc_1-X", b"new")  # overwrite
        self.assertEqual(self.req("GET", "/api/files/abc_1-X")[2], b"new")
        self.assertEqual(self.req("GET", "/api/files/missing")[0], 404)
        self.assertEqual(self.req("HEAD", "/api/files/missing")[0], 404)
        self.assertEqual(glob.glob(str(plannerd.DATA_DIR / "files" / "*.tmp")), [])

    def test_bad_id_and_limits(self):
        self.assertEqual(self.req("PUT", "/api/files/bad.id", b"x")[0], 400)
        self.assertEqual(self.req("GET", "/api/files/" + "a" * 65)[0], 400)
        with mock.patch.object(plannerd, "MAX_FILE", 10):
            self.assertEqual(self.req("PUT", "/api/files/big", b"x" * 11)[0], 413)
            self.assertEqual(self.req("PUT", "/api/files/big", b"x" * 10)[0], 200)
        self.assertEqual(self.req("GET", "/api/files/big")[0], 200)
        # missing Content-Length -> 411
        import socket
        s = socket.create_connection(("127.0.0.1", self.port))
        auth = ("Authorization: Bearer %s\r\n" % TOKEN) if self.server_mode else ""
        s.sendall(("PUT /api/files/nolen HTTP/1.1\r\nHost: x\r\n%s\r\n" % auth).encode())
        self.assertIn(b" 411 ", s.recv(200))
        s.close()

    def test_deleted_file_removes_content(self):
        self.sync([self.item(id="f-del", kind="file")])
        self.req("PUT", "/api/files/f-del", b"data")
        path = plannerd.DATA_DIR / "files" / "f-del"
        self.assertTrue(path.exists())
        self.sync([self.item(id="f-del", kind="file", deleted=True, updated_at=plannerd.now_ms() + 10)])
        self.assertFalse(path.exists())
        self.assertEqual(self.req("GET", "/api/files/f-del")[0], 404)
        # via /api/items/<id>/delete
        self.sync([self.item(id="f-del2", kind="file")])
        self.req("PUT", "/api/files/f-del2", b"data")
        st, _, _ = self.req("POST", "/api/items/f-del2/delete", b"")
        self.assertEqual(st, 200)
        self.assertFalse((plannerd.DATA_DIR / "files" / "f-del2").exists())

    def test_convert_501_without_soffice(self):
        with mock.patch.object(plannerd.shutil, "which", return_value=None):
            st, _, d = self.req("POST", "/api/convert?to=pdf", b"abc", {"X-Filename": "a.docx"})
        self.assertEqual((st, json.loads(d)), (501, {"error": "convert unavailable"}))

    @unittest.skipUnless(shutil.which("soffice") or shutil.which("libreoffice"), "no soffice")
    def test_convert_real(self):
        before = set(glob.glob("/dev/shm/plannerconv-*"))
        st, h, d = self.req("POST", "/api/convert?to=pdf", make_docx(), {"X-Filename": "x.docx"})
        self.assertEqual(st, 200, d[:200])
        self.assertEqual(h["Content-Type"], "application/pdf")
        self.assertTrue(d.startswith(b"%PDF"))
        self.assertEqual(set(glob.glob("/dev/shm/plannerconv-*")), before)

    def test_convert_too_large(self):
        with mock.patch.object(plannerd, "MAX_CONVERT", 5), \
                mock.patch.object(plannerd.shutil, "which", return_value="/bin/true"):
            self.assertEqual(self.req("POST", "/api/convert?to=pdf", b"x" * 6)[0], 413)


class LanMode(Base, unittest.TestCase):
    server_mode = False


class ServerMode(Base, unittest.TestCase):
    server_mode = True

    def test_requires_token(self):
        for method, path in (("PUT", "/api/files/abc"), ("GET", "/api/files/abc"), ("HEAD", "/api/files/abc"),
                             ("POST", "/api/convert?to=pdf"), ("GET", "/api/items")):
            self.assertEqual(self.req(method, path, b"x" if method in ("PUT", "POST") else None, auth=False)[0], 401, path)


class Migration(unittest.TestCase):
    def test_old_schema_gets_columns(self):
        d = tempfile.mkdtemp()
        try:
            path = Path(d) / "old.db"
            db = sqlite3.connect(path)
            db.execute("CREATE TABLE items (id TEXT PRIMARY KEY, kind TEXT NOT NULL, title TEXT NOT NULL DEFAULT '', "
                       "body TEXT NOT NULL DEFAULT '', date TEXT, start_time TEXT, end_time TEXT, "
                       "done INTEGER NOT NULL DEFAULT 0, color TEXT, updated_at INTEGER NOT NULL, "
                       "deleted INTEGER NOT NULL DEFAULT 0, device TEXT NOT NULL DEFAULT '', seq INTEGER NOT NULL)")
            db.commit()
            db.close()
            store = plannerd.Store(path)
            cols = {r[1] for r in store.db.execute("PRAGMA table_info(items)")}
            self.assertTrue({"parent", "meta", "blob", "series", "trashed"} <= cols)
            store.db.close()
        finally:
            shutil.rmtree(d, ignore_errors=True)


class CloudRoundTrip(unittest.TestCase):
    def test_parent_meta_survive_encrypt(self):
        import base64
        from cloud_crypto import new_key
        cfg = {"cloud": {"url": "http://x", "token": "t", "key": base64.b64encode(new_key()).decode()}}
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(plannerd, "DATA_DIR", Path(tmp)):
            cs = plannerd.CloudSync(plannerd.Store(Path(tmp) / "planner.db"), cfg)
        item = {"id": "i", "kind": "file", "title": "a.pdf", "body": "", "date": None, "start_time": None,
                "end_time": None, "done": False, "color": None, "remind": None, "series": None,
                "parent": "p1", "meta": '{"size":1}', "updated_at": 5, "deleted": False}
        wire = cs._to_wire(item)
        self.assertNotIn("a.pdf", json.dumps(wire))
        back = plannerd.Store.normalize(cs._from_wire(wire), "desktop")
        self.assertEqual((back["parent"], back["meta"], back["title"]), ("p1", '{"size":1}', "a.pdf"))


if __name__ == "__main__":
    unittest.main()
