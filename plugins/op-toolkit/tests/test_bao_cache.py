import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import unquote, urlsplit


BIN = Path(__file__).resolve().parents[1] / "bin"
VALUE = 'line1\nline2\t"quoted" \\slash é'


class Server(HTTPServer):
    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.secrets = {"app": {"pass": VALUE, "empty": ""}, "dir/db": {"pass": "two"}, "dir/we ird[1]": {"f": "x"}}
        self.broken = {}
        self.connections = 0

    def get_request(self):
        self.connections += 1
        return super().get_request()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, code, body):
        data = json.dumps(body).encode() + b"\n"
        self.send_response(code)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_any(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        path = unquote(urlsplit(self.path).path).removeprefix("/v1/")
        secrets = self.server.secrets
        if path in self.server.broken:
            return self.reply(self.server.broken[path], {"errors": ["broken"]})
        if path == "sys/health":
            return self.reply(200, {"initialized": True})
        if path == "auth/approle/login":
            return self.reply(200, {"auth": {"client_token": "synthetic-token"}})
        if self.headers.get("X-Vault-Token") != "synthetic-token":
            return self.reply(403, {"errors": ["denied"]})
        kind, _, name = path.removeprefix("secret/").partition("/")
        if kind == "metadata" and self.command == "GET":
            prefix = name.rstrip("/") + "/" if name else ""
            rest = [k[len(prefix):] for k in secrets if k.startswith(prefix)]
            keys = sorted({r.split("/")[0] + ("/" if "/" in r else "") for r in rest})
            return self.reply(200 if keys else 404, {"data": {"keys": keys}})
        if self.command == "POST" and kind == "data":
            secrets[name] = json.loads(body)["data"]
        if self.command == "DELETE":
            secrets[name] = None
        if secrets.get(name) is None:
            return self.reply(404, {"data": {"data": None}})
        self.reply(200, {"data": {"data": secrets[name]}})

    do_GET = do_POST = do_DELETE = handle_any


@unittest.skipUnless(all(map(shutil.which, ("age", "age-keygen", "jq", "curl"))), "age, jq and curl are required")
class BaoCacheTest(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.cache = self.home / "cache/secrets.age"
        self.server = Server()
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        key = self.home / "id"
        subprocess.run(["age-keygen", "-o", key], capture_output=True, check=True)
        recipient = subprocess.run(["age-keygen", "-y", key], capture_output=True, text=True, check=True).stdout.strip()
        role = {"role_id": "r", "secret_id": "s"}
        subprocess.run(["age", "-r", recipient, "-o", self.home / "approle.age"], check=True, capture_output=True,
                       text=True, input=json.dumps({"automation": role, "ansible-controller": role}))
        config = self.home / ".config/op-toolkit"
        config.mkdir(parents=True)
        (config / "bao.env").write_text(f"BAO_ADDR=http://127.0.0.1:{self.server.server_port}\n")
        (self.home / "tmp").mkdir()
        self.env = {"HOME": str(self.home), "PATH": os.environ["PATH"], "TMPDIR": str(self.home / "tmp"),
                    "OP_TOOLKIT_AUDIT": "1", "BAO_CACHE_DIR": str(self.cache.parent), "BAO_AGE_IDENTITY": str(key),
                    "BAO_APPROLE_FILE": str(self.home / "approle.age"), "OP_AGE_IDENTITY": str(key),
                    "OP_APPROLE_FILE": str(self.home / "approle.age")}

    def run_tool(self, name, *args):
        runner = [sys.executable, "-I"] if name.endswith(".py") else ["bash"]
        return subprocess.run([*runner, str(BIN / name), *args], env=self.env, capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=60)

    def refresh(self, *args, code=0):
        result = self.run_tool("bao-cache-refresh.sh", *args)
        self.assertEqual(result.returncode, code, result.stderr)
        self.assertEqual(list((self.home / "tmp").iterdir()), [])
        self.assertEqual(sorted(p.name for p in self.cache.parent.iterdir()), ["secrets.age", "source"])
        return result

    def get(self, ref):
        return self.run_tool("op-cache-get.sh", ref)

    def test_refresh_and_read(self):
        self.server.secrets["gone"] = None
        self.refresh()
        self.assertEqual(stat.S_IMODE(self.cache.stat().st_mode), 0o600)
        self.assertEqual(self.get("bao://secret/app/pass").stdout, VALUE)
        self.assertEqual(self.get("bao://secret/dir/db/pass").stdout, "two")
        self.assertEqual(self.get("bao://secret/dir/we ird[1]/f").stdout, "x")
        empty = self.get("bao://secret/app/empty")
        self.assertEqual((empty.returncode, empty.stdout), (0, ""))
        # health, login, revoke and one per listing level or read pass, not one per secret
        self.assertLessEqual(self.server.connections, 7)

    def test_failed_refresh_keeps_the_previous_cache(self):
        self.refresh()
        before = self.cache.read_bytes()
        for path in ("secret/data/dir/db", "secret/metadata/dir", "auth/approle/login", "sys/health"):
            with self.subTest(path):
                self.server.broken = {path: 503}
                self.refresh(code=1)
                self.assertEqual(self.cache.read_bytes(), before)
        self.server.broken = {}
        self.server.secrets.clear()
        self.refresh(code=1)
        self.assertEqual(self.cache.read_bytes(), before)

    def test_timer_mode_only_refreshes_an_old_cache(self):
        self.refresh()
        before = self.cache.read_bytes()
        self.refresh("--if-older-than", "60")
        self.assertEqual(self.cache.read_bytes(), before)
        old = time.time() - 120
        os.utime(self.cache, (old, old))
        self.refresh("--if-older-than", "60")
        self.assertNotEqual(self.cache.read_bytes(), before)

    def test_miss_offers_names_but_no_values(self):
        self.refresh()
        typo, field = self.get("bao://secret/dir/bd/pass"), self.get("bao://secret/app/passwd")
        self.assertEqual((typo.returncode, typo.stdout, field.returncode, field.stdout), (1, "", 1, ""))
        self.assertIn("similar names: secret/dir/db", typo.stderr)
        self.assertIn("fields: empty, pass", field.stderr)
        self.assertNotIn("line1", typo.stderr + field.stderr)

    def test_put_and_rm_update_the_cache_without_a_refresh(self):
        self.refresh()
        old = time.time() - 120
        os.utime(self.cache, (old, old))
        put = self.run_tool("bao-kv.py", "put", "app", "pass=new")
        self.assertEqual((put.returncode, put.stderr), (0, ""))
        self.assertEqual(self.run_tool("bao-kv.py", "put", "fresh", "k=v").returncode, 0)
        self.assertEqual(self.get("bao://secret/app/pass").stdout, "new")
        self.assertEqual(self.get("bao://secret/app/empty").returncode, 0)
        self.assertEqual(self.get("bao://secret/fresh/k").stdout, "v")
        self.assertEqual(self.run_tool("bao-kv.py", "rm", "app").returncode, 0)
        self.assertEqual(self.get("bao://secret/app/pass").returncode, 1)
        self.assertEqual(self.get("bao://secret/dir/db/pass").stdout, "two")
        self.assertAlmostEqual(self.cache.stat().st_mtime, old, delta=1)

    def test_put_leaves_the_cache_of_another_server_alone(self):
        self.refresh()
        (self.cache.parent / "source").write_text("https://other.invalid secret\n")
        before = self.cache.read_bytes()
        self.assertEqual(self.run_tool("bao-kv.py", "put", "app", "pass=new").returncode, 0)
        self.assertEqual(self.cache.read_bytes(), before)

    def test_repeated_misses_share_a_scrambled_id(self):
        self.refresh()
        for ref in ("bao://secret/nope/a", "bao://secret/nope/a", "bao://secret/nope/b"):
            self.get(ref)
        state = self.home / ".local/state/op-toolkit"
        log = "".join(p.read_text() for p in state.glob("*.jsonl"))
        refs = [e["ref"] for e in map(json.loads, log.splitlines()) if e["action"] == "lookup"]
        self.assertEqual((refs[0] == refs[1], refs[0] == refs[2]), (True, False))
        self.assertNotIn("nope", log)
        self.assertEqual(stat.S_IMODE((state / "ref.key").stat().st_mode), 0o600)
        report = self.run_tool("op_audit.py", "--days", "1").stdout
        self.assertIn(f"{refs[0]}\tmiss\t2\t", report)
        self.assertEqual(self.run_tool("op_audit.py", "ref", "bao://secret/nope/a").stdout.strip(), refs[0])


if __name__ == "__main__":
    unittest.main()
