#!/bin/bash
# 鍵と専用モデルを必要としない再現性検査。通常の出力先には配置しない。
set -euo pipefail
cd "$(dirname "$0")/.."
unset SDKROOT MINUTES_LLAMA_DIR MINUTES_LOGIC_ONLY MINUTES_TEST_SIGNED_APP MINUTES_TEST_PACK MINUTES_TEST_ECHO_MODEL
source scripts/env.sh
minutes_check_toolchain
/usr/bin/python3 -B - <<'PY'
import json, platform, subprocess, re

def read(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT).strip()

expected = json.load(open("scripts/local_assets.json"))["toolchain"]
version = read("xcodebuild", "-version").splitlines()[-2:]
swift = re.search(r"Swift version ([0-9.]+)", read("xcrun", "swift", "--version"))
actual = dict(xcode=version[0].split()[-1], build=version[1].split()[-1],
              swift=swift[1] if swift else "", sdk=read("xcrun", "--sdk", "macosx", "--show-sdk-version").splitlines()[-1],
              arch=platform.machine())
print("ビルド環境", actual)
if actual != expected:
    print(f"注意　基準の環境と異なります。組み立てと検査は続けます。基準　{expected}")
PY
/usr/bin/python3 -B scripts/prepare_local.py --llama >/dev/null
/usr/bin/python3 -B scripts/test_build.py
/usr/bin/python3 -B scripts/test_store.py
scripts/test.sh --no-parallel
MINUTES_VERIFY_ONLY=1 scripts/make_app.sh release
