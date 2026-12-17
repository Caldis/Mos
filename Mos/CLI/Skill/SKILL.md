---
name: mos-cli
description: Control, configure, and troubleshoot Mos (macOS smooth-scrolling app) through its embedded `mos` CLI. Use when asked to inspect Mos status or permissions, tune scrolling feel, manage per-app scroll or button exceptions, export and import Mos settings, or diagnose a Mos bug and prepare a GitHub issue report.
---

# Mos CLI

Operate and troubleshoot Mos through its embedded `mos` CLI. The CLI help and schema are the single source of truth — always discover commands, keys, types, ranges, and defaults from the installed binary rather than memorizing them.

## 1. Resolve & Baseline

1. Locate the executable: prefer `mos` in `PATH`. If absent, tell the user to add it in Mos Preferences -> General (first tab) -> Agent Integration -> Show Me How… (or use `/Applications/Mos.app/Contents/MacOS/Mos` only on Mos versions with embedded CLI — older builds ignore subcommands and launch the GUI).
2. Run `mos --json status` first. Prefer `--json` for machine parsing (`{"ok":bool,"error":string|null,"data":{...}}` on stdout; notes on stderr).
3. If `status` reports `mode: "unreachable"`, do not attempt writes; ask the user to restart or update Mos. Never edit preference plist files behind a running Mos.
4. If `installedSkill` is `"out-of-sync"`, refresh with `mos skill install` (or `mos skill print` for custom agent directories).

## 2. Progressive Discovery

Query only what the current task needs:
- Overview & per-command usage: `mos --help`, `mos help <command>`
- Every addressable key, type, range, and default: `mos help settings` or `mos schema --json`
- Semantic exit codes: `mos help exit-codes`

## 3. Safe Configuration Workflow (Settings Changes Only)

When the user asks to inspect or change Mos settings (not bug reporting):
1. Read before mutating: `mos --json status`, `mos --json get`, and `mos --json app list` (when touching per-app rules).
2. Apply minimal deltas and batch related keys into one `set` call. Validation is atomic (non-zero exit = nothing written).
3. For complex JSON values (hotkeys, button bindings), `get` the current value first as a template; pass `null` to clear nullable keys.
4. For per-app scroll or button overrides, see `mos help app` for the independent mode flags alongside per-app keys.
5. Verify touched keys after every write.

## 4. Troubleshooting & GitHub Issue Diagnostics

Follow this interactive, consent-first flow whenever the user reports a Mos problem or asks to prepare a GitHub issue (overrides Section 3 until the user consents):

1. **Interview first; do NOT read user settings before consent** (respond in the user's language):
   - Before explicit consent, run ONLY `mos --json status` and `mos help ...`. Do NOT run `mos get`, `mos app list`, `mos config export`, or `mos debug doctor/capture`.
   - Ask what happened (symptom, expected vs actual behavior), whether it affects one app or the whole system, what mouse/trackpad model and connection type (Bluetooth, USB receiver, wired) they use, and the reproduction steps.
2. **Ask explicit permission before collecting diagnostics**:
   - Explain that Mos can collect privacy-sanitized system, display, permission, configuration, and short live scroll/mouse-button diagnostics for troubleshooting and submitting to GitHub — excluding keystrokes, window titles, personal file paths, custom open-target paths/scripts, hardware serials, and unrelated running apps.
   - Wait for the user's explicit consent before running `mos debug ...`.
3. **Enable opt-in Diagnostic Capture**:
   - Diagnostic capture is OFF by default for zero runtime overhead, and the CLI cannot turn it on.
   - Check `mos --json debug status`. If `enabled` is `false`, ask the user to open **Mos Preferences -> General (first tab) -> Agent Integration -> click "Show Me How…" -> Allow Diagnostic Capture** (include the English control names alongside the user's language so buttons are easy to locate), then confirm once enabled.
4. **Collect sanitized diagnostics, then turn capture off**:
   - Always collect config and environment summaries for troubleshooting/issues via `mos --json debug doctor` (privacy-sanitized) rather than raw `mos get`, `mos app list`, or `mos config export` stdout.
   - If reproducing a live scroll or mouse-button symptom, coordinate timing with the user, then run `mos --json debug capture --seconds 8` (use `--scope button` or `--scope all` for mouse-button issues). If zero input events are captured, ask the user whether to retry once while actively reproducing the symptom.
   - Immediately turn capture off with `mos debug off` once collection completes (it also auto-disables after inactivity, on sleep/user switch, or on app quit).
   - If diagnostics reveal a clear local cause (stale Accessibility permission, conflicting mouse utility, or a disabled rule), explain it and offer a fix before filing an issue. Never change user settings without separate user approval; for any temporary A/B check, back up to a local file (`mos config export --file <path>`, never stdout) and restore it afterward.
5. **Confirm before submitting to GitHub**:
   - Draft a clear bug report (English preferred, or bilingual if the user prefers) with symptom, reproduction steps, environment, and the sanitized diagnostic summary.
   - **Show the complete report and every diagnostic block to the user and wait for explicit approval** before opening or submitting an issue at `https://github.com/Caldis/Mos/issues/new?template=bug-report.yml` (via `gh` if available and approved, or by giving the user the ready-to-paste report).

## 5. Knowledge Base (Fetch Only When Needed)

Consult these pages only when the user asks for advanced recipes, troubleshooting, or reference details beyond `mos --help`:
- Tuning recipes & scrolling feel (`tuning`, `speed`, `step`, `duration`): https://mos.caldis.me/kb/en/tips/tuning/
- Backup, restore & multi-Mac provisioning (`export`, `import`, `replace`, `lenient`): https://mos.caldis.me/kb/en/tips/provisioning/
- CLI reference & automation workflows (`cli`, `schema`, `app`): https://mos.caldis.me/kb/en/cli/
- Permissions, compatibility & AI-assisted diagnostics (`accessibility`, `debug`, `not working`): https://mos.caldis.me/kb/en/troubleshooting/
