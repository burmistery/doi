# Прогон по маршруту `stead-map.route`

Начат 03:36:30, всего 67.3 с, шагов 26, снимков 10, провалов 0.

Этот файл — единственное, что нужно читать при разборе: деревья доступности уже внутри, снимки — по ссылкам. Разбирай провалы, а не все шаги подряд.

| № | шаг | сек | итог | снимок |
|---|---|---|---|---|
| 1 | `launch` | 4.2 | · |  |
| 2 | `tap 0.125 0.945` | 1.3 | · |  |
| 3 | `expect "Контейнеры, Header"` | 2.8 | PASS |  |
| 4 | `snap контейнеры` | 1.6 | · | 01-контейнеры.png |
| 5 | `tap 0.375 0.945` | 2.6 | · | 02-образы.png |
| 6 | `expect "Образы, Header"` | 2.3 | PASS |  |
| 7 | `expect "Настройки образов, Button"` | 2.5 | PASS |  |
| 8 | `tap 0.625 0.945` | 2.6 | · | 03-тома.png |
| 9 | `expect "Тома, Header"` | 2.2 | PASS |  |
| 10 | `expect "Создать том, Button"` | 2.2 | PASS |  |
| 11 | `tap 0.875 0.945` | 2.6 | · | 04-настройки.png |
| 12 | `expect "Настройки, Header"` | 2.5 | PASS |  |
| 13 | `expect "АДРЕС ТЕЛЕФОНА, Header"` | 2.5 | PASS |  |
| 14 | `tap 0.125 0.945` | 2.6 | · | 05-контейнеры-снова.png |
| 15 | `expect "Контейнеры, Header"` | 2.5 | PASS |  |
| 16 | `expect "Добавить сервис, Button"` | 2.6 | PASS |  |
| 17 | `api? /containers/json` | 2.9 | · | 06-контейнеры-api.png |
| 18 | `api? /images/json` | 2.8 | · | 07-образы-api.png |
| 19 | `log --grep "POST\|GET"` | 2.5 | · | 08-журнал.png |
| 20 | `press home` | 4.1 | · |  |
| 21 | `sleep 2` | 2.0 | · |  |
| 22 | `snap в-фоне` | 2.6 | · | 09-в-фоне.png |
| 23 | `launch` | 4.2 | · |  |
| 24 | `sleep 2` | 2.0 | · |  |
| 25 | `snap возврат` | 1.7 | · | 10-возврат.png |
| 26 | `expect "Контейнеры, Header"` | 2.6 | PASS |  |

**Провалов нет.** Все проверки `expect` прошли: снимки нужны только если проверяем визуальное, а не наличие и подпись.

## 4. `snap контейнеры`

Снимок: `01-контейнеры.png`

**дерево доступности**

```
Настройки контейнеров, Button
Контейнеры, Header
Имя или образ, Search Field
nginx-6a04ae
nginx-8e11dc
nginx:alpine
nginx:alpine
Удалить контейнер, Button
остановлен
Запустить, Button, Not Enabled
среда загружается
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда загружается
Запустить, Button, Not Enabled
среда загружается
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда загружается
Запустить, Button, Not Enabled
среда загружается
probe-scrub-3
nginx:alpine
Запустить, Button, Not Enabled
среда загружается
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Добавить сервис, Button
```

## 5. `tap 0.375 0.945`

Снимок: `02-образы.png`

**дерево доступности после «образы»**

```
Скачать образ, Button
Настройки образов, Button
Образы, Header
Имя образа, Search Field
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
Имя тома, Search Field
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
АДРЕС ТЕЛЕФОНА, Header
IP, 100.94.115.183
Обновить, Button
СРЕДА, Header
Движок
Среда: загрузка · 14 с (попытка 3)
Ресурсы, Button
Перезапустить движок, Button
ФОН, Header
Сервисы работают, пока Stead открыт. При сворачивании система приостанавливает приложение вместе со средой, поэтому открывай сервисы в самом Stead, а не в Safari.
Уведомлять о приостановке, 0, Button, Toggle
ДИАГНОСТИКА, Header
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
Добавить сервис, Button
Настройки контейнеров, Button
Контейнеры, Header
Имя или образ, Search Field
nginx-6a04ae
nginx-8e11dc
nginx:alpine
nginx:alpine
Удалить контейнер, Button
остановлен
Запустить, Button, Not Enabled
среда загружается · 21 с
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда загружается · 21 с
Запустить, Button, Not Enabled
среда загружается · 21 с
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда загружается · 21 с
Запустить, Button, Not Enabled
среда загружается · 21 с
probe-scrub-3
nginx:alpine
Запустить, Button, Not Enabled
среда загружается · 21 с
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
```

## 17. `api? /containers/json`

Снимок: `06-контейнеры-api.png`

**дерево доступности после «контейнеры-api»**

```
nginx-6a04ae
nginx-8e11dc
nginx:alpine
nginx:alpine
Удалить контейнер, Button
остановлен
Запустить, Button, Not Enabled
среда загружается · 28 с
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда загружается · 28 с
Запустить, Button, Not Enabled
среда загружается · 28 с
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда загружается · 28 с
Запустить, Button, Not Enabled
среда загружается · 28 с
probe-scrub-3
nginx:alpine
Запустить, Button, Not Enabled
среда загружается · 28 с
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Добавить сервис, Button
Настройки контейнеров, Button
Контейнеры, Header
Имя или образ, Search Field
```

**заметка**

```
гость не поднят (по экрану: «среда загружается · 28 с») — проба пропущена
```

## 18. `api? /images/json`

Снимок: `07-образы-api.png`

**дерево доступности после «образы-api»**

```
nginx:alpine
nginx:alpine
Удалить контейнер, Button
остановлен
Запустить, Button, Not Enabled
среда загружается · 28 с
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда загружается · 28 с
Запустить, Button, Not Enabled
среда загружается · 28 с
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда загружается · 28 с
Запустить, Button, Not Enabled
среда загружается · 28 с
probe-scrub-3
nginx:alpine
Запустить, Button, Not Enabled
среда загружается · 28 с
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Добавить сервис, Button
Настройки контейнеров, Button
Контейнеры, Header
Имя или образ, Search Field
nginx-6a04ae
nginx-8e11dc
```

**заметка**

```
гость не поднят (по экрану: «среда загружается · 28 с») — проба пропущена
```

## 19. `log --grep "POST\|GET"`

Снимок: `08-журнал.png`

**дерево доступности после «журнал»**

```
nginx:alpine
Удалить контейнер, Button
остановлен
Запустить, Button, Not Enabled
среда загружается · 35 с
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда загружается · 35 с
Запустить, Button, Not Enabled
среда загружается · 35 с
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда загружается · 35 с
Запустить, Button, Not Enabled
среда загружается · 35 с
probe-scrub-3
nginx:alpine
Запустить, Button, Not Enabled
среда загружается · 35 с
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Добавить сервис, Button
Настройки контейнеров, Button
Контейнеры, Header
Имя или образ, Search Field
nginx-6a04ae
nginx-8e11dc
nginx:alpine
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
Имя или образ, Search Field
nginx-6a04ae
nginx-8e11dc
nginx:alpine
nginx:alpine
Удалить контейнер, Button
остановлен
Запустить, Button, Not Enabled
среда загружается
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда загружается
Запустить, Button, Not Enabled
среда загружается
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button, Not Enabled
среда загружается
Запустить, Button, Not Enabled
среда загружается
probe-scrub-3
nginx:alpine
Запустить, Button, Not Enabled
среда загружается
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
```
