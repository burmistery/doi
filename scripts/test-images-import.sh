#!/usr/bin/env bash
# Юнит-тест логики `guest/init/stead-images-import` без гостя:
#   - прогретый диск (метка + meta.db + блобы и теги в containerd) → пропуск импорта,
#     ctr import и tar не зовутся;
#   - пропала метка, meta.db, тег/контент в containerd или изменился набор образов →
#     импорт запускается;
#   - после импорта метка пишется на диск данных.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/guest/init/stead-images-import"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0
ok()  { printf 'ok   — %s\n' "$*"; }
bad() { printf 'FAIL — %s\n' "$*" >&2; fails=$((fails+1)); }

H="$(printf 'a%.0s' $(seq 1 64))"
C="$(printf 'b%.0s' $(seq 1 64))"
L="$(printf 'c%.0s' $(seq 1 64))"
H2="$(printf 'd%.0s' $(seq 1 64))"
REF="docker.io/library/it-tools:latest"

OCI="$TMP/mnt"
STATE="$TMP/state"
DOCKER="$TMP/docker"
CS="$DOCKER/containerd/content"
META="$DOCKER/containerd/meta.db"
SOCK="$TMP/ctr.sock"
MARKER="$DOCKER/.stead-images-ready"
LOG="$TMP/log"
CTRLOG="$TMP/ctr.log"
PIDLOG="$TMP/pidof.log"
CONTAINERDLOG="$TMP/containerd.log"
UMOUNTLOG="$TMP/umount.log"
STORE_TAGS="$TMP/store.tags"
STORE_CONTENT="$TMP/store.content"
mkdir -p "$OCI/blobs/sha256" "$DOCKER/containerd" "$TMP/bin"
: >"$STORE_TAGS"
: >"$STORE_CONTENT"

# Сокет-заглушка (нужен только `[ -S ]`).
python3 - "$SOCK" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX)
s.bind(sys.argv[1])
PY

make_image() { # $1 — hex манифеста
    local h="$1"
    printf '{"schemaVersion":2,"manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:%s","size":10,"annotations":{"org.opencontainers.image.ref.name":"it-tools:latest"}}]}' "$h" >"$OCI/index.json"
    printf '{"schemaVersion":2}' >"$OCI/oci-layout"
    printf '{"config":{"digest":"sha256:%s"},"layers":[{"digest":"sha256:%s"}]}' "$C" "$L" >"$OCI/blobs/sha256/$h"
    printf 'config-bytes' >"$OCI/blobs/sha256/$C"
    printf 'layer-bytes' >"$OCI/blobs/sha256/$L"
}

# Два образа в одном раскладе: it-tools:latest (H) и extra:latest (H2).
# Общий слой L у обоих — его нельзя удалять при удалении одного образа.
make_two_images() {
    printf '{"schemaVersion":2,"manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:%s","size":10,"annotations":{"org.opencontainers.image.ref.name":"it-tools:latest"}},{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:%s","size":10,"annotations":{"org.opencontainers.image.ref.name":"extra:latest"}}]}' "$H" "$H2" >"$OCI/index.json"
    printf '{"schemaVersion":2}' >"$OCI/oci-layout"
    printf '{"config":{"digest":"sha256:%s"},"layers":[{"digest":"sha256:%s"}]}' "$C" "$L" >"$OCI/blobs/sha256/$H"
    printf '{"config":{"digest":"sha256:%s"},"layers":[{"digest":"sha256:%s"}]}' "$C" "$L" >"$OCI/blobs/sha256/$H2"
    printf 'config-bytes' >"$OCI/blobs/sha256/$C"
    printf 'layer-bytes' >"$OCI/blobs/sha256/$L"
}

# Только второй образ: it-tools:latest удалён на iPhone.
make_extra_only() {
    printf '{"schemaVersion":2,"manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:%s","size":10,"annotations":{"org.opencontainers.image.ref.name":"extra:latest"}}]}' "$H2" >"$OCI/index.json"
    printf '{"schemaVersion":2}' >"$OCI/oci-layout"
    printf '{"config":{"digest":"sha256:%s"},"layers":[{"digest":"sha256:%s"}]}' "$C" "$L" >"$OCI/blobs/sha256/$H2"
    printf 'config-bytes' >"$OCI/blobs/sha256/$C"
    printf 'layer-bytes' >"$OCI/blobs/sha256/$L"
}

# Заглушка ctr: логирует вызовы; на запросы к store отвечает содержимым
# файлов STORE_TAGS / STORE_CONTENT (имитирует то, что отдал бы containerd).
cat >"$TMP/bin/ctr" <<EOF
#!/bin/sh
echo "ctr \$*" >>"$CTRLOG"
case " \$* " in
    *" images import "*) cat >/dev/null ;;
    *" images ls "*)  cat "$STORE_TAGS" 2>/dev/null ;;
    *" content ls "*) cat "$STORE_CONTENT" 2>/dev/null ;;
esac
exit 0
EOF
cat >"$TMP/bin/mount" <<EOF
#!/bin/sh
echo "\$*" >>"$TMP/mount.log"
exit 0
EOF
cat >"$TMP/bin/mountpoint" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$TMP/bin/umount" <<EOF
#!/bin/sh
echo "\$*" >>"$UMOUNTLOG"
exit 0
EOF
cat >"$TMP/bin/socat" <<'EOF'
#!/bin/sh
exit 0
EOF
cat >"$TMP/bin/pidof" <<EOF
#!/bin/sh
echo "\$*" >>"$PIDLOG"
exit 1
EOF
cat >"$TMP/bin/containerd" <<EOF
#!/bin/sh
echo "start \$*" >>"$CONTAINERDLOG"
exit 0
EOF
chmod +x "$TMP/bin/"*

export PATH="$TMP/bin:$PATH"
export STEAD_IMAGES_OCI="$OCI" STEAD_IMAGES_STATE="$STATE" STEAD_IMAGES_CS="$CS" \
    STEAD_IMAGES_CTR_SOCK="$SOCK" STEAD_IMAGES_DOCKER="$DOCKER" \
    STEAD_IMAGES_MARKER="$MARKER" STEAD_IMAGES_META="$META" \
    STEAD_IMAGES_CONTAINERD="$TMP/bin/containerd" STEAD_IMAGES_LOG="$LOG"

run() { rm -f "$LOG"; sh "$SCRIPT" "$@" || true; }
has() { grep -qF "$1" "$LOG"; }
ctr_has() { grep -qF "$1" "$CTRLOG"; }
store_populated() {
    printf '%s\n' "$REF" >"$STORE_TAGS"
    printf 'sha256:%s\nsha256:%s\nsha256:%s\n' "$H" "$C" "$L" >"$STORE_CONTENT"
}

# 1. prepare раскладывает state и монтирует блобы; метки ещё нет.
make_image "$H"
run prepare
[ -f "$STATE/stamp" ] && ok "prepare: state/stamp созданы" || bad "prepare: нет state/stamp"
[ -f "$STATE/bound" ] && bad "prepare без метки не должен ставить bound (блобы не привязаны)" || ok "prepare: bound не ставится до импорта"
[ -f "$MARKER" ] && bad "маркер не должен появляться после prepare" || ok "маркера нет до импорта"

# 2. Первый импорт: ctr import вызывается, маркер пишется.
#    Живой containerd не останавливаем: ни kill (pidof), ни umount, ни
#    перезапуск containerd во время импорта не должны вызываться.
: >"$CTRLOG" ; : >"$PIDLOG" ; : >"$CONTAINERDLOG" ; : >"$UMOUNTLOG"
run import
ctr_has "images import" && ok "чистый старт: ctr import вызван" || bad "чистый старт: ctr import не вызван"
[ ! -s "$PIDLOG" ] && ok "импорт: containerd не ищут/не убивают (pidof не звался)" || bad "импорт: pidof звался (kill containerd)"
[ ! -s "$CONTAINERDLOG" ] && ok "импорт: containerd не перезапускается" || bad "импорт: containerd перезапущен во время импорта"
! grep -q "$CS" "$UMOUNTLOG" && ok "импорт: bind-mount'ы content store не снимаются" || bad "импорт: umount content store во время импорта"
has "образы: готово" && ok "импорт: дописан при живом containerd" || bad "импорт: нет строки готово"
[ -f "$MARKER" ] && grep -q "$H" "$MARKER" && ok "маркер записан на диск данных" || bad "маркер не записан"
echo "meta" >"$META"
store_populated

# 2a. Чистый старт: tar-файл на диске не собирается, расклад идёт потоком
#     tar → stdin `ctr images import -`; временных файлов не остаётся.
rm -rf "$STATE" "$MARKER" "$META" "$DOCKER"/.stead-import* "$DOCKER"/.stead-import-stage*
: >"$STORE_TAGS"
: >"$STORE_CONTENT"
: >"$CTRLOG"
make_image "$H"
run prepare
run import
grep -q "(шаг tar)" "$LOG" && bad "чистый старт: шаг tar остался в логе" || ok "чистый старт: шага tar в логе нет"
ctr_has "images import --no-unpack -" && ok "чистый старт: tar-поток отдан в stdin ctr import" || bad "чистый старт: ctr import не читает stdin"
ls "$DOCKER"/*.tar "$DOCKER"/.stead-import* >/dev/null 2>&1 && bad "чистый старт: остался tar-файл/stage" || ok "чистый старт: tar-файла и stage на диске нет"
[ -f "$MARKER" ] && ok "чистый старт: маркер записан" || bad "чистый старт: маркер не записан"
echo "meta" >"$META"
store_populated

# 3. Прогретый старт: тот же набор, meta.db, блобы и записи containerd на месте
#    → пропуск импорта, ни tar, ни ctr import не зовутся.
make_image "$H"
: >"$TMP/mount.log"
run prepare
grep -q "$CS/blobs/sha256/$H" "$TMP/mount.log" \
    && ok "прогретый старт: манифест привязан bind-mount'ом" \
    || bad "прогретый старт: манифест не привязан"
: >"$CTRLOG"
run import
has "образ уже на месте — пропускаю импорт, 0 с" && ok "прогретый старт: лог пропуска" || bad "прогретый старт: нет строки пропуска"
ctr_has "images import" && bad "прогретый старт: ctr import всё-таки вызван" || ok "прогретый старт: ctr import не вызван"

# 4. Метка и meta.db есть, но в containerd нет тега (meta.db сброшен/пуст) → импорт.
store_populated
: >"$STORE_TAGS"
make_image "$H"
run prepare
: >"$CTRLOG"
run import
ctr_has "images import" && ok "нет тега в containerd: ctr import вызван" || bad "нет тега в containerd: ctr import не вызван"
store_populated

# 5. Появился новый образ (другой digest манифеста) → импорт обязателен.
make_image "$H2"
run prepare
: >"$CTRLOG"
run import
ctr_has "images import" && ok "новый образ: ctr import вызван" || bad "новый образ: ctr import не вызван"
grep -q "$H2" "$MARKER" && ok "новый образ: маркер обновлён" || bad "новый образ: маркер не обновлён"

# 6. Метка есть, но meta.db пропал (сброс data-диска) → импорт обязателен.
make_image "$H2"
run prepare
rm -f "$META"
: >"$CTRLOG"
run import
ctr_has "images import" && ok "нет meta.db: ctr import вызван" || bad "нет meta.db: ctr import не вызван"

# 7. Новый образ в наборе при уже импортированном старом: импортируется
#    только новый (один вызов ctr images import), старый не переимпортируется.
make_two_images
printf '%s\n' "$REF" >"$STORE_TAGS"
printf 'sha256:%s\nsha256:%s\nsha256:%s\n' "$H" "$C" "$L" >"$STORE_CONTENT"
echo "meta" >"$META"
run prepare
: >"$CTRLOG"
run import
n_import="$(grep -c 'images import' "$CTRLOG" 2>/dev/null || true)"
[ "${n_import:-0}" -eq 1 ] && ok "новый при существующем: импортирован только новый образ (1 вызов)" || bad "новый при существующем: вызовов импорта ${n_import:-0}, ожидался 1"
ctr_has "images rm" && bad "новый при существующем: images rm не должен вызываться" || ok "новый при существующем: удалений нет"
grep -q "docker.io/library/extra:latest" "$MARKER" && ok "новый при существующем: маркер знает оба образа" || bad "новый при существующем: маркер без нового образа"

# 8. Образ удалён на iPhone (it-tools остался только в docker): в containerd
#    убирается дешёвым images rm, импорт и чтение/удаление блобов не нужны.
make_extra_only
printf '%s\n%s\n' "$REF" "docker.io/library/extra:latest" >"$STORE_TAGS"
printf 'sha256:%s\nsha256:%s\nsha256:%s\nsha256:%s\n' "$H" "$H2" "$C" "$L" >"$STORE_CONTENT"
run prepare
: >"$CTRLOG"
run import
ctr_has "images rm docker.io/library/it-tools:latest" && ok "удалённый образ: вызван ctr images rm" || bad "удалённый образ: ctr images rm не вызван"
n_import="$(grep -c 'images import' "$CTRLOG" 2>/dev/null || true)"
[ "${n_import:-0}" -eq 0 ] && ok "удалённый образ: ctr import не вызывался" || bad "удалённый образ: ctr import вызван ${n_import:-0} раз"
ctr_has "content rm" && bad "удалённый образ: общий слой удалять нельзя" || ok "удалённый образ: content rm не вызывался (общие блобы на месте)"
grep -q "^$H " "$MARKER" && bad "удалённый образ: маркер всё ещё содержит удалённый образ" || ok "удалённый образ: маркер обновлён без него"
grep -q "^$H2 " "$MARKER" && ok "удалённый образ: оставшийся образ в маркере" || bad "удалённый образ: маркер потерял оставшийся образ"

if [ "$fails" -ne 0 ]; then
    printf '%d FAIL\n' "$fails" >&2
    exit 1
fi
printf "все проверки прошли\n"
