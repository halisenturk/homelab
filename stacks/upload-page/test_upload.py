"""python3 test_upload.py   Starts the page on a temporary folder and a free port; the running service is not touched."""
import json
import os
import pathlib
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.request

APP = pathlib.Path(__file__).resolve().parent / "app"
CODE = "only-for-this-test"


class Upload(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = pathlib.Path(tempfile.mkdtemp())
        cls.incoming = cls.root / "incoming"
        cls.incoming.mkdir()
        (cls.root / "code.txt").write_text(CODE)
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            cls.port = s.getsockname()[1]
        cls.server = subprocess.Popen([sys.executable, APP / "server.py"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env={
            **os.environ, "INCOMING": str(cls.incoming), "CODE_FILE": str(cls.root / "code.txt"), "PORT": str(cls.port)})
        for _ in range(50):
            try:
                urllib.request.urlopen(f"http://127.0.0.1:{cls.port}/", timeout=1).close()
                break
            except OSError:
                time.sleep(0.1)

    @classmethod
    def tearDownClass(cls):
        cls.server.kill()
        cls.server.wait()
        shutil.rmtree(cls.root)

    def ask(self, method, path, data=None, code=CODE, **headers):
        request = urllib.request.Request(f"http://127.0.0.1:{self.port}{path}", data=data, method=method, headers={"X-Code": code, **headers})
        try:
            with urllib.request.urlopen(request, timeout=8) as r:
                status, body = r.status, r.read()
        except urllib.error.HTTPError as e:
            status, body = e.code, e.read()
        except OSError:
            return 0, None
        return status, json.loads(body) if body[:1] == b"{" else body.decode()

    def stored(self, name):
        return next((p for p in self.incoming.glob(f"20*/{name}")), None)

    def test_wrong_code(self):
        self.assertEqual(self.ask("GET", "/state?id=" + "a" * 32 + "&size=1", code="x")[0], 403)
        self.assertEqual(self.ask("POST", "/piece?id=" + "a" * 32 + "&size=1", b"x", code="")[0], 403)
        self.assertEqual(self.ask("POST", "/k/wrong", b"x")[0], 403)

    def test_pieces_become_the_same_file(self):
        data, q = os.urandom(3000), "?id=" + "1" * 32 + "&size=3000&name=a.mov"
        self.assertEqual(self.ask("POST", "/piece" + q + "&offset=0", data[:1500]), (200, {"offset": 1500}))
        self.assertEqual(self.ask("POST", "/piece" + q + "&offset=0", data[:1500]), (409, {"offset": 1500}))     # a repeated piece is not added twice
        self.assertTrue(self.ask("POST", "/piece" + q + "&offset=1500", data[1500:])[1]["done"])
        self.assertEqual(self.stored("a.mov").read_bytes(), data)
        self.assertTrue(self.ask("GET", "/state" + q)[1]["done"])       # the answer was lost: do not send it all again

    def test_complete_but_not_moved(self):
        data = os.urandom(2000)
        (self.incoming / ".partial" / ("2" * 32 + ".part")).write_bytes(data)      # the server stopped at the worst moment
        self.assertTrue(self.ask("GET", "/state?id=" + "2" * 32 + "&size=2000&name=b.mov")[1]["done"])
        self.assertEqual(self.stored("b.mov").read_bytes(), data)
        again = self.ask("POST", "/piece?id=" + "3" * 32 + "&size=2000&name=c.mov&offset=0", data)
        self.assertTrue(again[1]["duplicate"])
        self.assertIsNone(self.stored("c.mov"))

    def test_a_name_cannot_leave_the_folder(self):
        self.ask("POST", "/piece?id=" + "4" * 32 + "&size=5&offset=0&name=..%2F..%2F..%2Fevil.sh", b"abcde")
        self.assertIsNotNone(self.stored("evil.sh"))
        self.assertFalse((self.root / "evil.sh").exists())
        self.assertTrue(self.ask("POST", "/piece?id=" + "5" * 32 + "&size=5&offset=0&name=" + "%C3%A9" * 300 + ".mov", b"12345")[1]["done"])

    def test_shortcut_with_two_files(self):
        b = "XX"
        form = b"".join(f'--{b}\r\nContent-Disposition: form-data; name="f"; filename="k.jpg"\r\n\r\n'.encode() + c + b"\r\n"
                        for c in (b"picture 1", b"picture 2")) + f"--{b}--\r\n".encode()
        status, text = self.ask("POST", f"/k/{CODE}", form, **{"Content-Type": f"multipart/form-data; boundary={b}"})
        self.assertEqual((status, text.count("✅")), (200, 2))
        self.assertEqual(self.stored("k_2.jpg").read_bytes(), b"picture 2")

    def test_bad_requests_do_not_stop_the_server(self):
        self.assertEqual(self.ask("GET", "/state?id=../../etc&size=1")[0], 400)
        self.ask("POST", "/piece?id=" + "6" * 32 + "&size=5&offset=0", b"x", **{"Content-Length": "abc"})
        self.assertEqual(self.ask("GET", "/")[0], 200)


if __name__ == "__main__":
    unittest.main()
