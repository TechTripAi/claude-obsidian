#!/usr/bin/env bash
# test_detect_transport.sh — tests for scripts/detect-transport.sh.
#
# Hermetic: throwaway vaults under mktemp, stand-in `obsidian` binaries on a
# restricted PATH, no network, Obsidian itself is never run. Covers:
#   - the snapshot lands in the vault named with --vault, never in the plugin
#   - with no --vault, the vault is found from the current directory
#   - outside any vault the script exits 2 and writes nothing
#   - CLI switched on: preferred=cli, binary `obsidian`, a real version string,
#     and the vault name Obsidian registered
#   - CLI switched off: reported absent, with where to switch it on
#   - no CLI binary: filesystem
#   - a vault Obsidian does not list: filesystem (the CLI cannot address it)
#   - manual_override survives --force
#
# Usage: bash tests/test_detect_transport.sh

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DETECT="$ROOT/scripts/detect-transport.sh"

PASS=0
FAIL=0

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    echo "OK   $label"
    PASS=$((PASS + 1))
  else
    echo "FAIL $label: expected '$expected', got '$actual'"
    FAIL=$((FAIL + 1))
  fi
}

SANDBOX="$(cd "$(mktemp -d /tmp/detect-transport-test-XXXXXX)" && pwd -P)"
trap 'rm -rf "$SANDBOX"' EXIT

PYTHON_DIR="$(dirname "$(command -v python3)")"
BASE_PATH="$PYTHON_DIR:/usr/bin:/bin"

# field <file> <dotted.key>: print one value of a snapshot (JSON-encoded).
field() {
  python3 - "$1" "$2" <<'PY'
import json, sys
v = json.load(open(sys.argv[1]))
for k in sys.argv[2].split("."):
    v = v[k]
print(json.dumps(v))
PY
}

new_vault() { mkdir -p "$1/wiki" "$1/.vault-meta" "$1/.raw"; }

# A stand-in for the Obsidian 1.16 CLI: `version` is a command, `--version` is
# an error printed with exit 0, `vaults verbose` lists name<TAB>path.
make_cli_on() {
  mkdir -p "$1"
  cat > "$1/obsidian" <<SH
#!/bin/sh
case "\$1" in
  version) echo "1.16.2 (installer 1.16.2)" ;;
  vaults)  printf 'Registered Name\t%s\n' "$2" ;;
  *)       echo "Error: Command \"\$1\" not found. Did you mean: version?" ;;
esac
exit 0
SH
  chmod +x "$1/obsidian"
}

make_cli_off() {
  mkdir -p "$1"
  cat > "$1/obsidian" <<'SH'
#!/bin/sh
echo "Command line interface is not enabled. Please turn it on in Settings > General > Advanced."
exit 0
SH
  chmod +x "$1/obsidian"
}

plugin_snapshot_before="$(ls "$ROOT/.vault-meta/transport.json" 2>/dev/null || true)"

# ── CLI switched on, vault named with --vault, run from elsewhere ────────────
V1="$SANDBOX/vault-on"; new_vault "$V1"
make_cli_on "$SANDBOX/bin-on" "$V1"
( cd "$SANDBOX" && PATH="$SANDBOX/bin-on:$BASE_PATH" bash "$DETECT" --vault "$V1" --force --quiet )
assert_eq "exit 0 with --vault" "0" "$?"
assert_eq "snapshot written in the vault" "yes" "$([ -f "$V1/.vault-meta/transport.json" ] && echo yes || echo no)"
assert_eq "nothing new in the plugin folder" "$plugin_snapshot_before" "$(ls "$ROOT/.vault-meta/transport.json" 2>/dev/null || true)"
S="$V1/.vault-meta/transport.json"
assert_eq "vault_root is the vault" "\"$V1\"" "$(field "$S" vault_root)"
assert_eq "preferred is cli" '"cli"' "$(field "$S" preferred)"
assert_eq "fallback chain" '["cli", "filesystem"]' "$(field "$S" fallback_chain)"
assert_eq "cli present" 'true' "$(field "$S" available.cli.present)"
assert_eq "cli enabled" 'true' "$(field "$S" available.cli.enabled)"
assert_eq "binary is obsidian" '"obsidian"' "$(field "$S" available.cli.binary)"
assert_eq "version is a version, not an error" '"1.16.2 (installer 1.16.2)"' "$(field "$S" available.cli.version_string)"
assert_eq "vault name as registered" '"Registered Name"' "$(field "$S" available.cli.vault_name)"
assert_eq "invocation names the vault" '"obsidian vault=Registered Name <command> key=value"' "$(field "$S" available.cli.invocation)"

# ── No --vault: found from a folder inside the vault ─────────────────────────
V2="$SANDBOX/vault-cwd"; new_vault "$V2"; mkdir -p "$V2/wiki/concepts"
( cd "$V2/wiki/concepts" && PATH="$BASE_PATH" bash "$DETECT" --force --quiet )
assert_eq "exit 0 from inside a vault" "0" "$?"
assert_eq "snapshot at the vault root" "yes" "$([ -f "$V2/.vault-meta/transport.json" ] && echo yes || echo no)"

# ── Outside any vault: exit 2, nothing written ───────────────────────────────
mkdir -p "$SANDBOX/not-a-vault"
( cd "$SANDBOX/not-a-vault" && PATH="$BASE_PATH" bash "$DETECT" --force --quiet 2>/dev/null )
assert_eq "exit 2 outside a vault" "2" "$?"
assert_eq "nothing written outside a vault" "" "$(find "$SANDBOX/not-a-vault" -type f)"
( cd "$SANDBOX" && PATH="$BASE_PATH" bash "$DETECT" --vault "$SANDBOX/missing" --quiet 2>/dev/null )
assert_eq "exit 2 for a vault path that is not there" "2" "$?"

# ── No CLI binary ────────────────────────────────────────────────────────────
S="$V2/.vault-meta/transport.json"
assert_eq "no binary: preferred filesystem" '"filesystem"' "$(field "$S" preferred)"
assert_eq "no binary: cli absent" 'false' "$(field "$S" available.cli.present)"
assert_eq "no binary: enabled unknown" 'null' "$(field "$S" available.cli.enabled)"

# ── CLI switched off ─────────────────────────────────────────────────────────
V3="$SANDBOX/vault-off"; new_vault "$V3"
make_cli_off "$SANDBOX/bin-off"
err="$( cd "$SANDBOX" && PATH="$SANDBOX/bin-off:$BASE_PATH" bash "$DETECT" --vault "$V3" --force 2>&1 >/dev/null )"
S="$V3/.vault-meta/transport.json"
assert_eq "switched off: preferred filesystem" '"filesystem"' "$(field "$S" preferred)"
assert_eq "switched off: cli absent" 'false' "$(field "$S" available.cli.present)"
assert_eq "switched off: enabled false" 'false' "$(field "$S" available.cli.enabled)"
assert_eq "switched off: version is empty" '""' "$(field "$S" available.cli.version_string)"
assert_eq "switched off: says where to turn it on" "yes" "$(printf '%s' "$err" | grep -q 'Settings > General > Advanced' && echo yes || echo no)"

# ── CLI on, but Obsidian does not list this vault ────────────────────────────
V4="$SANDBOX/vault-unlisted"; new_vault "$V4"
( cd "$SANDBOX" && PATH="$SANDBOX/bin-on:$BASE_PATH" bash "$DETECT" --vault "$V4" --force --quiet )
S="$V4/.vault-meta/transport.json"
assert_eq "unlisted vault: cli present" 'true' "$(field "$S" available.cli.present)"
assert_eq "unlisted vault: no vault name" '""' "$(field "$S" available.cli.vault_name)"
assert_eq "unlisted vault: preferred filesystem" '"filesystem"' "$(field "$S" preferred)"

# ── manual_override survives --force ─────────────────────────────────────────
python3 - "$V1/.vault-meta/transport.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d.update(manual_override=True, preferred="mcp-obsidian", fallback_chain=["mcp-obsidian", "filesystem"])
json.dump(d, open(p, "w"))
PY
( cd "$SANDBOX" && PATH="$SANDBOX/bin-on:$BASE_PATH" bash "$DETECT" --vault "$V1" --force --quiet )
S="$V1/.vault-meta/transport.json"
assert_eq "override: preferred kept" '"mcp-obsidian"' "$(field "$S" preferred)"
assert_eq "override: chain kept" '["mcp-obsidian", "filesystem"]' "$(field "$S" fallback_chain)"
assert_eq "override: flag kept" 'true' "$(field "$S" manual_override)"
assert_eq "override: cli still refreshed" '"obsidian"' "$(field "$S" available.cli.binary)"

# ── --peek writes nothing ────────────────────────────────────────────────────
V5="$SANDBOX/vault-peek"; mkdir -p "$V5/wiki" "$V5/.raw"
out="$( cd "$SANDBOX" && PATH="$BASE_PATH" bash "$DETECT" --vault "$V5" --peek --quiet )"
assert_eq "peek prints a snapshot" '"filesystem"' "$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin)["preferred"]))')"
assert_eq "peek creates no .vault-meta" "no" "$([ -e "$V5/.vault-meta" ] && echo yes || echo no)"

echo ""
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
