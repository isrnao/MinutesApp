#!/bin/bash
# Gijineko.app を dist/ に作って署名する。/Applications には置かない（置くのはユーザーの確認を取ってから）。
# 通常は固定署名。MINUTES_VERIFY_ONLY=1 のときだけ鍵不要の検証用候補を別に作る。
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MINUTES_ROOT"

configuration="${1:-release}"
SIGN_NAME="${SIGN_NAME:-MinutesApp Local Signing}"
destination="$MINUTES_ROOT/dist/local"
MINUTES_LLAMA_DIR="$(/usr/bin/python3 -B scripts/prepare_local.py --llama)"
mkdir -p "$destination"
stage="$(mktemp -d "$destination/.packing.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
APP="$stage/Gijineko.app"

if [ "${MINUTES_VERIFY_ONLY:-0}" = 1 ]; then
    if [ "${MINUTES_REQUIRE_SIGNING:-0}" = 1 ]; then
        echo "検証専用と固定署名の両方は指定できません" >&2
        exit 1
    fi
    identity=""
    MINUTES_CANDIDATE_ONLY=1
else
    identities="$(security find-identity -p codesigning 2>/dev/null | awk -v name="\"$SIGN_NAME\"" 'index($0,name) && length($2)==40 {print $2}' | sort -u || true)"
    identity="$(printf '%s\n' "$identities" | head -1)"
    if [ "$identity" != "$identities" ]; then
        echo "同名の署名鍵が複数あります。SIGN_NAME を確認してください" >&2
        exit 1
    fi
    previous="$destination/Gijineko.app"
    # 改名前の版（MinutesApp.app）しかなければ、それと証明書を照合する。
    [ -d "$previous" ] || previous="$destination/MinutesApp.app"
    if [ -d "$previous" ] && [ -n "$identity" ]; then
        old="$(codesign -d -r- "$previous" 2>&1 | sed -n 's/.*certificate leaf = H"\([0-9a-fA-F]*\)".*/\1/p' | tr a-f A-F)"
        if [ -n "$old" ] && [ "$identity" != "$old" ]; then
            echo "署名証明書が前の版と一致しません" >&2
            exit 1
        fi
    fi
    if [ -z "$identity" ]; then
        echo "固定署名に必要な鍵がありません。既存のアプリは変更しません" >&2
        exit 1
    fi
fi

scripts/build.sh "$configuration"
bin_dir="$(minutes_swift build -c "$configuration" --show-bin-path)"
binary="$bin_dir/Gijineko"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$binary" "$APP/Contents/MacOS/Gijineko"
cp Support/Icons/{AppIcon.icns,MenuFrames.json} "$APP/Contents/Resources/"
for state in Idle Watching Recording Processing Diarizing AwaitingNames Writing PermissionMissing; do
    cp Support/Icons/Menu"${state}"{Template,Template@2x,Frames}.png "$APP/Contents/Resources/"
done
cp Sources/MinutesRuntime/Resources/ja_v4.md "$APP/Contents/Resources/ja_v4.md"

# Haas 1.5 は本体に同梱し、配布後に取得しない。共通モデルの検査一覧は v3 用。
haas="$MINUTES_ROOT/.deps/offline/haas15"
/usr/bin/python3 -B scripts/verify_haas.py "$haas"
cp Sources/MinutesRuntime/Resources/shared_models.json "$APP/Contents/Resources/"
cp -c "$haas"/*.gguf "$APP/Contents/Resources/"
cp "$haas"/*-LICENSE.txt "$APP/Contents/Resources/"

build_number="$(date +%Y%m%d%H%M)"
sed -e "s/@VERSION@/$(grep -E 'static let version' Sources/MinutesCore/AppIdentity.swift | sed -E 's/.*"(.*)".*/\1/')/" \
    -e "s/@BUILD@/$build_number/" Support/Info.plist > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# 検証した b13030 の原本から毎回作る。旧版のアプリには依存しない。
helpers="$APP/Contents/Helpers"
frameworks="$APP/Contents/Frameworks"
mkdir -p "$helpers" "$frameworks"
cp "$haas/speech" "$helpers/"
codesign --force --sign "${identity:--}" --identifier local.llm-minutes.speech "$helpers/speech"
codesign --verify --strict "$helpers/speech"
cp -L "$MINUTES_LLAMA_DIR/llama-server" "$helpers/"
for lib in "$MINUTES_LLAMA_DIR"/*.dylib; do
    [ -f "$lib" ] || continue
    cp -L "$lib" "$frameworks/"
done
for item in "$frameworks"/*.dylib "$helpers/llama-server"; do
    [ -f "$item" ] || continue
    while read -r dep; do
        case "$dep" in
            /usr/lib/*|/System/Library/*) continue ;;
        esac
        base="${dep##*/}"
        if [ ! -f "$frameworks/$base" ]; then
            echo "不足する依存ライブラリ $base" >&2
            exit 1
        fi
        install_name_tool -change "$dep" "@executable_path/../Frameworks/$base" "$item"
    done < <(otool -L "$item" | tail -n +2 | sed -E 's/^[[:space:]]+//; s/ \(compatibility version.*$//')
    codesign --force --sign "${identity:--}" "$item"
    codesign --verify --strict "$item"
done
cp "$bin_dir/minutes" "$APP/Contents/Helpers/minutes-asr"
codesign --force --sign "${identity:--}" --identifier local.llm-minutes.asr "$APP/Contents/Helpers/minutes-asr"
codesign --verify --strict "$APP/Contents/Helpers/minutes-asr"

if [ -n "$identity" ]; then
    codesign --force --sign "$identity" --identifier "local.llm-minutes.app" \
        --entitlements Support/Gijineko.entitlements "$APP"
    echo "署名: $SIGN_NAME ($identity)"
else
    codesign --force --sign - --identifier "local.llm-minutes.app" \
        --entitlements Support/Gijineko.entitlements "$APP"
    echo "署名: 簡易署名（ビルド検証専用）"
fi
codesign --verify --deep --strict "$APP"
codesign -d -r- "$APP" 2>&1 | sed -n 's/^designated => /指定要件: /p'
/usr/bin/python3 -B scripts/verify_bundle.py "$APP"
# 実際のヘルパーが移設後のライブラリを読み込めることも確認する。
"$APP/Contents/Helpers/llama-server" --version
"$APP/Contents/Helpers/minutes-asr" version
mkdir "$stage/bin"
cp "$bin_dir/minutes" "$stage/bin/"
mkdir "$stage/bin/Gijineko_MinutesRuntime.bundle"
cp "$APP/Contents/Resources/"{ja_v4.md,shared_models.json} "$stage/bin/Gijineko_MinutesRuntime.bundle/"
ln -s ../Gijineko.app/Contents/Helpers "$stage/bin/Helpers"
ln -s ../Gijineko.app/Contents/Frameworks "$stage/bin/Frameworks"
"$stage/bin/minutes" version

if [ -d "$HOME/Library/Application Support/MinutesApp/Models/v3" ] && [ "${MINUTES_CANDIDATE_ONLY:-0}" != 1 ]; then
    "$stage/bin/minutes" doctor
fi
if [ "${MINUTES_CANDIDATE_ONLY:-0}" = 1 ]; then
    candidate="$(mktemp -d "$destination/candidate.XXXXXXXX")"
    mv "$APP" "$stage/bin" "$candidate/"
    echo "検証用　$candidate"
    exit 0
fi
if [ -e "$destination/Gijineko.app" ] || [ -e "$destination/MinutesApp.app" ] || { [ -d "$stage/bin" ] && [ -e "$destination/bin" ]; }; then
    backup="$(mktemp -d "$destination/previous.XXXXXXXX")"
    for old in Gijineko MinutesApp; do
        if [ -e "$destination/$old.app" ]; then mv "$destination/$old.app" "$backup/"; fi
    done
    if [ -d "$stage/bin" ] && [ -e "$destination/bin" ]; then mv "$destination/bin" "$backup/"; fi
    echo "前の版を保管しました　$backup"
fi
mv "$APP" "$destination/"
if [ -d "$stage/bin" ]; then mv "$stage/bin" "$destination/"; fi
echo "作成　$destination/Gijineko.app"
