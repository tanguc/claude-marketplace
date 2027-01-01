---
name: op-toolkit
description: "Read secrets from 1Password (op://) and OpenBao or Vault (bao://) through a local cache, without a biometric prompt per secret. Create, edit and delete 1Password items, write OpenBao secrets. Use whenever a shell command needs a secret OR when creating or changing one."
allowed-tools:
  - Bash
---

# op-toolkit

Reads secrets from a local cache: 1Password vaults (`op://`, one prompt per vault) and an OpenBao or Vault KV v2 mount (`bao://`, no prompt at all). Also creates, edits and deletes items.

## The rule

**Never call `op` directly — not `op item get`/`read` for reads, and not `op item create`/`edit`/`delete` for writes.** Always route through the bundled scripts (on `PATH` when the plugin is enabled). Direct calls re-trigger biometric prompts and skip the cache refresh.

```bash
# wrong
PASS=$(op item get "Proxmox VE" --fields password --reveal)
op item edit "My Item" 'config[file]=./x.conf'

# right
PASS=$(op-cache-get.sh 'op://Infrastructure/Proxmox VE/password')
op-item-edit.sh changes.yaml
```

## First-time setup

```bash
op-toolkit-init.sh
```

Picks which vaults to cache and writes config. Run once per machine. At a terminal the first `op-cache-get.sh` call then loads the vaults. An agent has no terminal: run `op-bulk-load.sh` once.

## Reading secrets

```bash
PASS=$(op-cache-get.sh 'op://Vault/Item Title/field label')
TOKEN=$(op-cache-get.sh --alias CF_TOKEN)
```

### OpenBao / Vault (`bao://`)

```bash
PASS=$(op-cache-get.sh 'bao://secret/myapp/db/password')   # bao://<mount>/<path>/<field>
bao-cache-refresh.sh                                       # copy the whole mount into the local cache
```

Never prompts, so it is the one to use from sub-agents, timers and scripts. The cache is age-encrypted and good for an hour (`BAO_CACHE_TTL`). Stale or missing: run `bao-cache-refresh.sh` and retry. On a miss the error lists similar names: fix the name before you refresh.

Never run `bao-kv.py get <path>` without a field where the output is logged or read by a model: it prints every value of the secret.

Write with `bao-kv.py put <path> field=@file` or `field=-` (stdin), never a literal secret in the arguments. `put` and `rm` update the local cache themselves, no refresh needed. After a secret was changed any other way, refresh.

The server comes from `BAO_ADDR` or from a `BAO_ADDR=https://...` line in `~/.config/op-toolkit/bao.env`.

### 1Password (`op://`)

Reference format: `op://<vault>/<item title>/<field label>` — same as 1Password's native `op read` URI scheme. `section.field` works as the last part.

**Without a terminal (every agent's Bash) the reader never prompts.** It reads what is cached and fails at once on the rest, naming the command to run: `op-bulk-load.sh "<vault>"`. That one asks the owner for approval, so run it from the main session, never from a sub-agent.

At a terminal, or with `OP_SERVICE_ACCOUNT_TOKEN` set, auto-refresh-on-miss is on by default. When a key is not found and the cache is older than `OP_TOOLKIT_REFRESH_DEBOUNCE` seconds (default 30), the vault is re-fetched and the lookup retried. No manual refresh needed in normal use.

Disable: `--no-refresh`. Override debounce: `OP_TOOLKIT_REFRESH_DEBOUNCE=60`.

## Downloading attachments

Attachments are metadata-only in the bulk cache. For content, use the reader's explicit
file mode rather than calling `op` directly:

```bash
op-bulk-load.sh 'Example Vault'
mkdir -p "$HOME/.config/example"
chmod 700 "$HOME/.config/example"
op-cache-get.sh --file-output "$HOME/.config/example/config.json" \
  'op://Example Vault/Service Config/config.json'
```

The item is an exact title or ID; the final component is a file name or ID, not a field
label. Exactly one item and one attachment must match the warmed `.files` metadata.
The toolkit resolves stable vault/item/file IDs and calls native `op read` internally.
This may prompt for authorization. Missing, ambiguous or invalid metadata fails without
an automatic refresh; warm the vault explicitly first. No alias/refresh flags can be
combined with `--file-output`.

The output must be new. Its existing parent must belong to the current user and not be
group/world-writable. Symlinks anywhere in the output directory chain and `..` components
are rejected. Ancestors must belong to root or the current user and not be writable by
others, except root-owned sticky ancestors. BSD ACL `allow` entries and GNU extended ACL
markers are rejected; deny-only BSD ACLs are accepted. Use physical temporary paths on macOS:
`/tmp` is a symlink to `/private/tmp`.

Content is staged privately and atomically published as a `0600` file with native `link`.
An existing destination, including one created during the download, is never overwritten
or followed. Empty downloads fail. Bytes never go to stdout or shell variables/arguments;
native stdout/stderr is suppressed. Failure and HUP/INT/TERM remove staging. SIGKILL or a
crash can leave private staging behind. The filesystem must support hard links and
`link` must be on `PATH`. These checks don't protect against root or same-user processes.
Downloaded files are not cache entries and are not removed by `op-cache-clear.sh`.

## Creating items

```bash
op-item-new.sh path/to/template.yaml
op-item-new.sh path/to/template.yaml --dry-run
```

YAML template schema:

```yaml
category: login          # required: login, server, api-credential, etc.
vault: Infrastructure    # required
title: My Service - Prod # required, min 10 chars
username: admin
password: ""             # or "generate" for a random one
url: https://example.com
notes: |                 # required, prose only — not structured data
  Purpose and rotation notes here.
sections:                # grouped fields; concealed if name ~ password/token/secret/key
  API:
    API Key: ""
files:                   # optional attachments; ~ is expanded, file must exist
  "config.ovpn": ~/vpn/config.ovpn
  "Certs.CA": ~/vpn/ca.crt   # a dot in the label = op section.field
```

## Editing items

```bash
op-item-edit.sh changes.yaml                       # target via 'item:'/'vault:' in yaml
op-item-edit.sh changes.yaml --item <id> --vault V
op-item-edit.sh changes.yaml --dry-run
```

Same YAML as create, but every key is optional except `item` + `vault`. Only the
keys present are applied — `notes` REPLACES notesPlain wholesale. Add a `delete:`
list to remove fields or attachments by reference:

```yaml
item: opyian7xhf2bt5u44wlglwnlry   # id or exact title
vault: Private
sections:
  Setup:
    folder: ~/app
files:
  "config.ovpn": ~/vpn/config.ovpn
delete:
  - "old-attachment"
  - "Section.field"
```

## Deleting items

```bash
op-item-rm.sh "Item Title" --vault Private          # archive (recoverable)
op-item-rm.sh <item-id> --vault Private --hard       # permanent
op-item-rm.sh "Item Title" --vault Private --dry-run
```

## Commands

| Script | Purpose |
|--------|---------|
| `op-toolkit-init.sh` | one-time setup: pick vaults, write config |
| `op-bulk-load.sh [vault...]` | pre-warm cache (one biometric prompt per vault) |
| `op-cache-get.sh <ref>` | read an `op://` or `bao://` field from cache |
| `bao-cache-refresh.sh` | renew the OpenBao cache |
| `bao-kv.py <list\|tree\|get\|put\|rm>` | read and write OpenBao secrets |
| `op-cache-get.sh --file-output OUTPUT <ref>` | download attachment to a new private file using warmed metadata |
| `op-cache-clear.sh [vault...]` | clear all or specific vault caches |
| `op-item-new.sh <template.yaml>` | create new item (fields + attachments) |
| `op-item-edit.sh <changes.yaml>` | edit item: update fields, attach files, delete fields |
| `op-item-rm.sh <id-or-title> --vault V` | delete item (archive by default, `--hard` for permanent) |

## Aliases

`~/.config/op-toolkit/aliases.env` — `NAME=op://...` or `NAME=bao://...` lines. Use with `--alias NAME`.

## Cache

`/tmp/.op-toolkit-$(id -u)/` (dir 700, files 600). Cleared on reboot. Plaintext JSON. Override with `OP_TOOLKIT_CACHE_DIR`.

## Timeouts

If the 1Password prompt is not approved within `OP_TOOLKIT_AUTH_TIMEOUT` seconds (default 25), the script exits `124` with `1Password prompt not approved within 25s`. Ask the owner to approve the prompt and retry; do not loop. Once authorized, each `op` call is capped by `OP_TOOLKIT_OP_TIMEOUT` (default 25; `OP_TOOLKIT_TRANSFER_TIMEOUT`, default 120, for attachments). The first timeout ends the script with `124`. `0` disables a limit.

## Common gotchas

- `title` must be 10+ characters — shorter values fail validation
- `notes` is required and must be prose, not key-value data
- Item titles with `/` break the `op://` parser — 1Password limitation, not a bug
- `--fields` flag on `op item get` aborts stream if any item lacks the field — the bulk load script deliberately omits it

## Limits

- Document category primary content: unsupported by this reader, which only uses `.files` attachment metadata
- File attachments: metadata-only cache; download explicitly with `--file-output`
- TOTP: returns OTP URI, not live 6-digit code

## Requirements

- `op` 2.x signed in
- `jq`
- `yq` (for `op-item-new.sh` and `op-item-edit.sh`)
- `age` and `curl` (for `bao://`)
- Bash 3.2+ (scripts are compatible with the default macOS bash)
- `perl` (ships with macOS; runs the deadline wrapper)
- Native `link` (macOS or GNU coreutils, for `--file-output` only)
