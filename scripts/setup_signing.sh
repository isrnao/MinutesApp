#!/bin/bash
# Mac のターミナルで本人が実行する。証明書の信頼設定、TCC、ログイン項目は変更しない。
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/env.sh
if [ -n "$(lsappinfo find bundleid=local.llm-minutes.app)" ] || pgrep -x 'Gijineko|MinutesApp' >/dev/null; then
    echo "録音・処理を終え、Gijineko を終了してから再実行してください" >&2
    exit 1
fi
minutes_check_toolchain
scripts/make_cert.sh
MINUTES_REQUIRE_SIGNING=1 scripts/make_app.sh release
app=dist/local/Gijineko.app
codesign --verify --deep --strict "$app"
for item in "$app" "$app"/Contents/Helpers/{minutes-asr,llama-server} "$app"/Contents/Frameworks/*.dylib; do
    signature=$(codesign -dv "$item" 2>&1)
    if [[ "$signature" == *"Signature=adhoc"* ]]; then
        echo "簡易署名のファイルが残っています" >&2
        exit 1
    fi
done
if [ -d "$HOME/Library/Application Support/MinutesApp/Models/v3" ]; then
    dist/local/bin/minutes doctor
else
    echo "モデルは未導入です。dist/local/bin/minutes install-models .deps/models-v3 で取り込めます。"
fi
echo "固定署名を確認しました。起動するには open dist/local/Gijineko.app を実行してください。"
