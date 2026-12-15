#!/usr/bin/env bash
# Рабочее дерево для одной карточки: ветка от свежего develop + артефакты сборки.
#
#   ./scripts/worktree-new.sh t_abc123 engine-restart [базовая-ветка]
#
# Что делает:
#   1. `git fetch origin` и ветка `feature/<task-id>-<slug>` от `origin/develop`
#      (вливается в `develop` прямым merge/push, без PR);
#   2. worktree в `~/.hermes/worktrees/stead/<task-id>/Stead` — вне `~/Projects`
#      (там только папки владельца), **листовой каталог обязан называться
#      `Stead`**: xtool определяет SwiftPM-пакет по имени каталога, и дерево
#      `Stead-wt-<id>` падает с `unknown package 'Stead'`. Каталог с id уровнем
#      выше, поэтому у каждой карточки свой путь и своё имя пакета;
#   3. подкладывает артефакты, которых нет в git (гостевые образы, dylib-ы
#      ~380 МБ), из общего кэша вне репозитория ~/.cache/stead: без них
#      `ios.sh build` падает на «в xtool.yml перечислены отсутствующие файлы».
#      Копия — reflink/байтами (кэш остаётся неприкосновенным). Если кэш
#      пуст — дерево остаётся без артефактов, и при первой сборке их готовит
#      ensure-guest-resources.sh (prepare-guest.sh / fetch-engine.sh);
#      основное дерево владельца больше не «эталон»;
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

# Артефакты, которых нет в git: гостевые образы и dylib-ы — из кэша
# ~/.cache/stead (scripts/cache-env.sh), а не из основного дерева владельца.
# Копируем reflink/байтами, чтобы правка в дереве не дошла до кэша; если чего-то
# в кэше нет, ensure-guest-resources.sh подготовит при сборке.
# shellcheck source=scripts/cache-env.sh
source "$MAIN/scripts/cache-env.sh"
shared=0
if [ -d "$STEAD_CACHE_GUEST" ]; then
    mkdir -p "$WT/App/Resources"
    for f in "$STEAD_CACHE_GUEST"/vmlinuz "$STEAD_CACHE_GUEST"/initramfs-virt \
             "$STEAD_CACHE_GUEST"/guest.img.zlib "$STEAD_CACHE_GUEST"/data.img.zlib \
             "$STEAD_CACHE_GUEST"/data.img.map.json "$STEAD_CACHE_GUEST"/guest.img.stamp; do
        [ -e "$f" ] || continue
        rel="App/Resources/$(basename "$f")"
        [ -e "$WT/$rel" ] && continue
        stead_cp "$f" "$WT/$rel"
        shared=$(( shared + 1 ))
    done
fi
for pair in "frameworks:App/Frameworks" "bios:App/Resources/bios"; do
    src_dir="$STEAD_CACHE_ENGINE/${pair%%:*}"
    dst_rel="${pair#*:}"
    [ -d "$src_dir" ] || continue
    mkdir -p "$WT/$dst_rel"
    for f in "$src_dir"/*; do
        [ -f "$f" ] || continue
        [ -e "$WT/$dst_rel/$(basename "$f")" ] && continue
        stead_cp "$f" "$WT/$dst_rel/"
        shared=$(( shared + 1 ))
    done
done

printf '\nworktree: %s\nветка:    %s\nартефактов подложено: %s\n' "$WT" "$BRANCH" "$shared"
printf 'сборка пишет только внутрь дерева: %s/App/xtool, %s/dist\n' "$WT" "$WT"
