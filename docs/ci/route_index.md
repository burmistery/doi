# Прогон по маршруту `stead-map.route`

Начат 04:30:00, всего 70.4 с, шагов 26, снимков 10, провалов 0.

Этот файл — единственное, что нужно читать при разборе: деревья доступности уже внутри, снимки — по ссылкам. Разбирай провалы, а не все шаги подряд.

| № | шаг | сек | итог | снимок |
|---|---|---|---|---|
| 1 | `launch` | 4.2 | · |  |
| 2 | `tap 0.125 0.945` | 1.3 | · |  |
| 3 | `expect "Контейнеры, Header"` | 3.1 | PASS |  |
| 4 | `snap контейнеры` | 1.6 | · | 01-контейнеры.png |
| 5 | `tap 0.375 0.945` | 2.7 | · | 02-образы.png |
| 6 | `expect "Образы, Header"` | 2.5 | PASS |  |
| 7 | `expect "Настройки образов, Button"` | 2.5 | PASS |  |
| 8 | `tap 0.625 0.945` | 2.7 | · | 03-тома.png |
| 9 | `expect "Тома, Header"` | 2.5 | PASS |  |
| 10 | `expect "Создать том, Button"` | 2.4 | PASS |  |
| 11 | `tap 0.875 0.945` | 2.8 | · | 04-настройки.png |
| 12 | `expect "Настройки, Header"` | 2.8 | PASS |  |
| 13 | `expect "АДРЕС ТЕЛЕФОНА, Header"` | 2.8 | PASS |  |
| 14 | `tap 0.125 0.945` | 3.0 | · | 05-контейнеры-снова.png |
| 15 | `expect "Контейнеры, Header"` | 3.1 | PASS |  |
| 16 | `expect "Добавить сервис, Button"` | 3.0 | PASS |  |
| 17 | `api? /containers/json` | 4.0 | · | 06-контейнеры-api.png |
| 18 | `api? /images/json` | 3.7 | · | 07-образы-api.png |
| 19 | `log --grep "POST\|GET"` | 3.0 | · | 08-журнал.png |
| 20 | `press home` | 1.2 | · |  |
| 21 | `sleep 2` | 2.0 | · |  |
| 22 | `snap в-фоне` | 2.4 | · | 09-в-фоне.png |
| 23 | `launch` | 4.3 | · |  |
| 24 | `sleep 2` | 2.0 | · |  |
| 25 | `snap возврат` | 1.8 | · | 10-возврат.png |
| 26 | `expect "Контейнеры, Header"` | 2.9 | PASS |  |

**Провалов нет.** Все проверки `expect` прошли: снимки нужны только если проверяем визуальное, а не наличие и подпись.

## 4. `snap контейнеры`

Снимок: `01-контейнеры.png`

**дерево доступности**

```
Настройки контейнеров, Button
Warning, Image
Среда не запустилась
не удалось загрузить движок: dlopen(/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib, 0x000A): tried: '/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib' (no such file), '/private/preboot/Cryptexes/OS/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib' (no such file), '/private
Перезапустить движок, Button
nginx-6a04ae
nginx-8e11dc
nginx:alpine
nginx:alpine
Удалить контейнер, Button
остановлен
Запустить, Button, Not Enabled
среда не поднялась
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Запустить, Button, Not Enabled
среда не поднялась
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Запустить, Button, Not Enabled
среда не поднялась
probe-scrub-3
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Контейнеры, Header
Добавить сервис, Button
```

## 5. `tap 0.375 0.945`

Снимок: `02-образы.png`

**дерево доступности после «образы»**

```
Скачать образ, Button
Настройки образов, Button
Образы, Header
corentinth/it-tools:latest
excalidraw/excalidraw:latest
88,6 MB
145,2 MB
8b8128748339
f7ee194addd6
neosmemo/memos:stable
nginx:alpine
102,6 MB
125,5 MB
15306c4d7466
544d36b5f2a0
Контейнеры, Button, Tab
Образы, Button, Selected, Tab
Тома, Button, Tab
Настройки, Button, Tab
```

## 8. `tap 0.625 0.945`

Снимок: `03-тома.png`

**дерево доступности после «тома»**

```
Создать том, Button
Настройки томов, Button
Тома, Header
External Hard Drive, Image
Томов нет. Нажми «+» и создай том — данные в нём останутся, даже если контейнер пересоздать.
Контейнеры, Button, Tab
Образы, Button, Tab
Тома, Button, Selected, Tab
Настройки, Button, Tab
```

## 11. `tap 0.875 0.945`

Снимок: `04-настройки.png`

**дерево доступности после «настройки»**

```
Настройки, Header
Адрес телефона, Header
IP, 100.94.115.183
Обновить, Button
Среда, Header
Движок
Среда: ошибка
Ресурсы, Button
Перезапустить движок, Button
Фон, Header
Сервисы работают, пока Stead открыт. При сворачивании система приостанавливает приложение вместе со средой, поэтому открывай сервисы в самом Stead, а не в Safari.
Уведомлять о приостановке, 0, Button, Toggle
Диагностика, Header
Состояние и логи, Button
Контейнеры, Button, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Selected, Tab
```

## 14. `tap 0.125 0.945`

Снимок: `05-контейнеры-снова.png`

**дерево доступности после «контейнеры-снова»**

```
Контейнеры, Header
Добавить сервис, Button
Настройки контейнеров, Button
Warning, Image
Среда не запустилась
не удалось загрузить движок: dlopen(/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib, 0x000A): tried: '/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib' (no such file), '/private/preboot/Cryptexes/OS/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib' (no such file), '/private
Перезапустить движок, Button
nginx-6a04ae
nginx-8e11dc
nginx:alpine
nginx:alpine
Удалить контейнер, Button
остановлен
Запустить, Button, Not Enabled
среда не поднялась
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Запустить, Button, Not Enabled
среда не поднялась
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Запустить, Button, Not Enabled
среда не поднялась
probe-scrub-3
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
```

## 17. `api? /containers/json`

Снимок: `06-контейнеры-api.png`

**дерево доступности после «контейнеры-api»**

```
Среда не запустилась
не удалось загрузить движок: dlopen(/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib, 0x000A): tried: '/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib' (no such file), '/private/preboot/Cryptexes/OS/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib' (no such file), '/private
Перезапустить движок, Button
nginx-6a04ae
nginx-8e11dc
nginx:alpine
nginx:alpine
Удалить контейнер, Button
остановлен
Запустить, Button, Not Enabled
среда не поднялась
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Запустить, Button, Not Enabled
среда не поднялась
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Запустить, Button, Not Enabled
среда не поднялась
probe-scrub-3
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Контейнеры, Header
Добавить сервис, Button
Настройки контейнеров, Button
Warning, Image
```

**заметка**

```
гость не ответил: гость не ответил за 1 попытки: RemoteDisconnected: Remote end closed connection without response
```

## 18. `api? /images/json`

Снимок: `07-образы-api.png`

**дерево доступности после «образы-api»**

```
Перезапустить движок, Button
nginx-6a04ae
nginx-8e11dc
nginx:alpine
nginx:alpine
Удалить контейнер, Button
остановлен
Запустить, Button, Not Enabled
среда не поднялась
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Запустить, Button, Not Enabled
среда не поднялась
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Запустить, Button, Not Enabled
среда не поднялась
probe-scrub-3
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Контейнеры, Header
Добавить сервис, Button
Настройки контейнеров, Button
Warning, Image
Среда не запустилась
не удалось загрузить движок: dlopen(/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib, 0x000A): tried: '/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib' (no such file), '/private/preboot/Cryptexes/OS/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib' (no such file), '/private
```

**заметка**

```
гость не ответил: гость не ответил за 1 попытки: RemoteDisconnected: Remote end closed connection without response
```

## 19. `log --grep "POST\|GET"`

Снимок: `08-журнал.png`

**дерево доступности после «журнал»**

```
nginx-6a04ae
nginx-8e11dc
nginx:alpine
nginx:alpine
Удалить контейнер, Button
остановлен
Запустить, Button, Not Enabled
среда не поднялась
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Запустить, Button, Not Enabled
среда не поднялась
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Запустить, Button, Not Enabled
среда не поднялась
probe-scrub-3
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Контейнеры, Header
Добавить сервис, Button
Настройки контейнеров, Button
Warning, Image
Среда не запустилась
не удалось загрузить движок: dlopen(/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib, 0x000A): tried: '/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib' (no such file), '/private/preboot/Cryptexes/OS/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib' (no such file), '/private
Перезапустить движок, Button
```

## 22. `snap в-фоне`

Снимок: `09-в-фоне.png`

**дерево доступности**

```
Связь folder, 13 apps, Updates Frequently
Shortcuts, Updates Frequently
Эффективность folder, 11 apps, 1 new item, Updates Frequently
Связь folder, 3 apps, Updates Frequently
AI folder, 9 apps, Updates Frequently
スベル folder, 6 apps, 14 new items, Updates Frequently
Passwords, Updates Frequently
KeeForge, Updates Frequently
All Inboxes, Button
CDEK, Yesterday, Заказ 10362282796 (7f-831465488190755) поступил в пункт выдачи, Button
CDEK, 10.12.2026, Заказ 10362282796 (7f-831465488190755) передан в СДЭК, Button
VPN folder, 8 apps, Updates Frequently
Stead, Updates Frequently
Search, Page 2 of 4, Adjustable, Activate to open Spotlight.
Phone, Updates Frequently
Yandex Music, Updates Frequently
Safari, Updates Frequently
Telegram, Updates Frequently
```

## 25. `snap возврат`

Снимок: `10-возврат.png`

**дерево доступности**

```
Добавить сервис, Button
Настройки контейнеров, Button
Контейнеры, Header
Warning, Image
Среда не запустилась
не удалось загрузить движок: dlopen(/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib, 0x000A): tried: '/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib' (no such file), '/private/preboot/Cryptexes/OS/private/var/containers/Bundle/Application/A7BD0FED-F5A3-460D-B3D7-A6BB277259EB/Stead.app/libqemu-aarch64-softmmu.dylib' (no such file), '/private
Перезапустить движок, Button
nginx-6a04ae
nginx-8e11dc
nginx:alpine
nginx:alpine
Удалить контейнер, Button
остановлен
Запустить, Button, Not Enabled
среда не поднялась
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Запустить, Button, Not Enabled
среда не поднялась
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Запустить, Button, Not Enabled
среда не поднялась
probe-scrub-3
nginx:alpine
Запустить, Button, Not Enabled
среда не поднялась
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Контейнеры, Header
```
