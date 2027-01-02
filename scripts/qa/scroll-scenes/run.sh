#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
scroll="$here/../../../Mos/ScrollCore"
scenes="$scroll/Scenes"
case "${1:-}" in
    replay|bench|capture) ;;
    *) echo 'Usage: run.sh replay [ishot-manual|fixture.json] | bench | capture ishot-manual --live' >&2; exit 2 ;;
esac
tmp="$(mktemp -d "${TMPDIR:-/tmp}/mos-scenes.XXXXXXXX")"
trap 'rm -rf -- "$tmp"' EXIT
xcrun clang -O2 -std=c11 -c "$scenes/ScrollSceneState.c" -o "$tmp/state.o"
xcrun swiftc -O -whole-module-optimization -swift-version 5 \
    -import-objc-header "$scenes/ScrollSceneState.h" "$tmp/state.o" \
    "$scroll/../Options/ScrollSceneSettings.swift" "$scenes"/ScrollScene{Router,Regions,Probe}.swift "$scroll/ApplicationSwitcherMonitor.swift" \
    "$here/main.swift" -o "$tmp/scenes"
if [[ "$1" == replay && "${2:-ishot-manual}" == ishot-manual ]]; then
    set -- replay "$here/fixtures/ishot-manual.json"
fi
"$tmp/scenes" "$@"
