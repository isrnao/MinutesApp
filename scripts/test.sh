#!/bin/bash
# テストを流す。引数はそのまま swift test に渡す（例: scripts/test.sh --filter SegmentBuilder）。
# モデルを使うテストは、モデルがあるときだけ動く（.enabled(if:)）。モデルを使うテストも流すときは、
# 普段使いの MinutesApp が録音・処理中でないことを先に確かめる。
set -euo pipefail
source "$(dirname "$0")/env.sh"
minutes_check_toolchain
cd "$MINUTES_ROOT"

log="$(mktemp -t minutes-test)"
trap 'rm -f "$log"' EXIT

set +e
minutes_swift test --disable-xctest "$@" > "$log" 2>&1
status=$?
set -e
# 失敗とエラーと、最後のまとめの行だけを出す。
grep -E '✘|error:' "$log" | head -50 || true
grep -E 'Test run with' "$log" | tail -1 || true

own_warnings="$(grep -E "^$MINUTES_PACKAGE/(Sources|Tests)/.*warning:" "$log" | sort -u || true)"
if [ -n "$own_warnings" ]; then
    echo "自分のターゲットに警告があります:" >&2
    echo "$own_warnings" >&2
    exit 1
fi
exit "$status"
