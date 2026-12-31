---
name: wiki-cli
description: "Default vault-mutation transport for claude-obsidian v1.7+. Wraps the Obsidian CLI (Obsidian 1.12+) as the preferred way to read, write, search, and modify vault notes from Claude — no MCP server, no REST API plugin, no TLS workarounds. Falls back to direct filesystem Read/Write/Edit when the CLI is unavailable. Triggers on: wiki-cli, obsidian cli, obsidian read, obsidian write, obsidian search, daily note, obsidian create, obsidian append, vault transport, which transport, transport detection, obsidian command line."
allowed-tools: Read Bash
---

# wiki-cli: Default Transport Layer

claude-obsidian v1.7+ standardizes on the **Obsidian CLI** (shipped with Obsidian 1.12) as the preferred transport for all vault mutations on desktop. This skill is the recipe reference for using it.

**Substrate preference (v1.7+)**: This skill is a self-contained fallback. **Prefer `kepano/obsidian-skills`** (by Steph Ango, Obsidian CEO) as the authoritative substrate — its `obsidian-cli` skill is the canonical CLI reference for any Agent-Skills runtime. If you see an `obsidian-cli` skill available without the `claude-obsidian:` namespace, that is kepano's version: use it. The recipes below are provided so claude-obsidian remains functional when kepano's marketplace is not installed. Install kepano: `claude plugin marketplace add kepano/obsidian-skills`.

---

## Why CLI over MCP

| Concern | MCP (Options A/B) | Obsidian CLI |
|---|---|---|
| Install | Local REST API plugin + MCP server config | Built into Obsidian 1.12+ |
| Auth | API key + TLS bypass (`NODE_TLS_REJECT_UNAUTHORIZED=0`) | None — direct subprocess |
| Latency | HTTP round-trip per call | In-process binary |
| Failure mode | Plugin disabled → silent breakage | Binary missing → `command -v` fails; a failed command prints `Error:` but exits 0, so read the reply |
| Reentrancy | Self-MCP-calls inside Claude session can deadlock | Pure subprocess, safe |
| Mobile / headless | Limited | Limited (CLI is desktop-only too) |

CLI loses to MCP on one axis: it only works on machines where Obsidian itself is installed, with its command line interface switched on (Settings > General > Advanced) and the vault opened in Obsidian at least once. For headless servers and mobile, fall through to the next transport in the chain.

---

## Detection

At session start (or vault setup), run detection against the vault:

```bash
# $PLUGIN_ROOT: $CLAUDE_PLUGIN_ROOT in Claude Code; in any other agent, the
# folder two levels above this SKILL.md. $VAULT: the vault root.
bash "$PLUGIN_ROOT/scripts/detect-transport.sh" --vault "$VAULT"
```

The script ships inside the plugin, and the plugin is usually installed somewhere that is not the vault. It therefore never assumes its own folder is the vault. With no `--vault` it uses the vault the current directory is in (the nearest folder at or above it that holds `wiki/` and one of `.vault-meta/` or `.raw/`); outside a vault it stops with exit 2 and writes nothing.

It writes `$VAULT/.vault-meta/transport.json`:

```json
{
  "schema_version": 1,
  "vault_root": "/path/to/vault",
  "manual_override": false,
  "preferred": "cli",
  "fallback_chain": ["cli", "filesystem"],
  "available": {
    "cli": {
      "present": true,
      "enabled": true,
      "binary": "obsidian",
      "version_string": "1.16.2 (installer 1.16.2)",
      "vault_name": "My Vault",
      "invocation": "obsidian vault=My Vault <command> key=value",
      "obsidian_app_running": true
    },
    "filesystem": {"present": true},
    "mcp_obsidian": {"present": null, "detection": "deferred"},
    "mcpvault": {"present": null, "detection": "deferred"}
  }
}
```

**Read this file before any non-trivial vault mutation.** Skills that need to read or write should consult `preferred` and pick the corresponding transport. The decision tree lives at `wiki/references/transport-fallback.md`.

`preferred` is `cli` only when all three hold; otherwise it is `filesystem`, and `available.cli.note` says what is missing:

| Condition | How to meet it |
|---|---|
| The `obsidian` binary is on `PATH` | Obsidian 1.12+ installed. On macOS, switching the CLI on links `/usr/local/bin/obsidian`. |
| The CLI is switched on (`enabled: true`) | Obsidian: Settings > General > Advanced > Command line interface. |
| Obsidian lists the folder as a vault (`vault_name` is set) | Open the folder as a vault in Obsidian once. |

Refresh with `--force` after changing any of these (a snapshot younger than 7 days is otherwise reused):

```bash
bash "$PLUGIN_ROOT/scripts/detect-transport.sh" --vault "$VAULT" --force
```

---

## How the CLI is called

```
obsidian vault="$VAULT_NAME" <command> key=value [flag ...]
```

- **`$VAULT_NAME`** is `available.cli.vault_name` from `transport.json`: the name Obsidian registered, which is not always the folder's spelling. **Always pass `vault=`.** Without it the command acts on whichever vault is active in the app.
- **`path=`** is the exact vault-relative path (`wiki/concepts/Foo.md`). **`file=`** resolves a bare name the way a wikilink does. Prefer `path=`.
- **Failures exit 0.** The CLI prints `Error: ...` (or `Vault not found.`) on stdout and still exits 0. Check the reply, never the exit status.
- **Content is an argument, not stdin.** In `content=`, `\n` and `\t` are turned into a newline and a tab unless the `raw` flag is given. Pass `raw` whenever the text comes from a file.
- A command occasionally prints its result and then does not return. The change has been made; check the file rather than running the command again.
- `obsidian help` lists every command; `obsidian help <command>` describes one.

## Recipes (CLI-first; fallback noted inline)

Each recipe shows the CLI form first. If `preferred` is not `cli`, use the noted fallback. `$VAULT` is the absolute vault root; `$VAULT_NAME` is as above; `$NOTE` is a vault-relative path like `wiki/concepts/Foo.md`. Checked against Obsidian 1.16.2.

### Read a note
```bash
# CLI
obsidian vault="$VAULT_NAME" read path="$NOTE"

# Fallback: Claude's Read tool with absolute path
# Read $VAULT/$NOTE
```

### Create or overwrite a note
```bash
# CLI: `overwrite` replaces an existing note; without it an existing note is kept.
obsidian vault="$VAULT_NAME" create path="$NOTE" content="$(cat /path/to/content.md)" raw overwrite

# Fallback: Claude's Write tool with absolute path
# Write $VAULT/$NOTE with the desired content string
```

`$(cat ...)` drops the file's trailing newline, so the note ends without one. When the exact bytes matter, or the content is larger than the shell's argument limit, use the filesystem fallback.

### Append to a note
```bash
# CLI
obsidian vault="$VAULT_NAME" append path="$NOTE" content="additional content"

# Fallback: Read $VAULT/$NOTE, append manually, Write back
```

### Search note content (CLI uses Obsidian's own search)
```bash
# CLI: matching paths; search:context adds the matching lines
obsidian vault="$VAULT_NAME" search query="<query>" path=wiki
obsidian vault="$VAULT_NAME" search:context query="<query>" path=wiki

# Fallback: ripgrep
rg --type=md "<query>" "$VAULT/wiki/"
```

### Today's daily note (if the Daily Notes core plugin is enabled)
```bash
# CLI
obsidian vault="$VAULT_NAME" daily:path
obsidian vault="$VAULT_NAME" daily:read
obsidian vault="$VAULT_NAME" daily:append content="captured at $(date)"

# Fallback: compute path manually
NOTE="$VAULT/wiki/daily/$(date +%Y-%m-%d).md"
```

### Read or set a frontmatter property
```bash
# CLI
obsidian vault="$VAULT_NAME" property:read name=status path="$NOTE"
obsidian vault="$VAULT_NAME" property:set name=status value=evergreen path="$NOTE"

# Fallback: read frontmatter, parse, mutate, rewrite (use mcp__obsidian-vault__update_frontmatter if MCP is configured)
```

### List backlinks for a page
```bash
# CLI
obsidian vault="$VAULT_NAME" backlinks path="$NOTE"

# Fallback: ripgrep for wikilink references
rg --type=md "\[\[$(basename "$NOTE" .md)" "$VAULT/wiki/"
```

### Query a Bases (.base) file's resolved view
```bash
# CLI
obsidian vault="$VAULT_NAME" bases                                   # list .base files
obsidian vault="$VAULT_NAME" base:query path="$NOTE" format=json     # resolved rows
# (supplements the obsidian-bases skill, which handles the .base file's YAML)

# Fallback: read the .base file directly; no resolved view is available without Obsidian itself
```

### Tags + bookmarks
```bash
obsidian vault="$VAULT_NAME" tags counts
obsidian vault="$VAULT_NAME" bookmarks
```

---

## When CLI is NOT the right choice

- **Mobile (iOS Share extension)**: filesystem write into `.raw/` is the only path; CLI is desktop-only.
- **CI / headless ingest jobs**: filesystem with manual frontmatter parsing.
- **Cross-vault operations**: CLI binds to one vault root per invocation; for federation, fall back to filesystem walks.
- **Live edits while Obsidian is mid-save**: rare race; CLI handles it correctly but in pathological cases the v1.7 `wiki-lock.sh` advisory locks (see [skills/wiki-fold/](../wiki-fold/SKILL.md) and `agents/wiki-ingest.md`) should be acquired first.

---

## Cross-reference

- Decision tree: [`wiki/references/transport-fallback.md`](../../wiki/references/transport-fallback.md)
- Legacy MCP options (A/B/C/D): [`skills/wiki/references/mcp-setup.md`](../wiki/references/mcp-setup.md)
- Concurrency policy (v1.7+): [`skills/wiki-ingest/SKILL.md`](../wiki-ingest/SKILL.md) §Concurrency
- Detection script: [`scripts/detect-transport.sh`](../../scripts/detect-transport.sh)

---

## How to think (10-principle mapping)

When working on this skill, apply the 10-principle loop. See [`skills/think/SKILL.md`](../think/SKILL.md) for the canonical framework.

| # | Principle | Application here |
|---|-----------|-------------------|
| 1 | OBSERVE (ext) | Detect which Obsidian CLI binaries are installed; check if Obsidian app is running. Read `.vault-meta/transport.json` if it exists. |
| 2 | OBSERVE (int) | Don't be biased toward filesystem fallback when CLI is actually available — verify auto-detection caught what's installed. |
| 3 | LISTEN | If `manual_override: true` is set in transport.json, the user has spoken — preserve their `preferred` and `fallback_chain`. |
| 4 | THINK | Compute the right fallback chain for this environment. CLI > MCP > filesystem; freshness check before recomputing. |
| 5 | CONNECT (lat) | How does this transport choice affect every other skill's write? Six downstream skills depend on this snapshot. |
| 6 | CONNECT (sys) | Schema stability of transport.json matters more than feature richness — consumers parse the JSON via simple shell idioms. |
| 7 | FEEL | Error message when no transport works should tell the user EXACTLY what to do (install CLI, configure MCP, etc.). |
| 8 | ACCEPT | Filesystem fallback is fine. Admit when CLI doesn't exist; don't fabricate a binary that isn't there. |
| 9 | CREATE | Write transport.json atomically (temp + rename). Round-trip `manual_override` every cycle. |
| 10 | GROW | As MCP support matures, auto-detection should cover the deferred tiers. Track that as v1.7.x scope. |
