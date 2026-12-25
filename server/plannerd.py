#!/usr/bin/env python3
"""plannerd — LAN sync server for events, day tasks and quick notes.

Storage: SQLite (~/.local/share/planner/planner.db)
API (JSON; HTTPS with a self-signed cert pinned via the pairing QR on the LAN port,
plain HTTP on 127.0.0.1:<local_port> for the Serpantinum panel):
  GET  /api/ping                      -> {"name", "version"}
  GET  /api/items?from=YYYY-MM-DD&to=YYYY-MM-DD&kind=event,task&q=text
  GET  /api/notes
  POST /api/items          {item}     -> create or update (id optional)
    optional "repeat": {"unit": "day"|"week"|"month", "count": N} creates a series
  POST /api/items/<id>/delete
  POST /api/series/<series>/delete
  GET  /api/trash                     -> {"items": [...]} (panel only)
  POST /api/trash/<id>/move|restore|purge, POST /api/trash/empty (panel only)
  POST /api/quick          {"text", "date"?} -> parse Russian free text ("завтра 18:00 занятие"), create it
  PUT/GET/HEAD /api/files/<id>       -> attachment bytes (<= 100 MB, DATA_DIR/files/<id>)
  POST /api/convert?to=pdf            -> document/sheet/slides/image/text bytes in, PDF out (soffice, in /dev/shm)
  POST /api/sync           {"since": seq, "changes": [item...]}
                           -> {"seq": seq, "changes": [item...]}
Requests from loopback need no token; everything else needs
"Authorization: Bearer <token>".
Events with "remind" (minutes before start_time) also pop a desktop notification.

Server mode (`plannerd serve --server 127.0.0.1:47212`) is for a machine behind a TLS
reverse proxy: plain HTTP on that one address only, the token is required from every
client (loopback included, since the proxy connects from there), no mDNS, no desktop
notifications, no carry-over (see below). `plannerd pair --url ...` run there just
prints the address + token for a human to copy - it never sees an encryption key.

Local-only mode (`plannerd serve --local-only`) is for a headless box that keeps its own
decrypted copy through CloudSync and serves it to programs on that same machine (e.g. a
voice assistant): only http 127.0.0.1:<local_port>, no LAN port, no mDNS, no desktop
notifications (the daily task carry-over still runs). Name it with "cloud.device" in the
config so its changes are told apart from the desktop's.

End-to-end encryption for the cloud: the desktop generates and keeps an AES-256 key that
the server never sees (`plannerd cloud-pair --url <address> --token <from the server>`,
see cmd_cloud_pair). A cloud-mode item's real content (title/body/date/time/done/...,
see BLOB_FIELDS) travels only inside an encrypted "blob"; the server-side columns for
those fields stay at empty defaults. Because dates are opaque to it, a server-mode
plannerd cannot run carry-over or the morning summary - those only happen where the
data is in the clear (the phone, and the desktop's own local plannerd via CloudSync).
LAN-mode sync (desktop <-> phone on the home network) is unchanged and unencrypted at
this layer - it already runs over TLS with a pinned certificate.

Conflict rule: last writer wins by updated_at (ms), ties broken by device id.
Deletes are tombstones (deleted = 1) so they sync too.
"""

import argparse
import base64
import hashlib
import io
import json
import mimetypes
import os
import re
import secrets
import shutil
import socket
import sqlite3
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlparse, urlsplit

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))  # quickparse.py next to the real file
import quickparse  # noqa: E402
from cloud_crypto import CloudCrypto, new_key  # noqa: E402

VERSION = 2
CLOUD_PAIR_VERSION = 3
DEFAULT_PORT = 47210
DEFAULT_LOCAL_PORT = 47211
DATA_DIR = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local/share")) / "planner"
CONFIG_DIR = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config")) / "planner"
KINDS = ("event", "task", "note", "file", "folder")
INBOX_ID = "inbox"
INBOX_TITLE = "Входящие"
PREFETCH_MAX = 20 * 1024 * 1024
WAIT_DEFAULT, WAIT_MAX = 25, 50
WAIT_BACKOFF = (5, 10, 20, 40, 60)
PANEL_KINDS = ("event", "task", "note")  # what /api/items shows when no kind is asked for
MAX_FILE = 100 * 1024 * 1024
MAX_CONVERT = 30 * 1024 * 1024
CHUNK = 1024 * 1024
EDIT_SETTLE = 2  # s without writes before an edited file is uploaded
EDIT_POLL = 5  # s between checks of the opened files
FILE_CRYPTO_OVERHEAD = 28
FILE_ID = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
CONVERT_EXTS = ("docx", "doc", "odt", "rtf")
# Opened by LibreOffice as they are; any other file goes in as UTF-8 text, binaries are refused.
CONVERT_DIRECT = CONVERT_EXTS + (
    "xls", "xlsx", "ods", "csv", "ppt", "pptx", "odp", "odg", "html", "htm", "xml",
    "fodt", "fods", "fodp", "wpd", "vsd", "vsdx", "pub",
    "png", "jpg", "jpeg", "gif", "bmp", "tif", "tiff", "webp", "svg")
CONVERT_EXT_RE = re.compile(r"[a-z0-9]{1,10}")
NOT_CONVERTIBLE = "Этот формат не перевести в PDF"
CONVERT_LOCK = threading.Lock()
FIELDS = ("id", "kind", "title", "body", "date", "start_time", "end_time",
          "done", "color", "remind", "series", "updated_at", "deleted", "device", "blob", "parent", "meta")

# Fields folded into the encrypted "blob" for cloud sync; the server (and anyone who only
# has the cleartext columns) never sees these for a cloud-mode item.
BLOB_FIELDS = ("title", "body", "date", "start_time", "end_time", "done", "color", "remind", "series", "parent", "meta", "trashed")

SCHEMA = """
CREATE TABLE IF NOT EXISTS items (
    id          TEXT PRIMARY KEY,
    kind        TEXT NOT NULL,
    title       TEXT NOT NULL DEFAULT '',
    body        TEXT NOT NULL DEFAULT '',
    date        TEXT,
    start_time  TEXT,
    end_time    TEXT,
    done        INTEGER NOT NULL DEFAULT 0,
    color       TEXT,
    remind      INTEGER,
    series      TEXT,
    parent      TEXT,
    meta        TEXT,
    updated_at  INTEGER NOT NULL,
    deleted     INTEGER NOT NULL DEFAULT 0,
    device      TEXT NOT NULL DEFAULT '',
    blob        TEXT,
    seq         INTEGER NOT NULL,
    dirty       INTEGER NOT NULL DEFAULT 0,
    uploaded    INTEGER NOT NULL DEFAULT 1
);
CREATE INDEX IF NOT EXISTS items_date ON items(date);
CREATE INDEX IF NOT EXISTS items_seq ON items(seq);
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
"""


MAX_REPEAT = {"day": 366, "week": 52, "month": 24}
TRASH_RETENTION_MS = 30 * 24 * 60 * 60 * 1000


def shift_date(date_str, unit, steps):
    """date + steps days/weeks/months; months clamp to the last day (31 Jan + 1 month = 28/29 Feb)."""
    import calendar
    from datetime import date, timedelta
    d = date.fromisoformat(date_str)
    if unit == "day":
        return (d + timedelta(days=steps)).isoformat()
    if unit == "week":
        return (d + timedelta(weeks=steps)).isoformat()
    month0 = d.month - 1 + steps
    year, month = d.year + month0 // 12, month0 % 12 + 1
    return date(year, month, min(d.day, calendar.monthrange(year, month)[1])).isoformat()


def now_ms():
    return int(time.time() * 1000)


def load_config():
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    path = CONFIG_DIR / "config.json"
    cfg = {}
    if path.exists():
        cfg = json.loads(path.read_text())
    changed = False
    if "token" not in cfg:
        cfg["token"] = secrets.token_urlsafe(24)
        changed = True
    if "port" not in cfg:
        cfg["port"] = DEFAULT_PORT
        changed = True
    if "local_port" not in cfg:
        cfg["local_port"] = DEFAULT_LOCAL_PORT
        changed = True
    if "name" not in cfg:
        cfg["name"] = socket.gethostname()
        changed = True
    if changed:
        save_config(cfg)
    return cfg


def save_config(cfg):
    path = CONFIG_DIR / "config.json"
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(cfg, indent=2))
    path.chmod(0o600)


class Store:
    def __init__(self, path, *, opaque=False):
        path.parent.mkdir(parents=True, exist_ok=True)
        self.db = sqlite3.connect(path, check_same_thread=False)
        self.db.row_factory = sqlite3.Row
        self.db.executescript(SCHEMA)
        cols = {r[1] for r in self.db.execute("PRAGMA table_info(items)")}
        for col, decl in (("remind", "INTEGER"), ("series", "TEXT"), ("blob", "TEXT"),
                          ("parent", "TEXT"), ("meta", "TEXT"),
                          ("dirty", "INTEGER NOT NULL DEFAULT 0"),
                          ("uploaded", "INTEGER NOT NULL DEFAULT 1")):  # older databases
            if col not in cols:
                self.db.execute("ALTER TABLE items ADD COLUMN %s %s" % (col, decl))
        if not opaque and "trashed" not in cols:
            self.db.execute("ALTER TABLE items ADD COLUMN trashed INTEGER NOT NULL DEFAULT 0")
        self.db.commit()
        self.lock = threading.RLock()
        self.cond = threading.Condition(self.lock)  # notified after every write (GET /api/wait)

    def wait_for_change(self, since, timeout):
        """Block until the sequence number passes `since` or `timeout` s elapse. -> (seq, changed)"""
        deadline = time.monotonic() + timeout
        with self.cond:
            while True:
                seq = self.current_seq()
                if seq > since:
                    return seq, True
                left = deadline - time.monotonic()
                if left <= 0:
                    return seq, False
                self.cond.wait(left)

    def _next_seq(self):
        row = self.db.execute("SELECT COALESCE(MAX(seq), 0) FROM items").fetchone()
        return row[0] + 1

    def current_seq(self):
        with self.lock:
            return self._next_seq() - 1

    @staticmethod
    def _row(row):
        d = {k: row[k] for k in FIELDS}
        d["done"] = bool(d["done"])
        d["deleted"] = bool(d["deleted"])
        if d["blob"] is None and "trashed" in row.keys():
            d["trashed"] = row["trashed"]
        return d

    @staticmethod
    def normalize(raw, device):
        if not isinstance(raw, dict):
            raise ValueError("item must be an object")
        kind = raw.get("kind")
        if kind not in KINDS:
            raise ValueError("kind must be one of %s" % ", ".join(KINDS))
        blob = raw.get("blob")
        # A cloud-mode item carries its semantic content (title/body/date/... - see
        # BLOB_FIELDS) only inside the encrypted "blob"; this server never decrypts it,
        # so the cleartext columns stay at harmless defaults for such a row.
        if blob is not None:
            item = {f: ("" if f in ("title", "body") else (0 if f == "done" else None))
                    for f in BLOB_FIELDS if f != "trashed"}
        else:
            item = {
                "title": str(raw.get("title") or "")[:500],
                "body": str(raw.get("body") or "")[:20000],
                "date": raw.get("date") or None,
                "start_time": raw.get("start_time") or None,
                "end_time": raw.get("end_time") or None,
                "done": 1 if raw.get("done") else 0,
                "color": raw.get("color") or None,
                "remind": Store._remind(raw.get("remind")),
                "series": str(raw["series"]) if raw.get("series") else None,
                "parent": str(raw["parent"])[:64] if raw.get("parent") else None,
                "meta": Store._meta(raw.get("meta")),
                "trashed": max(0, int(raw.get("trashed") or 0)),
            }
        item.update({
            "id": str(raw.get("id") or uuid.uuid4()),
            "kind": kind,
            "updated_at": int(raw.get("updated_at") or now_ms()),
            "deleted": 1 if raw.get("deleted") else 0,
            "device": str(raw.get("device") or device),
            "blob": blob,
        })
        if blob is None and kind in ("event", "task") and not item["date"] and not item["deleted"]:
            raise ValueError("%s needs a date" % kind)
        return item

    @staticmethod
    def _meta(value):
        if value is None or value == "":
            return None
        if isinstance(value, (dict, list)):
            value = json.dumps(value, ensure_ascii=False, separators=(",", ":"))
        value = str(value)
        if len(value) > 4000:
            raise ValueError("meta too long")
        return value

    @staticmethod
    def _remind(value):
        if value is None or value == "":
            return None
        return max(0, min(int(value), 7 * 24 * 60))

    def upsert(self, item, dirty=True, uploaded=None):
        """Apply one change if it is newer. Returns True when stored.

        dirty=False marks a row as already caught up with the cloud (used when CloudSync
        applies a change it just pulled down, so it doesn't immediately push it back up).
        """
        with self.lock:
            cur = self.db.execute(
                "SELECT updated_at, device, uploaded FROM items WHERE id = ?", (item["id"],)
            ).fetchone()
            if cur and (cur["updated_at"], cur["device"]) >= (item["updated_at"], item["device"]):
                return False
            item = dict(item, seq=self._next_seq(), dirty=1 if dirty else 0)
            if uploaded is None:
                uploaded = cur["uploaded"] if cur else 1
            item["uploaded"] = uploaded
            cols = ", ".join(item)
            marks = ", ".join("?" for _ in item)
            self.db.execute(
                "INSERT OR REPLACE INTO items (%s) VALUES (%s)" % (cols, marks),
                tuple(item.values()),
            )
            self.db.commit()
            self._drop_content(item)
            self.cond.notify_all()
            return True

    @staticmethod
    def _drop_content(item):
        if item["kind"] == "file" and item["deleted"] and FILE_ID.fullmatch(item["id"]):
            directory = DATA_DIR / "files"
            (directory / item["id"]).unlink(missing_ok=True)
            shutil.rmtree(DATA_DIR / "opened-files" / item["id"], ignore_errors=True)
            shutil.rmtree(DATA_DIR / "preview-cache" / item["id"], ignore_errors=True)

    def pending_files(self):
        with self.lock:
            return [row[0] for row in self.db.execute(
                "SELECT id FROM items WHERE kind = 'file' AND deleted = 0 AND uploaded = 0"
            )]

    def mark_uploaded(self, file_id):
        with self.lock, self.db:
            self.db.execute("UPDATE items SET uploaded = 1 WHERE id = ?", (file_id,))

    def visible(self, item):
        seen = set()
        with self.lock:
            while item:
                if item["deleted"] or item.get("trashed") or item["id"] in seen:
                    return False
                seen.add(item["id"])
                item = self.get(item["parent"]) if item["parent"] is not None else None
        return True

    def children(self, parent):
        with self.lock:
            rows = [self._row(row) for row in self.db.execute(
                "SELECT * FROM items WHERE parent IS ? AND deleted = 0 ORDER BY updated_at DESC",
                (parent,),
            )]
            if parent is not None and not self.visible(self.get(parent)):
                return []
            return [item for item in rows if not item.get("trashed")]

    def require_parent(self, parent, kinds):
        if parent is None:
            return
        if parent == INBOX_ID and "folder" in kinds:
            ensure_inbox(self)
        item = self.get(parent)
        if not item or item["kind"] not in kinds or not self.visible(item):
            raise PanelError(404, "Папка или запись не найдена")

    def trash_contents(self):
        """Rows in display order, with children grouped under their trashed ancestor."""
        with self.lock:
            rows = [self._row(row) for row in self.db.execute("""
                WITH RECURSIVE contents(id) AS (
                    SELECT id FROM items WHERE deleted = 0 AND trashed > 0
                    UNION
                    SELECT i.id FROM items i JOIN contents c ON i.parent = c.id WHERE i.deleted = 0
                )
                SELECT items.* FROM items JOIN contents USING (id)
                ORDER BY trashed DESC, updated_at DESC
            """)]
        ids = {item["id"] for item in rows}
        children = {}
        for item in rows:
            children.setdefault(item["parent"], []).append(item)
        pending = [(item, 0) for item in reversed(rows) if item["parent"] not in ids]
        result = []
        while pending:
            item, depth = pending.pop()
            result.append(dict(item, depth=depth))
            pending.extend((child, depth + 1) for child in reversed(children.get(item["id"], ())))
        return result

    def set_trashed(self, item, trashed):
        parent = item["parent"]
        if not trashed and parent is not None and item["kind"] in ("note", "file", "folder"):
            container = self.get(parent)
            allowed = ("folder", "task", "event") if item["kind"] == "file" else ("folder",)
            if not container or container["kind"] not in allowed or not self.visible(container):
                parent = None
        return self.upsert(dict(item, parent=parent, trashed=trashed, device="laptop",
                                updated_at=max(now_ms(), item["updated_at"] + 1)))

    def purge_trash(self, before=None):
        with self.lock:
            sql = "SELECT * FROM items WHERE deleted = 0 AND trashed > 0"
            args = ()
            if before is not None:
                sql += " AND trashed < ?"
                args = (before,)
            return self.delete_tree([self._row(row) for row in self.db.execute(sql, args)], cascade=True)

    def delete_tree(self, roots, cascade):
        with self.lock:
            pending = list(roots)
            seen = {}
            while pending:
                item = pending.pop()
                item_id = item["id"]
                if item_id in seen:
                    continue
                seen[item_id] = item
                if cascade:
                    pending.extend(self._row(row) for row in self.db.execute(
                        "SELECT * FROM items WHERE parent = ?", (item_id,),
                    ))
            seq = self._next_seq()
            with self.db:
                for item in seen.values():
                    if item["deleted"]:
                        continue
                    self.db.execute(
                        "UPDATE items SET deleted = 1, updated_at = ?, device = 'laptop', "
                        "seq = ?, dirty = 1 WHERE id = ?",
                        (max(now_ms(), item["updated_at"] + 1), seq, item["id"]),
                    )
                    seq += 1
            for item in seen.values():
                self._drop_content(dict(item, deleted=True))
            count = sum(not item["deleted"] for item in seen.values())
            if count:
                self.cond.notify_all()
            return count

    def dirty(self):
        """Local rows not yet pushed to the cloud."""
        with self.lock:
            return [self._row(r) for r in self.db.execute("SELECT * FROM items WHERE dirty = 1")]

    def mark_clean(self, items):
        """Clear the dirty flag, but only for rows that weren't edited again since `items`
        (a snapshot from dirty()) was read - avoids losing a concurrent local edit."""
        with self.lock:
            for it in items:
                cur = self.db.execute(
                    "SELECT updated_at FROM items WHERE id = ?", (it["id"],)
                ).fetchone()
                if cur and cur["updated_at"] == it["updated_at"]:
                    self.db.execute("UPDATE items SET dirty = 0 WHERE id = ?", (it["id"],))
            self.db.commit()

    def get(self, item_id):
        with self.lock:
            row = self.db.execute("SELECT * FROM items WHERE id = ?", (item_id,)).fetchone()
        return self._row(row) if row else None

    def range(self, date_from, date_to, kinds, text=None):
        q = "SELECT * FROM items WHERE deleted = 0 AND date >= ? AND date <= ?"
        args = [date_from, date_to]
        kinds = kinds or list(PANEL_KINDS)
        if kinds:
            q += " AND kind IN (%s)" % ", ".join("?" for _ in kinds)
            args += kinds
        q += " ORDER BY date, COALESCE(start_time, '99:99'), updated_at"
        with self.lock:
            rows = [item for r in self.db.execute(q, args) if self.visible(item := self._row(r))]
        if text:
            # in Python: SQLite's LIKE/lower() ignore case only for ASCII, not Cyrillic
            needle = text.casefold()
            rows = [r for r in rows if needle in (r["title"] + "\n" + r["body"]).casefold()]
        return rows

    def notes(self):
        with self.lock:
            rows = self.db.execute(
                "SELECT * FROM items WHERE deleted = 0 AND kind = 'note' ORDER BY updated_at DESC"
            )
            return [item for r in rows if self.visible(item := self._row(r))]

    def create(self, item, repeat=None):
        """Store a new item; repeat={"unit","count"} makes a series of count occurrences."""
        if repeat and item["date"]:
            unit = repeat.get("unit")
            if unit not in MAX_REPEAT:
                raise ValueError("repeat.unit must be day, week or month")
            count = max(1, min(int(repeat.get("count") or 1), MAX_REPEAT[unit]))
            if count > 1:
                series = str(uuid.uuid4())
                for i in range(count):
                    occ = dict(item, series=series, date=shift_date(item["date"], unit, i))
                    if i:
                        occ["id"] = str(uuid.uuid4())
                    self.upsert(occ)
                return self.get(item["id"])
        self.upsert(item)
        return self.get(item["id"])

    def carry_over_tasks(self, today):
        """Unfinished one-off tasks from past days move to today. Returns how many moved."""
        with self.lock:
            rows = self.db.execute(
                "SELECT * FROM items WHERE kind = 'task' AND deleted = 0 AND trashed = 0 AND done = 0 "
                "AND series IS NULL AND date < ?", (today,)).fetchall()
            stamp = now_ms()
            for r in rows:
                it = self._row(r)
                it.update(date=today, updated_at=max(stamp, it["updated_at"] + 1), device="laptop")
                self.upsert(Store.normalize(it, "laptop"))
        return len(rows)

    def series_items(self, series):
        with self.lock:
            rows = self.db.execute("SELECT * FROM items WHERE series = ? AND deleted = 0", (series,))
            return [self._row(r) for r in rows]

    def get_meta(self, key, default=None):
        with self.lock:
            row = self.db.execute("SELECT value FROM meta WHERE key = ?", (key,)).fetchone()
        return row[0] if row else default

    def set_meta(self, key, value):
        with self.lock:
            self.db.execute("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", (key, value))
            self.db.commit()

    def since(self, seq):
        with self.lock:
            rows = self.db.execute("SELECT * FROM items WHERE seq > ? ORDER BY seq", (seq,))
            return [self._row(r) for r in rows]


def ensure_inbox(store):
    """The shared "Входящие" folder (fixed id, so devices never duplicate it). Returns it."""
    with store.lock:
        cur = store.get(INBOX_ID)
        if cur and not cur["deleted"]:
            return cur
        item = Store.normalize({"id": INBOX_ID, "kind": "folder", "title": INBOX_TITLE,
                                "updated_at": max(now_ms(), cur["updated_at"] + 1 if cur else 0)}, "laptop")
        store.upsert(item)
        return store.get(INBOX_ID)


def download_dir():
    """Where "Сохранить в Загрузки" puts files (tests override this)."""
    home = Path.home()
    try:
        out = subprocess.run(["xdg-user-dir", "DOWNLOAD"], capture_output=True, text=True,
                             timeout=5).stdout.strip()
        if out and Path(out) != home and Path(out).is_dir():
            return Path(out)
    except (OSError, subprocess.SubprocessError):
        pass
    for name in ("Загрузки", "Downloads"):
        if (home / name).is_dir():
            return home / name
    path = home / "Downloads"
    path.mkdir(parents=True, exist_ok=True)
    return path


def copy_unique(directory, name, source):
    """Write `source` (file object) as directory/name; on a clash use "name (2).ext", "(3)"..."""
    stem, ext = os.path.splitext(name)
    n = 1
    while True:
        target = directory / (name if n == 1 else "%s (%d)%s" % (stem, n, ext))
        try:
            fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        except FileExistsError:
            n += 1
            continue
        with os.fdopen(fd, "wb") as out:
            shutil.copyfileobj(source, out, CHUNK)
        return target


def safe_name(title, fallback):
    name = str(title or "").replace("/", "_").replace("\x00", "").strip()[:120].strip()
    return fallback if not name or set(name) == {"."} else name


def gui_env():
    """Environment for GUI helpers (zenity, xdg-open). The service starts with the user manager,
    before Hyprland exports WAYLAND_DISPLAY/DISPLAY, so read the current values from systemd."""
    env = dict(os.environ)
    try:
        out = subprocess.run(["systemctl", "--user", "show-environment"], capture_output=True,
                             text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return env
    for line in out.splitlines():
        key, _, value = line.partition("=")
        if key in ("WAYLAND_DISPLAY", "DISPLAY", "XDG_CURRENT_DESKTOP", "HYPRLAND_INSTANCE_SIGNATURE",
                   "XDG_SESSION_TYPE", "GTK_USE_PORTAL") and value:
            env[key] = value
    return env


def desktop_notify(title, body):
    """notify-send for new incoming files (tests replace this)."""
    try:
        subprocess.run(["notify-send", "-a", "Planner", title, body], check=False, timeout=10,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except (OSError, subprocess.SubprocessError):
        pass


class RawReply:
    """Binary reply of a panel endpoint (image bytes), sent as-is by _send."""
    def __init__(self, ctype, data):
        self.ctype = ctype
        self.data = data


RAW_TYPES = {"png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif",
             "webp": "image/webp", "bmp": "image/bmp"}
MAX_RAW = 30 * 1024 * 1024


class PanelError(ValueError):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


def pdf_pages(path):
    if not shutil.which("pdfinfo"):
        raise PanelError(501, "pdfinfo не установлен")
    try:
        out = subprocess.run(["pdfinfo", str(path)], capture_output=True, text=True, timeout=30,
                             stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired as exc:
        raise PanelError(504, "pdfinfo: время вышло") from exc
    for line in out.stdout.splitlines():
        if line.startswith("Pages:"):
            return int(line.split()[1])
    raise PanelError(422, "Не удалось прочитать PDF")


def pdf_page(file_id, path, n, width):
    """PNG of page n, cached in DATA_DIR/preview-cache/<id>/<n>-<width>.png."""
    if not shutil.which("pdftoppm"):
        raise PanelError(501, "pdftoppm не установлен")
    cache = DATA_DIR / "preview-cache" / file_id
    target = cache / ("%d-%d.png" % (n, width))
    if target.is_file():
        return target.read_bytes()
    cache.mkdir(parents=True, exist_ok=True, mode=0o700)
    with tempfile.TemporaryDirectory(dir=cache) as tmp:
        try:
            subprocess.run(["pdftoppm", "-png", "-f", str(n), "-l", str(n), "-scale-to-x", str(width),
                            "-scale-to-y", "-1", str(path), tmp + "/p"], capture_output=True,
                           timeout=30, stdin=subprocess.DEVNULL)
        except subprocess.TimeoutExpired as exc:
            raise PanelError(504, "Страница рендерится слишком долго") from exc
        made = sorted(Path(tmp).glob("p-*.png"))
        if not made:
            raise PanelError(404, "Нет такой страницы")
        data = made[0].read_bytes()
        os.replace(made[0], target)
    return data


def convert_pdf(data, ext):
    """Any supported file -> PDF bytes. A PDF comes back as is; unknown extensions are
    converted as UTF-8 text when they decode as text, otherwise refused with 415."""
    ext = (ext or "").lower()
    if not CONVERT_EXT_RE.fullmatch(ext):
        ext = ""
    if ext == "pdf" and data.startswith(b"%PDF"):
        return data
    infilter = []
    if ext not in CONVERT_DIRECT:
        if b"\x00" in data:
            raise PanelError(415, NOT_CONVERTIBLE)
        try:
            data.decode("utf-8")
        except UnicodeDecodeError as exc:
            raise PanelError(415, NOT_CONVERTIBLE) from exc
        ext = "txt"
        infilter = ["--infilter=Text (encoded):UTF8"]
    soffice = shutil.which("soffice") or shutil.which("libreoffice")
    if not soffice:
        raise PanelError(501, "convert unavailable")
    if not CONVERT_LOCK.acquire(timeout=30):
        raise PanelError(503, "converter busy")
    try:
        with tempfile.TemporaryDirectory(dir="/dev/shm" if os.path.isdir("/dev/shm") else None,
                                         prefix="plannerconv-") as directory:
            tmp = Path(directory)
            src = tmp / ("in." + ext)
            src.write_bytes(data)
            subprocess.run([soffice, "--headless", "--norestore",
                            "-env:UserInstallation=" + (tmp / "profile").as_uri(), *infilter,
                            "--convert-to", "pdf", "--outdir", directory, str(src)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=90, check=True, env=dict(os.environ, HOME=directory))
            return (tmp / "in.pdf").read_bytes()
    except (OSError, subprocess.SubprocessError) as exc:
        raise PanelError(502, "conversion failed") from exc
    finally:
        CONVERT_LOCK.release()


class Handler(BaseHTTPRequestHandler):
    server_version = "plannerd/%d" % VERSION
    store = None
    config = None
    cloud = None  # the running CloudSync, if enabled
    trust_loopback = True  # off in server mode: the reverse proxy connects from loopback
    # Server mode: accept only end-to-end encrypted items (with a "blob"). Anything that would
    # store content in the clear on the server - quick add, a plain item - is refused.
    require_blob = False
    NEED_BLOB = "server mode stores only end-to-end encrypted items (blob); pair with a key"

    def log_message(self, fmt, *args):
        if os.environ.get("PLANNER_DEBUG"):
            super().log_message(fmt, *args)

    def _send(self, code, payload):
        if isinstance(payload, RawReply):
            self.send_response(code)
            self.send_header("Content-Type", payload.ctype)
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Content-Length", str(len(payload.data)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(payload.data)
            return
        body = json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _authorized(self):
        if self.trust_loopback and self.client_address[0] in ("127.0.0.1", "::1"):
            return True
        auth = self.headers.get("Authorization", "")
        return secrets.compare_digest(auth, "Bearer " + self.config["token"])

    def _json_body(self):
        length = int(self.headers.get("Content-Length") or 0)
        if not 0 <= length <= 5_000_000:
            raise ValueError("body too large")
        return json.loads(self.rfile.read(length) or b"{}")

    def _dispatch(self, method):
        url = urlparse(self.path)
        parts = [p for p in url.path.split("/") if p]
        if parts == ["api", "ping"]:
            return self._send(200, {"name": self.config["name"], "version": VERSION})
        if not self._authorized():
            return self._send(401, {"error": "unauthorized"})
        if method == "GET" and parts == ["api", "wait"]:
            # Long poll. This thread does no socket I/O while it waits, so Handler.timeout
            # (an idle recv/send timeout, 60 s) cannot cut a wait of at most 50 s short.
            try:
                qs = parse_qs(url.query)
                since = int(qs.get("since", [""])[0])
                timeout = max(1, min(int(qs.get("timeout", [WAIT_DEFAULT])[0]), WAIT_MAX))
                if since < 0:
                    raise ValueError
            except ValueError:
                return self._send(400, {"error": "since and timeout must be integers"})
            seq, changed = self.store.wait_for_change(since, timeout)
            return self._send(200, {"seq": seq, "changed": changed})
        if method == "POST" and parts == ["api", "cloud", "sync"]:
            # Panel button: plain loopback HTTP only (not the TLS port, not the server mode).
            if (self.client_address[0] not in ("127.0.0.1", "::1") or not self.trust_loopback
                    or isinstance(self.connection, ssl.SSLSocket)):
                return self._send(403, {"ok": False, "error": "local only"})
            if self.cloud is None:
                return self._send(409, {"ok": False, "error": "cloud off"})
            result = self.cloud.sync_now()
            return self._send(200 if result["ok"] else 502, result)
        try:
            panel_endpoint = (
                parts[:2] == ["api", "trash"]
                or (method == "GET" and parts in (["api", "tree"], ["api", "attachments"]))
                or (method == "POST" and parts in (["api", "folders"], ["api", "pick"], ["api", "pick-pdf"],
                                                   ["api", "import"]))
                or (method == "POST" and len(parts) == 4 and parts[:2] == ["api", "files"]
                    and parts[3] in ("open", "pdf", "save"))
                or (method == "GET" and len(parts) == 4 and parts[:2] == ["api", "files"]
                    and parts[3] in ("pdfinfo", "page", "raw"))
                or (method == "POST" and len(parts) == 4 and parts[:2] == ["api", "notes"]
                    and parts[3] == "save")
            )
            if panel_endpoint:
                if (self.require_blob or not self.trust_loopback
                        or self.client_address[0] not in ("127.0.0.1", "::1")
                        or isinstance(self.connection, ssl.SSLSocket)
                        or self.server.server_port != self.config.get("local_port", DEFAULT_LOCAL_PORT)):
                    return self._send(403, {"error": "local only"})
                if self.headers.get("Host") not in (
                    "127.0.0.1:%d" % self.server.server_port, "localhost:%d" % self.server.server_port
                ):
                    return self._send(403, {"error": "local only"})
                if method == "POST" and self.headers.get_content_type() != "application/json":
                    return self._send(415, {"error": "application/json required"})
                return self._send(200, self._panel(method, parts, parse_qs(url.query)))
            if method == "GET" and parts == ["api", "items"]:
                qs = parse_qs(url.query)
                date_from = qs.get("from", ["0000-01-01"])[0]
                date_to = qs.get("to", ["9999-12-31"])[0]
                kinds = [k for k in qs.get("kind", [""])[0].split(",") if k]
                text = qs.get("q", [""])[0].strip()
                return self._send(200, self.store.range(date_from, date_to, kinds, text))
            if len(parts) == 3 and parts[:2] == ["api", "files"] and method in ("PUT", "GET", "HEAD"):
                return self._file(method, parts[2])
            if method == "POST" and parts == ["api", "convert"]:
                return self._convert(parse_qs(url.query))
            if method == "GET" and parts == ["api", "notes"]:
                return self._send(200, self.store.notes())
            if method == "POST" and parts == ["api", "items"]:
                raw = self._json_body()
                if self.require_blob and not raw.get("blob"):
                    return self._send(400, {"error": self.NEED_BLOB})
                raw["updated_at"] = now_ms()
                repeat = raw.pop("repeat", None)
                item = Store.normalize(raw, "laptop")
                with self.store.lock:
                    current = self.store.get(item["id"])
                    if current:
                        repeat = None  # editing an existing item never fans out
                        if item["kind"] in ("note", "folder") and not item["blob"]:
                            item["updated_at"] = max(item["updated_at"], current["updated_at"] + 1)
                    if item["kind"] in ("note", "folder") and not item["deleted"]:
                        self.store.require_parent(item["parent"], ("folder",))
                    saved = self.store.create(item, repeat)
                return self._send(200, saved)
            if method == "POST" and parts == ["api", "quick"]:
                if self.require_blob:
                    return self._send(400, {"error": "quick add needs the text in the clear; "
                                                     "not available in server mode"})
                body = self._json_body()
                return self._send(200, quick_add(self.store, str(body.get("text") or ""), body.get("date")))
            if method == "POST" and len(parts) == 4 and parts[:2] == ["api", "series"] and parts[3] == "delete":
                with self.store.lock:
                    items = self.store.series_items(parts[2])
                    self.store.delete_tree(items, cascade=not self.require_blob)
                return self._send(200, {"deleted": len(items)})
            if method == "POST" and len(parts) == 4 and parts[:2] == ["api", "items"] and parts[3] == "delete":
                with self.store.lock:
                    cur = self.store.get(parts[2])
                    if not cur:
                        return self._send(404, {"error": "not found"})
                    count = self.store.delete_tree([cur], cascade=not self.require_blob)
                result = {"ok": True}
                if not self.require_blob:
                    result["deleted"] = max(1, count)
                return self._send(200, result)
            if method == "POST" and parts == ["api", "sync"]:
                body = self._json_body()
                since = int(body.get("since") or 0)
                changes = body.get("changes") or []
                # All or nothing: one plain item refuses the whole batch, nothing is stored.
                if self.require_blob and any(not (isinstance(c, dict) and c.get("blob")) for c in changes):
                    return self._send(400, {"error": self.NEED_BLOB})
                for raw in changes:
                    item = Store.normalize(raw, "phone")
                    self.store.upsert(item)
                return self._send(200, {
                    "seq": self.store.current_seq(),
                    "changes": self.store.since(since),
                })
        except PanelError as exc:
            return self._send(exc.status, {"error": str(exc)})
        except (ValueError, TypeError, json.JSONDecodeError) as exc:
            return self._send(400, {"error": str(exc)})
        return self._send(404, {"error": "not found"})

    def _panel(self, method, parts, qs):
        if parts[1] == "trash":
            return self._panel_trash(method, parts[2:])
        if method == "GET" and parts[1] == "files":
            return self._panel_file(parts[2], parts[3], qs)
        if method == "GET":
            with self.store.lock:
                if parts[1] == "attachments":
                    ids = dict.fromkeys(filter(None, qs.get("ids", [""])[0].split(",")))
                    return {key: self._sorted_files(self.store.children(key)) for key in ids}
                parent = qs.get("parent", [None])[0]
                path = []
                visited = set()
                folder_id = parent
                while folder_id is not None:
                    if folder_id in visited:
                        raise PanelError(409, "Цикл в пути папки")
                    visited.add(folder_id)
                    if folder_id == INBOX_ID:
                        ensure_inbox(self.store)
                    folder = self.store.get(folder_id)
                    if not folder or folder["deleted"] or folder["trashed"] or folder["kind"] != "folder":
                        raise PanelError(404, "Папка или запись не найдена")
                    path.append({"id": folder_id, "title": folder["title"]})
                    folder_id = folder["parent"]
                children = self.store.children(parent)
                return {"parent": parent, "path": path[::-1],
                        "folders": sorted((it for it in children if it["kind"] == "folder"),
                                          key=lambda it: (it["id"] != INBOX_ID, it["title"].casefold())),
                        "notes": [dict(it, name=self._note_name(it),
                                       size=len((it["body"] or "").encode("utf-8")))
                                  for it in children if it["kind"] == "note"],
                        "files": self._sorted_files(children)}

        body = self._json_body()
        if not isinstance(body, dict):
            raise ValueError("body must be an object")
        if parts[1] == "files":
            return self._panel_file(parts[2], parts[3])
        if parts[1] == "notes":
            return self._panel_note_save(parts[2])
        parent = body.get("parent") or None
        if parent is not None and not isinstance(parent, str):
            raise ValueError("bad parent")
        with self.store.lock:
            allowed = ("folder",) if parts[1] == "folders" else ("folder", "task", "event")
            self.store.require_parent(parent, allowed)
            if parts[1] == "folders":
                title = str(body.get("title") or "").strip()
                if not title:
                    raise ValueError("empty folder title")
                return self.store.create(Store.normalize(
                    {"kind": "folder", "title": title, "parent": parent}, "laptop"
                ))
        if parts[1] == "import":
            paths = body.get("paths")
            if not isinstance(paths, list) or not paths or not all(isinstance(p, str) for p in paths):
                raise ValueError("paths must be a non-empty list of strings")
            results = []
            for raw in paths:
                try:
                    if raw.startswith("file:"):
                        raw = unquote(urlsplit(raw).path)
                    path = Path(raw)
                    if not path.is_file():
                        raise PanelError(400, "Не обычный файл")
                    with path.open("rb") as source:
                        item = self._save_file(path.name, parent, source)
                    results.append({"path": raw, "ok": True, "item": item})
                except PanelError as exc:
                    results.append({"path": raw, "ok": False, "status": exc.status, "error": str(exc)})
                except OSError:
                    results.append({"path": raw, "ok": False, "status": 500,
                                    "error": "Не удалось прочитать файл"})
            return {"results": results}
        if parts[1] == "pick-pdf":
            path = self._zenity_pick("Файл для перевода в PDF")
            if path is None:
                return {"cancelled": True}
            try:
                with path.open("rb") as source:
                    data = source.read(MAX_CONVERT + 1)
            except OSError as exc:
                raise PanelError(500, "Не удалось прочитать файл") from exc
            if len(data) > MAX_CONVERT:
                raise PanelError(413, "Файл слишком большой для PDF (больше 30 МБ)")
            ext = path.suffix.lower().lstrip(".")
            pdf = self._cloud_pdf(data, ext) if self.cloud is not None else convert_pdf(data, ext)
            return self._save_file(path.stem + ".pdf", parent, io.BytesIO(pdf))
        path = self._zenity_pick("Прикрепить файл")
        if path is None:
            return {"cancelled": True}
        try:
            with path.open("rb") as source:
                return self._save_file(path.name, parent, source)
        except OSError as exc:
            raise PanelError(500, "Не удалось сохранить выбранный файл") from exc

    @staticmethod
    def _zenity_pick(title):
        """Path picked in zenity, or None when the dialog was cancelled."""
        try:
            picked = subprocess.run(["zenity", "--file-selection", "--title=" + title],
                                    capture_output=True, text=True, timeout=600, env=gui_env())
        except FileNotFoundError as exc:
            raise PanelError(404, "Файл или zenity не найден") from exc
        except subprocess.TimeoutExpired as exc:
            raise PanelError(408, "Время выбора файла истекло") from exc
        if picked.returncode == 1:
            return None
        if picked.returncode != 0 or not picked.stdout:
            raise PanelError(502, "Не удалось открыть окно выбора файла")
        path = Path(picked.stdout.removesuffix("\n"))
        if not path.is_file():
            raise PanelError(400, "Выберите обычный файл")
        return path

    def _panel_trash(self, method, parts):
        if method == "GET" and not parts:
            return {"items": self.store.trash_contents()}
        if method != "POST":
            raise PanelError(404, "Действие корзины не найдено")
        self._json_body()
        if parts == ["empty"]:
            return {"deleted": self.store.purge_trash()}
        if len(parts) != 2 or parts[1] not in ("move", "restore", "purge"):
            raise PanelError(404, "Действие корзины не найдено")
        item_id, action = parts
        with self.store.lock:
            item = self.store.get(unquote(item_id))
            if not item or item["deleted"] or item["id"] == INBOX_ID:
                raise PanelError(404, "Запись не найдена")
            if action == "move":
                if not item["trashed"]:
                    self.store.set_trashed(item, now_ms())
            elif item["trashed"]:
                if action == "restore":
                    self.store.set_trashed(item, 0)
                else:
                    return {"deleted": self.store.delete_tree([item], cascade=True)}
            return {"ok": True}

    @staticmethod
    def _note_name(note):
        return (note["title"] or "").strip() + ".md" if (note["title"] or "").strip() else "Без названия.md"

    def _panel_note_save(self, note_id):
        if not FILE_ID.fullmatch(note_id):
            raise ValueError("bad note id")
        note = self.store.get(note_id)
        if not note or note["kind"] != "note" or not self.store.visible(note):
            raise PanelError(404, "Заметка не найдена")
        name = safe_name(note["title"], "Без названия") + ".md"
        text = "# %s\n\n%s" % (note["title"] or "", note["body"] or "")
        try:
            target = copy_unique(download_dir(), name, io.BytesIO(text.encode("utf-8")))
        except OSError as exc:
            raise PanelError(500, "Не удалось сохранить заметку") from exc
        return {"ok": True, "path": str(target)}

    @staticmethod
    def _sorted_files(items):
        return sorted((it for it in items if it["kind"] == "file"),
                      key=lambda it: it["title"].casefold())

    def _save_file(self, title, parent, source):
        mime = mimetypes.guess_type(title)[0] or "application/octet-stream"
        item = Store.normalize({"kind": "file", "title": title, "parent": parent}, "laptop")
        directory = DATA_DIR / "files"
        directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        path = directory / item["id"]
        limit = MAX_FILE - FILE_CRYPTO_OVERHEAD if self.cloud else MAX_FILE
        size = 0
        try:
            with tempfile.NamedTemporaryFile(dir=directory) as tmp:
                while chunk := source.read(CHUNK):
                    size += len(chunk)
                    if size > limit:
                        raise PanelError(413, "Файл слишком большой")
                    tmp.write(chunk)
                tmp.flush()
                item["meta"] = Store._meta({"mime": mime, "size": size})
                with self.store.lock:
                    self.store.require_parent(parent, ("folder", "task", "event"))
                    os.link(tmp.name, path)
                    try:
                        self.store.upsert(item, uploaded=0)
                    except Exception:
                        path.unlink(missing_ok=True)
                        raise
                    return self.store.get(item["id"])
        except OSError as exc:
            raise PanelError(500, "Не удалось сохранить файл") from exc

    def _cloud_pdf(self, data, ext):
        from urllib.error import HTTPError, URLError
        try:
            return self.cloud.convert_pdf(data, ext)
        except HTTPError as exc:
            exc.close()
            if exc.code == 501:
                raise PanelError(501, "Перевод в PDF недоступен на сервере") from exc
            if exc.code == 415:
                raise PanelError(415, NOT_CONVERTIBLE) from exc
            if exc.code == 413:
                raise PanelError(413, "Файл слишком большой для PDF (больше 30 МБ)") from exc
            raise PanelError(502, "Облако вернуло ошибку %d" % exc.code) from exc
        except (URLError, OSError) as exc:  # includes timeouts
            raise PanelError(502, "Облако недоступно") from exc

    def _panel_file(self, file_id, action, qs=None):
        from urllib.error import HTTPError, URLError
        from cryptography.exceptions import InvalidTag

        if not FILE_ID.fullmatch(file_id):
            raise ValueError("bad file id")
        item = self.store.get(file_id)
        if not item or item["kind"] != "file" or not self.store.visible(item):
            raise PanelError(404, "Файл не найден")
        title = Path(item["title"]).name
        ext = Path(title).suffix.lower().lstrip(".")
        if title in ("", ".", "..") or "\x00" in title or len(title.encode("utf-8", "replace")) > 255:
            title = file_id + ("." + ext if ext in CONVERT_EXTS else "")
        if action == "pdf" and ext == "pdf":
            raise PanelError(400, "Это уже PDF")
        if action in ("pdfinfo", "page") and ext != "pdf":
            raise PanelError(400, "Это не PDF")
        if action == "raw" and ext not in RAW_TYPES:
            raise PanelError(400, "Предпросмотр только для изображений")
        path = DATA_DIR / "files" / file_id
        if not path.is_file():
            if self.cloud is None:
                raise PanelError(404, "Содержимое файла не найдено")
            try:
                data = self.cloud.download_file(file_id)
            except HTTPError as exc:
                exc.close()
                if exc.code == 404:
                    raise PanelError(404, "Содержимое файла не найдено") from exc
                raise PanelError(502, "Не удалось скачать файл") from exc
            except (URLError, OSError, InvalidTag, ValueError) as exc:
                raise PanelError(502, "Не удалось получить содержимое файла") from exc
            try:
                with self.store.lock:
                    current = self.store.get(file_id)
                    if not current or not self.store.visible(current):
                        raise PanelError(404, "Файл удалён")
                    if not path.is_file():
                        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                        with tempfile.NamedTemporaryFile(dir=path.parent) as tmp:
                            tmp.write(data)
                            tmp.flush()
                            os.link(tmp.name, path)
            except OSError as exc:
                raise PanelError(500, "Не удалось сохранить скачанный файл") from exc
        try:
            if action == "raw":
                if path.stat().st_size > MAX_RAW:
                    raise PanelError(413, "Изображение слишком большое")
                return RawReply(RAW_TYPES[ext], path.read_bytes())
            if action == "pdfinfo":
                return {"pages": pdf_pages(path)}
            if action == "page":
                try:
                    n = int(qs.get("n", ["1"])[0])
                    w = int(qs.get("w", ["900"])[0])
                except ValueError:
                    raise ValueError("n and w must be integers")
                if n < 1:
                    raise ValueError("n must be >= 1")
                return RawReply("image/png", pdf_page(file_id, path, n, max(200, min(2000, w))))
            if action == "save":
                with path.open("rb") as source:
                    target = copy_unique(download_dir(), safe_name(title, file_id), source)
                return {"ok": True, "path": str(target)}
            if action == "open":
                with self.store.lock:
                    if not path.is_file():
                        raise PanelError(404, "Файл удалён")
                    named = DATA_DIR / "opened-files" / file_id / title
                    named.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                    if self.cloud is not None:
                        self.cloud.track_file(file_id)
                    if not named.is_symlink() and not named.exists():
                        named.symlink_to(path)
                    subprocess.Popen(["xdg-open", str(named)], start_new_session=True, env=gui_env(),
                                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                     stderr=subprocess.DEVNULL)
                return {"ok": True}
            with path.open("rb") as source:
                data = source.read(MAX_CONVERT + 1)
            if len(data) > MAX_CONVERT:
                raise PanelError(413, "Документ слишком большой для PDF")
            if self.cloud is not None:
                pdf = self._cloud_pdf(data, ext)
            else:
                pdf = convert_pdf(data, ext)
            with self.store.lock:
                current = self.store.get(file_id)
                if not current or not self.store.visible(current):
                    raise PanelError(404, "Файл удалён")
                return self._save_file(Path(title).stem + ".pdf", current["parent"], io.BytesIO(pdf))
        except OSError as exc:
            raise PanelError(500, "Не удалось открыть файл") from exc

    def _file(self, method, file_id):
        if not FILE_ID.match(file_id):
            return self._send(400, {"error": "bad file id"})
        path = DATA_DIR / "files" / file_id
        if method == "PUT":
            raw_len = self.headers.get("Content-Length")
            if raw_len is None:
                self.close_connection = True
                return self._send(411, {"error": "Content-Length required"})
            try:
                length = int(raw_len)
                if length < 0:
                    raise ValueError
            except ValueError:
                self.close_connection = True
                return self._send(400, {"error": "bad Content-Length"})
            if length > MAX_FILE:
                self.close_connection = True  # body is not read
                return self._send(413, {"error": "file too large"})
            path.parent.mkdir(parents=True, exist_ok=True)
            tmp = path.parent / ("%s.%s.tmp" % (file_id, secrets.token_hex(4)))  # ids have no dots
            try:
                left = length
                with open(tmp, "wb") as f:
                    while left:
                        chunk = self.rfile.read(min(CHUNK, left))
                        if not chunk:
                            break
                        f.write(chunk)
                        left -= len(chunk)
                if left:
                    self.close_connection = True
                    return self._send(400, {"error": "body shorter than Content-Length"})
                with self.store.lock:
                    item = self.store.get(file_id)
                    if item and item["kind"] == "file" and item["deleted"]:
                        return self._send(404, {"error": "not found"})
                    os.replace(tmp, path)
            finally:
                tmp.unlink(missing_ok=True)
            return self._send(200, {"ok": True, "size": length})
        try:
            size = path.stat().st_size
        except OSError:
            return self._send(404, {"error": "not found"})
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(size))
        self.end_headers()
        if method == "GET":
            with open(path, "rb") as f:
                while True:
                    chunk = f.read(CHUNK)
                    if not chunk:
                        break
                    self.wfile.write(chunk)

    def _convert(self, qs):
        if qs.get("to", [""])[0] != "pdf":
            return self._send(400, {"error": "only to=pdf"})
        if not (shutil.which("soffice") or shutil.which("libreoffice")):
            return self._send(501, {"error": "convert unavailable"})
        try:
            length = int(self.headers.get("Content-Length") or -1)
        except ValueError:
            length = -1
        if length < 0:
            self.close_connection = True
            return self._send(411, {"error": "Content-Length required"})
        if length > MAX_CONVERT:
            self.close_connection = True
            return self._send(413, {"error": "document too large"})
        ext = os.path.splitext(self.headers.get("X-Filename") or "")[1].lstrip(".").lower()
        if not ext:
            ext = "docx"  # older clients sent no name for a .docx
        data = self.rfile.read(length)
        if len(data) < length:
            return self._send(400, {"error": "body shorter than Content-Length"})
        started = time.time()
        pdf = convert_pdf(data, ext)
        print("convert: %d bytes in, %d s" % (length, time.time() - started), flush=True)
        self.send_response(200)
        self.send_header("Content-Type", "application/pdf")
        self.send_header("Content-Length", str(len(pdf)))
        self.end_headers()
        self.wfile.write(pdf)

    def do_PUT(self):
        self._dispatch("PUT")

    def do_HEAD(self):
        self._dispatch("HEAD")

    def do_GET(self):
        self._dispatch("GET")

    def do_POST(self):
        before = self.store.current_seq()
        self._dispatch("POST")
        # a local write: let CloudSync push it now instead of on the next poll
        if self.cloud is not None and self.store.current_seq() != before:
            self.cloud.wake.set()


def quick_add(store, text, default_date=None):
    parsed = quickparse.parse(text, default_date)
    if not parsed["title"]:
        raise ValueError("пустое название")
    repeat = parsed.pop("repeat", None)
    parsed["updated_at"] = now_ms()
    item = store.create(Store.normalize(parsed, "laptop"), repeat)
    return {"item": item, "summary": quickparse.describe(dict(parsed, repeat=repeat))}


def notify(title, body="", urgency="normal"):
    subprocess.run(["notify-send", "-a", "Planner", "-i", "x-office-calendar", "-u", urgency, title, body], check=False)


def ensure_cert():
    """Self-signed certificate for the LAN port; phones pin its SHA-256 fingerprint."""
    cert, key = CONFIG_DIR / "cert.pem", CONFIG_DIR / "key.pem"
    if not (cert.exists() and key.exists()):
        CONFIG_DIR.mkdir(parents=True, exist_ok=True)
        subprocess.run([
            "openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
            "-nodes", "-days", "3650", "-subj", "/CN=plannerd",
            "-keyout", str(key), "-out", str(cert),
        ], check=True, capture_output=True)
        key.chmod(0o600)
    der = ssl.PEM_cert_to_DER_cert(cert.read_text())
    return cert, key, hashlib.sha256(der).hexdigest()


class Reminder(threading.Thread):
    """Desktop notifications for events with a reminder, checked every 30 s."""

    def __init__(self, store, notify=True):
        super().__init__(daemon=True)
        self.store = store
        self.notify = notify  # False on a headless server: only the daily task carry-over runs
        self.sent = set(json.loads(store.get_meta("reminded", "[]")))
        self._purge_day = None

    SUMMARY_HOUR = 8

    def daily(self, now):
        """Once per day: move unfinished tasks to today, then the morning summary (until noon)."""
        today = now.strftime("%Y-%m-%d")
        if self._purge_day != today:
            self.store.purge_trash(int(now.timestamp() * 1000) - TRASH_RETENTION_MS)
            self._purge_day = today
        if self.store.get_meta("carried") != today:
            moved = self.store.carry_over_tasks(today)
            self.store.set_meta("carried", today)
            if moved:
                print("carried %d task(s) to %s" % (moved, today), flush=True)
        if not self.notify:
            return
        if self.store.get_meta("summary") == today or not (self.SUMMARY_HOUR <= now.hour < 12):
            return
        self.store.set_meta("summary", today)
        items = self.store.range(today, today, ["event", "task"])
        events = [i for i in items if i["kind"] == "event"]
        tasks = [i for i in items if i["kind"] == "task" and not i["done"]]
        if not events and not tasks:
            return
        lines = ["%s %s" % (e["start_time"] or "весь день", e["title"] or e["body"].split("\n")[0]) for e in events]
        lines += ["☐ %s" % (t["title"] or t["body"].split("\n")[0]) for t in tasks]
        head = []
        if events:
            head.append("%d %s" % (len(events), "событие" if len(events) == 1 else ("события" if len(events) < 5 else "событий")))
        if tasks:
            head.append("%d %s" % (len(tasks), "задача" if len(tasks) == 1 else ("задачи" if len(tasks) < 5 else "задач")))
        notify("Сегодня: " + ", ".join(head), "\n".join(lines[:8]))

    def run(self):
        from datetime import datetime, timedelta
        while True:
            try:
                now = datetime.now()
                self.daily(now)
                if not self.notify:
                    time.sleep(30)
                    continue
                days = [(now + timedelta(days=d)).strftime("%Y-%m-%d") for d in (-1, 0, 1, 8)]
                for it in self.store.range(days[0], days[3], ["event"]):
                    if it["remind"] is None or not it["start_time"]:
                        continue
                    start = datetime.strptime(it["date"] + " " + it["start_time"], "%Y-%m-%d %H:%M")
                    fire = start - timedelta(minutes=it["remind"])
                    mark = "%s@%s %s" % (it["id"], it["date"], it["start_time"])
                    if mark in self.sent or not (fire <= now < start + timedelta(minutes=10)):
                        continue
                    body = "%s%s" % (it["start_time"], (" — " + it["body"]) if it["body"] else "")
                    notify(it["title"] or it["body"].split("\n")[0] or "Событие", body)
                    self.sent.add(mark)
                    self.store.set_meta("reminded", json.dumps(sorted(self.sent)[-500:]))
            except Exception as exc:
                print("reminder error: %s" % exc, file=sys.stderr, flush=True)
            time.sleep(30)


class CloudSync(threading.Thread):
    """Background bridge between the desktop's own (plaintext) local DB and the cloud
    plannerd: pushes locally dirty items up encrypted, pulls remote changes down and
    decrypts them. The cloud never sees anything but opaque blobs (see cloud_crypto.py)."""

    def __init__(self, store, cfg):
        super().__init__(daemon=True)
        self.store = store
        self.cfg = cfg
        cloud = cfg["cloud"]
        self.crypto = CloudCrypto(base64.b64decode(cloud["key"]))
        self.url = cloud["url"].rstrip("/")
        self.token = cloud["token"]
        self.interval = cloud.get("interval", 60)
        # signs this machine's changes; ties in updated_at are broken by it (default: the desktop)
        self.device = cloud.get("device") or "desktop"
        self.stop_event = threading.Event()
        self.lock = threading.Lock()  # one round at a time (background loop vs. panel button)
        self.wake = threading.Event()  # set by local writes and by the long-poll thread
        self.round_done = threading.Event()
        self.fail_delay = 0
        self._first_round_done = False  # the first sync after start never notifies
        self._incoming = {}  # file id -> {"notify": bool, "tries": int}, filled under self._incoming_lock
        self._incoming_lock = threading.Lock()
        self.wait_timeout = WAIT_DEFAULT
        # file id -> [mtime_ns, size, sha256] of the content the cloud is known to have
        self._known = json.loads(store.get_meta("file_state") or "{}")
        for opened in (DATA_DIR / "opened-files").glob("*"):  # opened before edits were tracked
            if (DATA_DIR / "files" / opened.name).is_file():
                self.track_file(opened.name)

    def _post(self, path, body):
        import urllib.request
        req = urllib.request.Request(
            "%s/api/%s" % (self.url, path),
            data=json.dumps(body).encode(),
            headers={"Content-Type": "application/json", "Authorization": "Bearer " + self.token},
        )
        with urllib.request.urlopen(req, timeout=20) as r:
            return json.load(r)

    def _file_request(self, file_id, data=None):
        import urllib.request
        if not FILE_ID.fullmatch(file_id):
            raise ValueError("bad file id")
        req = urllib.request.Request(
            "%s/api/files/%s" % (self.url, file_id), data=data,
            method="PUT" if data is not None else "GET",
            headers={"Content-Type": "application/octet-stream", "Authorization": "Bearer " + self.token},
        )
        return urllib.request.urlopen(req, timeout=60)

    def convert_pdf(self, data, ext):
        """Plain document bytes -> the cloud's /api/convert (same as the phone). Only the
        extension is sent as the file name."""
        import urllib.request
        req = urllib.request.Request(
            "%s/api/convert?to=pdf" % self.url, data=data, method="POST",
            headers={"Content-Type": "application/octet-stream", "X-Filename": "document." + ext,
                     "Authorization": "Bearer " + self.token})
        with urllib.request.urlopen(req, timeout=150) as response:
            return response.read(MAX_FILE + 1)[:MAX_FILE]

    def download_file(self, file_id, limit=None):
        with self._file_request(file_id) as response:
            if limit is not None and int(response.headers.get("Content-Length") or 0) > limit + FILE_CRYPTO_OVERHEAD:
                raise ValueError("file too large to prefetch")
            encrypted = response.read(MAX_FILE + 1)
        if not FILE_CRYPTO_OVERHEAD <= len(encrypted) <= MAX_FILE:
            raise ValueError("invalid encrypted file size")
        return self.crypto.decrypt_bytes(encrypted)

    def _upload_files(self):
        from urllib.error import HTTPError, URLError

        failed = 0
        for file_id in self.store.pending_files():
            try:
                with (DATA_DIR / "files" / file_id).open("rb") as source:
                    data = source.read(MAX_FILE - FILE_CRYPTO_OVERHEAD + 1)
                if len(data) > MAX_FILE - FILE_CRYPTO_OVERHEAD:
                    raise ValueError("file too large for encrypted upload")
                with self._file_request(file_id, self.crypto.encrypt_bytes(data)):
                    pass
                self.store.mark_uploaded(file_id)
            except HTTPError as exc:
                exc.close()
                failed += 1
            except (URLError, OSError, ValueError):
                failed += 1
        if failed:
            raise OSError("attachment upload pending: %d" % failed)

    # --- files edited on this machine (opened from the Cloud window and saved) ---

    @staticmethod
    def _content_state(path):
        """[mtime_ns, size, sha256], or None when the file is being written right now."""
        before = path.stat()
        digest = hashlib.sha256()
        with path.open("rb") as source:
            while chunk := source.read(CHUNK):
                digest.update(chunk)
        after = path.stat()
        if (before.st_mtime_ns, before.st_size) != (after.st_mtime_ns, after.st_size):
            return None
        return [after.st_mtime_ns, after.st_size, digest.hexdigest()]

    def track_file(self, file_id):
        """Remember the current content as the starting point; later edits are compared to it."""
        with self.store.lock:
            if file_id not in self._known:
                state = self._content_state(DATA_DIR / "files" / file_id)
                if state:
                    self._known[file_id] = state
                    self.store.set_meta("file_state", json.dumps(self._known))

    def forget_file(self, file_id):
        with self.store.lock:
            if self._known.pop(file_id, None):
                self.store.set_meta("file_state", json.dumps(self._known))

    def edited_files(self):
        """Ids of tracked files whose content on disk was touched and has settled since."""
        out = []
        for file_id in list(self._known):
            item = self.store.get(file_id)
            if not item or item["deleted"]:
                self.forget_file(file_id)
                continue
            path = DATA_DIR / "files" / file_id
            named = DATA_DIR / "opened-files" / file_id / Path(item["title"]).name
            try:
                # Editors that save via a temporary file replace our symlink with a real file.
                replaced = named.is_file() and not named.is_symlink()
                st = (named if replaced else path).stat()
                if time.time() - st.st_mtime < EDIT_SETTLE:
                    continue
                if replaced:
                    os.replace(named, path)
                    named.symlink_to(path)
                if [st.st_mtime_ns, st.st_size] != self._known[file_id][:2]:
                    out.append(file_id)
            except OSError:
                continue
        return out

    def _push_edited(self):
        """Upload changed content first, then update the record: other devices drop their
        cached copy when "sha" in the record changes, so the new bytes must already be there."""
        for file_id in self.edited_files():
            path = DATA_DIR / "files" / file_id
            state = self._content_state(path)
            if state is None:
                continue
            if state[2] != self._known[file_id][2]:
                if state[1] > MAX_FILE - FILE_CRYPTO_OVERHEAD:
                    print("edited file is too large for the cloud", file=sys.stderr, flush=True)
                else:
                    data = path.read_bytes()
                    if hashlib.sha256(data).hexdigest() != state[2]:
                        continue  # saved again meanwhile: next round
                    with self._file_request(file_id, self.crypto.encrypt_bytes(data)):
                        pass
                    shutil.rmtree(DATA_DIR / "preview-cache" / file_id, ignore_errors=True)
                    with self.store.lock:
                        item = self.store.get(file_id)
                        if not item or item["deleted"]:
                            continue
                        meta = dict(json.loads(item["meta"] or "{}"), size=state[1], sha=state[2])
                        self.store.upsert(dict(item, meta=Store._meta(meta), device="laptop",
                                               updated_at=max(now_ms(), item["updated_at"] + 1)), uploaded=1)
            with self.store.lock:
                self._known[file_id] = state
                self.store.set_meta("file_state", json.dumps(self._known))

    @staticmethod
    def _sha(item):
        return json.loads(item["meta"] or "{}").get("sha") if item else None

    def _to_wire(self, item):
        blob = self.crypto.encrypt({f: item.get(f) for f in BLOB_FIELDS})
        return {"id": item["id"], "kind": item["kind"], "updated_at": item["updated_at"],
                "deleted": item["deleted"], "device": self.device, "blob": blob}

    def _from_wire(self, w):
        payload = self.crypto.decrypt(w["blob"]) if w.get("blob") else {}
        return dict(payload, id=w["id"], kind=w["kind"], updated_at=w["updated_at"],
                    deleted=w.get("deleted", False), device=w.get("device") or "cloud")

    def _sync_once(self):
        edit_error = None
        try:
            self._push_edited()
        except OSError as exc:  # includes HTTP errors; the records below still sync
            edit_error = exc
        dirty = self.store.dirty()
        wire = [self._to_wire(it) for it in dirty]
        seq = self.cfg["cloud"].get("seq", 0)
        resp = self._post("sync", {"since": seq, "changes": wire})
        # Cloud database was recreated: its counter is behind ours, pull everything (the
        # dirty items above already went out in the call just made - same rule as the app).
        if int(resp.get("seq") or 0) < seq:
            resp = self._post("sync", {"since": 0, "changes": []})
        if dirty:
            self.store.mark_clean(dirty)
        pulled = resp.get("changes") or []
        fresh = []
        for w in pulled:
            item = Store.normalize(self._from_wire(w), "desktop")
            before = self.store.get(item["id"])
            stored = self.store.upsert(item, dirty=False)
            if stored and not before and self.store.visible(item) \
                    and item["kind"] == "file" and item["device"] not in ("laptop", "desktop"):
                fresh.append(item["id"])
            if stored and before and item["kind"] == "file" and self._sha(item) \
                    and self._sha(item) != self._sha(before):
                self.forget_file(item["id"])  # edited elsewhere: fetch the new content on demand
                (DATA_DIR / "files" / item["id"]).unlink(missing_ok=True)
                shutil.rmtree(DATA_DIR / "preview-cache" / item["id"], ignore_errors=True)
        if fresh:
            with self._incoming_lock:
                for file_id in fresh:
                    self._incoming[file_id] = {"notify": self._first_round_done, "tries": 0}
        self._first_round_done = True
        new_seq = resp.get("seq")
        if new_seq is not None and new_seq != seq:
            self.cfg["cloud"]["seq"] = new_seq
            save_config(self.cfg)
        self._upload_files()
        if edit_error:
            raise edit_error
        return len(dirty), len(pulled)

    def sync_now(self):
        """One immediate round for the panel button; the error text never carries URL or token."""
        result = self._sync_now()
        if result["ok"] and self._incoming:
            self.wake.set()  # the loop thread prefetches/notifies, not the panel request
        if not result["ok"]:
            print("panel sync failed: %s" % result["error"], file=sys.stderr, flush=True)
        return result

    def _sync_now(self):
        import urllib.error
        if not self.lock.acquire(timeout=20):
            return {"ok": False, "error": "busy"}
        try:
            pushed, pulled = self._sync_once()
            return {"ok": True, "pushed": pushed, "pulled": pulled}
        except urllib.error.HTTPError as exc:
            return {"ok": False, "error": "hub answered %d" % exc.code}
        except (urllib.error.URLError, OSError):
            return {"ok": False, "error": "hub unreachable"}
        except Exception as exc:
            return {"ok": False, "error": type(exc).__name__}
        finally:
            self.lock.release()

    def _in_cloud_folder(self, item):
        """True for inbox / "Облако" files, false for attachments of a task or event."""
        seen = set()
        parent = item["parent"]
        while parent is not None and parent != INBOX_ID:
            if parent in seen:
                return False
            seen.add(parent)
            node = self.store.get(parent)
            if not node or node["deleted"] or node.get("trashed") or node["kind"] != "folder":
                return False
            parent = node["parent"]
        return True

    def _process_incoming(self):
        """Prefetch small new files and notify. Runs outside self.lock (downloads can be slow).
        Content that is not in the cloud yet (the phone uploads after syncing the record)
        is retried on the next rounds. Returns True while something is left to retry."""
        with self._incoming_lock:
            todo = dict(self._incoming)
        names = []
        for file_id, state in todo.items():
            item = self.store.get(file_id)
            done = True
            if item and self.store.visible(item) and self._in_cloud_folder(item):
                path = DATA_DIR / "files" / file_id
                size = (json.loads(item["meta"]) if item["meta"] else {}).get("size") or 0
                if not path.is_file() and size <= PREFETCH_MAX:
                    try:
                        data = self.download_file(file_id, PREFETCH_MAX)
                        with self.store.lock:
                            cur = self.store.get(file_id)
                            if cur and self.store.visible(cur) and not path.is_file():
                                path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
                                with tempfile.NamedTemporaryFile(dir=path.parent) as tmp:
                                    tmp.write(data)
                                    tmp.flush()
                                    os.link(tmp.name, path)
                    except Exception:
                        state["tries"] += 1
                        done = state["tries"] >= 8
                if state["notify"] and not state.get("told"):
                    state["told"] = True
                    names.append(item["title"])
            with self._incoming_lock:
                if done:
                    self._incoming.pop(file_id, None)
                elif file_id in self._incoming:
                    self._incoming[file_id].update(state)
        if names:
            if len(names) == 1:
                desktop_notify("Planner: новый файл", names[0])
            else:
                desktop_notify("Planner: новые файлы", "%d новых файлов" % len(names))
        with self._incoming_lock:
            return bool(self._incoming)

    def _poll_loop(self):
        """Long-poll the cloud's /api/wait in its own thread (never under self.lock, so the
        panel button and the sync loop stay free) and wake the sync loop on a change."""
        import urllib.request
        failures = 0
        while not self.stop_event.is_set():
            since = int(self.cfg["cloud"].get("seq", 0))
            req = urllib.request.Request(
                "%s/api/wait?since=%d&timeout=%d" % (self.url, since, self.wait_timeout),
                headers={"Authorization": "Bearer " + self.token})
            try:
                with urllib.request.urlopen(req, timeout=self.wait_timeout + 15) as r:
                    answer = json.load(r)
                failures = 0
            except Exception:
                self.stop_event.wait(WAIT_BACKOFF[min(failures, len(WAIT_BACKOFF) - 1)])
                failures += 1
                continue
            if answer.get("changed"):
                self.round_done.clear()
                self.wake.set()
                self.round_done.wait(30)  # don't re-poll with a stale seq
                if self.fail_delay:
                    self.stop_event.wait(self.fail_delay)

    def run(self):
        threading.Thread(target=self._poll_loop, daemon=True).start()
        failures = 0
        while not self.stop_event.is_set():
            self.wake.clear()
            try:
                with self.lock:
                    self._sync_once()
                failures = self.fail_delay = 0
            except Exception as exc:
                print("cloud sync error: %s" % exc, file=sys.stderr, flush=True)
                self.fail_delay = WAIT_BACKOFF[min(failures, len(WAIT_BACKOFF) - 1)]
                failures += 1
            self.round_done.set()
            try:
                retry = self._process_incoming()
            except Exception as exc:
                print("cloud prefetch error: %s" % type(exc).__name__, file=sys.stderr, flush=True)
                retry = False
            if self.fail_delay:
                self.stop_event.wait(self.fail_delay)  # backoff; not cut short by local writes
            else:
                deadline = time.monotonic() + (3 if retry else self.interval)
                while (left := deadline - time.monotonic()) > 0:
                    if self.wake.wait(min(left, EDIT_POLL)) or self.edited_files():
                        break


def lan_addresses():
    """Private IPv4 addresses of real LAN interfaces (skips VPN tunnels and docker)."""
    import ipaddress
    import subprocess
    try:
        out = subprocess.run(["ip", "-j", "-4", "addr"], capture_output=True, text=True, check=True).stdout
        links = json.loads(out)
    except (OSError, subprocess.CalledProcessError, json.JSONDecodeError):
        return []
    skip = ("lo", "tun", "tap", "wg", "docker", "br-", "veth", "virbr", "hiddify", "singbox")
    addrs = []
    for link in links:
        name = link.get("ifname", "")
        if name.startswith(skip) or "UP" not in link.get("flags", []):
            continue
        for a in link.get("addr_info", []):
            ip = ipaddress.ip_address(a["local"])
            if ip.is_private and not ip.is_loopback and not ip.is_link_local:
                addrs.append(str(ip))
    return sorted(set(addrs))


class Advertiser(threading.Thread):
    """Publishes _planner._tcp over mDNS and re-publishes when the LAN address changes."""

    def __init__(self, cfg):
        super().__init__(daemon=True)
        self.cfg = cfg
        self.zc = None
        self.info = None
        self.addrs = None
        self.stop_event = threading.Event()

    def _publish(self, addrs):
        from zeroconf import ServiceInfo, Zeroconf
        self._unpublish()
        if not addrs:
            return
        self.info = ServiceInfo(
            "_planner._tcp.local.",
            "%s._planner._tcp.local." % self.cfg["name"],
            addresses=[socket.inet_aton(a) for a in addrs],
            port=self.cfg["port"],
            properties={"version": str(VERSION)},
            server="%s.local." % self.cfg["name"],
        )
        self.zc = Zeroconf(interfaces=addrs)
        self.zc.register_service(self.info)

    def _unpublish(self):
        if self.zc:
            try:
                self.zc.unregister_service(self.info)
                self.zc.close()
            except Exception:
                pass
        self.zc = self.info = None

    def run(self):
        try:
            import zeroconf  # noqa: F401
        except ImportError:
            print("zeroconf not installed; mDNS discovery disabled", file=sys.stderr)
            return
        while not self.stop_event.is_set():
            addrs = lan_addresses()
            if addrs != self.addrs:
                try:
                    self._publish(addrs)
                    self.addrs = addrs
                    print("mDNS: %s" % (", ".join(addrs) or "no LAN"), flush=True)
                except Exception as exc:
                    print("mDNS error: %s" % exc, file=sys.stderr, flush=True)
            self.stop_event.wait(15)
        self._unpublish()


def cmd_serve(args):
    cfg = load_config()
    Handler.config = cfg
    Handler.store = Store(DATA_DIR / "planner.db", opaque=bool(args.server))
    if args.server:
        return serve_behind_proxy(args.server)
    if args.local_only:
        return serve_local_only(cfg)
    cert, key, fingerprint = ensure_cert()
    ctx = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.load_cert_chain(cert, key)
    Handler.timeout = 60
    httpd = ThreadingHTTPServer(("0.0.0.0", cfg["port"]), Handler)
    # Handshake happens lazily in the handler thread, so a stalled client can't block accept().
    httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True, do_handshake_on_connect=False)
    def handle_error(request, client_address):
        # Plain-HTTP or wrong-certificate clients just fail the handshake; no traceback spam.
        exc = sys.exc_info()[1]
        if isinstance(exc, (ssl.SSLError, ConnectionError, TimeoutError)):
            return
        ThreadingHTTPServer.handle_error(httpd, request, client_address)
    httpd.handle_error = handle_error
    local = ThreadingHTTPServer(("127.0.0.1", cfg["local_port"]), Handler)
    threading.Thread(target=local.serve_forever, daemon=True).start()
    Reminder(Handler.store).start()
    if cfg.get("cloud", {}).get("enabled"):
        Handler.cloud = CloudSync(Handler.store, cfg)
        Handler.cloud.start()
    mdns = Advertiser(cfg)
    mdns.start()
    print("plannerd: https :%d (LAN), http 127.0.0.1:%d (panel), cert %s…"
          % (cfg["port"], cfg["local_port"], fingerprint[:16]), flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        mdns.stop_event.set()
        mdns.join(timeout=3)


def serve_local_only(cfg):
    """Loopback only: no LAN port (nothing to pair with on the network), no mDNS, no
    notify-send (headless). The data comes and goes through CloudSync."""
    Handler.timeout = 60
    httpd = ThreadingHTTPServer(("127.0.0.1", cfg["local_port"]), Handler)
    Reminder(Handler.store, notify=False).start()
    if cfg.get("cloud", {}).get("enabled"):
        Handler.cloud = CloudSync(Handler.store, cfg)
        Handler.cloud.start()
    else:
        print("cloud sync is off (no \"cloud\" in the config)", file=sys.stderr, flush=True)
    print("plannerd: local-only, http 127.0.0.1:%d" % cfg["local_port"], flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


def serve_behind_proxy(addr):
    host, _, port = addr.rpartition(":")
    if not host or not port.isdigit():
        print("--server expects HOST:PORT, e.g. 127.0.0.1:47212", file=sys.stderr)
        return 2
    Handler.trust_loopback = False
    Handler.require_blob = True
    Handler.timeout = 60
    httpd = ThreadingHTTPServer((host.strip("[]"), int(port)), Handler)
    # No Reminder here: dates live only inside the encrypted blob in cloud mode, so this
    # server can't compute carry-over or a summary, and has no desktop to notify anyway.
    print("plannerd: server mode, http %s:%s (token required, behind a TLS proxy)" % (host, port), flush=True)
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


def cmd_pair(args):
    import shutil
    import subprocess
    cfg = load_config()
    if args.url:
        # Server mode: the phone reaches a public HTTPS address with a CA-signed certificate,
        # so there is nothing to pin and no LAN hosts to try.
        payload = json.dumps({"planner": VERSION, "name": cfg["name"], "url": args.url.rstrip("/"),
                              "token": cfg["token"]}, separators=(",", ":"))
        if shutil.which("qrencode"):
            subprocess.run(["qrencode", "-t", "ansiutf8", "-m", "2", payload])
        print("\nОтсканируй QR в приложении Planner на телефоне.")
        print("Вручную: адрес %s, ключ %s" % (args.url.rstrip("/"), cfg["token"]))
        return 0
    addrs = lan_addresses()
    _, _, fingerprint = ensure_cert()
    payload = json.dumps({
        "planner": VERSION,
        "fp": fingerprint,
        "name": cfg["name"],
        "hosts": addrs,
        "port": cfg["port"],
        "token": cfg["token"],
    }, separators=(",", ":"))
    if shutil.which("qrencode"):
        subprocess.run(["qrencode", "-t", "ansiutf8", "-m", "2", payload])
    print("\nОтсканируй QR в приложении Planner на телефоне.")
    print("Вручную: адрес %s, порт %d, ключ %s" % (", ".join(addrs) or "?", cfg["port"], cfg["token"]))


def cmd_cloud_pair(args):
    """Pair a phone against the cloud plannerd, and arm this desktop's own CloudSync.

    The encryption key is generated and kept here, on the desktop - never on the server.
    --token is whatever `plannerd pair --url ...` printed when run once on the server
    (a manual, already-approved read of it; this command never talks to the server)."""
    import shutil
    import subprocess
    cfg = load_config()
    key_path = CONFIG_DIR / "cloud_key.json"
    if key_path.exists():
        key_b64 = json.loads(key_path.read_text())["key"]
    else:
        key_b64 = base64.b64encode(new_key()).decode()
        CONFIG_DIR.mkdir(parents=True, exist_ok=True)
        key_path.write_text(json.dumps({"key": key_b64, "created": now_ms()}))
        key_path.chmod(0o600)
    url = args.url.rstrip("/")
    cfg["cloud"] = {"url": url, "token": args.token, "key": key_b64,
                     "seq": cfg.get("cloud", {}).get("seq", 0), "enabled": True}
    save_config(cfg)
    payload = json.dumps({"planner": CLOUD_PAIR_VERSION, "name": cfg["name"], "url": url,
                          "token": args.token, "key": key_b64}, separators=(",", ":"))
    if shutil.which("qrencode"):
        subprocess.run(["qrencode", "-t", "ansiutf8", "-m", "2", payload])
    print("\nОтсканируй QR в приложении Planner на телефоне.")
    print("Или вставь вручную (экран сопряжения -> «Ввести вручную»):\n%s" % payload)
    print("\nПерезапусти plannerd, чтобы включилась фоновая синхронизация этого компьютера с облаком.")
    return 0


def cmd_add(args):
    """Quick add from the command line / Win+P window, via the running service when possible."""
    import urllib.error
    import urllib.request
    text = " ".join(args.text).strip()
    if not text:
        return 1
    cfg = load_config()
    req = urllib.request.Request(
        "http://127.0.0.1:%d/api/quick" % cfg["local_port"],
        data=json.dumps({"text": text}).encode(),
        headers={"Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=3) as r:
            res = json.load(r)
    except urllib.error.HTTPError as e:
        print("Ошибка: %s" % json.load(e).get("error"), file=sys.stderr)
        return 1
    except OSError:
        # Service is down: write straight to the database; it syncs once plannerd runs again.
        res = quick_add(Store(DATA_DIR / "planner.db"), text)
    print(res["summary"])
    return 0


def cmd_reset_token(args):
    path = CONFIG_DIR / "config.json"
    cfg = load_config()
    cfg["token"] = secrets.token_urlsafe(24)
    path.write_text(json.dumps(cfg, indent=2))
    (CONFIG_DIR / "cert.pem").unlink(missing_ok=True)
    (CONFIG_DIR / "key.pem").unlink(missing_ok=True)
    print("Новый ключ и сертификат созданы. Перезапусти службу и заново сопряги телефон.")


def main():
    p = argparse.ArgumentParser(prog="plannerd")
    sub = p.add_subparsers(dest="cmd")
    serve = sub.add_parser("serve", help="run the server (default)")
    serve.add_argument("--server", metavar="HOST:PORT",
                       help="server mode behind a TLS reverse proxy: plain HTTP here, token always required")
    serve.add_argument("--local-only", action="store_true",
                       help="headless copy for this machine only: http on 127.0.0.1, no LAN port, no mDNS")
    pair = sub.add_parser("pair", help="show pairing QR code")
    pair.add_argument("--url", help="public HTTPS address of a server-mode plannerd")
    cloud_pair = sub.add_parser("cloud-pair", help="pair a phone against the cloud, arm this desktop's cloud sync")
    cloud_pair.add_argument("--url", required=True, help="public HTTPS address of the server-mode plannerd")
    cloud_pair.add_argument("--token", required=True, help="token printed by `plannerd pair --url` on the server")
    sub.add_parser("reset-token", help="revoke all paired phones")
    add = sub.add_parser("add", help='quick add, e.g. plannerd add "завтра 18:00 занятие"')
    add.add_argument("text", nargs="+")
    args = p.parse_args()
    if args.cmd is None:
        args.server = None
        args.local_only = False
    sys.exit({"pair": cmd_pair, "cloud-pair": cmd_cloud_pair, "reset-token": cmd_reset_token,
              "add": cmd_add}.get(args.cmd, cmd_serve)(args))


if __name__ == "__main__":
    main()
