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

if [ "$fails" -ne 0 ]; then
    printf '\n%d проверок не прошло\n' "$fails" >&2
    exit 1
fi
printf '\nвсе проверки прошли\n'
