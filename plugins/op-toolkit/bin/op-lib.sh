#!/bin/bash
# op-lib.sh -- sourced by every script that calls `op`
#
# op_auth_gate [VAULT]  cheap check under a short deadline: lists the vault
#                       when the script knows it (the call that really hangs),
#                       else op account get
# op_run ARGS           run `op ARGS` after the gate, stdin from /dev/null
# op_run_stdin ARGS     same, but keep our stdin (the `item list | item get -` pipe)
# op_run_transfer ARGS  same as op_run with the longer file transfer deadline
#
# op reads piped stdin for item get, list and edit, and the Claude Code Bash
# tool hands out a pipe that never closes: without /dev/null op waits forever.
#
# a deadline returns 124, says why on the original stderr and, when called
# from the script's own shell, exits the script. no message carries op
# arguments or output, only the subcommand name
#
# env:
#   OP_TOOLKIT_AUTH_TIMEOUT      seconds for the auth check (default 25, 0 = off)
#   OP_TOOLKIT_OP_TIMEOUT        seconds per op call (default 25, 0 = off)
#   OP_TOOLKIT_TRANSFER_TIMEOUT  seconds for attachment up/downloads (default 120, 0 = off)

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
  if [ -n "${1:-}" ]; then
    _op_timed "$secs" op item list --vault "$1" --format=json >/dev/null 2>&1 </dev/null || rc=$?
  else
    _op_timed "$secs" op account get --format=json >/dev/null 2>&1 </dev/null || rc=$?
  fi
  case "$rc" in
    0) export OP_TOOLKIT_AUTH_OK=1 ;;
    124)
      _op_say "1Password prompt not approved within ${secs}s (OP_TOOLKIT_AUTH_TIMEOUT sets the wait)"
      exit 124
      ;;
    # fast failure is not a hang: the real call reports its own error
  esac
  return 0
}

# _op_call KEEP_STDIN VAR DEFAULT ARGS...
_op_call() {
  local keep="$1" var="$2" def="$3" secs rc=0 what
  shift 3
  what="op $1"
  case "${2:-}" in *[!a-z]*|'') ;; *) what="op $1 $2" ;; esac
  op_auth_gate
  secs=$(_op_secs "$var" "$def")
  if [ "$keep" = 1 ]; then
    _op_timed "$secs" op "$@" || rc=$?
  else
    _op_timed "$secs" op "$@" </dev/null || rc=$?
  fi
  if [ "$rc" -eq 124 ]; then
    _op_say "$what did not finish within ${secs}s ($var sets the limit)"
    exit 124
  fi
  return "$rc"
}

op_run()          { _op_call 0 OP_TOOLKIT_OP_TIMEOUT 25 "$@"; }
op_run_stdin()    { _op_call 1 OP_TOOLKIT_OP_TIMEOUT 25 "$@"; }
op_run_transfer() { _op_call 0 OP_TOOLKIT_TRANSFER_TIMEOUT 120 "$@"; }

if [ -r "$OP_LIB_DIR/op-audit.sh" ]; then
  case "${0##*/}" in
    op-bulk-load.sh) . "$OP_LIB_DIR/op-audit.sh"; op_audit_start refresh 1password ;;
    op-item-new.sh)  . "$OP_LIB_DIR/op-audit.sh"; op_audit_start create 1password ;;
    op-item-edit.sh) . "$OP_LIB_DIR/op-audit.sh"; op_audit_start edit 1password ;;
    op-item-rm.sh)   . "$OP_LIB_DIR/op-audit.sh"; op_audit_start delete 1password ;;
  esac
fi
