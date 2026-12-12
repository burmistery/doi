#!/usr/bin/env bash
# Хелпер для прогона UX: снимок/тап с осмысленными именами.
# Использование:
#   ./docs/ux/uxrun.sh shot basename          -> docs/ux/round1/basename.png
#   ./docs/ux/uxrun.sh tap X Y [basename]     -> тап + снимок
#   ./docs/ux/uxrun.sh type "текст"
#   ./docs/ux/uxrun.sh a11y
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
D=docs/ux/round1
mkdir -p "$D"
cmd=${1:-}; shift || true
case "$cmd" in
  shot) ./scripts/devcheck.py shot "$D/$1.png" >/dev/null 2>&1 && echo "$D/$1.png" ;;
  tap) x=$1; y=$2; name=${3:-tap}; ./scripts/devcheck.py tap "$x" "$y" >/dev/null 2>&1; sleep "${TAPWAIT:-1.2}"; ./scripts/devcheck.py shot "$D/$name.png" >/dev/null 2>&1 && echo "$D/$name.png" ;;
  type) ./scripts/devcheck.py type "$1" 2>&1 | tail -2 ;;
  key) ./scripts/devcheck.py key "$@" 2>&1 | tail -2 ;;
  a11y) ./scripts/devcheck.py a11y 2>&1 ;;
  api) ./scripts/devcheck.py api "$1" 2>&1 ;;
  log) shift 0; ./scripts/devcheck.py log "$@" 2>&1 ;;
  launch) ./scripts/devcheck.py launch 2>&1 | tail -2 ;;
  home) ./scripts/devcheck.py press home 2>&1 | tail -2 ;;
  pid) ./scripts/devcheck.py pid 2>&1 | tail -2 ;;
  *) echo "usage: shot|tap|type|key|a11y|api|log|launch|home|pid"; exit 2 ;;
esac
