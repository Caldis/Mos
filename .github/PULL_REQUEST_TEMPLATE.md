## Summary

<!-- Describe what changed and why. Link any related issue or discussion (e.g. Fixes #123). -->

## Scope & Compatibility

- [ ] Changes are focused on a single topic without unrelated formatting sweeps
- [ ] Compatible with minimum deployment target macOS 10.13 (`#available` + fallback for newer APIs, `NSLocalizedString` instead of `String(localized:)`)
- [ ] Does not silently break legacy user data, persisted preferences, update checks, or Accessibility permission flows

## Verification

<!-- List exact commands run and key observed outcomes. -->

- [ ] Built and verified locally (`xcodebuild -scheme Debug ...` or `scripts/qa/check-scroll-pipeline.sh --auto`)

## Scroll Interpolation Pipeline Checklist (if touching `Mos/ScrollCore/` or display callbacks)

- [ ] `scripts/qa/lint-scroll-boundary.sh` passed
- [ ] `scripts/qa/check-scroll-pipeline.sh --auto` passed (Tier 1 deterministic tests + Tier 2 `-O` paired benchmark or `--headless` CI check)
- [ ] Any test/benchmark hooks in `Mos/` are strictly behind `#if DEBUG` or `#if DEBUG && MOS_SCROLL_BENCHMARK` (Release zero-leak)
- [ ] Did NOT modify `scripts/qa/scroll-pipeline/golden-baseline.json` or weaken thresholds in `MosTests/ScrollPipelineRegressionTests.swift` without maintainer approval and before/after curve comparison

## Hotkey & Per-App Policy Pipeline Checklist (if touching `Mos/ButtonCore/`, `Mos/InputEvent/`, `Mos/Integration/`, `Mos/Shortcut/`, `Mos/Options/ApplicationPolicyContext.swift`, `Mos/Logi/` divert/usage/session, or scroll hotkeys)

- [ ] `scripts/qa/lint-hotkey-boundary.sh` and `scripts/qa/lint-logi-boundary.sh` passed
- [ ] `scripts/qa/check-hotkey-pipeline.sh --auto` passed (Tier 1 21-scenario E2E matrix & enum exhaustiveness + Tier 2 `-O` real-slice hot-path zero-alloc budget)
- [ ] Any test seams in `Mos/` are strictly behind `#if DEBUG` (Release zero-leak)
- [ ] Did NOT remove scenarios from `scripts/qa/hotkey-pipeline/scenario-matrix.json` or weaken assertions in `MosTests/HotkeyPipelineRegressionTests.swift` without maintainer approval

## AI-Assisted Disclosure (if applicable)

- [ ] I reviewed every changed line, verified the behavior myself, and followed `AGENTS.md`
