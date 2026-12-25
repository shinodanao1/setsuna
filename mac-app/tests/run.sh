#!/usr/bin/env bash
# 小さなテスト。swiftc だけで動く。使い方: bash tests/run.sh
set -euo pipefail
cd "$(dirname "$0")/.."
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
swiftc -parse-as-library Words.swift Learn.swift Clipboard.swift Rules.swift History.swift tests/Tests.swift -o "$TMP/tests"
"$TMP/tests"
