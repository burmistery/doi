#!/usr/bin/env bash
# Одна команда: собрать Stead из свежего origin/develop и поставить на
# подключённый iPhone.
#
#   ./scripts/install.sh
#
# Ни флагов, ни вопросов. Сборка идёт в отдельной временной рабочей копии
# origin/develop (текущая ветка и занятые worktree не важны), после сборки она
# удаляется. Транспорт выбирается сам: USB, иначе Wi-Fi.
#
# Приложение после установки НЕ открывается, экран не трогается. В конце —
# строка «Stead установлен, develop @ <sha> — откройте его на телефоне сами».
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/App"
IPA="$ROOT/dist/Stead.ipa"
INSTALL_TIMEOUT=1200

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
RC="$(find_tool rcodesign "$HOME/.local/bin/rcodesign")"
PMD3="$(find_tool pymobiledevice3 "$HOME/.local/pymd3/bin/pymobiledevice3")"

SIGN_DIR="$HOME/xtool-identity"
IDENTITY="$SIGN_DIR/identity.pem"
PROFILE="$SIGN_DIR/embedded.mobileprovision"
ENTITLEMENTS="$SIGN_DIR/entitlements.plist"

[ -n "$XTOOL" ] || die "не найден xtool. Что сделать: установите xtool по шагам из docs/ios-device.md."
[ -n "$RC" ] || die "не найден rcodesign. Что сделать: установите rcodesign рядом с xtool (docs/ios-device.md)."

command -v git >/dev/null 2>&1 || die "не найден git. Что сделать: установите git и повторите ./scripts/install.sh."
git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1 || die "скрипт запущен не из git-копии Stead. Что сделать: запустите ./scripts/install.sh из клона репозитория."

missing_sign=()
[ -f "$IDENTITY" ] || missing_sign+=("identity.pem")
[ -f "$PROFILE" ] || missing_sign+=("embedded.mobileprovision")
[ -f "$ENTITLEMENTS" ] || missing_sign+=("entitlements.plist")
if [ "${#missing_sign[@]}" -gt 0 ]; then
    die "нет подписи для установки: не хватает файлов в ~/xtool-identity (${missing_sign[*]}). Что сделать: один раз выполните «xtool auth login» и положите туда identity.pem, embedded.mobileprovision и entitlements.plist — подробно в docs/ios-device.md."
fi

# Свежий origin/develop. Никогда не собираем из main или текущей ветки.
if ! git -C "$ROOT" fetch origin develop --quiet 2>/dev/null; then
    git -C "$ROOT" rev-parse --verify --quiet origin/develop >/dev/null \
        || die "не удалось получить origin/develop. Что сделать: проверьте git remote origin и сеть, затем повторите ./scripts/install.sh."
fi
DEV_SHA="$(git -C "$ROOT" rev-parse --short origin/develop)"
[ -n "$DEV_SHA" ] || die "не удалось определить коммит origin/develop."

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
    die "iPhone не найден: подключите iPhone по кабелю или включите Wi-Fi-установку (телефон и компьютер в одной сети; один раз по кабелю: pymobiledevice3 lockdown wifi-connections on, затем переподключитесь по Wi-Fi)."
fi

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

# Артефакты, которых нет в git, берём из того дерева, откуда запущен скрипт
# (или готовим заново — если их нет, сборка скажет, что сделать).
for rel in App/Frameworks App/Resources/bios; do
    [ -d "$ROOT/$rel" ] || continue
    mkdir -p "$WT/$rel"
    [ -z "$(ls -A "$WT/$rel" 2>/dev/null)" ] || continue
    cp -al "$ROOT/$rel/." "$WT/$rel/" 2>/dev/null || cp -a "$ROOT/$rel/." "$WT/$rel/"
done
for f in "$ROOT"/App/Resources/*.zlib "$ROOT"/App/Resources/*.map.json \
         "$ROOT"/App/Resources/vmlinuz "$ROOT"/App/Resources/initramfs-virt \
         "$ROOT"/App/Resources/guest.img.stamp; do
    [ -e "$f" ] || continue
    rel="App/Resources/$(basename "$f")"
    [ -e "$WT/$rel" ] && continue
    mkdir -p "$(dirname "$WT/$rel")"
    cp -al "$f" "$WT/$rel" 2>/dev/null || cp -a "$f" "$WT/$rel"
done

info "сборка develop @ $DEV_SHA (в отдельной рабочей копии)"
"$WT/scripts/ios.sh" build

BUNDLE_DIR="$(ls -d "$WT"/App/xtool/*.app 2>/dev/null | head -1)"
[ -n "$BUNDLE_DIR" ] || die "сборка не дала .app: нет $WT/App/xtool/*.app"

cp "$PROFILE" "$BUNDLE_DIR/embedded.mobileprovision"
info "подпись (вместе с библиотеками движка)"
if ! "$RC" sign --pem-file "$IDENTITY" -e "$ENTITLEMENTS" "$BUNDLE_DIR" >/dev/null; then
    die "не удалось подписать сборку. Что сделать: проверьте файлы в ~/xtool-identity (identity.pem, embedded.mobileprovision, entitlements.plist) и доступ к серверу меток Apple."
fi

info "упаковка .ipa"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/stead-pkg-XXXXXX")"
trap 'rm -rf "$TMP" 2>/dev/null || true; cleanup' EXIT
mkdir -p "$TMP/Payload" "$ROOT/dist"
cp -R "$BUNDLE_DIR" "$TMP/Payload/"
rm -f "$IPA"
(cd "$TMP" && zip -qry "$IPA" Payload)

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

printf '==> Stead установлен, develop @ %s — откройте его на телефоне сами\n' "$DEV_SHA"
