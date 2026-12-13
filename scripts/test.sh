#!/usr/bin/env bash
# Runs the core test suite.
#
# On Linux the Swift toolchain's libFoundationNetworking is built against
# Ubuntu's libcurl symbol versions; Fedora's libcurl exports different ones, so
# the linker needs --allow-shlib-undefined. XCTest links that library anyway,
# even though the tests never make network calls.
#
# SWIFT_BIN lets you point at a locally unpacked toolchain, e.g.
#   SWIFT_BIN=$HOME/.local/swift/usr/bin ./scripts/test.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ -n "${SWIFT_BIN:-}" ]; then
    export PATH="$SWIFT_BIN:$PATH"
fi

cd "$ROOT"

# Режимы устройства (off/allow/auto) — без телефона и без Swift.
"$ROOT/scripts/test-device-mode.sh"

case "$(uname -s)" in
    Linux) exec "$ROOT/scripts/filter-noise.sh" swift test -Xlinker --allow-shlib-undefined "$@" ;;
    *) exec "$ROOT/scripts/filter-noise.sh" swift test "$@" ;;
esac
