#!/bin/bash
# op-lib.sh -- sourced by every script that calls `op`
#
# op_auth_gate   cheap auth check under a short deadline. when the 1Password
#                prompt is never approved, fail fast instead of hanging
# op_run ARGS    run `op ARGS` after the gate, under a longer deadline.
#                stdin, stdout, stderr and the exit code of op pass through
#
# both return 124 on a deadline and say why on the original stderr.
# no message ever carries op arguments or output, only the subcommand name
#
# env:
#   OP_TOOLKIT_AUTH_TIMEOUT  seconds to wait for approval (default 25, 0 = off)
#   OP_TOOLKIT_OP_TIMEOUT    seconds for the real operation (default 120, 0 = off)

OP_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)

# fd 9 keeps the original stderr, so messages survive callers' 2>/dev/null
# shellcheck disable=SC2261
exec 9>&2

_op_say() { printf 'op-toolkit: %s\n' "$1" >&9; }

# _op_secs VAR DEFAULT -> seconds, bad values fall back with a warning
_op_secs() {
  local v="${!1:-$2}"
  case "$v" in
    ''|*[!0-9]*) _op_say "ignoring invalid $1, using $2s"; v=$2 ;;
  esac
  printf '%s' "$v"
}

# _op_timed SECONDS cmd... (no perl: run unguarded rather than not at all)
_op_timed() {
  local secs="$1"; shift
  if [ "$secs" -eq 0 ]; then
    "$@" 9>&-
  elif command -v perl >/dev/null 2>&1; then
    perl "$OP_LIB_DIR/op-timeout.pl" "$secs" "$@" 9>&-
  else
    _op_say 'perl not found, running without a deadline'
    "$@" 9>&-
  fi
}

op_auth_gate() {
  [ -z "${OP_TOOLKIT_AUTH_OK:-}" ] || return 0
  local secs rc=0
  secs=$(_op_secs OP_TOOLKIT_AUTH_TIMEOUT 25)
  _op_timed "$secs" op account get --format=json >/dev/null 2>&1 </dev/null || rc=$?
  case "$rc" in
    0) export OP_TOOLKIT_AUTH_OK=1 ;;
    124)
      _op_say "1Password prompt not approved within ${secs}s (OP_TOOLKIT_AUTH_TIMEOUT sets the wait)"
      return 124
      ;;
    # fast failure is not a hang: the real call reports its own error
  esac
  return 0
}

op_run() {
  local secs rc=0 what="op $1"
  op_auth_gate || return $?
  case "${2:-}" in *[!a-z]*|'') ;; *) what="op $1 $2" ;; esac
  secs=$(_op_secs OP_TOOLKIT_OP_TIMEOUT 120)
  _op_timed "$secs" op "$@" || rc=$?
  if [ "$rc" -eq 124 ]; then
    _op_say "$what did not finish within ${secs}s (OP_TOOLKIT_OP_TIMEOUT sets the limit)"
  fi
  return "$rc"
}
