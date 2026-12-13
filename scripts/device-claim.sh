#!/usr/bin/env bash
# Мьютекс устройства: одна карточка = эксклюзивное право на iPhone.
#
#   ./scripts/device-claim.sh status            кто держит право сейчас
#   ./scripts/device-claim.sh acquire [--note "что делаю"] [--ttl 1800] [--wait 120]
#   ./scripts/device-claim.sh release           отдать право (teardown)
#   ./scripts/device-claim.sh guard             код 2, если право не у меня (для скриптов)
#   ./scripts/device-claim.sh run -- cmd ...    acquire → cmd → release
#
# Почему аренда, а не flock на время процесса: воркер обращается к телефону
# десятком отдельных команд (`devcheck.py tap`, `shot`, `a11y`), и между ними
# процесса нет. Аренда живёт на диске и обновляется heartbeat'ом, а от
# протухшей аренды спасает TTL. Право держится не «на процесс», а на карточку.
#
# Кто я: $STEAD_DEVICE_OWNER → $HERMES_KANBAN_TASK → "$USER@$(hostname -s):$$".
# Аренда ищет ещё и device-карточки в `running` на доске: карточка с полем
# «Требует устройство: да», запущенная рядом, — тоже причина отказа.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOCK_DIR="${STEAD_DEVICE_LOCK_DIR:-$HOME/.hermes/locks/stead-device}"
CLAIM="$LOCK_DIR/claim"
MUTEX="$LOCK_DIR/mutex"
BOARDS="${STEAD_DEVICE_BOARDS:-stead default}"
OWNER="${STEAD_DEVICE_OWNER:-${HERMES_KANBAN_TASK:-$USER@$(hostname -s):$$}}"
TTL_DEFAULT=1800
WAIT_DEFAULT=0

mkdir -p "$LOCK_DIR"

say() { printf '%s\n' "$*"; }
die() { printf 'ОТКАЗ: %s\n' "$*" >&2; exit 2; }

now() { date +%s; }
iso() { date -d "@$1" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date -r "$1" '+%Y-%m-%d %H:%M:%S'; }

# Поля аренды: owner, task, note, since, beat, ttl, host
read_claim() {
    [ -f "$CLAIM" ] || return 1
    # shellcheck disable=SC1090
    . "$CLAIM"
    [ -n "${owner:-}" ]
}

write_claim() {
    local note=$1 ttl=$2 since=$3 beat=$4
    printf 'owner=%q\ntask=%q\nnote=%q\nsince=%q\nbeat=%q\nttl=%q\nhost=%q\n' \
        "$OWNER" "${HERMES_KANBAN_TASK:-}" "$note" "$since" "$beat" "$ttl" "$(hostname -s)" > "$CLAIM"
}

# Чужие device-карточки в running: поле «Требует устройство: да» в теле карточки.
foreign_device_cards() {
    local board id body
    for board in $BOARDS; do
        for id in $(env -u HERMES_DELEGATED_CHILD_CONTEXT hermes kanban --board "$board" \
                       list --status running 2>/dev/null | awk '/^[▶◻✓]/ {print $2}'); do
            [ "$id" = "${HERMES_KANBAN_TASK:-}" ] && continue
            body="$(env -u HERMES_DELEGATED_CHILD_CONTEXT hermes kanban --board "$board" show "$id" 2>/dev/null)"
            case "$body" in
                *"Требует устройство: да"*|*"Требует устройство:  да"*)
                    printf '%s (%s)\n' "$id" "$board" ;;
            esac
        done
    done
}

cmd_status() {
    if read_claim; then
        local age=$(( $(now) - beat ))
        printf 'держит: %s\nкарточка: %s\nзапись: %s\nначало: %s\nheartbeat: %s назад (TTL %s с)\n' \
            "$owner" "${task:-—}" "${note:-—}" "$(iso "$since")" "$age" "$ttl"
        if [ "$age" -gt "$ttl" ]; then printf 'состояние: ПРОТУХЛА (аренду можно перехватить)\n'; fi
        [ "$owner" = "$OWNER" ] && printf 'это моя аренда\n'
    else
        printf 'свободно\n'
    fi
    local cards; cards="$(foreign_device_cards || true)"
    [ -n "$cards" ] && printf 'device-карточки в running: %s\n' "$cards"
    return 0
}

cmd_acquire() {
    local note="—" ttl=$TTL_DEFAULT wait=$WAIT_DEFAULT
    while [ $# -gt 0 ]; do
        case "$1" in
            --note) note=${2:-—}; shift 2 ;;
            --ttl) ttl=$2; shift 2 ;;
            --wait) wait=$2; shift 2 ;;
            *) die "неизвестный аргумент: $1" ;;
        esac
    done
    local deadline=$(( $(now) + wait ))
    while :; do
        # Мьютекс на короткий миг: читаем, решаем, пишем атомарно.
        exec 9>"$MUTEX"
        flock -w 30 9 || die "не взял мьютекс аренды ($MUTEX) за 30 с"
        local verdict="" holder="" since=""
        if read_claim; then
            holder=$owner; since=$since
            if [ "$owner" = "$OWNER" ]; then
                write_claim "$note" "$ttl" "$since" "$(now)"
                verdict="refresh"
            elif [ $(( $(now) - beat )) -gt "${ttl:-$TTL_DEFAULT}" ]; then
                write_claim "$note" "$ttl" "$(now)" "$(now)"
                verdict="takeover"
                say "аренда $holder протухла (heartbeat $(iso "$beat")), беру себе"
            else
                verdict="busy"
            fi
        else
            write_claim "$note" "$ttl" "$(now)" "$(now)"
            verdict="new"
        fi
        flock -u 9 || die "не отдал мьютекс аренды ($MUTEX)"
        exec 9>&-
        case "$verdict" in
            refresh) say "право уже моё (${HERMES_KANBAN_TASK:-$OWNER})"; return 0 ;;
            new|takeover) break ;;
            busy)
                if [ "$(now)" -lt "$deadline" ]; then sleep 5; continue; fi
                printf 'ОТКАЗ: устройство занято.\n  держит: %s %s\n  с: %s\n  что делает: %s\n' \
                    "$holder" "${task:-}" "$(iso "$since")" "${note:-—}" >&2
                printf '  повтори: ./scripts/device-claim.sh acquire --wait 300  (или дождись чужой карточки)\n' >&2
                exit 2 ;;
        esac
    done
    local cards; cards="$(foreign_device_cards || true)"
    if [ -n "$cards" ]; then
        cmd_release_quiet
        die "рядом уже идёт device-карточка: $cards — телефон один, две карточки на нём ломают обе"
    fi
    say "право взято: ${HERMES_KANBAN_TASK:-$OWNER} (TTL ${ttl} с, $LOCK_DIR)"
}

cmd_release_quiet() { rm -f "$CLAIM"; }
cmd_release() {
    if read_claim && [ "$owner" = "$OWNER" ]; then
        cmd_release_quiet; say "право отдано"
    else
        say "право не моё — не трогаю"
    fi
}

cmd_guard() {
    read_claim || die "право на устройство не взято: сначала ./scripts/device-claim.sh acquire"
    [ "$owner" = "$OWNER" ] || die "право на устройство у другой карточки ($owner) — жди или block(kind=dependency)"
    [ $(( $(now) - beat )) -le "${ttl:-$TTL_DEFAULT}" ] || die "моя аренда протухла — acquire заново"
    return 0
}

cmd_run() {
    [ "${1:-}" = "--" ] && shift
    [ $# -gt 0 ] || die "run -- <команда>"
    cmd_acquire --note "$*"
    local rc=0
    "$@" || rc=$?
    cmd_release
    return $rc
}

case "${1:-status}" in
    status) cmd_status ;;
    acquire) shift; cmd_acquire "$@" ;;
    release) cmd_release ;;
    guard) cmd_guard ;;
    run) shift; cmd_run "$@" ;;
    -h|--help|help) sed -n '2,18p' "$0" ;;
    *) die "неизвестная команда: $1 (status|acquire|release|guard|run)" ;;
esac
