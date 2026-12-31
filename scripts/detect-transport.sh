#!/usr/bin/env bash
# detect-transport.sh — discover which vault-mutation transports are available
# on this machine, write a normalized JSON snapshot to <vault>/.vault-meta/transport.json,
# and pick a preferred transport per the v1.7 fallback chain.
#
# Fallback chain (highest to lowest precedence):
#   1. cli         — Obsidian CLI binary (Obsidian 1.12+). No MCP server, no TLS, no plugin.
#   2. mcp-obsidian — REST-API-backed MCP server (Local REST API plugin required).
#   3. mcpvault    — Filesystem-backed MCP server (BM25 search; no Obsidian plugin).
#   4. filesystem  — Direct Read/Write/Edit tools. Always available (ultimate floor).
#
# MCP auto-detection is deferred (calling `claude mcp list` from inside a running
# claude session has reentrancy concerns). We detect CLI + filesystem and leave the
# MCP fields as `{"present": null, "detection": "deferred"}`. Users with MCP
# transports configured can edit transport.json by hand (see manual_override below)
# or follow the legacy guidance in wiki/references/mcp-setup.md.
#
# Which vault: this script ships inside the plugin, and the plugin is usually
# installed somewhere that is not the vault (a marketplace cache). The vault is
# therefore never assumed to be the script's own folder. It is, in order:
#   1. the path given with --vault <path> (or as a bare argument);
#   2. the nearest folder at or above the current directory that holds `wiki/`
#      and one of `.vault-meta/` or `.raw/`.
# With neither, the script stops with exit 2 and writes nothing.
#
# Usage:
#   detect-transport.sh --vault <path>     # detect and write <path>/.vault-meta/transport.json
#   detect-transport.sh                    # same, for the vault the current directory is in
#   detect-transport.sh --peek             # print result to stdout without writing
#   detect-transport.sh --force            # refresh even if existing snapshot is fresh (<7d)
#   detect-transport.sh --quiet            # suppress informational stderr output
#
# Exit codes:
#   0 — success (transport.json written or peeked)
#   2 — no vault found, or .vault-meta/ cannot be created in it
#   3 — unrecognized flag

set -euo pipefail

STALE_AFTER_DAYS=7
PROBE_TIMEOUT_SECONDS=5

MODE="write"
QUIET=false
VAULT_ARG=""

while [ $# -gt 0 ]; do
  case "$1" in
    --peek)  MODE="peek" ;;
    --force) MODE="force" ;;
    --quiet) QUIET=true ;;
    --vault)
      [ $# -ge 2 ] || { echo "ERR: --vault needs a path" >&2; exit 3; }
      VAULT_ARG="$2"; shift ;;
    --vault=*) VAULT_ARG="${1#--vault=}" ;;
    -h|--help)
      sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    -*)
      echo "ERR: unknown flag: $1" >&2
      exit 3
      ;;
    *)
      [ -z "$VAULT_ARG" ] || { echo "ERR: more than one vault path given" >&2; exit 3; }
      VAULT_ARG="$1" ;;
  esac
  shift
done

log() { $QUIET || echo "$@" >&2; }

# ── Resolve the vault ────────────────────────────────────────────────────────
is_vault_dir() {
  [ -d "$1/wiki" ] && { [ -d "$1/.vault-meta" ] || [ -d "$1/.raw" ]; }
}

VAULT_ROOT=""
if [ -n "$VAULT_ARG" ]; then
  if [ ! -d "$VAULT_ARG" ]; then
    echo "ERR: vault path is not a directory: $VAULT_ARG" >&2
    exit 2
  fi
  VAULT_ROOT="$(cd "$VAULT_ARG" && pwd -P)"
else
  dir="$(pwd -P)"
  while :; do
    if is_vault_dir "$dir"; then VAULT_ROOT="$dir"; break; fi
    [ "$dir" = "/" ] && break
    dir="$(dirname "$dir")"
  done
  # An installed copy of the plugin carries its own wiki/ and .vault-meta/ (the
  # plugin repository is also a vault). Never adopt that copy by accident.
  case "$VAULT_ROOT" in
    */.claude/plugins/*)
      echo "ERR: the current directory is inside an installed plugin ($VAULT_ROOT), not a vault." >&2
      VAULT_ROOT="" ;;
  esac
  if [ -z "$VAULT_ROOT" ]; then
    echo "ERR: no vault found at or above $PWD (a vault holds wiki/ and .vault-meta/ or .raw/)." >&2
    echo "     Name it: bash \"$0\" --vault /path/to/vault" >&2
    exit 2
  fi
fi

META_DIR="${VAULT_ROOT}/.vault-meta"
OUTPUT_FILE="${META_DIR}/transport.json"

if [ "$MODE" != "peek" ]; then
  mkdir -p "$META_DIR" 2>/dev/null || {
    echo "ERR: cannot create .vault-meta/ at $META_DIR" >&2
    exit 2
  }
fi

# ── Freshness check: skip detection if snapshot is recent ────────────────────
if [ "$MODE" = "write" ] && [ -f "$OUTPUT_FILE" ]; then
  if find "$OUTPUT_FILE" -mtime -${STALE_AFTER_DAYS} -print 2>/dev/null | grep -q .; then
    log "transport.json is fresh (<${STALE_AFTER_DAYS}d). Use --force to refresh."
    cat "$OUTPUT_FILE"
    exit 0
  fi
fi

# ── 1. CLI detection ─────────────────────────────────────────────────────────
# Obsidian 1.12+ ships the CLI as `obsidian` (on macOS, switching it on under
# Settings > General > Advanced links /usr/local/bin/obsidian to the binary inside
# the app). Its syntax is `obsidian [vault=<name>] <command> key=value`; the
# version is a command (`obsidian version`), not a flag. It reports failures on
# stdout and still exits 0, so the output is inspected, never the exit status.
# `obsidian-cli` is kept as a second name for older and third-party builds.

# probe <cmd...>: run a command with a time limit and print what it wrote. A
# binary named `obsidian` that is not the CLI may open the app and never return.
probe() {
  local out pid watcher
  out="$(mktemp "${TMPDIR:-/tmp}/detect-transport.XXXXXX")"
  "$@" >"$out" 2>&1 </dev/null &
  pid=$!
  ( sleep "$PROBE_TIMEOUT_SECONDS"; kill "$pid" 2>/dev/null ) >/dev/null 2>&1 &
  watcher=$!
  wait "$pid" 2>/dev/null || true
  kill "$watcher" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  cat "$out"
  rm -f "$out"
}

is_version() { printf '%s' "$1" | grep -Eq '^v?[0-9]+\.[0-9]+'; }

CLI_PRESENT=false
CLI_ENABLED=null        # true / false / null (no binary found)
CLI_BINARY=""
CLI_VERSION=""
CLI_VAULT_NAME=""
CLI_NOTE=""

for candidate in obsidian obsidian-cli; do
  command -v "$candidate" >/dev/null 2>&1 || continue
  reply="$(probe "$candidate" version | head -1)"
  if printf '%s' "$reply" | grep -qi 'not enabled'; then
    CLI_BINARY="$candidate"
    CLI_ENABLED=false
    CLI_NOTE="The Obsidian command line interface is switched off. Turn it on in Obsidian: Settings > General > Advanced > Command line interface."
    break
  fi
  if ! is_version "$reply"; then
    # Builds that take the version as a flag.
    reply="$(probe "$candidate" --version | head -1)"
  fi
  if is_version "$reply"; then
    CLI_PRESENT=true
    CLI_ENABLED=true
    CLI_BINARY="$candidate"
    CLI_VERSION="$reply"
    break
  fi
done

# The CLI addresses a vault by the name Obsidian registered it under, which need
# not match the folder's spelling (a case-insensitive disk, a renamed folder).
if $CLI_PRESENT; then
  CLI_VAULT_NAME="$(probe "$CLI_BINARY" vaults verbose | VAULT_ROOT="$VAULT_ROOT" python3 -c '
import os, sys
root = os.environ["VAULT_ROOT"]
for line in sys.stdin:
    name, sep, path = line.rstrip("\n").partition("\t")
    if not sep:
        continue
    try:
        if os.path.samefile(path, root):
            print(name)
            break
    except OSError:
        continue
' 2>/dev/null || true)"
  if [ -z "$CLI_VAULT_NAME" ]; then
    CLI_NOTE="Obsidian does not list this folder as a vault, so the CLI cannot address it. Open the folder as a vault in Obsidian once, then run this again with --force."
  fi
fi

# ── 2. Obsidian app running? (informational only) ────────────────────────────
OBSIDIAN_RUNNING=false
if command -v pgrep >/dev/null 2>&1; then
  if pgrep -x Obsidian >/dev/null 2>&1 || pgrep -x obsidian >/dev/null 2>&1; then
    OBSIDIAN_RUNNING=true
  fi
fi

# ── 3. Compute preferred + fallback chain ────────────────────────────────────
# The CLI is preferred only when it can name this vault; without vault=<name>
# it acts on whichever vault is active in the app.
if $CLI_PRESENT && [ -n "$CLI_VAULT_NAME" ]; then
  PREFERRED="cli"
  CHAIN_CSV="cli,filesystem"
else
  PREFERRED="filesystem"
  CHAIN_CSV="filesystem"
fi

# ── 4. Build JSON snapshot ───────────────────────────────────────────────────
# Users can pin a non-detected transport (mcp-obsidian, mcpvault, or any custom
# value) by editing transport.json to set:
#     "manual_override": true
#     "preferred": "<their-choice>"
#     "fallback_chain": [...]
# Detection still runs (to refresh the CLI fields), but `preferred` and
# `fallback_chain` are carried over from the existing file on every run,
# including --force. Documented at wiki/references/transport-fallback.md
# §Manual override. Every value goes through json.dumps, so a path or a binary's
# output can never break the file.
TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
HOSTNAME_VALUE="$(hostname 2>/dev/null || echo unknown)"

snapshot() {
  T_OUTPUT_FILE="$OUTPUT_FILE" T_TIMESTAMP="$TIMESTAMP" T_HOST="$HOSTNAME_VALUE" \
  T_VAULT_ROOT="$VAULT_ROOT" T_PREFERRED="$PREFERRED" T_CHAIN="$CHAIN_CSV" \
  T_CLI_PRESENT="$CLI_PRESENT" T_CLI_ENABLED="$CLI_ENABLED" T_CLI_BINARY="$CLI_BINARY" \
  T_CLI_VERSION="$CLI_VERSION" T_CLI_VAULT_NAME="$CLI_VAULT_NAME" T_CLI_NOTE="$CLI_NOTE" \
  T_RUNNING="$OBSIDIAN_RUNNING" python3 - <<'PYEOF'
import json, os

env = os.environ
tri = {"true": True, "false": False, "null": None}

preferred = env["T_PREFERRED"]
chain = env["T_CHAIN"].split(",")
manual = False
try:
    with open(env["T_OUTPUT_FILE"]) as fh:
        old = json.load(fh)
    if old.get("manual_override") is True:
        manual = True
        preferred = old.get("preferred", preferred)
        chain = old.get("fallback_chain", chain)
except Exception:
    pass

mcp_note = ("MCP servers are not auto-detected. Configure manually per "
            "wiki/references/mcp-setup.md and edit this file by hand if needed.")
cli = {
    "present": tri[env["T_CLI_PRESENT"]],
    "enabled": tri[env["T_CLI_ENABLED"]],
    "binary": env["T_CLI_BINARY"],
    "version_string": env["T_CLI_VERSION"],
    "vault_name": env["T_CLI_VAULT_NAME"],
    "invocation": "",
    "obsidian_app_running": tri[env["T_RUNNING"]],
}
if cli["present"] and cli["vault_name"]:
    cli["invocation"] = "%s vault=%s <command> key=value" % (cli["binary"], cli["vault_name"])
if env["T_CLI_NOTE"]:
    cli["note"] = env["T_CLI_NOTE"]

print(json.dumps({
    "schema_version": 1,
    "detected_at": env["T_TIMESTAMP"],
    "host": env["T_HOST"],
    "vault_root": env["T_VAULT_ROOT"],
    "manual_override": manual,
    "preferred": preferred,
    "fallback_chain": chain,
    "available": {
        "cli": cli,
        "filesystem": {
            "present": True,
            "vault_root": env["T_VAULT_ROOT"],
            "note": "ultimate fallback; uses Claude's Read/Write/Edit tools directly",
        },
        "mcp_obsidian": {"present": None, "detection": "deferred", "note": mcp_note},
        "mcpvault": {"present": None, "detection": "deferred", "note": mcp_note},
    },
}, indent=2))
PYEOF
}

if [ "$MODE" = "peek" ]; then
  snapshot
  exit 0
fi

# Atomic write: stage to .tmp then rename. Avoids partial files if killed mid-write.
TMP="${OUTPUT_FILE}.$$.tmp"
trap 'rm -f "$TMP"' EXIT
snapshot > "$TMP"
mv "$TMP" "$OUTPUT_FILE"
trap - EXIT

WRITTEN_PREFERRED="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["preferred"])' "$OUTPUT_FILE" 2>/dev/null || echo "$PREFERRED")"
log "Wrote: ${OUTPUT_FILE}"
[ "$WRITTEN_PREFERRED" = "$PREFERRED" ] || log "manual_override=true; preserving preferred=${WRITTEN_PREFERRED}"
log "Preferred transport: ${WRITTEN_PREFERRED}"
if $CLI_PRESENT; then
  log "  CLI:        ${CLI_BINARY} ${CLI_VERSION}${CLI_VAULT_NAME:+ (vault=${CLI_VAULT_NAME})}"
else
  log "  CLI:        not available"
fi
[ -z "$CLI_NOTE" ] || log "              ${CLI_NOTE}"
log "  Filesystem: always available (Read/Write/Edit tools)"
log "  MCP:        not auto-detected (see wiki/references/mcp-setup.md to configure)"
