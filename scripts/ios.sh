#!/usr/bin/env bash
# Один вход в цикл разработки iOS-приложения с Linux: сборка, установка
# на iPhone, запуск и логи. Поверх xtool (сборка/подпись/устройства)
# и pymobiledevice3 (логи и крэши).
#
#   ./scripts/ios.sh doctor          что готово, а что нет
#   ./scripts/ios.sh build           debug .app
#   ./scripts/ios.sh ipa             подписанный .ipa в dist/
#   ./scripts/ios.sh deploy          собрать и установить (без запуска)
#   ./scripts/ios.sh launch          запустить установленное приложение
#   ./scripts/ios.sh logs            поток логов приложения
#   ./scripts/ios.sh crashes         крэш-репорты приложения
#   ./scripts/ios.sh devices         какие устройства видны
#   ./scripts/ios.sh pid             работает ли приложение и с каким pid
#   ./scripts/ios.sh shot            снимок экрана телефона
#   ./scripts/ios.sh debug           lldb, точки останова (нужен терминал)
#   ./scripts/ios.sh uninstall       снять приложение
#   ./scripts/ios.sh watch           deploy на каждое изменение исходников
#
# Переменные окружения:
#   IOS_UDID       какое устройство брать (иначе все найденные)
#   IOS_TRANSPORT  usb | network | all (по умолчанию all)
#   IOS_CONFIG     debug | release (по умолчанию debug)
#   IOS_LAUNCH     1 — запустить приложение после установки (по умолчанию 0)
#   XTOOL          путь к xtool
#   PMD3           venv pymobiledevice3 (по умолчанию ~/.local/pymd3)
#   STEAD_REFERENCE_ROOT          откуда подхватывать ресурсы гостя
#                                 (по умолчанию ~/Projects/Stead)
#   STEAD_NO_REFERENCE_RESOURCES  =1 — не подхватывать, только проверить
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/App"
XTOOL="${XTOOL:-$HOME/.local/bin/xtool}"
PMD3="${PMD3:-$HOME/.local/pymd3/bin/pymobiledevice3}"
TRANSPORT="${IOS_TRANSPORT:-all}"
CONFIG="${IOS_CONFIG:-debug}"
BUNDLE_FALLBACK="dev.stead.app"
APP_NAME="Stead"

if [ -d "$HOME/.local/swift/usr/bin" ]; then
    export PATH="$HOME/.local/swift/usr/bin:$PATH"
fi

# Шум линкера: тулчейн собран под Ubuntu, хост — Fedora.
noise_filter() {
    grep --line-buffered -vE \
        -e 'no version information available' \
        -e "^warning: '\.xtool-tmp'" \
        -e '^\(anon\):setopt' \
        -e 'gitstatus failed to initialize' \
        -e '^\s*$'
}

# Запуск с фильтром шума и кодом возврата самой команды, не grep.
run() {
    local status
    set +e
    "$@" 2>&1 | noise_filter
    status=${PIPESTATUS[0]}
    set -e
    return "$status"
}

die() { printf 'ОШИБКА: %s\n' "$*" >&2; exit 1; }
info() { printf '==> %s\n' "$*"; }

bundle_id() {
    local id
    id="$(awk '/^bundleID:/{print $2; exit}' "$APP/xtool.yml" 2>/dev/null)"
    printf '%s' "${id:-$BUNDLE_FALLBACK}"
}

# xtool ставит приложение с префиксом команды: XTL-<TEAM>.dev.stead.app.
# Поэтому «bundle id для устройства» — не то, что написано в xtool.yml.
installed_bundle_id() {
    local base
    base="$(bundle_id)"
    "$PMD3" apps list 2>/dev/null | python3 -c '
import json, sys
base = sys.argv[1]
try:
    data = json.load(sys.stdin)
except Exception:
    raise SystemExit

# pymobiledevice3 отдаёт словарь «bundle id -> сведения о приложении»;
# старые версии — список записей. Собираем идентификаторы из обоих вида.
idents = []
if isinstance(data, dict):
    idents.extend(data.keys())
    entries = data.values()
else:
    entries = data
for entry in entries:
    if isinstance(entry, dict):
        ident = entry.get("CFBundleIdentifier") or entry.get("BundleIdentifier")
        if ident:
            idents.append(ident)
    elif isinstance(entry, list):
        for inner in entry:
            if isinstance(inner, dict):
                ident = inner.get("CFBundleIdentifier") or inner.get("BundleIdentifier")
                if ident:
                    idents.append(ident)

for ident in idents:
    if ident == base or ident.endswith("." + base):
        print(ident)
        break
' "$base"
}

running_pid() {
    local id
    id="$(installed_bundle_id)"
    [ -n "$id" ] || return 1
    "$PMD3" developer dvt process-id-for-bundle-id "$id" 2>/dev/null | tail -1
}

# iOS 27 и xtool 1.24: launch через debugserver падает с
# DebugserverClient.Error.unknown, приложение не стартует. DVT-запуск работает.
launch_via_dvt() {
    local id
    id="$(installed_bundle_id)"
    [ -n "$id" ] || { echo "приложение не установлено" >&2; return 1; }
    "$PMD3" developer dvt launch "$id" 2>&1 | grep -v 'INFO Trying again' | tail -1 || true
}

udid_flags() {
    local flags=("--$TRANSPORT")
    if [ -n "${IOS_UDID:-}" ]; then
        flags+=(--udid "$IOS_UDID")
    fi
    printf '%s\n' "${flags[@]}"
}

require_tool() {
    [ -x "$XTOOL" ] || die "xtool не найден: $XTOOL (или задай XTOOL=...)"
}

# usbmuxd держит USB-канал до iPhone. Без него xtool устройств не увидит.
usbmuxd_alive() {
    python3 - <<'PY' >/dev/null 2>&1
import socket
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(1)
s.connect("/run/usbmuxd")
PY
}

hint_usbmuxd() {
    cat <<'MSG' >&2
usbmuxd не отвечает. Без него iPhone по USB не виден.

  sudo systemctl start usbmuxd

Если сервис не установлен: sudo dnf install usbmuxd
MSG
}

resources_missing() {
    awk '/^resources:/{f=1;next} f&&/^[^ -]/{f=0} f&&/^- /{sub(/^- /,"");print}' \
        "$APP/xtool.yml" 2>/dev/null |
        while read -r rel; do
            [ -z "$rel" ] && continue
            [ -e "$APP/$rel" ] || printf '%s\n' "$rel"
        done
}

# Ресурсы гостя (ядро, initramfs, образы дисков, dylib'ы движка, rom-файлы)
# в git не входят: в чистом worktree их нет, и xtool падает уже на упаковке —
# «Error Code=260 … App/Resources/vmlinuz: No such file or directory», без
# указания, чего не хватает. До сборки подхватываем недостающее из эталонной
# копии и говорим, что взяли; если брать неоткуда — внятный список и код ≠ 0.
ensure_guest_resources() {
    local helper="$ROOT/scripts/ensure-guest-resources.sh"
    [ -x "$helper" ] || die "нет скрипта подхвата ресурсов гостя: $helper"
    "$helper" "$APP"
}

# В PATH первым идёт Swift-тулчейн, а его lldb на Fedora не запускается.
resolve_lldb() {
    local c
    for c in "${LLDB:-}" "$HOME/.local/bin/lldb" "$(command -v lldb 2>/dev/null || true)" \
             "$HOME/.local/swift/usr/bin/lldb"; do
        [ -n "$c" ] && [ -x "$c" ] || continue
        if "$c" --version >/dev/null 2>&1; then
            printf '%s' "$c"
            return 0
        fi
    done
    return 1
}

cmd_doctor() {
    local ok=0
    printf 'Stead — окружение для сборки и установки на iPhone\n'

    if [ -x "$XTOOL" ]; then
        printf '  ✓ xtool %s\n' "$("$XTOOL" --version 2>/dev/null | awk '{print $2}')"
    else
        printf '  ✗ xtool не найден (%s)\n' "$XTOOL"; ok=1
    fi

    local sdk
    sdk="$("$XTOOL" sdk status 2>&1 | head -1 || true)"
    case "$sdk" in
        *installed*) printf '  ✓ iOS SDK: %s\n' "$sdk" ;;
        *) printf '  ✗ iOS SDK: %s\n' "${sdk:-нет ответа}"
           printf '      xtool sdk install <путь к Xcode.xip>\n'; ok=1 ;;
    esac

    local auth
    auth="$("$XTOOL" auth status 2>&1 | head -2 | tr '\n' ' ' || true)"
    case "$auth" in
        *"Logged in"*) printf '  ✓ Apple ID: %s\n' "$auth" ;;
        *) printf '  ✗ Apple ID: %s\n' "${auth:-нет ответа}"
           printf '      xtool auth login\n'; ok=1 ;;
    esac

    if command -v swift >/dev/null 2>&1; then
        printf '  ✓ swift: %s\n' "$(swift --version 2>/dev/null | head -1)"
    else
        printf '  ✗ swift не в PATH\n'; ok=1
    fi

    local lldb_bin
    if lldb_bin="$(resolve_lldb)"; then
        printf '  ✓ lldb: %s\n' "$("$lldb_bin" --version 2>&1 | grep -v 'no version information' | head -1)"
    else
        printf '  ! lldb не работает (Swift-тулчейн просит libedit.so.2):\n'
        printf '      dnf download --destdir /tmp/lldbpkg lldb llvm-libs clang-libs python3-lldb && распаковать в ~/.local/lldb22\n'
    fi

    if usbmuxd_alive; then
        printf '  ✓ usbmuxd отвечает\n'
        local devs
        devs="$("$XTOOL" devices --all --no-wait 2>&1 || true)"
        if [ -n "$devs" ]; then
            printf '  ✓ устройства:\n'
            printf '%s\n' "$devs" | sed 's/^/      /' 
        else
            printf '  ! устройств не видно: подключи iPhone по USB и разреши «Доверять»\n'
        fi
    else
        printf '  ✗ usbmuxd не отвечает — iPhone по USB не виден\n'
        printf '      sudo systemctl start usbmuxd\n'; ok=1
    fi

    if [ -x "$PMD3" ]; then
        printf '  ✓ pymobiledevice3 %s\n' "$("$PMD3" version 2>/dev/null || echo '?')"
    else
        printf '  ! pymobiledevice3 нет: логи и крэши недоступны (%s)\n' "$PMD3"
        printf '      python3 -m venv ~/.local/pymd3 && ~/.local/pymd3/bin/pip install pymobiledevice3\n'
    fi

    local missing
    missing="$(resources_missing)"
    if [ -z "$missing" ]; then
        printf '  ✓ ресурсы из App/xtool.yml на месте\n'
    else
        printf '  ✗ в App/xtool.yml перечислены отсутствующие файлы:\n'
        printf '%s\n' "$missing" | sed 's/^/      /'
        printf '      ./scripts/prepare-guest.sh\n'
        ok=1
    fi

    local free_gb
    free_gb="$(df -BG --output=avail "$ROOT" 2>/dev/null | tail -1 | tr -dc '0-9')"
    if [ -n "$free_gb" ] && [ "$free_gb" -lt 5 ]; then
        printf '  ! %s ГБ свободно — сборка с образом просит больше\n' "$free_gb"
    elif [ -n "$free_gb" ]; then
        printf '  ✓ %s ГБ свободно\n' "$free_gb"
    fi

    printf '\nBundle ID: %s\n' "$(bundle_id)"
    if [ "$ok" -ne 0 ]; then
        printf '\nЕсть блокеры — см. ✗ выше.\n'
        return 1
    fi
    printf '\nВсё готово: ./scripts/ios.sh deploy\n'
}

cmd_build() {
    require_tool
    ensure_guest_resources
    # Движок — до сборки, а не «на телефоне»: сборка без QEMU не выпускается
    # (дефект `t_23e0fe3e`, заглушка «нужен QEMU.xcframework» 14.12).
    bash "$ROOT/scripts/check-engine.sh" "$APP"
    info "xtool dev build ($CONFIG)"
    cd "$APP"
    run "$XTOOL" dev build -c "$CONFIG" "$@"
    local app
    app="$(ls -d "$APP"/xtool/*.app 2>/dev/null | head -1)"
    info "готово: ${app:-$APP/xtool/}"
}

cmd_ipa() {
    require_tool
    ensure_guest_resources
    bash "$ROOT/scripts/check-engine.sh" "$APP"
    mkdir -p "$ROOT/dist"
    info "подписанный .ipa ($CONFIG)"
    cd "$APP"
    run "$XTOOL" dev build -c "$CONFIG" -s -i "$@"
    local ipa
    ipa="$(find "$APP" "$ROOT/dist" -maxdepth 3 -name '*.ipa' -newermt '-10 minutes' 2>/dev/null | head -1)"
    if [ -n "$ipa" ]; then
        mkdir -p "$ROOT/dist"
        if [ "$(dirname "$ipa")" != "$ROOT/dist" ]; then
            mv -f "$ipa" "$ROOT/dist/"
            ipa="$ROOT/dist/$(basename "$ipa")"
        fi
        info "ipa: $ipa"
        python3 - "$ipa" <<'PY'
import sys, zipfile
path = sys.argv[1]
names = zipfile.ZipFile(path).namelist()
signed = any("_CodeSignature/CodeResources" in n for n in names)
profile = any(n.endswith("embedded.mobileprovision") for n in names)
print(f"  {'✓' if signed else '✗'} подпись (_CodeSignature)")
print(f"  {'✓' if profile else '✗'} provisioning profile")
if not signed:
    print("  собрано без подписи: установка на устройство не пройдёт")
PY
    else
        info "ipa собран, но файл не найден в App/ или dist/ — проверь вывод выше"
    fi
}

# Установка без запуска: приложение на телефоне не должно открываться само.
# Запуск — только когда идёт тестирование (IOS_LAUNCH=1).
# Сборку и установку делает deploy-signed.sh: xtool подписывает только основной
# бандл, а QEMU лежит отдельными dylib'ами, и без рекурсивной подписи iOS
# убивает приложение без крэш-репорта.
cmd_deploy() {
    require_tool
    usbmuxd_alive || { hint_usbmuxd; exit 1; }
    if [ "${IOS_LAUNCH:-0}" = "1" ]; then
        info "сборка, подпись, установка и запуск ($CONFIG)"
    else
        info "сборка, подпись, установка без запуска ($CONFIG)"
    fi
    STEAD_LAUNCH="${IOS_LAUNCH:-0}" "$ROOT/scripts/deploy-signed.sh"
}

cmd_install() {
    require_tool
    usbmuxd_alive || { hint_usbmuxd; exit 1; }
    local path="${1:-}"
    [ -n "$path" ] || die "укажи путь к .app или .ipa"
    shift || true
    local flags=()
    while IFS= read -r f; do flags+=("$f"); done < <(udid_flags)
    run "$XTOOL" install "${flags[@]}" "$path" "$@"
}

cmd_launch() {
    require_tool
    usbmuxd_alive || { hint_usbmuxd; exit 1; }
    # xtool launch на iOS 27 падает на debugserver, поэтому DVT — основной путь.
    launch_via_dvt && return 0
    local flags=()
    while IFS= read -r f; do flags+=("$f"); done < <(udid_flags)
    run "$XTOOL" launch "${flags[@]}" "$(installed_bundle_id)" "$@"
}

cmd_pid() {
    local pid
    pid="$(running_pid || echo 0)"
    printf '%s (pid %s)\n' "$(installed_bundle_id)" "${pid:-0}"
}

cmd_debug() {
    [ -x "$PMD3" ] || die "pymobiledevice3 не найден: $PMD3"
    usbmuxd_alive || { hint_usbmuxd; exit 1; }
    [ -t 0 ] || die "нужен терминал: lldb интерактивный (запускай руками, не из скрипта)"
    local id
    id="$(installed_bundle_id)"
    [ -n "$id" ] || die "приложение не установлено: ./scripts/ios.sh deploy"
    local lldb_bin
    lldb_bin="$(resolve_lldb)" || die "lldb не найден (см. ./scripts/ios.sh doctor)"
    local args=(developer debugserver lldb "$id" --lldb-command "$lldb_bin")
    if [ "${1:-}" = "--attach" ]; then
        shift
    else
        args+=(--launch)
    fi
    # Первый attach ползёт минутами: lldb читает системные библиотеки из памяти
    # телефона. Один раз лечит: pymobiledevice3 developer fetch-symbols download
    exec "$PMD3" "${args[@]}" "$@"
}

cmd_shot() {
    [ -x "$PMD3" ] || die "pymobiledevice3 не найден: $PMD3"
    local out="${1:-$ROOT/dist/shots/$(date +%H%M%S).png}"
    mkdir -p "$(dirname "$out")"
    local msg
    msg="$("$PMD3" developer dvt screenshot "$out" 2>&1 | grep -v 'INFO Trying again' | tail -1 || true)"
    if [ -f "$out" ]; then
        printf 'снимок: %s\n' "$out"
    else
        printf 'снимок не получился: %s\n' "$msg" >&2
        return 1
    fi
}

cmd_uninstall() {
    require_tool
    usbmuxd_alive || { hint_usbmuxd; exit 1; }
    local flags=()
    while IFS= read -r f; do flags+=("$f"); done < <(udid_flags)
    local id
    id="$(installed_bundle_id)"
    if [ -n "$id" ]; then
        "$PMD3" apps uninstall "$id" 2>&1 | grep -v 'INFO Trying again' | tail -1
    else
        run "$XTOOL" uninstall "${flags[@]}" "$(bundle_id)"
    fi
}

cmd_devices() {
    require_tool
    usbmuxd_alive || { hint_usbmuxd; exit 1; }
    info "xtool devices"
    "$XTOOL" devices --all --no-wait
    if [ -x "$PMD3" ]; then
        info "usbmux (pymobiledevice3)"
        "$PMD3" usbmux list 2>&1 | tail -20 || true
    fi
}

cmd_logs() {
    [ -x "$PMD3" ] || die "pymobiledevice3 не найден: $PMD3"
    usbmuxd_alive || { hint_usbmuxd; exit 1; }
    local out="$ROOT/dist/logs"
    mkdir -p "$out"
    local file="$out/$(date +%Y%m%d-%H%M%S)-$APP_NAME.log"
    info "логи $APP_NAME → $file  (Ctrl+C — стоп)"
    # -pn берёт процесс по имени; до первого запуска приложения совпадений нет,
    # поэтому поток продолжается и подхватывает его после старта.
    set +e
    "$PMD3" --no-color syslog live -pn "$APP_NAME" -o "$file" "$@"
    set -e
}

cmd_crashes() {
    [ -x "$PMD3" ] || die "pymobiledevice3 не найден: $PMD3"
    usbmuxd_alive || { hint_usbmuxd; exit 1; }
    local out="$ROOT/dist/crashes"
    mkdir -p "$out"
    info "крэш-репорты $APP_NAME → $out"
    "$PMD3" crash pull "$out" -m "$APP_NAME" 2>&1 || true
    find "$out" -name "*$APP_NAME*" -newermt '-24 hours' -printf '%T+ %p\n' 2>/dev/null |
        sort -r | head -5 | cut -d' ' -f2-
}

cmd_watch() {
    command -v inotifywait >/dev/null 2>&1 || die "нужен inotify-tools (sudo dnf install inotify-tools)"
    info "слежу за исходниками; Ctrl+C — стоп"
    cmd_deploy || true
    while true; do
        inotifywait -q -r -e modify,create,delete,move \
            "$APP/Sources" "$ROOT/Sources" "$APP/Package.swift" "$ROOT/Package.swift" \
            >/dev/null 2>&1 || true
        sleep 1   # склеиваем серию событий от одного сохранения
        info "изменение — пересобираю"
        cmd_deploy || true
    done
}

usage() {
    sed -n '2,/^set -euo/p' "$0" | sed -e 's/^# \{0,1\}//' -e '/^set -euo/d'
}

main() {
    local cmd="${1:-}"
    [ $# -gt 0 ] && shift || true
    # Сборка и .ipa устройство не трогают — разрешены всегда. Всё остальное
    # (install, launch, doctor с «xtool devices», logs, crashes, shot, pid,
    # uninstall, watch, deploy) требует телефона и проходит через режим.
    case "$cmd" in
        ''|-h|--help|help|build|ipa) : ;;
        *) python3 "$ROOT/scripts/device_gate.py" require scripts/ios.sh "$cmd" "$@" || exit $? ;;
    esac
    case "$cmd" in
        doctor)    cmd_doctor "$@" ;;
        build)     cmd_build "$@" ;;
        ipa)       cmd_ipa "$@" ;;
        deploy|run) cmd_deploy "$@" ;;
        install)   cmd_install "$@" ;;
        launch)    cmd_launch "$@" ;;
        uninstall) cmd_uninstall "$@" ;;
        devices)   cmd_devices "$@" ;;
        logs)      cmd_logs "$@" ;;
        crashes)   cmd_crashes "$@" ;;
        pid)       cmd_pid "$@" ;;
        debug)     cmd_debug "$@" ;;
        shot|screenshot) cmd_shot "$@" ;;
        watch)     cmd_watch "$@" ;;
        ''|-h|--help|help) usage ;;
        *) die "неизвестная команда: $cmd (см. --help)" ;;
    esac
}

main "$@"
