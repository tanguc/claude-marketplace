#!/usr/bin/env python3
import argparse
from collections import Counter
from datetime import datetime, timedelta, timezone
import fcntl
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import stat
import sys


BACKENDS = {"1password", "openbao", "unknown"}
ACTIONS = {
    "lookup", "alias-lookup", "attachment", "refresh", "scheduled-refresh", "clear", "create", "edit", "delete",
    "get", "list", "tree", "put", "rm", "session", "op-read", "op-run",
    "op-inject", "op-item-get", "op-item-list", "op-item-create", "op-item-edit",
    "op-item-delete", "op-document-get", "op-document-create",
    "op-document-delete", "op-vault-list",
}
OUTCOMES = {"ok", "error", "timeout", "dry-run", "skipped", "shell-ok", "shell-error", "started"}
CACHES = {"-", "hit", "miss", "stale", "refresh"}
SOURCES = {"standalone", "plugin", "source", "other", "harness"}
ID = re.compile(r"[0-9a-f]{16}")
REF_ID = re.compile(r"[0-9a-f]{12}")
UUID = re.compile(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", re.I)
DIRECT_OP = re.compile(
    r"(?:^[ \t]*|[;|&(`][ \t]*|\b(?:then|do)[ \t]+)"
    r"(?:(?:command|exec|env)[ \t]+)?(?:[A-Za-z_]\w*=\S+[ \t]+)*"
    r"[\"']?(?:[^\s\"';|&()]+/)?op[\"']?[ \t]+"
    r"(read|run|inject|item[ \t]+(?:get|list|create|edit|delete)|"
    r"document[ \t]+(?:get|create|delete)|vault[ \t]+list)(?=$|[\s;|&)])",
    re.M,
)


def enabled():
    toggle = os.environ.get("OP_TOOLKIT_AUDIT")
    if toggle:
        return toggle == "1"
    return (Path.home() / ".config/op-toolkit/audit.enabled").is_file()


def state_dir():
    return Path.home() / ".local/state/op-toolkit"


def private(fd, kind):
    info = os.fstat(fd)
    if not kind(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise PermissionError("audit storage is not private")
    if kind is stat.S_ISREG and info.st_nlink != 1:
        raise PermissionError("audit file has multiple links")


def open_private(name, writing=False):
    directory = state_dir()
    if writing:
        directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    parent = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        private(parent, stat.S_ISDIR)
        flags = os.O_RDWR | os.O_APPEND | os.O_CREAT if writing else os.O_RDONLY
        fd = os.open(name, flags | os.O_NOFOLLOW | os.O_NONBLOCK,
                     0o600, dir_fd=parent)
        try:
            private(fd, stat.S_ISREG)
        except BaseException:
            os.close(fd)
            raise
        return fd
    finally:
        os.close(parent)


def open_day(day, writing=False):
    return open_private(day.isoformat() + ".jsonl", writing)


def ref_id(ref):
    # names are guessable, so a plain hash would give them away. the key never leaves this machine
    fd = open_private("ref.key", writing=True)
    with os.fdopen(fd, "r+b", buffering=0) as f:
        fcntl.flock(f, fcntl.LOCK_EX)
        key = f.read()
        if len(key) != 32:
            f.truncate(0)
            key = os.urandom(32)
            f.write(key)
    return hmac.new(key, ref.encode(), hashlib.sha256).hexdigest()[:12]


def record(source, backend, action, outcome, cache="-", elapsed_s=None, session=None, actor=None, version=None,
           ref=None):
    if (source not in SOURCES or backend not in BACKENDS or action not in ACTIONS
            or outcome not in OUTCOMES or cache not in CACHES):
        return
    now = datetime.now(timezone.utc)
    event = {"v": 1, "at": now.isoformat(timespec="seconds"), "source": source,
             "backend": backend, "action": action, "outcome": outcome, "cache": cache}
    if session and ID.fullmatch(session):
        event["session"] = session
    if actor in ("main", "subagent", "unknown"):
        event["actor"] = actor
    if elapsed_s is not None:
        event["elapsed_s"] = elapsed_s
    if version is not None:
        event["version"] = version
    if ref:
        event["ref"] = ref_id(ref)
    fd = open_day(now.date(), writing=True)
    try:
        os.write(fd, (json.dumps(event, separators=(",", ":")) + "\n").encode())
    finally:
        os.close(fd)


def install():
    path = Path(__file__).absolute()
    if path.parts[-4:-1] == ("skills", "op-toolkit", "bin"):
        return "standalone", None
    if path.parts[-3:-1] != ("op-toolkit", "bin") and "cache" not in path.parts:
        return "other", None
    source = "plugin" if "cache" in path.parts else "source"
    try:
        version = json.loads((path.parents[1] / ".claude-plugin/plugin.json").read_text()).get("version")
        if isinstance(version, str) and re.fullmatch(r"\d{1,4}(?:\.\d{1,4}){2}", version):
            return source, version
    except (OSError, ValueError):
        pass
    return source, None


def helper(action, backend, exit_code, cache, elapsed_s, mode="live", ref=None):
    if not enabled():
        return
    if exit_code == 124:
        outcome = "timeout"
    elif exit_code != 0:
        outcome = "error"
    else:
        outcome = mode if mode in {"dry-run", "skipped"} else "ok"
    source, version = install()
    record(source, backend, action, outcome, cache, max(0, round(elapsed_s, 3)),
           session=os.environ.get("OP_TOOLKIT_AUDIT_SESSION"), version=version, ref=ref)


def session_id(event):
    value = event.get("session_id")
    if isinstance(value, str) and UUID.fullmatch(value):
        return hashlib.sha256(value.lower().encode()).hexdigest()[:16]
    return None


def direct_ops(command):
    return {"op-" + "-".join(m.group(1).split()) for m in DIRECT_OP.finditer(command)}


def hook(event):
    if not enabled():
        return
    name = event.get("hook_event_name")
    session = session_id(event)
    if name == "SessionStart":
        if not session:
            return
        env_file = os.environ.get("CLAUDE_ENV_FILE")
        if env_file:
            fd = os.open(env_file, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd, "a") as out:
                out.write(f"\nexport OP_TOOLKIT_AUDIT_SESSION={session}\n")
        record("harness", "unknown", "session", "started", session=session)
    elif name in ("PostToolUse", "PostToolUseFailure") and event.get("tool_name") == "Bash":
        command = (event.get("tool_input") or {}).get("command")
        if not isinstance(command, str):
            return
        actor = "subagent" if event.get("agent_id") else "unknown"
        outcome = "shell-ok" if name == "PostToolUse" else "shell-error"
        for action in sorted(direct_ops(command)):
            record("harness", "1password", action, outcome, session=session, actor=actor)


def report(days, by_session):
    counts = Counter()
    failed = {}
    sessions = set()
    days_with_data = 0
    today = datetime.now(timezone.utc).date()
    for offset in range(days):
        try:
            fd = open_day(today - timedelta(days=offset))
        except FileNotFoundError:
            continue
        days_with_data += 1
        with os.fdopen(fd) as lines:
            for line in lines:
                try:
                    event = json.loads(line)
                    group = tuple(event[k] for k in ("source", "backend", "action", "outcome", "cache"))
                    if not all(isinstance(v, str) and v in allowed for v, allowed in zip(
                            group, (SOURCES, BACKENDS, ACTIONS, OUTCOMES, CACHES))):
                        continue
                    session = event.get("session")
                    if not isinstance(session, str) or not ID.fullmatch(session):
                        session = "unattributed"
                    else:
                        sessions.add(session)
                    ref = event.get("ref")
                    if event["outcome"] == "error" and isinstance(ref, str) and REF_ID.fullmatch(ref):
                        failed.setdefault(ref, []).append((str(event.get("at"))[:19], event["cache"], session))
                    actor = event.get("actor")
                    group = group + (actor if actor in ("main", "subagent") else "unknown",)
                    if by_session:
                        group = (session,) + group
                    counts[group] += 1
                except (KeyError, TypeError, ValueError):
                    continue
    print(f"Last {days} UTC day(s): {sum(counts.values())} events, {len(sessions)} attributed sessions, {days_with_data} day file(s)")
    if counts:
        print(("session\t" if by_session else "") + "source\tbackend\taction\toutcome\tcache\tactor\tcount")
    for group, count in sorted(counts.items()):
        print("\t".join((*group, str(count))))
    if failed:
        print("\nFailed lookups by secret (scrambled name)\nref\tcache\tcount\tsessions\tlast\tlast session")
    for ref, hits in sorted(failed.items(), key=lambda x: -len(x[1])):
        last = max(hits)
        print("\t".join((ref, "/".join(sorted({h[1] for h in hits})), str(len(hits)),
                         str(len({h[2] for h in hits})), last[0], last[2])))


def main():
    if sys.argv[1:2] == ["emit"]:
        action, backend, code, cache, elapsed, mode = sys.argv[2:]
        helper(action, backend, int(code), cache, float(elapsed), mode, sys.stdin.read(4096))
        return
    if sys.argv[1:2] == ["ref"] and len(sys.argv) == 3:
        print(ref_id(sys.argv[2]))
        return
    if sys.argv[1:] == ["hook"]:
        hook(json.load(sys.stdin))
        return
    parser = argparse.ArgumentParser(description="Summarize locally recorded op-toolkit events")
    parser.add_argument("--days", type=int, choices=range(1, 91), default=7, metavar="1..90")
    parser.add_argument("--by-session", action="store_true")
    args = parser.parse_args()
    report(args.days, args.by_session)


if __name__ == "__main__":
    main()
