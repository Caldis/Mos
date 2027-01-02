#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
cd "$ROOT_DIR"

failures=0

fail() {
  echo "FAIL: $*"
  failures=$((failures + 1))
}

pass() {
  echo "PASS: $*"
}

require_file() {
  local path="$1"
  [[ -f "$path" ]] && pass "file exists: $path" || fail "missing file: $path"
}

require_absent_dir() {
  local path="$1"
  [[ ! -d "$path" ]] && pass "legacy dir absent: $path" || fail "unexpected legacy dir exists: $path"
}

require_contains() {
  local path="$1"
  local pattern="$2"
  if grep -REq "$pattern" "$path"; then
    pass "$path contains /$pattern/"
  else
    fail "$path missing /$pattern/"
  fi
}

require_not_contains() {
  local path="$1"
  local pattern="$2"
  if grep -REq "$pattern" "$path"; then
    fail "$path unexpectedly contains /$pattern/"
  else
    pass "$path avoids /$pattern/"
  fi
}

require_thin_entrypoint() {
  local path="$1"
  local pattern="$2"
  local max_lines="$3"
  require_file "$path"
  require_contains "$path" "$pattern"
  local line_count
  line_count=$(wc -l < "$path" | tr -d ' ')
  if [[ "$line_count" -le "$max_lines" ]]; then
    pass "$path stays thin ($line_count <= $max_lines lines)"
  else
    fail "$path grew too thick ($line_count > $max_lines lines); keep rules in AGENTS.md"
  fi
}

require_file AGENTS.md
require_file .agents/INDEX.md
require_file .agents/docs/code-map.md
require_file .agents/docs/testing.md
require_file .agents/docs/quality-gates.md
require_file .agents/docs/scroll-pipeline-gate.md
require_file .agents/docs/hotkey-pipeline-gate.md
require_file .agents/docs/app-policy.md
require_file scripts/qa/check-scroll-pipeline.sh
require_file scripts/qa/check-hotkey-pipeline.sh
require_file scripts/qa/check-hil-bench.sh
require_file scripts/qa/lint-scroll-boundary.sh
require_file scripts/qa/lint-hotkey-boundary.sh
require_file scripts/qa/lint-pr-hygiene.sh
require_file scripts/qa/audit-release-no-test-leak.sh
require_file scripts/qa/scroll-pipeline/BenchmarkSupport.swift
require_file scripts/qa/scroll-pipeline/golden-baseline.json
require_file scripts/qa/scroll-pipeline/regression-report.html
require_file scripts/qa/hotkey-pipeline/scenario-matrix.json
require_file scripts/qa/hotkey-pipeline/hotkey-benchmark.py
require_file scripts/qa/hotkey-pipeline/HotkeyBenchmarkSupport.swift
require_file MosTests/ScrollCoreHandleScrollTests.swift
require_file MosTests/ScrollUtilsLaunchpadTests.swift
require_file MosTests/HotkeyPipelineRegressionTests.swift
require_file .github/workflows/ci.yml
require_file .github/PULL_REQUEST_TEMPLATE.md
require_file .github/CODEOWNERS
require_file .agents/skills/README.md
require_file docs/README.md
require_file scripts/README.md
require_file website/README.md

# Issue forms set native types. GitHub supplies the initial status.
require_contains .github/ISSUE_TEMPLATE/bug-report.yml '^type: Bug$'
require_contains .github/ISSUE_TEMPLATE/feature-request.yml '^type: Feature$'
for form in .github/ISSUE_TEMPLATE/{bug-report,feature-request}.yml; do
  require_not_contains "$form" '^(labels|status):'
done

# Thin agent entrypoints
if [[ "$(cat CLAUDE.md 2>/dev/null || true)" == "@AGENTS.md" ]]; then
  pass "CLAUDE.md points to AGENTS.md"
else
  fail "CLAUDE.md must contain only @AGENTS.md"
fi

require_thin_entrypoint CODEX.md 'AGENTS\.md' 10
require_thin_entrypoint .github/copilot-instructions.md '@\.\./AGENTS\.md' 10

# Shared skills symlinks
if [[ -L .claude/skills && "$(readlink .claude/skills)" == "../.agents/skills" ]]; then
  pass ".claude/skills points to ../.agents/skills"
else
  fail ".claude/skills must point to ../.agents/skills"
fi

if [[ -L .codex/skills && "$(readlink .codex/skills)" == "../.agents/skills" ]]; then
  pass ".codex/skills points to ../.agents/skills"
else
  fail ".codex/skills must point to ../.agents/skills"
fi

# Core rules in AGENTS.md
require_contains AGENTS.md '\.agents/INDEX\.md'
require_contains AGENTS.md 'git status --short'
require_contains AGENTS.md 'xcodebuild -scheme Debug'
require_contains AGENTS.md 'LOGI_REAL_DEVICE=1'
require_contains AGENTS.md 'scripts/qa/lint-logi-boundary\.sh'
require_contains AGENTS.md 'scripts/qa/lint-hotkey-boundary\.sh'
require_contains AGENTS.md 'scripts/qa/lint-agents\.sh'
require_contains AGENTS.md 'scripts/qa/check-scroll-pipeline\.sh'
require_contains AGENTS.md 'scripts/qa/check-hotkey-pipeline\.sh'
require_contains AGENTS.md 'scripts/qa/check-hil-bench\.sh'
require_contains AGENTS.md 'NSLocalizedString'
require_contains AGENTS.md 'macOS 10\.13'
require_contains AGENTS.md '人类确认'
require_contains AGENTS.md '用户确认后执行'
require_contains AGENTS.md '并行开发与提交规范'
require_contains AGENTS.md '基于 `master`'
require_contains AGENTS.md '禁止主动执行 `git push`'
require_contains AGENTS.md '跟进对应 workflow 直至全部运行结束'

# Dynamic check: every .agents/docs/*.md must be registered in .agents/INDEX.md
for doc in .agents/docs/*.md; do
  require_file "$doc"
  require_contains .agents/INDEX.md "$(printf '%s' "$doc" | sed 's/[.[\*^$]/\\&/g')"
done

# Dynamic check: every skill under .agents/skills/*/ must have SKILL.md and be registered
skill_count=0
for skill_dir in .agents/skills/*/; do
  [[ -d "$skill_dir" ]] || continue
  skill_name="$(basename "$skill_dir")"
  skill_file=".agents/skills/${skill_name}/SKILL.md"
  require_file "$skill_file"
  # YAML treats whitespace followed by # as a comment even inside Markdown backticks.
  if sed -n '1,/^---$/p' "$skill_file" | grep -Eq "^description:[[:space:]]+[^[:space:]\"'|>].*[[:space:]]#"; then
    fail "$skill_file: quote the description or use a YAML block scalar to preserve # references"
  fi
  require_contains .agents/INDEX.md "$(printf '%s' "$skill_file" | sed 's/[.[\*^$]/\\&/g')"
  require_contains .agents/skills/README.md "^## ${skill_name}$"
  skill_count=$((skill_count + 1))
done
if [[ "$skill_count" -ge 1 ]]; then
  pass "skills registered: $skill_count"
else
  fail "expected at least 1 skill under .agents/skills/"
fi

# mos-cli skill canonical sync check (when present)
if [[ -f Mos/CLI/Skill/SKILL.md || -f .agents/skills/mos-cli/SKILL.md ]]; then
  if cmp -s Mos/CLI/Skill/SKILL.md .agents/skills/mos-cli/SKILL.md; then
    pass "mos-cli SKILL.md matches canonical Mos/CLI/Skill/SKILL.md"
  else
    fail "mos-cli SKILL.md differs from Mos/CLI/Skill/SKILL.md"
  fi
fi

# Core doc invariants
require_contains .agents/INDEX.md '历史 plans'
require_contains .agents/docs/code-map.md 'scripts/qa/lint-logi-boundary\.sh'
require_contains .agents/docs/testing.md 'xcodebuild -scheme Debug'
require_contains .agents/docs/testing.md 'LOGI_REAL_DEVICE=1'
require_contains .agents/docs/quality-gates.md 'CURRENT_PROJECT_VERSION'
require_contains .agents/docs/quality-gates.md 'NSLocalizedString'
require_contains .agents/docs/quality-gates.md 'String\(localized:\)'

# Release skill invariants
require_contains .agents/skills/release-preparation/SKILL.md 'scripts/release/prepare_zip\.sh'
require_contains .agents/skills/release-preparation/SKILL.md 'scripts/release/update_appcast\.sh'
require_contains .agents/skills/release-preparation/SKILL.md 'scripts/release/create_gh_draft\.sh'
require_contains .agents/skills/release-preparation/SKILL.md 'Do not publish the release'
require_contains .agents/skills/release-preparation/SKILL.md 'run `git push` as part of the autonomous release command sequence'

# Regression guards against stale paths and split doc directories
require_absent_dir .agents/evals
require_absent_dir .superpowers
require_absent_dir docs/superpowers
require_absent_dir website/docs
require_absent_dir website/archive
require_absent_dir website/backup
require_absent_dir packaging
require_absent_dir tools
require_not_contains .agents/skills/release-preparation/SKILL.md 'bash \.skills/release-preparation/scripts'
require_not_contains .agents/docs 'xcodebuild.*-target Mos'
require_not_contains .agents/skills 'xcodebuild.*-target Mos'
require_not_contains .agents/INDEX.md 'cross-review'
require_not_contains .agents/skills/README.md 'cross-review'

if python3 "$ROOT_DIR/scripts/qa/lint-storyboard.py"; then
  pass "storyboard static integrity lint passed"
else
  fail "storyboard static integrity lint failed"
fi

if [[ "$failures" -gt 0 ]]; then
  echo "AGENTS lint failed with $failures issue(s)."
  exit 1
fi

echo "AGENTS lint passed."
