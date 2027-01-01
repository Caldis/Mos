# Scripts

Repository automation lives here.

- `github/`: GitHub Actions automation scripts and unit tests (`issue-lifecycle.mjs`, `issue-lifecycle.test.mjs`).
- `qa/`: repeatable quality gates that can be run locally or from tests (`lint-agents.sh`, `lint-logi-boundary.sh`, `lint-scroll-boundary.sh`, `lint-hotkey-boundary.sh`, `lint-pr-hygiene.sh`, `audit-release-no-test-leak.sh`, `check-scroll-pipeline.sh`, `check-hotkey-pipeline.sh`, `check-hil-bench.sh`, `test-logi-device.sh`, `render-ui.sh`, `mouse-input-qa.py`, `scroll-pipeline-benchmark.py`).
- `release/`: release preparation helpers used by the `release-preparation` agent skill.
