---
name: mos-cli
description: Operate and provision Mos (macOS smooth-scrolling app) through its embedded CLI — inspect status, read and modify every setting including per-application exceptions, and batch-provision machines with config export/import. Use when a task asks to control Mos behavior, tune scrolling parameters, manage per-app scroll or button configs, or automate Mos from the command line.
---

# Mos CLI Ops

Use this skill to operate Mos safely and consistently through the `mos` CLI.
The CLI help is the single source of truth — this skill only tells you how to
find and use it, never duplicates it.

## Startup

1. Resolve the executable in this order:
   - `mos` in `PATH`
   - `/Applications/Mos.app/Contents/MacOS/Mos`
   - Ask the user where Mos is installed.
   The app binary IS the CLI: invoking it with a subcommand never launches or
   disturbs the GUI. A permanent `mos` command comes from Mos preferences →
   General → CLI → "Show Me How…" → Add, or from:
   `ln -s "/Applications/Mos.app/Contents/MacOS/Mos" /usr/local/bin/mos`
2. Establish baseline: run `mos version` and `mos --json status`.
   Effect timing needs no special handling: with Mos running, writes apply
   immediately; with Mos closed, writes apply on next launch (the reply says
   which). The CLI never launches the app. `status` flags one exceptional
   state — `mode: "unreachable"` (Mos runs without a CLI port): do not
   attempt writes there; follow the error guidance.
3. Keep this skill paired with the binary: the skill ships inside the app,
   so an installed copy can lag after a Mos update. When `status` reports
   `installedSkill: "out-of-sync"`, run `mos skill install`; for a copy
   installed in a custom location, re-read `mos skill print` and refresh it.
3. Prefer `--json` for machine parsing. Output is a single-line envelope
   `{"ok":bool,"error":string|null,"data":{...}}` on stdout; human notes go to
   stderr.

## Discovery

`mos --help`, `mos help <command>`, `mos help settings`, `mos help exit-codes`,
and `mos schema --json` are THE reference for commands, setting keys, types,
ranges and defaults. Never rely on memorized keys or this skill for them —
always discover from the installed binary, which matches its own version.

## Baseline context workflow

Before mutating settings, collect current state:

1. `mos --json status`
2. `mos --json get`
3. `mos --json app list` (when per-app work is involved)

## Mutation rules

1. Use minimal deltas: set only the keys you intend to change.
2. Batch related changes into one `set` invocation.
3. All assignments are validated before anything is applied — a non-zero exit
   means nothing changed.
4. Pass `null` to clear a nullable key (see `mos help settings`).
5. Use `--live` when the change must take effect immediately in the running
   app; otherwise writes apply immediately when Mos runs and on next launch
   when it does not (stderr notes the deferred case).
6. For complex values (hotkeys, button bindings), first `get` the current
   value and use it as the template; JSON values are passed inline.

## Verify after write

Re-read the touched keys after mutating. `set` replies already echo the
effective values; treat a mismatch as a failure. Scroll parameters take
effect on the next scroll gesture.

## Batch provisioning

1. On the reference machine: `mos config export --file mos-config.json`
2. On each target machine: `mos config import --file mos-config.json`
   (offline import on a fresh machine is first-launch-safe; add `--replace`
   for exact cloning, `--lenient` to skip keys unknown to older versions).
3. Verify with `mos --json get` afterwards.

## Failure handling

Exit codes are semantic — read `mos help exit-codes` once per session and
branch on them. On exit 2, Mos is running but unreachable: ask the user to
update or restart Mos rather than retrying blindly; never try to edit
preference files behind a running Mos.
