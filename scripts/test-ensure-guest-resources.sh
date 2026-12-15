#!/usr/bin/env bash
# Тест подхвата и кэша ресурсов гостя/движка (scripts/ensure-guest-resources.sh,
# scripts/prepare-guest.sh, scripts/fetch-engine.sh).
#
# Без xtool, без Docker, без сети и без телефона: только временные каталоги
# App и кэша (~/.cache/stead подменяется STEAD_CACHE) и хуки вместо настоящей
# сборки образа/скачивания sysroot. Проверяется:
#   - пустой App: ensure сам зовёт prepare-guest.sh и fetch-engine.sh;
#   - ненужный шаг не зовётся (есть движок / есть гость);
#   - упавшая подготовка останавливает сборку, а не оставляет дыру;
#   - устаревшая/отсутствующая отметка образа пересобирает образ из guest/;
#   - STEAD_NO_PREPARE=1 — только проверка со списком и подсказкой;
#   - попадание в кэш: prepare-guest и fetch-engine копируют из ~/.cache/stead
#     без сборки и без sysroot (чистое дерево + тёплый кэш).
#
#   ./scripts/test-ensure-guest-resources.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HELPER="$ROOT/scripts/ensure-guest-resources.sh"
PREPARE="$ROOT/scripts/prepare-guest.sh"
ENGINE="$ROOT/scripts/fetch-engine.sh"
for f in "$HELPER" "$PREPARE" "$ENGINE"; do
    [ -x "$f" ] || { printf 'нет %s\n' "$f" >&2; exit 1; }
done

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0
ok()  { printf 'ok   — %s\n' "$*"; }
bad() { printf 'FAIL — %s\n' "$*" >&2; fails=$((fails+1)); }

# Каталог App с манифестом ресурсов, как у настоящего приложения.
make_app() { # $1 — каталог
    mkdir -p "$1"
    cat > "$1/xtool.yml" <<'YML'
version: 1
bundleID: dev.stead.app
resources:
# комментарий между resources: и списком не должен ломать разбор манифеста
- Resources/build-info.json
- Resources/vmlinuz
- Resources/guest.img.zlib
- Resources/bios/bios.bin
- Frameworks/libzstd.1.dylib
YML
}

put_app() { # $1 — каталог App, $2… — какие файлы положить
    local app="$1"; shift
    local rel
    for rel in "$@"; do
        mkdir -p "$(dirname "$app/$rel")"
        printf 'app:%s\n' "$rel" > "$app/$rel"
    done
}

make_stamp() { # $1 — файл отметки (хеши текущих guest/init репозитория)
    {
        echo "собрано: 2026-12-14T00:00:00+03:00"
        echo "alpine: 3.25.0"
        echo "data: size=16G lazy_itable_init=0 lazy_journal_init=0"
        for script in "$ROOT"/guest/init/*; do
            [ -f "$script" ] || continue
            printf '%s %s\n' "$(sha256sum "$script" | cut -d' ' -f1)" "$(basename "$script")"
        done
    } >"$1"
}

make_prepare_hook() { # $1 — путь, $2 — app, $3 — лог, $4 — код, $5 — full|empty
    cat >"$1" <<EOF
#!/usr/bin/env bash
echo hook-called >> "$3"
if [ "$5" = "full" ]; then
    mkdir -p "$2/Resources"
    printf 'prepared\n' > "$2/Resources/vmlinuz"
    printf 'prepared\n' > "$2/Resources/guest.img.zlib"
    {
        echo "собрано: 2026-12-14T00:00:00+03:00"
        echo "alpine: 3.25.0"
        echo "data: size=16G lazy_itable_init=0 lazy_journal_init=0"
        for script in "$ROOT"/guest/init/*; do
            [ -f "\$script" ] || continue
            printf '%s %s\n' "\$(sha256sum "\$script" | cut -d' ' -f1)" "\$(basename "\$script")"
        done
    } > "$2/Resources/guest.img.stamp"
fi
exit $4
EOF
    chmod +x "$1"
}

make_engine_hook() { # $1 — путь, $2 — app, $3 — лог, $4 — код
    cat >"$1" <<EOF
#!/usr/bin/env bash
echo hook-called >> "$3"
mkdir -p "$2/Frameworks" "$2/Resources/bios"
printf 'prepared\n' > "$2/Frameworks/libzstd.1.dylib"
printf 'prepared\n' > "$2/Resources/bios/bios.bin"
exit $4
EOF
    chmod +x "$1"
}

# run <каталог App> [переменные через env …]: код в $CODE, вывод в $OUT.
OUT=""
run() {
    local app="$1"; shift
    set +e
    OUT="$(env "$@" "$HELPER" "$app" 2>&1)"
    CODE=$?
    set -e
}

# 1. Всё на месте и образ из текущих guest/init — тишина, код 0, хуки не зовутся.
app="$TMP/case1/App"; make_app "$app"
put_app "$app" Resources/vmlinuz Resources/guest.img.zlib Resources/bios/bios.bin Frameworks/libzstd.1.dylib
make_stamp "$app/Resources/guest.img.stamp"
make_prepare_hook "$TMP/case1/prep.sh" "$app" "$TMP/case1/prep.log" 9 empty
make_engine_hook "$TMP/case1/eng.sh" "$app" "$TMP/case1/eng.log" 9
run "$app" STEAD_CACHE="$TMP/case1/cache" STEAD_PREPARE_GUEST="$TMP/case1/prep.sh" STEAD_FETCH_ENGINE="$TMP/case1/eng.sh"
if [ "$CODE" -eq 0 ] && [ -z "$OUT" ] && [ ! -f "$TMP/case1/prep.log" ] && [ ! -f "$TMP/case1/eng.log" ]; then
    ok "всё на месте: код 0, вывода нет, хуки не званы"
else
    bad "всё на месте: код $CODE, вывод: $OUT"
fi

# 2. Пустой App — ensure сам зовёт prepare-guest и fetch-engine, файлы появляются.
app="$TMP/case2/App"; make_app "$app"
make_prepare_hook "$TMP/case2/prep.sh" "$app" "$TMP/case2/prep.log" 0 full
make_engine_hook "$TMP/case2/eng.sh" "$app" "$TMP/case2/eng.log" 0
run "$app" STEAD_CACHE="$TMP/case2/cache" STEAD_PREPARE_GUEST="$TMP/case2/prep.sh" STEAD_FETCH_ENGINE="$TMP/case2/eng.sh"
if [ "$CODE" -eq 0 ] && [ -f "$TMP/case2/prep.log" ] && [ -f "$TMP/case2/eng.log" ] &&
   [ -f "$app/Resources/vmlinuz" ] && [ -f "$app/Resources/guest.img.zlib" ] &&
   [ -f "$app/Frameworks/libzstd.1.dylib" ] && [ -f "$app/Resources/bios/bios.bin" ] &&
   grep -q 'нет гостевых ресурсов' <<< "$OUT" && grep -q 'нет движка' <<< "$OUT"; then
    ok "пустой App: подготовлены и гость, и движок"
else
    bad "пустой App: код $CODE, вывод: $OUT"
fi

# 3. Нет только гостя — prepare зовётся, движок не трогают.
app="$TMP/case3/App"; make_app "$app"
put_app "$app" Resources/bios/bios.bin Frameworks/libzstd.1.dylib
make_prepare_hook "$TMP/case3/prep.sh" "$app" "$TMP/case3/prep.log" 0 full
make_engine_hook "$TMP/case3/eng.sh" "$app" "$TMP/case3/eng.log" 9
run "$app" STEAD_CACHE="$TMP/case3/cache" STEAD_PREPARE_GUEST="$TMP/case3/prep.sh" STEAD_FETCH_ENGINE="$TMP/case3/eng.sh"
if [ "$CODE" -eq 0 ] && [ -f "$TMP/case3/prep.log" ] && [ ! -f "$TMP/case3/eng.log" ] && [ -f "$app/Resources/vmlinuz" ]; then
    ok "нет гостя: позван только prepare-guest"
else
    bad "нет гостя: код $CODE, вывод: $OUT"
fi

# 4. Нет только движка — prepare зовётся, но не из-за движка.
app="$TMP/case4/App"; make_app "$app"
put_app "$app" Resources/vmlinuz Resources/guest.img.zlib Resources/bios/bios.bin
make_stamp "$app/Resources/guest.img.stamp"
make_prepare_hook "$TMP/case4/prep.sh" "$app" "$TMP/case4/prep.log" 9 empty
make_engine_hook "$TMP/case4/eng.sh" "$app" "$TMP/case4/eng.log" 0
run "$app" STEAD_CACHE="$TMP/case4/cache" STEAD_PREPARE_GUEST="$TMP/case4/prep.sh" STEAD_FETCH_ENGINE="$TMP/case4/eng.sh"
if [ "$CODE" -eq 0 ] && [ -f "$TMP/case4/eng.log" ] && [ ! -f "$TMP/case4/prep.log" ] && [ -f "$app/Frameworks/libzstd.1.dylib" ]; then
    ok "нет движка: позван только fetch-engine"
else
    bad "нет движка: код $CODE, вывод: $OUT"
fi

# 5. Подготовка гостя упала — сборка остановлена, движок не начинают.
app="$TMP/case5/App"; make_app "$app"
make_prepare_hook "$TMP/case5/prep.sh" "$app" "$TMP/case5/prep.log" 1 empty
make_engine_hook "$TMP/case5/eng.sh" "$app" "$TMP/case5/eng.log" 0
run "$app" STEAD_CACHE="$TMP/case5/cache" STEAD_PREPARE_GUEST="$TMP/case5/prep.sh" STEAD_FETCH_ENGINE="$TMP/case5/eng.sh"
if [ "$CODE" -ne 0 ] && grep -q 'образ гостя не подготовлен' <<< "$OUT" && [ ! -f "$TMP/case5/eng.log" ]; then
    ok "prepare-guest упал: код $CODE, сборка остановлена"
else
    bad "prepare-guest упал: код $CODE, вывод: $OUT"
fi

# 6. Подготовка движка упала — тоже остановка.
app="$TMP/case6/App"; make_app "$app"
make_prepare_hook "$TMP/case6/prep.sh" "$app" "$TMP/case6/prep.log" 0 full
make_engine_hook "$TMP/case6/eng.sh" "$app" "$TMP/case6/eng.log" 1
run "$app" STEAD_CACHE="$TMP/case6/cache" STEAD_PREPARE_GUEST="$TMP/case6/prep.sh" STEAD_FETCH_ENGINE="$TMP/case6/eng.sh"
if [ "$CODE" -ne 0 ] && grep -q 'движок не подготовлен' <<< "$OUT"; then
    ok "fetch-engine упал: код $CODE, сборка остановлена"
else
    bad "fetch-engine упал: код $CODE, вывод: $OUT"
fi

# 7. STEAD_NO_PREPARE=1 — только проверка: список, подсказка и путь кэша.
app="$TMP/case7/App"; make_app "$app"
make_prepare_hook "$TMP/case7/prep.sh" "$app" "$TMP/case7/prep.log" 0 full
make_engine_hook "$TMP/case7/eng.sh" "$app" "$TMP/case7/eng.log" 0
run "$app" STEAD_CACHE="$TMP/case7/cache" STEAD_NO_PREPARE=1 STEAD_PREPARE_GUEST="$TMP/case7/prep.sh" STEAD_FETCH_ENGINE="$TMP/case7/eng.sh"
if [ "$CODE" -ne 0 ] && [ ! -f "$TMP/case7/prep.log" ] && [ ! -f "$TMP/case7/eng.log" ] &&
   grep -q 'STEAD_NO_PREPARE=1' <<< "$OUT" && grep -q 'prepare-guest.sh' <<< "$OUT" &&
   grep -q 'fetch-engine.sh' <<< "$OUT" && grep -q "$TMP/case7/cache" <<< "$OUT" && grep -q 'Resources/vmlinuz' <<< "$OUT"; then
    ok "STEAD_NO_PREPARE=1: ничего не готовит, список и подсказка на месте"
else
    bad "STEAD_NO_PREPARE=1: код $CODE, вывод: $OUT"
fi

# 8. Образ без отметки — пересобирается из guest/, а не берётся готовым
#    (запуск #126: фикс dev в git есть, а в образе его нет).
app="$TMP/case8/App"; make_app "$app"
put_app "$app" Resources/vmlinuz Resources/guest.img.zlib Resources/bios/bios.bin Frameworks/libzstd.1.dylib
make_prepare_hook "$TMP/case8/prep.sh" "$app" "$TMP/case8/prep.log" 0 full
make_engine_hook "$TMP/case8/eng.sh" "$app" "$TMP/case8/eng.log" 9
run "$app" STEAD_CACHE="$TMP/case8/cache" STEAD_PREPARE_GUEST="$TMP/case8/prep.sh" STEAD_FETCH_ENGINE="$TMP/case8/eng.sh"
if [ "$CODE" -eq 0 ] && [ -f "$TMP/case8/prep.log" ] && [ -f "$app/Resources/guest.img.stamp" ] &&
   grep -q 'пересобираю из guest/' <<< "$OUT" && grep -q 'нет отметки сборки' <<< "$OUT"; then
    ok "образ без отметки: пересобран из guest/"
else
    bad "образ без отметки: код $CODE, вывод: $OUT"
fi

# 9. Отметка есть, но init-скрипт изменился — тоже пересборка с именем скрипта.
app="$TMP/case9/App"; make_app "$app"
put_app "$app" Resources/vmlinuz Resources/guest.img.zlib Resources/bios/bios.bin Frameworks/libzstd.1.dylib
make_stamp "$app/Resources/guest.img.stamp"
sed -i '/^[0-9a-f]\{64\} /s/^[0-9a-f]*/0000000000000000000000000000000000000000000000000000000000000000/' "$app/Resources/guest.img.stamp"
make_prepare_hook "$TMP/case9/prep.sh" "$app" "$TMP/case9/prep.log" 0 full
make_engine_hook "$TMP/case9/eng.sh" "$app" "$TMP/case9/eng.log" 9
run "$app" STEAD_CACHE="$TMP/case9/cache" STEAD_PREPARE_GUEST="$TMP/case9/prep.sh" STEAD_FETCH_ENGINE="$TMP/case9/eng.sh"
if [ "$CODE" -eq 0 ] && [ -f "$TMP/case9/prep.log" ] && grep -q 'пересобираю из guest/' <<< "$OUT"; then
    ok "отметка не совпала: образ пересобран"
else
    bad "отметка не совпала: код $CODE, вывод: $OUT"
fi

# 10. Хук «успешно» ничего не создал — ensure не врёт, а падает со списком.
app="$TMP/case10/App"; make_app "$app"
make_prepare_hook "$TMP/case10/prep.sh" "$app" "$TMP/case10/prep.log" 0 empty
make_engine_hook "$TMP/case10/eng.sh" "$app" "$TMP/case10/eng.log" 0
run "$app" STEAD_CACHE="$TMP/case10/cache" STEAD_PREPARE_GUEST="$TMP/case10/prep.sh" STEAD_FETCH_ENGINE="$TMP/case10/eng.sh"
if [ "$CODE" -ne 0 ] && grep -q 'после подготовки их всё ещё нет' <<< "$OUT" && grep -q 'Resources/vmlinuz' <<< "$OUT"; then
    ok "подготовка ничего не дала: код $CODE, остаток перечислен"
else
    bad "подготовка ничего не дала: код $CODE, вывод: $OUT"
fi

# 11. prepare-guest при тёплом кэше копирует артефакты из ~/.cache/stead
#     без сборки (rootfs/guest/build.sh не трогаются).
cache="$TMP/case11/cache"; out="$TMP/case11/out"
mkdir -p "$cache/guest"
printf 'vmlinuz\n' >"$cache/guest/vmlinuz"
printf 'initramfs\n' >"$cache/guest/initramfs-virt"
printf 'guest-img\n' >"$cache/guest/guest.img.zlib"
printf 'data-img\n' >"$cache/guest/data.img.zlib"
printf '{}\n' >"$cache/guest/data.img.map.json"
make_stamp "$cache/guest/guest.img.stamp"
set +e
OUT="$(env STEAD_CACHE="$cache" GUEST_OUT_DIR="$out" STEAD_VERIFY_GUEST=true "$PREPARE" 2>&1)"
CODE=$?
set -e
if [ "$CODE" -eq 0 ] && grep -q 'беру из кэша' <<< "$OUT" &&
   [ -f "$out/vmlinuz" ] && [ -f "$out/initramfs-virt" ] && [ -f "$out/guest.img.zlib" ] &&
   [ -f "$out/data.img.zlib" ] && [ -f "$out/data.img.map.json" ] && [ -f "$out/guest.img.stamp" ]; then
    ok "prepare-guest: тёплый кэш — артефакты скопированы без сборки"
else
    bad "prepare-guest из кэша: код $CODE, вывод: $OUT"
fi

# 12. fetch-engine при тёплом кэше копирует движок из ~/.cache/stead и не
#     ходит ни в sysroot, ни в gh.
app="$TMP/case12/App"; mkdir -p "$app"
cat > "$app/xtool.yml" <<'YML'
version: 1
bundleID: dev.stead.app
resources:
- Frameworks/libzstd.1.dylib
- Resources/bios/efi-virtio.rom
YML
cache="$TMP/case12/cache"
mkdir -p "$cache/engine/frameworks" "$cache/engine/bios"
printf 'dylib\n' >"$cache/engine/frameworks/libzstd.1.dylib"
printf 'rom\n' >"$cache/engine/bios/efi-virtio.rom"
set +e
OUT="$(env STEAD_CACHE="$cache" WORK="$TMP/case12/нет-такого-work" "$ENGINE" "$app" 2>&1)"
CODE=$?
set -e
if [ "$CODE" -eq 0 ] && grep -q 'беру из кэша\|движок в кэше' <<< "$OUT" &&
   [ -f "$app/Frameworks/libzstd.1.dylib" ] && [ -f "$app/Resources/bios/efi-virtio.rom" ]; then
    ok "fetch-engine: тёплый кэш — движок скопирован без sysroot и сети"
else
    bad "fetch-engine из кэша: код $CODE, вывод: $OUT"
fi

# 13. Файл guest/init новее образа (хеш тот же) — образ пересобирается, а не
#     считается свежим по одной отметке.
app="$TMP/case13/App"; make_app "$app"
put_app "$app" Resources/vmlinuz Resources/guest.img.zlib Resources/bios/bios.bin Frameworks/libzstd.1.dylib
make_stamp "$app/Resources/guest.img.stamp"
touch -d '2020-01-01 00:00:00' "$app/Resources/guest.img.zlib"
make_prepare_hook "$TMP/case13/prep.sh" "$app" "$TMP/case13/prep.log" 0 full
make_engine_hook "$TMP/case13/eng.sh" "$app" "$TMP/case13/eng.log" 9
run "$app" STEAD_CACHE="$TMP/case13/cache" STEAD_PREPARE_GUEST="$TMP/case13/prep.sh" STEAD_FETCH_ENGINE="$TMP/case13/eng.sh"
if [ "$CODE" -eq 0 ] && [ -f "$TMP/case13/prep.log" ] &&
   grep -q 'пересобираю из guest/' <<< "$OUT" && grep -q 'новее образа' <<< "$OUT"; then
    ok "файл guest/init новее образа: образ пересобран"
else
    bad "файл новее образа: код $CODE, вывод: $OUT"
fi

# 14. Образ из кэша не прошёл распаковку (нет dev) — prepare падает и НЕ
#     кладёт плохой образ в App/Resources, значит .ipa не соберётся.
cache="$TMP/case14/cache"; out="$TMP/case14/out"; mkdir -p "$cache/guest" "$out"
printf 'vmlinuz\n' >"$cache/guest/vmlinuz"
printf 'initramfs\n' >"$cache/guest/initramfs-virt"
printf 'old-image-without-dev\n' >"$cache/guest/guest.img.zlib"
printf 'data-img\n' >"$cache/guest/data.img.zlib"
printf '{}\n' >"$cache/guest/data.img.map.json"
make_stamp "$cache/guest/guest.img.stamp"
cat >"$TMP/case14/verify.sh" <<'EOF'
#!/usr/bin/env bash
echo "FAIL — в образе нет /etc/init.d/dev" >&2
exit 1
EOF
chmod +x "$TMP/case14/verify.sh"
set +e
OUT="$(env STEAD_CACHE="$cache" GUEST_OUT_DIR="$out" STEAD_VERIFY_GUEST="$TMP/case14/verify.sh" "$PREPARE" 2>&1)"
CODE=$?
set -e
if [ "$CODE" -ne 0 ] && grep -q 'не прошёл проверку' <<< "$OUT" && [ ! -e "$out/guest.img.zlib" ]; then
    ok "старый образ из кэша (без dev) валит prepare и не попадает в App/Resources"
else
    bad "старый образ из кэша: код $CODE, вывод: $OUT, файлы: $(ls "$out" 2>/dev/null)"
fi

if [ "$fails" -ne 0 ]; then
    printf '\n%d проверок не прошло\n' "$fails" >&2
    exit 1
fi
printf '\nвсе проверки прошли\n'
