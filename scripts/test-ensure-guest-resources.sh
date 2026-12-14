#!/usr/bin/env bash
# Тест подхвата ресурсов гостя (scripts/ensure-guest-resources.sh).
#
# Без xtool, без образа и без сети: только два каталога (рабочий и эталонный)
# и xtool.yml в них. Проверяет то, из-за чего падала сборка в чистом worktree:
# недостающие файлы подхватываются из эталона, существующие не трогаются,
# а когда брать неоткуда — внятная ошибка со списком и prepare-guest.sh.
#
#   ./scripts/test-ensure-guest-resources.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HELPER="$ROOT/scripts/ensure-guest-resources.sh"
[ -x "$HELPER" ] || { printf 'нет %s\n' "$HELPER" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0
ok()  { printf 'ok   — %s\n' "$*"; }
bad() { printf 'FAIL — %s\n' "$*" >&2; fails=$((fails+1)); }

# Рабочий каталог = каталог App со своим xtool.yml; эталон — рядом.
make_app() { # $1 — каталог
    mkdir -p "$1"
    cat > "$1/xtool.yml" <<'YML'
version: 1
bundleID: dev.stead.app
resources:
- Resources/vmlinuz
- Resources/bios/bios.bin
- Frameworks/libzstd.1.dylib
YML
}

# Уже лежащие в рабочем каталоге файлы: содержимое помечено, чтобы отличить
# его от эталонного при проверке «не перезаписали».
put_app() { # $1 — каталог App, $2… — какие файлы положить
    local app="$1"; shift
    local rel
    for rel in "$@"; do
        mkdir -p "$(dirname "$app/$rel")"
        printf 'app:%s\n' "$rel" > "$app/$rel"
    done
}

make_ref() { # $1 — каталог эталонного корня, $2… — какие файлы положить
    local ref="$1"; shift
    mkdir -p "$ref/App"
    local rel
    for rel in "$@"; do
        mkdir -p "$(dirname "$ref/App/$rel")"
        printf 'ref:%s\n' "$rel" > "$ref/App/$rel"
    done
}

# run <каталог App> <эталон> [переменные через env …]: печатает код, вывод в $OUT.
OUT=""
run() {
    local app="$1" ref="$2"; shift 2
    set +e
    OUT="$(env STEAD_REFERENCE_ROOT="$ref" "$@" "$HELPER" "$app" 2>&1)"
    CODE=$?
    set -e
}

# 1. Всё на месте — тишина и код 0, ничего не копируется.
app="$TMP/case1/App"; make_app "$app"; put_app "$app" Resources/vmlinuz Resources/bios/bios.bin Frameworks/libzstd.1.dylib
run "$app" "$TMP/case1/ref"
if [ "$CODE" -eq 0 ] && [ -z "$OUT" ]; then ok "всё на месте: код 0, вывода нет"; else bad "всё на месте: код $CODE, вывод: $OUT"; fi

# 2. Чистый каталог — подхват из эталона, содержимое совпадает, лог называет источник.
app="$TMP/case2/App"; ref="$TMP/case2/ref"; make_app "$app"; make_ref "$ref" Resources/vmlinuz Resources/bios/bios.bin Frameworks/libzstd.1.dylib
run "$app" "$ref"
copied_ok=1
for rel in Resources/vmlinuz Resources/bios/bios.bin Frameworks/libzstd.1.dylib; do
    cmp -s "$ref/App/$rel" "$app/$rel" || copied_ok=0
done
if [ "$CODE" -eq 0 ] && [ "$copied_ok" -eq 1 ] &&
   grep -q "подхватил ресурсы гостя из $ref/App — 3 шт." <<< "$OUT" &&
   grep -q '+ Resources/vmlinuz' <<< "$OUT"; then
    ok "чистый каталог: подхвачено 3 файла, в логе источник $ref/App"
else
    bad "чистый каталог: код $CODE, вывод: $OUT"
fi

# 3. Существующий файл не перезаписывается эталоном.
app="$TMP/case3/App"; ref="$TMP/case3/ref"; make_app "$app"; make_ref "$ref" Resources/vmlinuz Resources/bios/bios.bin Frameworks/libzstd.1.dylib
mkdir -p "$app/Resources"; printf 'local\n' > "$app/Resources/vmlinuz"
run "$app" "$ref"
if [ "$CODE" -eq 0 ] && [ "$(cat "$app/Resources/vmlinuz")" = "local" ] &&
   [ -e "$app/Frameworks/libzstd.1.dylib" ] && grep -q "подхватил ресурсы гостя из $ref/App — 2 шт." <<< "$OUT"; then
    ok "существующий vmlinuz не перезаписан, добраны 2 файла"
else
    bad "существующий файл: код $CODE, содержимое $(cat "$app/Resources/vmlinuz" 2>/dev/null), вывод: $OUT"
fi

# 4. В эталоне тоже нет — код ≠ 0 и внятная ошибка вместо NSCocoaErrorDomain 260.
app="$TMP/case4/App"; ref="$TMP/case4/ref"; make_app "$app"
make_ref "$ref" Resources/vmlinuz
run "$app" "$ref"
if [ "$CODE" -ne 0 ] && grep -q 'нет ресурсов гостя: Resources/bios/bios.bin, Frameworks/libzstd.1.dylib' <<< "$OUT" &&
   grep -q 'prepare-guest.sh' <<< "$OUT" && [ -e "$app/Resources/vmlinuz" ]; then
    ok "нет и в эталоне: код $CODE, список остатка и prepare-guest.sh в ошибке"
else
    bad "нет и в эталоне: код $CODE, вывод: $OUT"
fi

# 5. Подхват выключен флагом — не копирует, но о нехватке сообщает так же.
app="$TMP/case5/App"; ref="$TMP/case5/ref"; make_app "$app"; make_ref "$ref" Resources/vmlinuz Resources/bios/bios.bin Frameworks/libzstd.1.dylib
run "$app" "$ref" STEAD_NO_REFERENCE_RESOURCES=1
if [ "$CODE" -ne 0 ] && [ ! -e "$app/Resources/vmlinuz" ] && grep -q 'prepare-guest.sh' <<< "$OUT" &&
   grep -q 'STEAD_NO_REFERENCE_RESOURCES=1' <<< "$OUT"; then
    ok "STEAD_NO_REFERENCE_RESOURCES=1: не копирует, ошибка со списком"
else
    bad "флаг отключения: код $CODE, вывод: $OUT"
fi

# 6. Эталона нет вовсе — та же внятная ошибка, а не падение на cp.
app="$TMP/case6/App"; make_app "$app"
run "$app" "$TMP/case6/нет-такого"
if [ "$CODE" -ne 0 ] && grep -q 'нет ресурсов гостя:' <<< "$OUT" && grep -q 'prepare-guest.sh' <<< "$OUT"; then
    ok "эталона нет: код $CODE, ошибка со списком"
else
    bad "эталона нет: код $CODE, вывод: $OUT"
fi

# 1a. Образ гостя без отметки сборки — пересобирается из guest/, а не берётся
#     готовым (запуск #126: фикс dev в git есть, а в образе его нет).
make_stamp() { # $1 — файл отметки
    {
        echo "собрано: 2026-12-14T00:00:00+03:00"
        for script in "$ROOT"/guest/init/*; do
            [ -f "$script" ] || continue
            printf '%s %s\n' "$(sha256sum "$script" | cut -d' ' -f1)" "$(basename "$script")"
        done
    } >"$1"
}

make_hook() { # $1 — путь хука, $2 — каталог App, $3 — код возврата
    cat >"$1" <<EOF
#!/usr/bin/env bash
echo "hook-called" >>"$2/hook.log"
make_stamp() {
    {
        echo "собрано: 2026-12-14T00:00:00+03:00"
        for script in "$ROOT"/guest/init/*; do
            [ -f "\$script" ] || continue
            printf '%s %s\n' "\$(sha256sum "\$script" | cut -d' ' -f1)" "\$(basename "\$script")"
        done
    } >"\$1"
}
[ "$3" = 0 ] && make_stamp "$2/Resources/guest.img.stamp"
exit $3
EOF
    chmod +x "$1"
}

app="$TMP/case1a/App"; make_app "$app"; put_app "$app" Resources/vmlinuz Resources/bios/bios.bin Frameworks/libzstd.1.dylib
mkdir -p "$app/Resources"; printf 'old image\n' >"$app/Resources/guest.img.zlib"
make_hook "$TMP/case1a/hook.sh" "$app" 0
run "$app" "$TMP/case1a/ref" STEAD_PREPARE_GUEST="$TMP/case1a/hook.sh"
if [ "$CODE" -eq 0 ] && [ -f "$app/hook.log" ] && [ -f "$app/Resources/guest.img.stamp" ] &&
   grep -q 'пересобираю из guest/' <<< "$OUT"; then
    ok "образ без отметки: пересобран из guest/, а не оставлен как был"
else
    bad "образ без отметки: код $CODE, вывод: $OUT"
fi

# 1b. Отметка есть, но init-скрипт изменился — тоже пересборка.
app="$TMP/case1b/App"; make_app "$app"; put_app "$app" Resources/vmlinuz Resources/bios/bios.bin Frameworks/libzstd.1.dylib
mkdir -p "$app/Resources"; printf 'old image\n' >"$app/Resources/guest.img.zlib"
make_stamp "$app/Resources/guest.img.stamp"
sed -i '2s/^[0-9a-f]*/0000000000000000000000000000000000000000000000000000000000000000/' "$app/Resources/guest.img.stamp"
make_hook "$TMP/case1b/hook.sh" "$app" 0
run "$app" "$TMP/case1b/ref" STEAD_PREPARE_GUEST="$TMP/case1b/hook.sh"
if [ "$CODE" -eq 0 ] && [ -f "$app/hook.log" ] && grep -q 'dev' <<< "$OUT"; then
    ok "отметка не совпала (dev): образ пересобран"
else
    bad "отметка не совпала: код $CODE, вывод: $OUT"
fi

# 1c. Отметка совпадает с guest/init — пересборки нет, тихо и код 0.
app="$TMP/case1c/App"; make_app "$app"; put_app "$app" Resources/vmlinuz Resources/bios/bios.bin Frameworks/libzstd.1.dylib
mkdir -p "$app/Resources"; printf 'fresh image\n' >"$app/Resources/guest.img.zlib"
make_stamp "$app/Resources/guest.img.stamp"
make_hook "$TMP/case1c/hook.sh" "$app" 0
run "$app" "$TMP/case1c/ref" STEAD_PREPARE_GUEST="$TMP/case1c/hook.sh"
if [ "$CODE" -eq 0 ] && [ ! -f "$app/hook.log" ] && [ -z "$OUT" ]; then
    ok "образ из текущих guest/init: пересборка не запускается"
else
    bad "образ свежий: код $CODE, вывод: $OUT"
fi

# 1d. Пересборка не удалась — сборка обязана упасть, а не взять старый образ.
app="$TMP/case1d/App"; make_app "$app"; put_app "$app" Resources/vmlinuz Resources/bios/bios.bin Frameworks/libzstd.1.dylib
mkdir -p "$app/Resources"; printf 'old image\n' >"$app/Resources/guest.img.zlib"
make_hook "$TMP/case1d/hook.sh" "$app" 1
run "$app" "$TMP/case1d/ref" STEAD_PREPARE_GUEST="$TMP/case1d/hook.sh"
if [ "$CODE" -ne 0 ] && grep -q 'образ гостя не пересобран из guest/' <<< "$OUT"; then
    ok "пересборка упала: код $CODE, сборка остановлена"
else
    bad "пересборка упала: код $CODE, вывод: $OUT"
fi

if [ "$fails" -ne 0 ]; then
    printf '\n%d проверок не прошло\n' "$fails" >&2
    exit 1
fi
printf '\nвсе проверки прошли\n'
