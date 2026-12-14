#!/usr/bin/env bash
# Страж основного дерева владельца.
#
#   ./scripts/guard-main-repo.sh git switch develop
#   ./scripts/guard-main-repo.sh reset --hard origin/develop
#   ./scripts/guard-main-repo.sh log --oneline -5          # чтение — можно
#
# Зачем: `/home/burmistery/Projects/Stead` — рабочая копия владельца. Бот,
# который переключает там ветку или коммитит, ломает ему рабочее состояние:
# он оставляет дерево на своей ветке, с чужими правками и незакоммиченным
# мусором. Работать боты могут только в своём дереве:
#
#   /home/burmistery/.hermes/worktrees/stead/<task-id>/Stead
#
# Правило: в основном дереве разрешено только чтение и регистрация деревьев
# (`worktree add/list/prune/move`), всё, что меняет индекс, HEAD или файлы, —
# отказ. Ответ на отказ один: иди в своё дерево.
#
# Код возврата: 0 — можно (команда при этом выполняется), 2 — отказ.
# Не git-hook: хук в основном дереве заблокировал бы и самого владельца,
# а он там работает законно.
set -euo pipefail

MAIN_REPO="${STEAD_MAIN_REPO:-/home/burmistery/Projects/Stead}"
WT_ROOT="${STEAD_WT_ROOT:-$HOME/.hermes/worktrees/stead}"

die() { printf 'guard-main-repo: %s\n' "$*" >&2; exit 2; }

usage() {
    cat >&2 <<EOF
использование: $0 <git-команда> [аргументы…]
  чтение и работа с чужими деревьями проходят, смена дерева в основном каталоге — нет
  основной каталог: $MAIN_REPO
  свои деревья:     $WT_ROOT/<task-id>/Stead
EOF
    exit 2
}

[ $# -gt 0 ] || usage
[ "$1" = "git" ] && shift
[ $# -gt 0 ] || usage

verb="$1"
shift

# Что в основном дереве разрешено: только чтение и регистрация деревьев.
readonly_ok=0
case "$verb" in
    log|show|diff|status|blame|describe|shortlog|rev-parse|rev-list|ls-files|ls-tree|cat-file|show-ref|show-index|grep|whatchanged|help|version)
        readonly_ok=1 ;;
    fetch|remote|branch|tag|worktree|submodule|config|lfs)
        # `branch`, `tag`, `config`, `worktree` в основном дереве нужны ботам:
        # именно оттуда регистрируются и убираются рабочие деревья. Но `branch -D`
        # убивает чужую ветку, а `config` может сломать репозиторий — эти формы
        # проверяются отдельно ниже.
        readonly_ok=1 ;;
esac

# Опасные формы «безобидных» команд: их не пускаем даже в основном дереве.
if [ "$readonly_ok" = 1 ]; then
    case "$verb" in
        branch)
            for a in "$@"; do
                case "$a" in
                    -d|-D|--delete|--delete-force|-m|-M|--move|--force|-f|-u|--unset-upstream|-c|-C|--copy)
                        readonly_ok=0 ;;
                esac
            done ;;
        tag)
            for a in "$@"; do
                case "$a" in
                    -d|--delete|-f|--force|-a|-s|-m|-F|--annotate|--sign|--message|--file)
                        readonly_ok=0 ;;
                esac
            done ;;
        config)
            for a in "$@"; do
                case "$a" in
                    --get|--get-all|--get-regexp|-l|--list|--show-origin|--show-scope)
                        : ;;
                    *)
                        [ "${a#--}" != "$a" ] && continue
                        [ "${a#-}" != "$a" ] && continue
                        readonly_ok=0 ;;
                esac
            done ;;
        worktree)
            for a in "$@"; do
                case "$a" in
                    remove)
                        readonly_ok=0 ;;
                esac
            done ;;
    esac
fi

top="$(git rev-parse --show-toplevel 2>/dev/null || true)"
[ -n "$top" ] || die "не git-репозиторий: $(pwd)"

# Своё дерево (worktree) — работай, страж не мешает.
if [ "$top" != "$MAIN_REPO" ]; then
    [ $# -ge 0 ] || true
    if [ "${GUARD_JUST_CHECK:-0}" = "1" ]; then exit 0; fi
    exec git "$verb" "$@"
fi

if [ "$readonly_ok" = 1 ]; then
    if [ "${GUARD_JUST_CHECK:-0}" = "1" ]; then exit 0; fi
    exec git "$verb" "$@"
fi

task="${HERMES_KANBAN_TASK:-<task-id>}"
die "$(cat <<EOF
в основном дереве нельзя менять рабочее состояние: git $verb

$top — рабочая копия владельца. Переключение ветки, коммит, reset, pull,
merge, stash и правка файлов тут ломают ему работу: он остаётся на чужой
ветке с чужими правками, и следующий запуск бота видит непонятное.

работай в своём дереве:
  $WT_ROOT/$task/Stead

создать, если ещё нет (из основного дерева это разрешено):
  git -C $MAIN_REPO fetch origin
  git -C $MAIN_REPO worktree add -b feature/$task-<slug> $WT_ROOT/$task/Stead origin/develop
EOF
)"
