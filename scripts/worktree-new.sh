#!/usr/bin/env bash
# Рабочее дерево для одной карточки: ветка от свежего develop + артефакты сборки.
#
#   ./scripts/worktree-new.sh t_abc123 engine-restart [базовая-ветка]
#
# Что делает:
#   1. `git fetch origin` и ветка `feature/<task-id>-<slug>` от `origin/develop`;
#   2. worktree в `~/.hermes/worktrees/stead/<task-id>/Stead` — вне `~/Projects`
#      (там только папки владельца), **листовой каталог обязан называться
#      `Stead`**: xtool определяет SwiftPM-пакет по имени каталога, и дерево
#      `Stead-wt-<id>` падает с `unknown package 'Stead'`. Каталог с id уровнем
#      выше, поэтому у каждой карточки свой путь и своё имя пакета;
#   3. кладёт артефакты, которых нет в git (гостевые образы, dylib-ы ~380 МБ):
#      без них `ios.sh build` падает на «в xtool.yml перечислены отсутствующие
#      файлы». Копия — hardlink'ами (`cp -al`): места не занимает, файлы только
#      читаются, поэтому основное дерево не страдает;
#   4. печатает путь, ветку и команды для карточки.
set -euo pipefail

TASK="${1:-}"
SLUG="${2:-}"
BASE="${3:-develop}"
[ -n "$TASK" ] && [ -n "$SLUG" ] || {
    printf 'использование: %s <task-id> <slug> [базовая-ветка]\n' "$0" >&2
    exit 1
}

MAIN="$(cd "$(dirname "$0")/.." && pwd)"
WT="${STEAD_WT_ROOT:-$HOME/.hermes/worktrees/stead}/${TASK}/Stead"
BRANCH="feature/${TASK}-${SLUG}"

git -C "$MAIN" fetch origin --quiet
BASE_REF="origin/${BASE#origin/}"

if [ -e "$WT/.git" ]; then
    printf '==> дерево уже есть: %s\n' "$WT"
    git -C "$WT" merge --ff-only "$BASE_REF" || \
        printf '! развилка с %s — реши руками (не делай merge чужой работы)\n' "$BASE_REF"
else
    mkdir -p "$(dirname "$WT")"
    # HERMES_ALLOW_WORKTREE_ADD: единственное, что боту разрешено делать в
    # основном дереве владельца (см. scripts/git-hooks/reference-transaction).
    if git -C "$MAIN" show-ref --verify --quiet "refs/heads/$BRANCH"; then
        printf '==> ветка %s уже есть, только worktree\n' "$BRANCH"
        HERMES_ALLOW_WORKTREE_ADD=1 git -C "$MAIN" worktree add "$WT" "$BRANCH"
    else
        printf '==> %s от %s → %s\n' "$BRANCH" "$BASE_REF" "$WT"
        HERMES_ALLOW_WORKTREE_ADD=1 git -C "$MAIN" worktree add -b "$BRANCH" "$WT" "$BASE_REF"
    fi
fi

# Артефакты, которых нет в git: гостевые образы и dylib-ы.
shared=0
for rel in App/Frameworks App/Resources/bios; do
    [ -d "$MAIN/$rel" ] || continue
    mkdir -p "$WT/$rel"
    [ -n "$(ls -A "$WT/$rel" 2>/dev/null)" ] && continue
    cp -al "$MAIN/$rel/." "$WT/$rel/" 2>/dev/null || cp -a "$MAIN/$rel/." "$WT/$rel/"
    shared=$(( shared + 1 ))
done
for f in "$MAIN"/App/Resources/*.zlib "$MAIN"/App/Resources/*.map.json \
         "$MAIN"/App/Resources/vmlinuz "$MAIN"/App/Resources/initramfs-virt \
         "$MAIN"/App/Resources/guest.img.stamp; do
    [ -e "$f" ] || continue
    rel="App/Resources/$(basename "$f")"
    [ -e "$WT/$rel" ] && continue
    cp -al "$f" "$WT/$rel" 2>/dev/null || cp -a "$f" "$WT/$rel"
    shared=$(( shared + 1 ))
done

printf '\nworktree: %s\nветка:    %s\nартефактов подложено: %s\n' "$WT" "$BRANCH" "$shared"
printf 'сборка пишет только внутрь дерева: %s/App/xtool, %s/dist\n' "$WT" "$WT"
