#!/bin/bash
# deadline tests for the op wrapper, with a fake op that never touches 1Password
set -euo pipefail

BIN=$(cd "$(dirname "$0")/../bin" && pwd -P)
ROOT=$(mktemp -d)
ROOT=$(cd "$ROOT" && pwd -P)
trap 'rm -rf -- "$ROOT"' EXIT
mkdir -p "$ROOT/bin" "$ROOT/home" "$ROOT/cache"
chmod 700 "$ROOT"
export HOME="$ROOT/home"
export PATH="$ROOT/bin:$PATH"
export OP_TOOLKIT_CACHE_DIR="$ROOT/cache"
export OP_TOOLKIT_VAULTS=Synthetic
export OP_LOG="$ROOT/op.log" STDIN_LOG="$ROOT/stdin.log"
export FAKE_HANG="" FAKE_EXIT=0
unset OP_TOOLKIT_AUTH_OK OP_TOOLKIT_AUTH_TIMEOUT OP_TOOLKIT_OP_TIMEOUT

# marker durations so leftover sleeps are easy to spot
SLEEP_MARK=7311

cat > "$ROOT/bin/op" <<'OP'
#!/bin/bash
printf '%s\n' "$*" >> "$OP_LOG"
case "$1 $2" in
  "account get") sub=account ;;
  "item delete") sub=delete ;;
  "item create") sub=create ;;
  "item edit")   sub=edit ;;
  "item list")   sub=list ;;
  "item get")    sub=get ;;
  *) sub=other ;;
esac
# a child process on purpose: the wrapper has to take it down too
if [ "$FAKE_HANG" = "$sub" ]; then sleep 7311; exit 0; fi
case "$sub" in
  account) printf '{"name":"synthetic"}\n' ;;
  delete) ;;
  create|edit) printf '{"id":"synthetic-1","title":"Synthetic Title Item","fields":[]}\n' ;;
  list) printf '[{"id":"synthetic-1"}]\n' ;;
  get) cat > "$STDIN_LOG"; printf '{"id":"synthetic-1","title":"T","fields":[]}\n' ;;
  *) cat > "$STDIN_LOG"; printf 'to-stdout\n'; printf 'to-stderr\n' >&2; exit "$FAKE_EXIT" ;;
esac
OP
chmod 700 "$ROOT/bin/op"

count=0
pass() { count=$((count + 1)); printf 'ok %s - %s\n' "$count" "$1"; }
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
reset() { : > "$OP_LOG"; : > "$STDIN_LOG"; export FAKE_HANG="" FAKE_EXIT=0; unset OP_TOOLKIT_AUTH_OK; }
no_leftover() {
  if pgrep -f "sleep $SLEEP_MARK" >/dev/null; then fail 'hung child survived'; fi
}
# run a script under a wall-clock cap so a broken deadline fails the test, not the suite
run() {
  local limit="$1"; shift
  local start=$SECONDS rc=0
  "$@" > "$ROOT/stdout" 2> "$ROOT/stderr" || rc=$?
  ELAPSED=$((SECONDS - start))
  [ "$ELAPSED" -le "$limit" ] || fail "took ${ELAPSED}s, limit ${limit}s"
  return "$rc"
}

# harness that sources the lib and forwards to op_run
cat > "$ROOT/runop.sh" <<RUNOP
#!/bin/bash
set -euo pipefail
. "$BIN/op-lib.sh"
op_run "\$@"
RUNOP

reset
rc=0
printf 'payload-from-stdin' | run 10 bash "$ROOT/runop.sh" read ref || rc=$?
[ "$rc" -eq 0 ] || fail 'instant op failed'
[ "$(< "$ROOT/stdout")" = to-stdout ] || fail 'stdout not passed through'
[ "$(< "$ROOT/stderr")" = to-stderr ] || fail 'stderr not passed through'
[ "$(< "$STDIN_LOG")" = payload-from-stdin ] || fail 'stdin not passed through'
[ "$(head -1 "$OP_LOG")" = 'account get --format=json' ] || fail 'auth gate did not run first'
pass 'instant op: stdin, stdout and stderr pass through after the gate'

reset
export FAKE_EXIT=7
rc=0
run 10 bash "$ROOT/runop.sh" read ref < /dev/null || rc=$?
[ "$rc" -eq 7 ] || fail "op exit code lost, got $rc"
pass 'op exit code is preserved'

reset
export FAKE_HANG=account OP_TOOLKIT_AUTH_TIMEOUT=1
rc=0
run 8 bash "$ROOT/runop.sh" read ref < /dev/null || rc=$?
[ "$rc" -eq 124 ] || fail "hung gate gave exit $rc"
grep -q 'op-toolkit: 1Password prompt not approved within 1s' "$ROOT/stderr" || fail 'gate message missing'
grep -q '^read' "$OP_LOG" && fail 'real operation ran after a failed gate'
no_leftover
unset OP_TOOLKIT_AUTH_TIMEOUT
pass 'hung auth check fails within the deadline with the message and 124'

reset
export FAKE_HANG=delete OP_TOOLKIT_OP_TIMEOUT=1
rc=0
run 8 bash "$ROOT/runop.sh" item delete x < /dev/null || rc=$?
[ "$rc" -eq 124 ] || fail "hung operation gave exit $rc"
grep -q 'op-toolkit: op item delete did not finish within 1s' "$ROOT/stderr" || fail 'operation message missing'
no_leftover
unset OP_TOOLKIT_OP_TIMEOUT
pass 'hung operation fails within its own deadline'

reset
export OP_TOOLKIT_AUTH_TIMEOUT=abc
run 10 bash "$ROOT/runop.sh" read ref < /dev/null || fail 'invalid timeout broke the call'
grep -q 'ignoring invalid OP_TOOLKIT_AUTH_TIMEOUT' "$ROOT/stderr" || fail 'invalid value not reported'
unset OP_TOOLKIT_AUTH_TIMEOUT
pass 'invalid timeout falls back to the default'

reset
export FAKE_HANG=account OP_TOOLKIT_AUTH_TIMEOUT=0 OP_TOOLKIT_OP_TIMEOUT=0
(sleep 3; pkill -f "sleep $SLEEP_MARK" || true) &
rc=0
run 20 bash "$ROOT/runop.sh" read ref < /dev/null || rc=$?
wait
[ "$ELAPSED" -ge 2 ] || fail 'timeout 0 did not disable the deadline'
unset OP_TOOLKIT_AUTH_TIMEOUT OP_TOOLKIT_OP_TIMEOUT
pass 'timeout 0 disables the deadline'

# scripts, end to end
reset
rc=0
run 15 bash "$BIN/op-item-rm.sh" Gone --vault Synthetic --hard || rc=$?
[ "$rc" -eq 0 ] || fail 'op-item-rm failed with a healthy op'
[ "$(grep -c '^account get' "$OP_LOG")" = 1 ] || fail 'gate ran more than once per script tree'
[ "$(< "$STDIN_LOG")" = '[{"id":"synthetic-1"}]' ] || fail 'bulk load did not pipe item list into item get'
[ -s "$ROOT/cache/Synthetic.json" ] || fail 'cache not refreshed'
pass 'op-item-rm and bulk load work, gate runs once, pipe passes stdin'

reset
export FAKE_HANG=account OP_TOOLKIT_AUTH_TIMEOUT=1
for script in "op-item-rm.sh Gone --vault Synthetic" "op-bulk-load.sh Synthetic"; do
  rc=0
  # shellcheck disable=SC2086
  run 8 bash "$BIN/${script%% *}" ${script#* } || rc=$?
  [ "$rc" -eq 124 ] || fail "${script%% *} exit $rc on a hung prompt"
  grep -q 'prompt not approved within 1s' "$ROOT/stderr" || fail "${script%% *} message missing"
  grep -q 'item delete' "$OP_LOG" && fail 'delete ran behind a failed gate'
  no_leftover
done
unset OP_TOOLKIT_AUTH_TIMEOUT
pass 'scripts exit 124 on a hung prompt before touching anything'

reset
rm -f "$ROOT/cache/Synthetic.json"
export FAKE_HANG=list OP_TOOLKIT_OP_TIMEOUT=1
rc=0
run 8 bash "$BIN/op-bulk-load.sh" Synthetic || rc=$?
[ "$rc" -eq 124 ] || fail "bulk load exit $rc on a hung list"
grep -q 'op item list did not finish within 1s' "$ROOT/stderr" || fail 'bulk load message missing'
[ ! -e "$ROOT/cache/Synthetic.json" ] || fail 'cache written after a timeout'
[ -z "$(find "$ROOT/cache" -name '.Synthetic.*' -print)" ] || fail 'temp file left behind'
no_leftover
unset OP_TOOLKIT_OP_TIMEOUT
pass 'bulk load stops a hung pipeline stage and cleans up'

cat > "$ROOT/new.yaml" <<'YAML'
title: "Synthetic Test Item Title"
category: secure-note
vault: Synthetic
notes: "A synthetic note written as ordinary prose for the validator."
YAML
cat > "$ROOT/edit.yaml" <<'YAML'
item: "Synthetic Test Item Title"
vault: Synthetic
title: "Synthetic Renamed Item Title"
YAML

for script in new edit; do
  reset
  rm -f "$ROOT/cache/Synthetic.json"
  rc=0
  run 15 bash "$BIN/op-item-$script.sh" "$ROOT/$script.yaml" || rc=$?
  [ "$rc" -eq 0 ] || { cat "$ROOT/stderr" >&2; fail "op-item-$script failed with a healthy op"; }
  [ "$(grep -c "^item ${script/new/create} " "$OP_LOG")" = 1 ] || fail "op-item-$script did not call op once"
  reset
  export FAKE_HANG=${script/new/create} OP_TOOLKIT_OP_TIMEOUT=1
  rc=0
  run 8 bash "$BIN/op-item-$script.sh" "$ROOT/$script.yaml" || rc=$?
  [ "$rc" -eq 124 ] || fail "op-item-$script exit $rc on a hung operation"
  grep -q "op item ${script/new/create} did not finish within 1s" "$ROOT/stderr" || fail "op-item-$script message missing"
  grep -q 'error: op item' "$ROOT/stderr" && fail "op-item-$script also printed a generic failure"
  no_leftover
  unset OP_TOOLKIT_OP_TIMEOUT
done
pass 'op-item-new and op-item-edit run once and stop a hung operation'

printf 'passed %s tests (synthetic fixtures only)\n' "$count"
