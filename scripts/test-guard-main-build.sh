#!/usr/bin/env bash
# Тест стража сборки в основном дереве (scripts/guard-main-build.sh).
#
# Без телефона, без Swift, без сети. Подставной «основной каталог» — это само
# дерево (STEAD_MAIN_REPO=$ROOT): страж сравнивает путь скрипта с ним.
# Проверяется:
#   1) чужое дерево — тишина и код 0;
#   2) основное + маркер бота — отказ (код 2), сообщение называет своё дерево;
#   3) основное без маркеров бота (владелец) — предупреждение и код 0;
#   4) входы сборки (test.sh, ios.sh build, ensure-guest-resources.sh)
#      действительно зовут стража и не начинают работу в основном дереве.
#
#   ./scripts/test-guard-main-build.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GUARD="$ROOT/scripts/guard-main-build.sh"
[ -x "$GUARD" ] || { test -f "$GUARD" && chmod +x "$GUARD" || { printf 'нет %s\n' "$GUARD" >&2; exit 1; }; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0
ok()  { printf 'ok   — %s\n' "$*"; }
bad() { printf 'FAIL — %s\n' "$*" >&2; fails=$((fails+1)); }

run_guard() { # переменные через env …; печатает код в $CODE, вывод в $OUT
    set +e
    OUT="$(env "$@" "$GUARD" 2>&1)"
    CODE=$?
    set -e
}

# 1. Не основное дерево: молча и 0.
run_guard STEAD_MAIN_REPO="$TMP/elsewhere" HERMES_KANBAN_TASK=t_selftest
if [ "$CODE" -eq 0 ] && [ -z "$OUT" ]; then ok "чужое дерево: код 0, вывода нет"
else bad "чужое дерево: код $CODE, вывод: $OUT"; fi

# 2. Основное дерево + бот: отказ 2, сообщение с путём своего дерева.
main_own="$TMP/own-tree"
run_guard STEAD_MAIN_REPO="$ROOT" HERMES_KANBAN_TASK=t_selftest HERMES_KANBAN_WORKSPACE="$main_own"
if [ "$CODE" -eq 2 ] &&
   grep -q "в основном дереве владельца собирать нельзя" <<< "$OUT" &&
   grep -q "$main_own" <<< "$OUT"; then
    ok "основное дерево + бот: отказ, код 2, своё дерево названо"
else bad "основное дерево + бот: код $CODE, вывод: $OUT"; fi

# 3. Владелец (маркеров бота нет): предупреждение, код 0.
set +e
OUT="$(env -u HERMES_KANBAN_TASK -u HERMES_KANBAN_DB -u HERMES_KANBAN_CLAIM_TTL_SECONDS \
    -u HERMES_KANBAN_WORKSPACES_ROOT -u HERMES_SUPERVISED_CHILD \
    STEAD_MAIN_REPO="$ROOT" "$GUARD" 2>&1)"
CODE=$?
set -e
if [ "$CODE" -eq 0 ] && grep -q "ВНИМАНИЕ" <<< "$OUT"; then
    ok "владелец в основном дереве: предупреждение, код 0"
else bad "владелец в основном дереве: код $CODE, вывод: $OUT"; fi

# 4. Входы сборки зовут стража до начала работы.
check_wired() { # $1 — имя, $2 — маркер нежелательного старта, $3… — команда
    local name="$1" forbidden="$2"; shift 2
    set +e
    OUT="$(env STEAD_MAIN_REPO="$ROOT" HERMES_KANBAN_TASK=t_selftest \
        timeout 30 "$@" 2>&1)"
    CODE=$?
    set -e
    if [ "$CODE" -eq 2 ] && grep -q "guard-main-build" <<< "$OUT" &&
       ! grep -q "$forbidden" <<< "$OUT"; then
        ok "$name: отказ до начала работы"
    else
        bad "$name: код $CODE, вывод: $OUT"
    fi
}

check_wired "test.sh --fast" "== фаза: сборка" "$ROOT/scripts/test.sh" --fast
check_wired "ios.sh build" "xtool dev build" "$ROOT/scripts/ios.sh" build
check_wired "ensure-guest-resources.sh" "подхватил ресурсы" "$ROOT/scripts/ensure-guest-resources.sh"
check_wired "install.sh" "xtool auth" "$ROOT/scripts/install.sh"

if [ "$fails" -gt 0 ]; then
    printf 'FAIL: %s проверок упало\n' "$fails" >&2
    exit 1
fi
printf 'все проверки стража сборки прошли\n'
