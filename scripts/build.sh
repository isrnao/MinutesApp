#!/bin/bash
# 組み立てる。自分のターゲット（Sources/）に警告が 1 つでもあれば失敗にする。
# FluidAudio の警告は数えない（外の依存）。
#   scripts/build.sh            デバッグ版
#   scripts/build.sh release    リリース版
set -euo pipefail
source "$(dirname "$0")/env.sh"
minutes_check_toolchain
cd "$MINUTES_ROOT"

configuration="${1:-debug}"
log="$(mktemp -t minutes-build)"
trap 'rm -f "$log"' EXIT

if ! minutes_swift build -c "$configuration" > "$log" 2>&1; then
    tail -n 60 "$log" >&2
    exit 1
fi
grep -E 'Compiling minutes|Build complete' "$log" || true

own_warnings="$(grep -E "^$MINUTES_PACKAGE/(Sources|Tests)/.*warning:" "$log" | sort -u || true)"
if [ -n "$own_warnings" ]; then
    echo "自分のターゲットに警告があります:" >&2
    echo "$own_warnings" >&2
    exit 1
fi
echo "組み立て完了（${configuration}、自分のターゲットの警告 0）"
