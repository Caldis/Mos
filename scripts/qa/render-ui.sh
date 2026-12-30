#!/bin/bash
# UI 布局验证一键脚本: 跑 MosTests/UILayoutSmokeTests 并列出渲染 PNG 路径.
# 断言: 全子树无约束歧义 (hasAmbiguousLayout)、无坍缩文本、高度区间;
# 产物: 双外观 (dark/light) 已垫底色的 PNG, 供人工目检.
# 前置: 无 Mos Debug 实例在跑 (test host 启动会终止已有实例).
set -euo pipefail
cd "$(dirname "$0")/../.."

if pgrep -f "Mos Debug.app" >/dev/null 2>&1; then
  echo "error: Mos Debug 正在运行, 先退出它 (Xcode 停止调试或 quit 应用) 再执行" >&2
  exit 1
fi

IDENTITY="${MOS_TEST_SIGN_IDENTITY:-Apple Development}"
TEAM="${MOS_TEST_TEAM:-N7Z52F27XK}"
LOG="$(mktemp -t mos-render-ui)"

if ! xcodebuild -scheme Debug -destination 'platform=macOS' test \
  -only-testing:MosTests/UILayoutSmokeTests \
  CODE_SIGN_IDENTITY="$IDENTITY" DEVELOPMENT_TEAM="$TEAM" \
  > "$LOG" 2>&1; then
  echo "UILayoutSmokeTests failed; last lines:" >&2
  tail -40 "$LOG" >&2
  exit 1
fi

grep -E "Test Suite 'UILayoutSmokeTests'" "$LOG" | tail -1
echo "渲染产物 (逐张目检):"
grep -oE "\[UILayoutSmoke\] rendered .+" "$LOG" | sed 's/\[UILayoutSmoke\] rendered /  /'
