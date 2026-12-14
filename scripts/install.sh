#!/usr/bin/env bash
# Одна команда: собрать Stead из свежего origin/develop и поставить на
# подключённый iPhone.
#
#   ./scripts/install.sh
#
# Ни флагов, ни вопросов. Сборка идёт в отдельной временной рабочей копии
# origin/develop (текущая ветка и занятые worktree не важны), после сборки она
# удаляется. Подпись делает сам xtool (нужен один раз выполненный xtool auth login).
# Транспорт выбирается сам: USB, иначе Wi-Fi.
#
# Приложение после установки НЕ открывается, экран не трогается. В конце —
# строка «Stead установлен, develop @ <sha> — откройте его на телефоне сами».
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IPA="$ROOT/dist/Stead.ipa"
INSTALL_TIMEOUT=1200

# Установка из основного дерева владельца пишет итоговый .ipa в его dist/:
# боту — отказ, владельцу — предупреждение (docs/dev.md).
"$ROOT/scripts/guard-main-build.sh"

die()  { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*"; }

# Прямой путь к инструменту: если рядом с обёрткой лежит <имя>.lib, берём его.
# Обёртки (гейт для ботов) остаются для автоматики и установке не мешают.
find_tool() {
    local name="$1" fallback="$2" found direct
    found="$(command -v "$name" 2>/dev/null || true)"
    [ -n "$found" ] || found="$fallback"
    [ -x "$found" ] || return 0
    direct="${found}.lib"
    if [ -x "$direct" ]; then
        printf '%s' "$direct"
    else
        printf '%s' "$found"
    fi
}

XTOOL="$(find_tool xtool "$HOME/.local/bin/xtool")"
PMD3="$(find_tool pymobiledevice3 "$HOME/.local/pymd3/bin/pymobiledevice3")"

[ -n "$XTOOL" ] || die "не найден xtool. Что сделать: установите xtool по шагам из docs/ios-device.md."
command -v git >/dev/null 2>&1 || die "не найден git. Что сделать: установите git и повторите ./scripts/install.sh."
git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1 || die "скрипт запущен не из git-копии Stead. Что сделать: запустите ./scripts/install.sh из клона репозитория."

# Подпись делает xtool через Apple ID. Без входа установка не подпишет приложение.
AUTH="$(timeout 20 "$XTOOL" auth status 2>&1 || true)"
case "$AUTH" in
    *"Logged in"*) ;;
    *) die "нет подписи: не выполнен вход в Apple ID для xtool. Что сделать: один раз выполните «xtool auth login» и повторите ./scripts/install.sh (подробно в docs/ios-device.md)." ;;
esac
SDK="$(timeout 20 "$XTOOL" sdk status 2>&1 | head -1 || true)"
case "$SDK" in
    *installed*) ;;
    *) die "не установлен iOS SDK для xtool. Что сделать: один раз выполните «xtool sdk install <путь к Xcode.xip>» и повторите ./scripts/install.sh (подробно в docs/ios-device.md)." ;;
esac

# Свежий origin/develop. Никогда не собираем из main или текущей ветки.
if ! git -C "$ROOT" fetch origin develop --quiet 2>/dev/null; then
    git -C "$ROOT" rev-parse --verify --quiet origin/develop >/dev/null \
        || die "не удалось получить origin/develop. Что сделать: проверьте git remote origin и сеть, затем повторите ./scripts/install.sh."
fi
DEV_SHA="$(git -C "$ROOT" rev-parse --short origin/develop)"
[ -n "$DEV_SHA" ] || die "не удалось определить коммит origin/develop."

# Мусор от прошлых запусков не должен мешать: чистим записи о пропавших
# деревьях, а сами деревья создаём в своём уникальном каталоге.
git -C "$ROOT" worktree prune >/dev/null 2>&1 || true

build_worktree() {
    local attempt parent wt log
    for attempt in 1 2 3; do
        parent="$(mktemp -d "${TMPDIR:-/tmp}/stead-install-XXXXXX")"
        wt="$parent/Stead"
        log="$parent/worktree.log"
        if git -C "$ROOT" worktree add --detach "$wt" origin/develop >"$log" 2>&1; then
            printf '%s\n' "$wt"
            return 0
        fi
        rm -rf "$parent" 2>/dev/null || true
    done
    die "рабочая копия develop занята другим процессом, собираю в отдельном каталоге — не удалось подготовить её за три попытки. Повторите ./scripts/install.sh."
}

WT="$(build_worktree)"
cleanup() {
    git -C "$ROOT" worktree remove --force "$WT" >/dev/null 2>&1 || true
    rm -rf "$(dirname "$WT")" 2>/dev/null || true
}
trap cleanup EXIT

# Ресурсы гостя и движок в git не входят и в основном дереве владельца их
# больше не держим: единый кэш — ~/.cache/stead (scripts/cache-env.sh).
# ensure-guest-resources.sh кладёт их в дерево сборки из кэша, а если кэш
# пуст или устарел — сам готовит (prepare-guest.sh / fetch-engine.sh).
"$WT/scripts/ensure-guest-resources.sh" "$WT/App"

# Убеждаемся, что в бандл пойдёт образ из guest/init с dev и dockerd в
# default runlevel, а не подменённый старый (проверка распаковкой образа).
info "проверяю образ гостя (распаковка: dev, runlevel, dockerd)"
python3 "$WT/scripts/verify-guest-image.py" --root "$WT" "$WT/App/Resources/guest.img.zlib" \
    || die "образ гостя не прошёл проверку: нет службы dev или dockerd не в default runlevel (scripts/verify-guest-image.py). Сборка остановлена, .ipa не создан."

info "сборка и подпись develop @ $DEV_SHA (в отдельной рабочей копии)"
if ! "$WT/scripts/ios.sh" ipa; then
    die "не удалось собрать или подписать сборку. Что сделать: проверьте, что выполнен «xtool auth login» и установлен iOS SDK (docs/ios-device.md), и повторите ./scripts/install.sh."
fi

BUILT_IPA="$(ls -t "$WT"/dist/*.ipa 2>/dev/null | head -1 || true)"
if [ -z "$BUILT_IPA" ]; then
    BUILT_IPA="$(find "$WT/App" "$WT/dist" -maxdepth 4 -name '*.ipa' 2>/dev/null | head -1 || true)"
fi
[ -n "$BUILT_IPA" ] && [ -f "$BUILT_IPA" ] || die "сборка не дала .ipa в $WT/dist. Повторите ./scripts/install.sh."

# Внутри .app должен лежать ровно тот guest.img.zlib, который мы собрали и
# проверили: иначе в бандл мог попасть старый образ из кэша xtool.
"$WT/scripts/verify-ipa-guest.sh" "$BUILT_IPA" "$WT/App/Resources/guest.img.zlib" \
    || die "в .ipa попал не тот guest.img.zlib (см. ошибку выше). Сборка остановлена, установка не выполнена."

mkdir -p "$ROOT/dist"
rm -f "$IPA"
cp "$BUILT_IPA" "$IPA"

# Устройство ищем после сборки: .ipa не зависит от телефона, и его сборку
# можно проверить без подключённого iPhone.
usb_visible() {
    local out
    out="$(timeout 10 "$XTOOL" devices --usb --no-wait 2>/dev/null || true)"
    [ -n "$out" ]
}

wifi_visible() {
    [ -n "$PMD3" ] || return 1
    timeout 15 "$PMD3" bonjour mobdev2 2>/dev/null | grep -q '"UniqueDeviceID"'
}

if usb_visible; then
    TRANSPORT=usb
elif wifi_visible; then
    TRANSPORT=wifi
else
    die "iPhone не найден: подключите iPhone по кабелю или включите Wi-Fi-установку (телефон и компьютер в одной сети; один раз по кабелю: pymobiledevice3 lockdown wifi-connections on, затем переподключитесь по Wi-Fi). Собранный .ipa: $IPA"
fi

info "установка (транспорт: $TRANSPORT)"
echo "    $IPA"
set +e
if [ "$TRANSPORT" = usb ]; then
    timeout "$INSTALL_TIMEOUT" "$XTOOL" install --usb "$IPA"
    rc=$?
else
    timeout "$INSTALL_TIMEOUT" "$PMD3" apps install --mobdev2 "$IPA"
    rc=$?
fi
set -e

if [ "$rc" = 124 ]; then
    die "установка не завершилась за $INSTALL_TIMEOUT с. Что сделать: разблокируйте iPhone и повторите ./scripts/install.sh."
fi
if [ "$rc" != 0 ]; then
    die "не удалось установить по транспорту $TRANSPORT (код $rc). Что сделать: проверьте, что iPhone разблокирован, включён режим разработчика, кабель или Wi-Fi-сеть доступны, и повторите ./scripts/install.sh."
fi

BANNER="$("$ROOT/scripts/gen-build-info.sh" --banner "$WT/App/Resources/build-info.json" 2>/dev/null || true)"
if [ -n "$BANNER" ]; then
    printf '==> %s\n' "$BANNER"
fi
STAMP_DATE="$(sed -n 's/^собрано:[[:space:]]*//p' "$WT/App/Resources/guest.img.stamp" 2>/dev/null | head -1 || true)"
printf '==> образ гостя: %s (init совпадает)\n' "${STAMP_DATE:-нет отметки}"
printf '==> develop @ %s\n' "$DEV_SHA"
printf '==> Stead установлен, develop @ %s — откройте его на телефоне сами\n' "$DEV_SHA"
