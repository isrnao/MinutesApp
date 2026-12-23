#!/bin/bash
# 音声エンジンもモデルも使わないテスト。通常のビルドとはキャッシュを分ける。
set -euo pipefail
cd "$(dirname "$0")/.."
export MINUTES_LOGIC_ONLY=1
if [ -f .mac-local/enabled ]; then
    source scripts/env.sh
    minutes_swift test --scratch-path "$MINUTES_LOCAL/logic" --disable-xctest --no-parallel "$@"
    exit $?
fi
exec xcrun swift test --scratch-path "$PWD/tmp/logic-build" --disable-xctest --no-parallel "$@"
