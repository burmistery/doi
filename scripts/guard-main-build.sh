#!/usr/bin/env bash
# Страж сборки в основном дереве владельца.
#
#   ./scripts/guard-main-build.sh
#
# Зачем: `/home/burmistery/Projects/Stead` — рабочая копия владельца. Сборка и
# тесты из неё (`ios.sh`, `test.sh`, подготовка гостя и движка) пишут артефакты
# и кэши в рабочее дерево владельца. Боту туда ходить нельзя: он обязан
# собирать в своём дереве `~/.hermes/worktrees/stead/<task-id>/Stead`
# (docs/dev.md, docs/gitflow.md). Человеку-владельцу сборка здесь разрешена с
# предупреждением — это его репозиторий.
#
# Код возврата: 0 — можно (сборка продолжается), 2 — отказ боту.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MAIN="${STEAD_MAIN_REPO:-/home/burmistery/Projects/Stead}"

# Не основное дерево — не мешаем.
[ "$ROOT" = "$MAIN" ] || exit 0

# Ручной ремонт человеком: тот же выключатель, что у guard-main-repo.sh.
[ "${HERMES_MAIN_REPO_GUARD:-on}" = "off" ] && exit 0

# Признак бота — те же маркеры kanban-воркера, что в git-hook reference-transaction.
bot=0
[ -n "${HERMES_KANBAN_TASK:-}" ] && bot=1
if [ -n "${HERMES_KANBAN_DB:-}" ]; then
    if [ -n "${HERMES_KANBAN_CLAIM_TTL_SECONDS:-}" ] ||
       [ -n "${HERMES_KANBAN_WORKSPACES_ROOT:-}" ] ||
       [ -n "${HERMES_SUPERVISED_CHILD:-}" ]; then
        bot=1
    fi
fi

if [ "$bot" = 1 ]; then
    task="${HERMES_KANBAN_TASK:-<task-id>}"
    own="${HERMES_KANBAN_WORKSPACE:-$HOME/.hermes/worktrees/stead/$task/Stead}"
    cat >&2 <<EOF
guard-main-build: в основном дереве владельца собирать нельзя
  каталог: $ROOT
  это рабочая копия владельца — сборка и тесты оставляют в ней App/xtool,
  dist, .build и кэши. Работай в своём дереве:
    $own
  создать дерево (из основного каталога это разрешено):
    ./scripts/worktree-new.sh $task <slug>
  правила — docs/dev.md, раздел «Где собирать».
EOF
    exit 2
fi

cat >&2 <<EOF
ВНИМАНИЕ: сборка идёт в основном дереве владельца ($ROOT).
Артефакты (App/xtool, dist, .build) останутся здесь и могут смешаться с
состоянием владельца. Агенты и отдельные задачи собирают в своём дереве:
  ./scripts/worktree-new.sh <task-id> <slug> && cd ~/.hermes/worktrees/stead/<task-id>/Stead
Правило: docs/dev.md, раздел «Где собирать».
EOF
exit 0
