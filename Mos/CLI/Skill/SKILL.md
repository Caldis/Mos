---
name: mos-cli
description: Control and configure Mos (macOS smooth-scrolling app) through its embedded `mos` CLI. Use when asked to inspect Mos status or permissions, tune scrolling feel, manage per-app scroll or button exceptions, or export and import Mos settings.
---

# Mos CLI

Operate Mos through its embedded `mos` CLI. The CLI help and schema are the single source of truth — always discover commands, keys, types, ranges, and defaults from the installed binary rather than memorizing them.

## 1. Resolve & Baseline

1. Locate the executable: prefer `mos` in `PATH`. If absent, tell the user to add it in Mos Preferences -> General -> Agent Integration (or use `/Applications/Mos.app/Contents/MacOS/Mos` only on Mos versions with embedded CLI — older builds ignore subcommands and launch the GUI).
2. Run `mos --json status` first. Prefer `--json` for machine parsing (`{"ok":bool,"error":string|null,"data":{...}}` on stdout; notes on stderr).
3. If `status` reports `mode: "unreachable"`, do not attempt writes; ask the user to restart or update Mos. Never edit preference plist files behind a running Mos.
4. If `installedSkill` is `"out-of-sync"`, refresh with `mos skill install` (or `mos skill print` for custom agent directories).

## 2. Progressive Discovery

Query only what the current task needs:
- Overview & per-command usage: `mos --help`, `mos help <command>`
- Every addressable key, type, range, and default: `mos help settings` or `mos schema --json`
- Semantic exit codes: `mos help exit-codes`

## 3. Safe Workflow

1. Read before mutating: `mos --json status`, `mos --json get`, and `mos --json app list` (when touching per-app rules).
2. Apply minimal deltas and batch related keys into one `set` call. Validation is atomic (non-zero exit = nothing written).
3. For complex JSON values (hotkeys, button bindings), `get` the current value first as a template; pass `null` to clear nullable keys.
4. For per-app scroll overrides, explicitly pass `inherit=false` alongside `scroll.*` keys (see `mos help app`).
5. Verify touched keys after every write.

## 4. Knowledge Base (Fetch Only When Needed)

Consult these pages only when the user asks for advanced recipes, troubleshooting, or reference details beyond `mos --help`:
- Recommended app & feel presets JSON (`presets`, `exceptions`, `figma`, `photoshop`, `remote desktop`): https://mos.caldis.me/kb/presets.json
- Tuning recipes & scrolling feel (`tuning`, `speed`, `step`, `duration`): https://mos.caldis.me/kb/en/tips/tuning/
- Backup, restore & multi-Mac provisioning (`export`, `import`, `replace`, `lenient`): https://mos.caldis.me/kb/en/tips/provisioning/
- CLI reference & automation workflows (`cli`, `schema`, `app`): https://mos.caldis.me/kb/en/cli/
- Permissions, compatibility & troubleshooting (`accessibility`, `not working`): https://mos.caldis.me/kb/en/troubleshooting/
