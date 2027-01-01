import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest


BIN = Path(__file__).resolve().parents[1] / "bin"
SESSION = "2e5d0011-8c31-43f9-8389-857f74369d64"
VALUE = "SYNTHETIC_SECRET_VALUE"
REF = "op://TestVault/TestItem/TestField"


class AuditTest(unittest.TestCase):
    def setUp(self):
        home = self.enterContext(tempfile.TemporaryDirectory())
        self.home = Path(home)
        self.state = self.home / ".local/state/op-toolkit"
        self.env = {"HOME": home, "PATH": os.environ["PATH"], "OP_TOOLKIT_AUDIT": "1",
                    "OP_TOOLKIT_CACHE_DIR": home, "OP_APPROLE_FILE": f"{home}/missing.age",
                    "BAO_ADDR": "https://example.invalid"}

    def run_audit(self, *args, data=None):
        return subprocess.run([sys.executable, "-I", str(BIN / "op_audit.py"), *args],
                              env=self.env, input=data, capture_output=True, text=True, check=True)

    def events(self):
        return [json.loads(line) for path in self.state.glob("*.jsonl")
                for line in path.read_text().splitlines()]

    def test_log_keeps_only_operation_and_pseudonymous_session(self):
        env_file = self.home / "session.env"
        self.env["CLAUDE_ENV_FILE"] = str(env_file)
        self.run_audit("hook", data=json.dumps({"hook_event_name": "SessionStart", "session_id": SESSION}))
        self.run_audit("hook", data=json.dumps({
            "hook_event_name": "PostToolUse", "session_id": SESSION, "agent_id": "subagent-id",
            "tool_name": "Bash", "tool_input": {"command": f'token="$(op read \'{REF}\')"'},
            "tool_response": {"stdout": VALUE}, "cwd": str(self.home),
        }))
        self.run_audit("hook", data=json.dumps({
            "hook_event_name": "PostToolUseFailure", "session_id": SESSION,
            "tool_name": "Bash", "tool_input": {"command": '/usr/local/bin/op vault list'},
            "error": VALUE,
        }))
        self.run_audit("hook", data=json.dumps({
            "hook_event_name": "PostToolUse", "tool_name": "Bash",
            "tool_input": {"command": f"printf '%s' 'op read {REF}'"},
        }))
        rows = self.events()
        self.assertEqual([x["action"] for x in rows], ["session", "op-read", "op-vault-list"])
        self.assertEqual(rows[1]["actor"], "subagent")
        self.assertEqual([x["outcome"] for x in rows[1:]], ["shell-ok", "shell-error"])
        self.assertEqual({x["session"] for x in rows}, {rows[0]["session"]})
        self.assertIn(rows[0]["session"], env_file.read_text())
        raw = json.dumps(rows)
        for forbidden in (VALUE, SESSION, REF, str(self.home), "subagent-id", "tool_response"):
            self.assertNotIn(forbidden, raw)
        self.assertEqual(stat.S_IMODE(self.state.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(next(self.state.iterdir()).stat().st_mode), 0o600)
        self.assertIn("op-read", self.run_audit("--days", "1", "--by-session").stdout)

    @unittest.skipUnless(shutil.which("jq"), "jq is required for cache lookups")
    def test_cached_reads_preserve_stdout_and_exit_code(self):
        (self.home / "TestVault.json").write_text(json.dumps([
            {"title": "TestItem", "fields": [{"label": "TestField", "value": VALUE}]},
        ]))
        self.env["OP_TOOLKIT_AUDIT_SESSION"] = "12ab34cd56ef7890"
        op_get = ["bash", str(BIN / "op-cache-get.sh"), "--no-refresh"]
        hit = subprocess.run([*op_get, REF], env=self.env, capture_output=True, text=True)
        miss = subprocess.run([*op_get, REF + "Missing"], env=self.env, capture_output=True, text=True)
        self.assertEqual((hit.returncode, hit.stdout, hit.stderr), (0, VALUE, ""))
        self.assertEqual((miss.returncode, miss.stdout), (1, ""))
        rows = self.events()
        self.assertEqual([(x["outcome"], x["cache"]) for x in rows], [("ok", "hit"), ("error", "miss")])
        self.assertEqual({x["session"] for x in rows}, {self.env["OP_TOOLKIT_AUDIT_SESSION"]})
        self.assertNotIn(VALUE, json.dumps(rows))
        self.assertNotIn(REF, json.dumps(rows))

    @unittest.skipUnless(shutil.which("jq"), "jq is required for cache lookups")
    def test_unsafe_audit_directory_does_not_break_a_lookup(self):
        self.state.parent.mkdir(parents=True)
        other = self.home / "other"
        other.mkdir()
        self.state.symlink_to(other, target_is_directory=True)
        (self.home / "TestVault.json").write_text(json.dumps([
            {"title": "TestItem", "fields": [{"label": "TestField", "value": VALUE}]},
        ]))
        result = subprocess.run(["bash", str(BIN / "op-cache-get.sh"), "--no-refresh", REF],
                                env=self.env, capture_output=True, text=True)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, VALUE, ""))
        self.assertEqual(list(other.iterdir()), [])

    def test_missing_approle_is_logged_without_path_or_field(self):
        result = subprocess.run([sys.executable, "-I", str(BIN / "bao-kv.py"), "get", "TestPath", "TestField"],
                                env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        row, = self.events()
        self.assertEqual((row["backend"], row["action"], row["outcome"]), ("openbao", "get", "error"))
        self.assertNotIn("TestPath", json.dumps(row))
        self.assertNotIn("TestField", json.dumps(row))

    def test_audit_can_be_disabled(self):
        self.env["OP_TOOLKIT_AUDIT"] = "0"
        self.run_audit("emit", "lookup", "1password", "0", "hit", "0", "live")
        self.assertFalse(self.state.exists())


if __name__ == "__main__":
    unittest.main()
