"""Phone → server upload page. Python standard library only.

Two ways in, both need the access code:
  - the web page: files travel in 8 MB pieces, so a lost connection continues where it stopped;
  - an iPhone shortcut: POST /k/<code>, one form with one or several files (the only way that keeps the original HEVC video).
With the code you can only drop files. There is no list, no download and no delete.
"""
import datetime
import hashlib
import hmac
import json
import mmap
import os
import re
import shutil
import threading
import time
import urllib.parse
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BASE = os.environ.get("INCOMING", "/incoming")
PARTIAL = os.path.join(BASE, ".partial")
HERE = os.path.dirname(os.path.abspath(__file__))
with open(os.environ.get("CODE_FILE", "/run/code.txt")) as f:
    CODE = f.read().strip()
if len(CODE) < 12:
    raise SystemExit("The access code is too short: use at least 12 random characters")
MAX_PIECE = 16 << 20
KEEP_FREE = 10 << 30         # always leave 10 GB on the disk
os.makedirs(PARTIAL, exist_ok=True)
locks, main_lock, finish_lock = {}, threading.Lock(), threading.Lock()
finished = {}                # id -> answer: if "done" is lost on the way, the phone must not send the whole file again


def digest(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while b := f.read(1 << 20):
            h.update(b)
    return h.digest()


def already_here(path):
    size, own = os.path.getsize(path), None
    for folder, sub, files in os.walk(BASE):
        sub[:] = [s for s in sub if not s.startswith(".")]
        for name in files:
            p = os.path.join(folder, name)
            try:
                if os.path.getsize(p) == size:      # cheap test first, the hash only for files of the same size
                    own = own or digest(path)
                    if digest(p) == own:
                        return True
            except FileNotFoundError:               # moved or deleted while we were looking
                pass
    return False


def store(part, name):
    """Move a complete file into today's folder. Same content already there: delete it and return None."""
    with finish_lock:
        if already_here(part):
            os.remove(part)
            return None
        name = re.sub(r"[^\w.\- ()]", "_", os.path.basename(name)).lstrip(".")
        stem, ext = os.path.splitext(name)
        stem, ext = stem[:80] or "file", ext[:10]
        day = os.path.join(BASE, datetime.date.today().isoformat())
        os.makedirs(day, exist_ok=True)
        path, k = os.path.join(day, stem + ext), 1
        while os.path.exists(path):
            k += 1
            path = os.path.join(day, f"{stem}_{k}{ext}")
        os.rename(part, path)
        return os.path.basename(path)


def finish(ident, part, name):
    """Called while the lock of this upload is held."""
    answer = {"done": True}
    if store(part, name) is None:
        answer["duplicate"] = True
    if len(finished) > 5000:
        finished.clear()
    finished[ident] = answer
    return answer


def lock_of(ident):
    with main_lock:
        return locks.setdefault(ident, threading.Lock())


def drop_old_partials():
    for name in os.listdir(PARTIAL):
        p = os.path.join(PARTIAL, name)
        try:
            if time.time() - os.path.getmtime(p) > 3 * 86400:
                os.remove(p)
        except OSError:
            pass


class Handler(BaseHTTPRequestHandler):
    timeout = 60

    def log_message(self, *args):       # the default log would write the shortcut's address, and the code is in it
        pass

    def answer(self, status, data, kind="application/json"):
        body = data if isinstance(data, bytes) else json.dumps(data).encode()
        self.send_response(status)
        for k, v in (("Content-Type", kind), ("Content-Length", str(len(body))), ("Cache-Control", "no-store"),
                     ("Referrer-Policy", "no-referrer"), ("X-Robots-Tag", "noindex")):
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def text(self, status, message):
        self.answer(status, message.encode(), "text/plain; charset=utf-8")

    def request_parts(self):
        """Check the code first, then the parameters. None = already answered."""
        if not hmac.compare_digest(self.headers.get("X-Code", "").encode(), CODE.encode()):
            return self.answer(403, {"error": "code"})
        query = {k: v[0] for k, v in urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query).items()}
        try:
            ident, size, offset = query["id"], int(query["size"]), int(query.get("offset", 0))
            if not re.fullmatch(r"[0-9a-f]{8,64}", ident) or size <= 0 or offset < 0:
                raise ValueError
        except (KeyError, ValueError):
            return self.answer(400, {"error": "request"})
        return ident, size, offset, query.get("name", "file"), os.path.join(PARTIAL, ident + ".part")

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/":
            with open(os.path.join(HERE, "index.html"), "rb") as f:
                return self.answer(200, f.read(), "text/html; charset=utf-8")
        if path != "/state":
            return self.answer(404, {"error": "not found"})
        if not (r := self.request_parts()):
            return
        ident, size, _, name, part = r
        with lock_of(ident):
            if ident in finished:
                return self.answer(200, {"offset": size, **finished[ident]})
            have = os.path.getsize(part) if os.path.exists(part) else 0
            # The last piece was written but the server stopped before moving the file: finish now, or the phone waits forever
            if have == size:
                return self.answer(200, {"offset": size, **finish(ident, part, name)})
        self.answer(200, {"offset": have})

    def do_POST(self):
        if self.path.startswith("/k/"):
            return self.shortcut()
        if not (r := self.request_parts()):
            return
        ident, size, offset, name, part = r
        try:
            n = int(self.headers.get("Content-Length", 0) or 0)
        except ValueError:
            return self.answer(400, {"error": "request"})
        if not 0 < n <= MAX_PIECE:
            return self.answer(413, {"error": "piece"})
        body = self.rfile.read(n)
        if len(body) != n:
            return
        with lock_of(ident):
            if ident in finished:
                return self.answer(200, finished[ident])
            have = os.path.getsize(part) if os.path.exists(part) else 0
            if offset != have or offset + n > size:
                return self.answer(409, {"offset": have})       # the phone and the server disagree: the server is right
            if offset == 0:
                drop_old_partials()
            if shutil.disk_usage(BASE).free - (size - offset) < KEEP_FREE:
                return self.answer(507, {"error": "disk"})
            with open(part, "ab") as f:
                f.write(body)
            if offset + n < size:
                return self.answer(200, {"offset": offset + n})
            self.answer(200, finish(ident, part, name))

    def read_exactly(self, n):
        while n > 0:
            b = self.rfile.read(min(1 << 20, n))
            if not b:
                raise OSError("connection cut")
            n -= len(b)
            yield b

    def body(self):
        if "chunked" in self.headers.get("Transfer-Encoding", "").lower():
            while n := int(self.rfile.readline(100).split(b";")[0].strip(), 16):
                yield from self.read_exactly(n)
                self.rfile.readline(10)
            while self.rfile.readline(1000).strip():
                pass
        else:
            yield from self.read_exactly(int(self.headers.get("Content-Length", 0) or 0))

    def shortcut(self):
        """The form goes to disk first and is cut up there: a video never has to fit in memory."""
        if not hmac.compare_digest(urllib.parse.unquote(self.path[3:]).encode(), CODE.encode()):
            return self.text(403, "❌ Wrong code")
        drop_old_partials()
        raw, results = os.path.join(PARTIAL, uuid.uuid4().hex + ".raw"), []
        try:
            total = 0
            with open(raw, "wb") as f:
                for b in self.body():
                    total += len(b)
                    if shutil.disk_usage(BASE).free < KEEP_FREE:
                        return self.text(507, "❌ No space left on the server")
                    f.write(b)
            m = re.search(r'boundary="?([^";]+)', self.headers.get("Content-Type", ""))
            if not total or not m:
                return self.text(400, "❌ No file arrived")
            border = b"\r\n--" + m[1].encode()
            with open(raw, "rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as mm:
                a = mm.find(border[2:])
                while a >= 0:
                    a = mm.find(b"\r\n", a + 2)
                    start = mm.find(b"\r\n\r\n", a) if a >= 0 else -1
                    if start < 0:
                        break
                    end = mm.find(border, start + 4)
                    if end < 0:
                        raise OSError("incomplete form")
                    name = re.search(r'filename="([^"]*)"', mm[a:start].decode("utf-8", "replace"))
                    if name and end > start + 4:
                        part = os.path.join(PARTIAL, uuid.uuid4().hex + ".part")
                        with open(part, "wb") as out:
                            for x in range(start + 4, end, 1 << 20):
                                out.write(mm[x:min(x + (1 << 20), end)])
                        stored = store(part, name[1] or "file")
                        results.append(f"✅ {stored}" if stored else f"☑️ Already here: {name[1]}")
                    a = end
            self.text(200 if results else 400, "\n".join(results) or "❌ No file arrived")
        except (OSError, ValueError) as e:
            print("shortcut error:", type(e).__name__, e, flush=True)
            self.text(500, "❌ Not sent, please try again")
        finally:
            if os.path.exists(raw):
                os.remove(raw)


if __name__ == "__main__":
    ThreadingHTTPServer((os.environ.get("HOST", "127.0.0.1"), int(os.environ.get("PORT", 8790))), Handler).serve_forever()
