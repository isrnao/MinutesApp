# 開発環境はスクリプト内だけで設定する。初回も同じオフライン構成を使う。
MINUTES_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MINUTES_LOCAL="$MINUTES_ROOT/.mac-local"
export MINUTES_ROOT MINUTES_LOCAL
# Anaconda などにある同名の lipo・otool・install_name_tool を使わない。
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
export MINUTES_PACKAGE="$MINUTES_LOCAL/package"
export CLANG_MODULE_CACHE_PATH="$MINUTES_LOCAL/cache/clang"
export SWIFTPM_MODULECACHE_OVERRIDE="$MINUTES_LOCAL/cache/swift"
echo_model="$MINUTES_ROOT/.deps/offline/localvqe-v1.4-aec-200K-f32.gguf"
if [ -f "$echo_model" ]; then
    export MINUTES_TEST_ECHO_MODEL="${MINUTES_TEST_ECHO_MODEL:-$echo_model}"
fi

minutes_check_toolchain() {
    local version
    version="$(xcrun swift --version 2>&1)"
    if [ "$(uname -m)" != arm64 ] || ! printf '%s\n' "$version" | grep -Eq 'Swift version 6\.([2-9]|[1-9][0-9]+)(\.| |$)'; then
        echo "Apple シリコンと Swift 6.2 以降の 6 系が必要です　$version" >&2
        echo "Xcode 16 では swift.org の Swift 6.2 以降を入れ、TOOLCHAINS にその識別子を指定してください（BUILD.md）" >&2
        return 1
    fi
    /usr/bin/python3 -B "$MINUTES_ROOT/scripts/prepare_local.py"
}

minutes_swift() {
    local command="$1"
    shift
    xcrun swift "$command" --package-path "$MINUTES_PACKAGE" --cache-path "$MINUTES_LOCAL/cache" \
        --disable-sandbox --build-system native -j "${MINUTES_BUILD_JOBS:-4}" "$@"
}
