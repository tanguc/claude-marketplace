#!/bin/bash

op_audit_start() {
  OP_AUDIT_ACTIVE=0
  case "${OP_TOOLKIT_AUDIT-}" in
    1) ;;
    '') [ -f "$HOME/.config/op-toolkit/audit.enabled" ] || return 0 ;;
    *) return 0 ;;
  esac
  OP_AUDIT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P) || return 0
  OP_AUDIT_ACTIVE=1
  OP_AUDIT_ACTION=$1
  OP_AUDIT_BACKEND=$2
  OP_AUDIT_CACHE=-
  OP_AUDIT_MODE=live
  OP_AUDIT_START=$SECONDS
  trap 'op_audit_finish "$?"' EXIT
}

op_audit_finish() {
  [ "${OP_AUDIT_ACTIVE:-0}" = 1 ] || return 0
  local mode=$OP_AUDIT_MODE
  [ "${DRY_RUN:-false}" != true ] || mode=dry-run
  # the reference goes in on stdin and is logged as a keyed hash only
  printf '%s' "${OP_AUDIT_REF:-}" | python3 -I "$OP_AUDIT_DIR/op_audit.py" emit "$OP_AUDIT_ACTION" "$OP_AUDIT_BACKEND" \
    "$1" "$OP_AUDIT_CACHE" "$((SECONDS - OP_AUDIT_START))" "$mode" \
    >/dev/null 2>&1 9>&- || true
}
