#!/bin/bash
# 書式をそろえる（swift format）。--check を付けると、直さずに違反だけを出す。
# 強制アンラップと try! の禁止は Sources/ にだけ掛ける（テストでは使ってよい）。
set -euo pipefail
source "$(dirname "$0")/env.sh"
cd "$MINUTES_ROOT"
if [ "${1:-}" = "--check" ]; then
    xcrun swift format lint --strict --recursive Sources Package.swift
    xcrun swift format lint --recursive Tests 2>&1 | grep -vE 'NeverForceUnwrap|NeverUseForceTry' || true
else
    xcrun swift format format --in-place --recursive Sources Tests Package.swift
fi
