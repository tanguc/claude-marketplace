import ast
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from unittest import mock


BIN = Path(__file__).resolve().parents[1] / "bin"


def load_curl(name):
    path = BIN / name
    tree = ast.parse(path.read_text(), filename=str(path))
    function = next(node for node in tree.body
                    if isinstance(node, ast.FunctionDef) and node.name == "curl")
    namespace = {"json": json, "subprocess": subprocess,
                 "ADDR": "https://vault.example.invalid", "SKIP_VERIFY": False}
    exec(compile(ast.Module(body=[function], type_ignores=[]), str(path), "exec"), namespace)
    return namespace


class CurlContract:
    script = None

    def setUp(self):
        self.module = load_curl(self.script)
        self.curl = self.module["curl"]

    def call(self, method="GET", token=None, body=None, stdout='{"ok": true}'):
        with mock.patch.object(subprocess, "run", return_value=mock.Mock(stdout=stdout)) as run:
            result = self.curl(method, "secret/data/example", token=token, body=body)
        args, kwargs = run.call_args
        return args[0], kwargs, result

    def test_token_is_only_in_stdin(self):
        token = 'synthetic-token-with-"quotes"-and-\\slashes'
        argv, kwargs, result = self.call(token=token)
        self.assertNotIn(token, " ".join(argv))
        self.assertEqual(argv[-2:], ["--config", "-"])
        self.assertEqual(kwargs["input"], 'header = ' + json.dumps(f"X-Vault-Token: {token}") + "\n")
        self.assertEqual(result, {"ok": True})

    def test_approle_credentials_are_only_in_stdin(self):
        body = {"role_id": "synthetic-role", "secret_id": "synthetic-secret"}
        argv, kwargs, _ = self.call(method="POST", body=body)
        self.assertNotIn(body["role_id"], " ".join(argv))
        self.assertNotIn(body["secret_id"], " ".join(argv))
        line = next(line for line in kwargs["input"].splitlines() if line.startswith("data = "))
        self.assertEqual(json.loads(json.loads(line.removeprefix("data = "))), body)

    def test_payload_preserves_quotes_unicode_and_multiline_values(self):
        body = {"data": {"value": 'first\n"quoted"\\tail\né', "empty": ""}}
        argv, kwargs, _ = self.call(method="POST", token="synthetic-token", body=body)
        self.assertNotIn(json.dumps(body), argv)
        line = next(line for line in kwargs["input"].splitlines() if line.startswith("data = "))
        self.assertEqual(json.loads(json.loads(line.removeprefix("data = "))), body)
        self.assertIn('header = "Content-Type: application/json"', kwargs["input"])

    def test_methods_and_endpoint_are_unchanged(self):
        for method in ["GET", "POST", "LIST", "DELETE"]:
            with self.subTest(method=method):
                argv, _, _ = self.call(method=method)
                self.assertEqual(argv[argv.index("-X") + 1], method)
                self.assertIn("https://vault.example.invalid/v1/secret/data/example", argv)
                self.assertIn("-4", argv)
                self.assertNotIn("-k", argv)

    def test_tls_skip_remains_explicit(self):
        self.module["SKIP_VERIFY"] = True
        argv, _, _ = self.call()
        self.assertIn("-k", argv)

    def test_empty_object_is_still_a_payload(self):
        _, kwargs, _ = self.call(method="POST", body={})
        line = next(line for line in kwargs["input"].splitlines() if line.startswith("data = "))
        self.assertEqual(json.loads(json.loads(line.removeprefix("data = "))), {})

    def test_empty_response_preserves_existing_result(self):
        _, _, result = self.call(stdout="")
        self.assertEqual(result, {})

    def test_native_curl_stdin_round_trip(self):
        if shutil.which("curl") is None:
            self.fail("curl is required for the native configuration test")
        received = []

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                received.append((self.headers.get("X-Vault-Token"),
                                 self.headers.get("Content-Type"),
                                 json.loads(self.rfile.read(int(self.headers["Content-Length"])))))
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b'{"ok": true}')

            def log_message(self, *_args):
                pass

        server = HTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            self.module["ADDR"] = f"http://127.0.0.1:{server.server_port}"
            body = {"data": {"value": 'first\n"quoted"\\tail\né'}}
            token = 'synthetic-"quoted"-\\token'
            with tempfile.TemporaryDirectory() as home:
                env = {"HOME": home, "CURL_HOME": home, "XDG_CONFIG_HOME": home,
                       "NO_PROXY": "*", "no_proxy": "*", "ALL_PROXY": "", "all_proxy": "",
                       "HTTP_PROXY": "", "http_proxy": "", "HTTPS_PROXY": "", "https_proxy": ""}
                with mock.patch.dict(os.environ, env):
                    self.assertEqual(self.curl("POST", "secret/data/example", token, body), {"ok": True})
            self.assertEqual(received, [(token, "application/json", body)])
        finally:
            server.shutdown()
            thread.join(timeout=5)
            server.server_close()
            self.assertFalse(thread.is_alive(), "owned HTTP test thread did not stop")


class BaoCurlTests(CurlContract, unittest.TestCase):
    script = "bao-kv.py"


class EnrichCurlTests(CurlContract, unittest.TestCase):
    script = "enrich-secret.py"


if __name__ == "__main__":
    unittest.main()
