#!/bin/bash
# bao-cache-refresh.sh -- copy an OpenBao / Vault KV v2 mount into a local encrypted cache
#
# logs in with an AppRole (creds from a local age-encrypted file), reads every secret of
# the mount and writes the age-encrypted JSON that op-cache-get.sh's bao:// refs read.
# never prompts, so it works from agents and timers.
#
# usage:
#   bao-cache-refresh.sh                          # refresh now
#   bao-cache-refresh.sh --if-older-than SECONDS  # timer mode: do nothing while the cache is younger
#
# a run that fails partway keeps the previous cache: a partial one would look like
# missing secrets. failures are one line on stderr and a non-zero exit.
#
# env:
#   BAO_ADDR           server URL [also VAULT_ADDR]
#                      (default: the BAO_ADDR= line of ~/.config/op-toolkit/bao.env)
#   BAO_MOUNT          KV v2 mount to read (default: secret)
#   BAO_AGE_IDENTITY   age private key (default: ~/.config/sops/age/keys.txt)
#   BAO_APPROLE_FILE   age-encrypted AppRole creds (default: ~/.config/openbao/approle.age)
#   BAO_APPROLE_ROLE   which role of that file to use (default: automation)
#   BAO_CURL_TIMEOUT   seconds per request (default: 10)
#   BAO_CACHE_DIR      cache directory (default: /tmp/.openbao-$(id -u))

set -euo pipefail

# launchd runs with a minimal PATH
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

CACHE_DIR="${BAO_CACHE_DIR:-/tmp/.openbao-$(id -u)}"
CACHE_FILE="$CACHE_DIR/secrets.age"
LOCK_DIR="$CACHE_DIR/.refresh.lock"
LOCK_MAX_AGE=600  # a lock older than this was left by a crash

die() { echo "$1" >&2; exit 1; }
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [bao-refresh] $*"; }
age_of() { echo $(( $(date +%s) - $(stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null || echo 0) )); }

audit_action=refresh
case "${1:-}" in
  '') ;;
  --if-older-than)
    [[ $# -eq 2 && "$2" =~ ^[0-9]+$ ]] || die "usage: bao-cache-refresh.sh [--if-older-than SECONDS]"
    audit_action=scheduled-refresh
    [ ! -f "$CACHE_FILE" ] || [ "$(age_of "$CACHE_FILE")" -ge "$2" ] || exit 0
    ;;
  *) die "usage: bao-cache-refresh.sh [--if-older-than SECONDS]" ;;
esac

if [ -r "$(dirname "$0")/op-audit.sh" ]; then
  . "$(dirname "$0")/op-audit.sh"
  op_audit_start "$audit_action" openbao
fi

ADDR="${BAO_ADDR:-${VAULT_ADDR:-}}"
if [ -z "$ADDR" ] && [ -f "$HOME/.config/op-toolkit/bao.env" ]; then
  ADDR=$(sed -n 's/^BAO_ADDR=//p' "$HOME/.config/op-toolkit/bao.env" | tail -1)
fi
ADDR="${ADDR%/}"
MOUNT="${BAO_MOUNT:-secret}"
IDENTITY="${BAO_AGE_IDENTITY:-$HOME/.config/sops/age/keys.txt}"
APPROLE_FILE="${BAO_APPROLE_FILE:-$HOME/.config/openbao/approle.age}"
ROLE="${BAO_APPROLE_ROLE:-automation}"
TIMEOUT="${BAO_CURL_TIMEOUT:-10}"

[ -n "$ADDR" ] || die "no server: set BAO_ADDR or put BAO_ADDR=https://... in ~/.config/op-toolkit/bao.env"
for tool in curl jq age; do command -v "$tool" >/dev/null || die "$tool not found"; done
for f in "$IDENTITY" "$APPROLE_FILE"; do [ -f "$f" ] || die "missing: $f"; done

mkdir -p "$CACHE_DIR"
chmod 700 "$CACHE_DIR"

# a manual run waits for the one in progress, which may have read a value that changed since
tries=0
until mkdir "$LOCK_DIR" 2>/dev/null; do
  if [ "$(age_of "$LOCK_DIR")" -ge "$LOCK_MAX_AGE" ]; then
    log "removing a stale lock"
    rmdir "$LOCK_DIR" 2>/dev/null || true
  elif [ "$audit_action" = scheduled-refresh ] || [ "$tries" -ge 30 ]; then
    OP_AUDIT_MODE=skipped
    log "another refresh is running, skipping"
    exit 0
  else
    sleep 1
  fi
  tries=$((tries + 1))
done

TOKEN=""
work=""
tmp_cache=""

# curl config on a pipe: printf is a shell builtin, so the token never shows in the process list
auth_config() { printf 'header = "X-Vault-Token: %s"\n' "$TOKEN"; }

finish() {
  [ -z "$work" ] || rm -rf -- "$work"
  [ -z "$tmp_cache" ] || rm -f -- "$tmp_cache"
  if [ -n "$TOKEN" ]; then
    curl -s -o /dev/null --max-time "$TIMEOUT" -f -K <(auth_config) \
      -X POST "$ADDR/v1/auth/token/revoke-self" 2>/dev/null \
      || echo "token not revoked, it expires on its own" >&2
  fi
  rmdir "$LOCK_DIR" 2>/dev/null || true
  if declare -F op_audit_finish >/dev/null; then op_audit_finish "$1"; fi
}
trap 'finish "$?"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

umask 077
work=$(mktemp -d)

# a captive portal or a proxy can answer 200 with HTML, so look at the body
health=$(curl -s --max-time "$TIMEOUT" -f "$ADDR/v1/sys/health" 2>/dev/null) \
  || die "cannot reach $ADDR (off the network? server down?)"
printf '%s' "$health" | jq -e 'has("initialized")' >/dev/null 2>&1 \
  || die "unexpected answer from $ADDR (wrong host or a proxy in the way?)"

login=$(age -d -i "$IDENTITY" "$APPROLE_FILE" \
  | jq -ec --arg r "$ROLE" '.[$r] | {role_id, secret_id} | select(all(.[]; type == "string" and . != ""))') \
  || die "no usable role '$ROLE' in $APPROLE_FILE"
TOKEN=$(printf '%s' "$login" \
  | curl -s --max-time "$TIMEOUT" -f -X POST "$ADDR/v1/auth/approle/login" \
      -H 'Content-Type: application/json' --data-binary @- \
  | jq -er '.auth.client_token') || { TOKEN=""; die "AppRole login failed"; }

# fetch KIND QUERY < paths > "status<TAB>body" per path, over one connection.
# bodies are one line of JSON, so a raw tab or newline can't occur in them
fetch() {
  {
    auth_config
    jq -Rr --arg base "$ADDR/v1/$MOUNT/$1" --arg query "$2" '
      rtrimstr("/") | split("/") | map("/" + @uri) | "url = \"" + $base + add + $query + "\""'
  } | curl -s -g --max-time "$TIMEOUT" --fail-early -K - -w '\n@@%{http_code}\n' \
    | LC_ALL=C awk '/^@@[0-9]+$/ { print substr($0, 3) "\t" body; body = ""; next } $0 != "" { body = body $0 }'
}

# deleted (404) and forbidden (403) secrets are skipped, anything else ends the run
fetch_all() {
  fetch "$1" "$2" < "$3" > "$work/resp" || return 1
  [ "$(wc -l < "$work/resp")" -eq "$(wc -l < "$3")" ] || return 1
  ! LC_ALL=C grep -qvE $'^(200|403|404)\t' "$work/resp"
}
partway() { die "reading the secrets failed partway, keeping the previous cache"; }

: > "$work/leaves"
echo > "$work/dirs"  # one empty path, the root of the mount
while [ -s "$work/dirs" ]; do
  fetch_all metadata '?list=true' "$work/dirs" || partway
  paste "$work/dirs" "$work/resp" \
    | jq -Rr 'split("\t") | select(.[1] == "200") | .[0] as $dir | .[2] | fromjson | .data.keys[] | $dir + .' \
    > "$work/keys" || partway
  grep '/$' "$work/keys" > "$work/dirs" || true
  grep -v '/$' "$work/keys" >> "$work/leaves" || true
done
[ -s "$work/leaves" ] || die "no secrets found under $MOUNT/, keeping the previous cache"

fetch_all data '' "$work/leaves" || partway

# age-encrypt, then swap in one step so a reader never sees half a file
tmp_cache=$(mktemp "$CACHE_DIR/.secrets.XXXXXX")
paste "$work/leaves" "$work/resp" \
  | jq -Rn --arg mount "$MOUNT" '
      [inputs | split("\t") | select(.[1] == "200")
       | {key: ($mount + "/" + .[0]), value: (.[2] | fromjson | .data.data)}] | from_entries' \
  | age -r "$(age-keygen -y "$IDENTITY" 2>/dev/null)" > "$tmp_cache" || partway
# lets bao-kv.py tell whether this cache mirrors the server it writes to
printf '%s %s\n' "$ADDR" "$MOUNT" > "$CACHE_DIR/source"
mv -f "$tmp_cache" "$CACHE_FILE"

log "cached $(LC_ALL=C grep -c '^200' "$work/resp") secrets -> $CACHE_FILE"
