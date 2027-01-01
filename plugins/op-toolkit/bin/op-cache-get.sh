#!/bin/bash
# op-cache-get.sh -- look up a single secret from the cache
# auto-refreshes the vault on miss (debounced) so newly-added items are picked up
#
# usage:
#   op-cache-get.sh 'op://Vault/Item/field'
#   op-cache-get.sh 'op://Vault/Item/section.field'
#   op-cache-get.sh 'bao://mount/path/field'               # OpenBao KV v2, from its own cache
#   op-cache-get.sh --alias PVE_PASS
#   op-cache-get.sh --refresh 'op://Vault/Item/field'      # force refresh first
#   op-cache-get.sh --no-refresh 'op://Vault/Item/field'   # disable auto-refresh
#   op-cache-get.sh --file-output OUTPUT 'op://Vault/Item/FileName'
#
# behavior (op://):
#   1. if vault cache file does not exist, bulk-load it (one prompt)
#   2. jq lookup
#   3. if miss AND cache mtime older than $OP_TOOLKIT_REFRESH_DEBOUNCE seconds:
#        refresh the vault (one prompt) and re-lookup
#      else: error out
#   loading a vault can pop a 1Password prompt. without a terminal or a service
#   account token nobody may be there to answer, so the script doesn't try: it serves
#   what is cached and fails at once on the rest. op-bulk-load.sh always tries.
#
# behavior (bao://):
#   reads the age-encrypted cache written by bao-cache-refresh.sh, never prompts.
#   last segment = field, the rest = secret path. a stale or missing cache is an error
#
# alias file (optional): ~/.config/op-toolkit/aliases.env
#   PVE_PASS=op://Infrastructure/Proxmox VE - Main/password
#   DB_PASS=bao://secret/myapp/db/password
#
# env:
#   OP_TOOLKIT_CACHE_DIR        override cache dir
#   OP_TOOLKIT_ALIAS_FILE       override alias file path
#   OP_TOOLKIT_REFRESH_DEBOUNCE seconds before a missed lookup is allowed to refresh
#                               (default: 30)
#   OP_TOOLKIT_AUTH_TIMEOUT     seconds to wait for the 1Password prompt (default: 25, 0 = no limit)
#   OP_TOOLKIT_OP_TIMEOUT       seconds for each op call once authorized (default: 120, 0 = no limit)
#   OP_TOOLKIT_PREWARM_ALL      on cold cache, pre-warm all configured vaults
#                               (default: 1; set to 0 to load only the requested vault)
#   OP_TOOLKIT_NONINTERACTIVE   1 = never load a vault, even at a terminal
#   OP_SERVICE_ACCOUNT_TOKEN    op works without a prompt, so loading is always fine
#   BAO_CACHE_DIR               OpenBao cache dir (default: /tmp/.openbao-$(id -u))
#   BAO_AGE_IDENTITY            age key for that cache (default: ~/.config/sops/age/keys.txt)
#   BAO_CACHE_TTL               max age of that cache in seconds (default: 3600)

set -euo pipefail

CACHE_DIR="${OP_TOOLKIT_CACHE_DIR:-/tmp/.op-toolkit-$(id -u)}"
ALIAS_FILE="${OP_TOOLKIT_ALIAS_FILE:-$HOME/.config/op-toolkit/aliases.env}"
DEBOUNCE="${OP_TOOLKIT_REFRESH_DEBOUNCE:-30}"
LOADER="$(dirname "$0")/op-bulk-load.sh"
# shellcheck source=op-lib.sh
. "$(dirname "$0")/op-lib.sh"
if [ -r "$OP_LIB_DIR/op-audit.sh" ]; then
  . "$OP_LIB_DIR/op-audit.sh"
  op_audit_start lookup unknown
fi

command -v jq >/dev/null || { echo "jq not found in PATH" >&2; exit 1; }

usage() {
  cat >&2 <<EOF
usage: op-cache-get.sh <ref> | --alias <name> | --refresh <ref> | --no-refresh <ref>
  ref:           op://Vault/Item/field or bao://mount/path/field
  --alias NAME:  resolve via \$OP_TOOLKIT_ALIAS_FILE (default: ~/.config/op-toolkit/aliases.env)
  --refresh:     force vault refresh before lookup
  --no-refresh:  disable auto-refresh-on-miss
  --file-output OUTPUT op://Vault/Item/FileName:
                 download an attachment to a new 0600 file (requires warm cache)
EOF
  exit 1
}

resolve_alias() {
  local name="$1"
  [ -f "$ALIAS_FILE" ] || { echo "alias file not found: $ALIAS_FILE" >&2; return 1; }
  local line
  line=$(grep -E "^${name}=" "$ALIAS_FILE" | head -1) || true
  [ -z "$line" ] && { echo "unknown alias: $name" >&2; return 1; }
  printf '%s' "${line#*=}"
}

parse_ref() {
  local ref="$1"
  if [[ "$ref" =~ ^op://([^/]+)/([^/]+)/(.+)$ ]]; then
    VAULT="${BASH_REMATCH[1]}"
    ITEM="${BASH_REMATCH[2]}"
    FIELD="${BASH_REMATCH[3]}"
    return 0
  fi
  echo "invalid reference (expected op://Vault/Item/field): $ref" >&2
  return 1
}

# portable mtime in seconds since epoch
file_mtime() {
  if stat -f %m "$1" 2>/dev/null; then return 0; fi    # macOS / BSD
  if stat -c %Y "$1" 2>/dev/null; then return 0; fi    # GNU / Linux
  echo 0
}

# stdout is always captured as the secret, so only stdin and stderr tell if a human is there
op_refresh_safe() {
  [ "${OP_TOOLKIT_NONINTERACTIVE:-0}" != 1 ] || return 1
  [ -z "${OP_SERVICE_ACCOUNT_TOKEN:-}" ] || return 0
  [ -t 0 ] || [ -t 2 ]
}

# a plain label wins, then "section.field"
lookup() {
  jq -r --arg item "$ITEM" --arg field "$FIELD" '
    [.[] | select(.title == $item)] as $items
    | ([$items[] | .fields[]? | select((.label // "") == $field) | .value // empty] | first)
      // (($field | index(".")) as $dot
          | if $dot == null then empty else
              $field[:$dot] as $sec | $field[$dot + 1:] as $fld
              | [$items[]
                 | (.sections[]? | select(.label == $sec) | .id) as $sid
                 | .fields[]?
                 | select((.section.id // "") == $sid and (.label // "") == $fld)
                 | .value // empty] | first
            end)
      // empty
  ' "$CACHE_FILE"
}

# names only, never values. stdin: {"secret": ["field", ...]}
suggest() {
  command -v python3 >/dev/null || return 0
  python3 -I -c '
import difflib, json, sys
names, want = json.load(sys.stdin), sys.argv[1]
if want in names:
    print("  it has these fields: " + ", ".join(sorted(names[want])))
else:
    near = difflib.get_close_matches(want, names, n=3, cutoff=0.6)
    last = want.rsplit("/", 1)[-1]
    near += [n for n in sorted(names) if n.rsplit("/", 1)[-1] == last and n not in near][:3]
    if near:
        print("  similar names: " + ", ".join(near))
' "$1" >&2 2>/dev/null || true
}

get_bao() {
  local path="${1#bao://}" field secret_path dir file identity ttl age_s refresher decrypted
  refresher="$(dirname "$0")/bao-cache-refresh.sh"
  field="${path##*/}"
  secret_path="${path%/*}"
  if [[ ! "$path" =~ ^[^/]+/.+/[^/]+$ ]]; then
    echo "bao:// ref needs at least 3 segments: bao://<mount>/<path>/<field>" >&2
    return 1
  fi
  dir="${BAO_CACHE_DIR:-/tmp/.openbao-$(id -u)}"
  file="$dir/secrets.age"
  identity="${BAO_AGE_IDENTITY:-$HOME/.config/sops/age/keys.txt}"
  ttl="${BAO_CACHE_TTL:-3600}"

  if [ ! -f "$file" ]; then
    OP_AUDIT_CACHE=miss
    echo "bao cache missing -- run: $refresher" >&2
    return 1
  fi
  age_s=$(( $(date +%s) - $(file_mtime "$file") ))
  if [ "$age_s" -ge "$ttl" ]; then
    OP_AUDIT_CACHE=stale
    echo "bao cache stale (${age_s}s >= ${ttl}s) -- run: $refresher" >&2
    return 1
  fi
  command -v age >/dev/null || { echo "age not found in PATH" >&2; return 1; }
  [ -f "$identity" ] || { echo "age identity not found: $identity" >&2; return 1; }
  decrypted=$(age -d -i "$identity" "$file" 2>/dev/null) || {
    echo "bao:// decrypt failed for $file (age identity $identity?) -- run: $refresher" >&2
    return 1
  }

  # an empty value that is really stored is fine, an absent one never passes as success
  if ! printf '%s' "$decrypted" | jq -e --arg sp "$secret_path" --arg fld "$field" \
       'has($sp) and (.[$sp] | type == "object") and (.[$sp] | has($fld))' >/dev/null 2>&1; then
    OP_AUDIT_CACHE=miss
    echo "bao:// miss for $1 [path=$secret_path field=$field] (added just now? run $refresher)" >&2
    printf '%s' "$decrypted" | jq -c 'map_values(if type == "object" then keys else [] end)' | suggest "$secret_path" || true
    return 1
  fi
  [ "${OP_AUDIT_CACHE:-}" = refresh ] || OP_AUDIT_CACHE=hit
  # through a variable, so trailing newlines go as they do for op:// fields
  VALUE=$(printf '%s' "$decrypted" | jq -r --arg sp "$secret_path" --arg fld "$field" '.[$sp][$fld]')
  printf '%s' "$VALUE"
}

# only root and this user may change the output's directory chain
check_output_dir() {
  local dir="$1" attrs owner mode bits uid listing perms
  uid=$(id -u)
  while :; do
    [ -d "$dir" ] && [ ! -L "$dir" ] || return 1
    # mode bits don't include ACL grants; BSD lists them, GNU marks them with +
    listing=$(LC_ALL=C ls -lde "$dir" 2>/dev/null) \
      || listing=$(LC_ALL=C ls -ld "$dir" 2>/dev/null) || return 1
    if [[ "$listing" = *$'\n'* ]]; then
      [[ "$listing" != *' allow '* ]] || return 1
    else
      read -r perms _ <<< "$listing"
      [[ "$perms" != *+* ]] || return 1
    fi
    attrs=$(stat -f '%u %Lp' "$dir" 2>/dev/null) \
      || attrs=$(stat -c '%u %a' "$dir" 2>/dev/null) || return 1
    read -r owner mode <<< "$attrs"
    [[ "$mode" =~ ^[0-7]{3,4}$ ]] || return 1
    [ "$owner" = "$uid" ] || [ "$owner" = 0 ] || return 1
    bits=$((8#$mode))
    if [ "$dir" = "$1" ]; then
      [ "$owner" = "$uid" ] && [ $((bits & 0022)) -eq 0 ] || return 1
    elif [ $((bits & 0022)) -ne 0 ]; then
      # a root-owned sticky ancestor cannot unlink another user's directory
      [ "$owner" = 0 ] && [ $((bits & 01000)) -ne 0 ] || return 1
    fi
    [ "$dir" = / ] && return 0
    dir=$(dirname -- "$dir")
  done
}

download_file() {
  fail() { printf '%s\n' "$1" >&2; exit 1; }
  command -v op >/dev/null || fail 'op CLI not found in PATH'
  command -v link >/dev/null || fail 'link not found in PATH'
  [ -f "$CACHE_FILE" ] || fail 'attachment metadata missing; warm the vault cache first'

  # resolve once, with no cached values or native diagnostics reaching the terminal
  ids=$(jq -er --arg vault "$VAULT" --arg item "$ITEM" --arg file "$FIELD" '
    def valid_id: type == "string" and test("^[a-z0-9]{26}$");
    [.[] | select(.title == $item or .id == $item)]
    | if length == 1 then .[0] else error("item not unique") end
    | select(.vault.name == $vault or .vault.id == $vault)
    | . as $item
    | [.files[]? | select(.name == $file or .id == $file)]
    | if length == 1 then .[0] else error("file not unique") end
    | [$item.vault.id, $item.id, .id]
    | if all(.[]; valid_id) then join("/") else error("invalid ids") end
  ' "$CACHE_FILE" 2>/dev/null) || fail 'attachment metadata missing, ambiguous or invalid'

  [[ ! "$FILE_OUTPUT" =~ [[:cntrl:]] ]] || fail 'unsafe output path'
  case "$FILE_OUTPUT" in
    */|*/../*|../*|*/..|..|.) fail 'unsafe output path' ;;
    /*) output="$FILE_OUTPUT" ;;
    *) output="$PWD/$FILE_OUTPUT" ;;
  esac
  [[ ! "$output" =~ [[:cntrl:]] ]] || fail 'unsafe output path'
  parent=$(dirname -- "$output")
  name=$(basename -- "$output")
  check_output_dir "$parent" || fail 'unsafe output directory'
  # pin the checked parent so later pathname changes cannot redirect placement
  cd -P -- "$parent" || fail 'cannot open output directory'
  [ ! -e "./$name" ] && [ ! -L "./$name" ] || fail 'output already exists'

  umask 077
  stage=$(mktemp -d './.op-attachment.XXXXXX') || fail 'cannot create private staging directory'
  trap 'rm -rf -- "$stage" || { printf "cannot remove private staging directory\n" >&2; exit 1; }' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  (set -C; : > "$stage/content") || fail 'cannot create private staging file'
  op_auth_gate "$VAULT"
  rc=0
  op_run_transfer read "op://$ids" --out-file "$stage/content" --file-mode 0600 --force >/dev/null 2>&1 || rc=$?
  # a deadline was already explained by op_run
  [ "$rc" -ne 124 ] || exit 124
  [ "$rc" -eq 0 ] || fail 'attachment read failed'
  [ ! -L "$stage/content" ] && [ -f "$stage/content" ] && [ -s "$stage/content" ] \
    || fail 'attachment empty or not a regular file'
  chmod 600 "$stage/content" || fail 'cannot set private file permissions'
  # link calls link(2), unlike ln/mv it never treats a raced destination as a directory
  link "$stage/content" "./$name" 2>/dev/null || fail 'cannot place attachment; output exists or hard links unavailable'
  printf 'attachment downloaded to private file\n' >&2
}

REFRESH_MODE=auto
REF=""
FILE_OUTPUT=""

[ $# -eq 0 ] && usage

case "$1" in
  --file-output)
    [ $# -eq 3 ] && [ -n "$2" ] || usage
    FILE_OUTPUT="$2"
    REF="$3"
    ;;
  --alias)
    [ $# -eq 2 ] || usage
    OP_AUDIT_ACTION=alias-lookup
    REF=$(resolve_alias "$2") || exit 1
    ;;
  --refresh)
    [ $# -eq 2 ] || usage
    REFRESH_MODE=force
    REF="$2"
    ;;
  --no-refresh)
    [ $# -eq 2 ] || usage
    REFRESH_MODE=never
    REF="$2"
    ;;
  -h|--help) usage ;;
  op://*|bao://*) REF="$1" ;;
  *) usage ;;
esac
OP_AUDIT_REF=$REF

if [[ "$REF" == bao://* ]]; then
  OP_AUDIT_BACKEND=openbao
  [ -z "$FILE_OUTPUT" ] || { echo "--file-output only works with op:// attachments" >&2; exit 1; }
  if [ "$REFRESH_MODE" = force ]; then
    OP_AUDIT_CACHE=refresh
    "$(dirname "$0")/bao-cache-refresh.sh" >&2 || true
  fi
  get_bao "$REF"
  exit $?
fi

parse_ref "$REF" || exit 1
OP_AUDIT_BACKEND=1password

safe=$(printf '%s' "$VAULT" | tr -c '[:alnum:]._-' '_')
CACHE_FILE="$CACHE_DIR/$safe.json"

if [ -n "$FILE_OUTPUT" ]; then
  OP_AUDIT_ACTION=attachment
  # keep the attachment cleanup trap separate from the audit trap
  ( download_file )
  exit $?
fi

# bootstrap if missing, or force refresh
if { [ "$REFRESH_MODE" = force ] || [ ! -f "$CACHE_FILE" ]; } && ! op_refresh_safe; then
  if [ ! -f "$CACHE_FILE" ]; then
    OP_AUDIT_CACHE=miss
    echo "vault '$VAULT' is not cached and nobody may be there to approve a 1Password prompt" >&2
    echo "  load it once: $LOADER \"$VAULT\"   then retry" >&2
    exit 1
  fi
  echo "warning: no terminal to approve a 1Password prompt, serving '$VAULT' from the existing cache" >&2
elif [ "$REFRESH_MODE" = "force" ] || [ ! -f "$CACHE_FILE" ]; then
  OP_AUDIT_CACHE=refresh
  # cold cache (no vault files at all) and not a force-refresh? pre-warm all
  # configured vaults so subsequent cross-vault reads don't trigger more prompts.
  # opt out with OP_TOOLKIT_PREWARM_ALL=0
  prewarm="${OP_TOOLKIT_PREWARM_ALL:-1}"
  if [ "$REFRESH_MODE" != "force" ] && [ "$prewarm" = "1" ] \
     && ! ls "$CACHE_DIR"/*.json >/dev/null 2>&1; then
    "$LOADER" >&2 || "$LOADER" "$VAULT" >&2
  else
    "$LOADER" "$VAULT" >&2
  fi
fi

VALUE=$(lookup)

# auto-refresh-on-miss with debounce
if [ -z "$VALUE" ] && [ "$REFRESH_MODE" = "auto" ]; then
  now=$(date +%s)
  mtime=$(file_mtime "$CACHE_FILE")
  age=$((now - mtime))
  if ! op_refresh_safe; then
    echo "miss for $REF, not reloading the vault without a terminal. if it is new: $LOADER \"$VAULT\"" >&2
  elif [ "$age" -ge "$DEBOUNCE" ]; then
    OP_AUDIT_CACHE=refresh
    echo "miss for $REF — cache age ${age}s >= debounce ${DEBOUNCE}s, refreshing vault" >&2
    "$LOADER" "$VAULT" >&2
    VALUE=$(lookup)
  else
    echo "miss for $REF — cache age ${age}s < debounce ${DEBOUNCE}s, not refreshing" >&2
  fi
fi

if [ -z "$VALUE" ]; then
  OP_AUDIT_CACHE=miss
  echo "not found: $REF (cache: $CACHE_FILE)" >&2
  jq -c 'map({key: (.title // ""), value: [.fields[]? | .label // empty]}) | from_entries' "$CACHE_FILE" \
    | suggest "$ITEM" || true
  exit 1
fi

[ "${OP_AUDIT_CACHE:-}" = refresh ] || OP_AUDIT_CACHE=hit
printf '%s' "$VALUE"
