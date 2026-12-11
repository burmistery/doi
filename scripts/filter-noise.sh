#!/usr/bin/env bash
# Фильтр шума Swift-тулчейна, собранного под Ubuntu и запущенного на Fedora.
#
# Динамический линкер ругается на отсутствие version-info у системных
# libtinfo/libcurl. На работу это не влияет, но в выводе занимает больше строк,
# чем сами ошибки компиляции.
#
# Использование:  ./scripts/filter-noise.sh <команда...>
# Код возврата — код команды, а не grep.

"$@" 2>&1 | grep -vE \
    -e 'no version information available' \
    -e "^warning: '\\.xtool-tmp'" \
    -e '^\(anon\):setopt' \
    -e 'gitstatus failed to initialize' \
| cat

exit "${PIPESTATUS[0]}"
