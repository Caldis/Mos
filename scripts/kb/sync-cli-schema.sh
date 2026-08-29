#!/bin/bash
# 刷新官网 KB 的 CLI schema 快照 (website/lib/kb/cli-schema.json).
# 快照由 CLIKnowledgeSyncTests 在 MOS_UPDATE_KB_SCHEMA=1 下写出 —
# 生成器与守门测试共用同一序列化路径, 保证零漂移.
set -euo pipefail
cd "$(dirname "$0")/../.."

if pgrep -fl "Mos Debug.app" >/dev/null 2>&1; then
  echo "error: a 'Mos Debug' instance is running; quit it before running tests" >&2
  echo "       (xcodebuild test 会重签并可能触发 TCC 弹窗, 见 AGENTS.md)" >&2
  exit 1
fi

TEST_RUNNER_MOS_UPDATE_KB_SCHEMA=1 xcodebuild \
  -scheme Debug -destination 'platform=macOS' test \
  -only-testing:MosTests/CLIKnowledgeSyncTests \
  CODE_SIGN_IDENTITY="Apple Development" DEVELOPMENT_TEAM=N7Z52F27XK \
  | grep -E "Test Case|Test Suite '.*' (passed|failed)|TEST" || true

echo
echo "== snapshot diff =="
git diff --stat website/lib/kb/cli-schema.json || true
