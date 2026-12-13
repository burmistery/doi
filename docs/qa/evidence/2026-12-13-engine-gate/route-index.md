# Прогон по маршруту `stead-map.route`

Начат 18:41:57, всего 237.0 с, шагов 26, снимков 10, провалов 0.

Этот файл — единственное, что нужно читать при разборе: деревья доступности уже внутри, снимки — по ссылкам. Разбирай провалы, а не все шаги подряд.

Контактный лист (все кадры одной картинкой): `sheet.png`

| № | шаг | сек | итог | снимок |
|---|---|---|---|---|
| 1 | `launch` | 15.8 | · |  |
| 2 | `tap 0.125 0.945` | 6.0 | · |  |
| 3 | `expect "Контейнеры, Header"` | 6.4 | PASS |  |
| 4 | `snap контейнеры` | 3.4 | · | 01-контейнеры.png |
| 5 | `tap 0.375 0.945` | 6.4 | · | 02-образы.png |
| 6 | `expect "Образы, Header"` | 6.1 | PASS |  |
| 7 | `expect "Настройки образов, Button"` | 5.5 | PASS |  |
| 8 | `tap 0.625 0.945` | 10.8 | · | 03-тома.png |
| 9 | `expect "Тома, Header"` | 9.3 | PASS |  |
| 10 | `expect "Создать том, Button"` | 13.3 | PASS |  |
| 11 | `tap 0.875 0.945` | 15.2 | · | 04-настройки.png |
| 12 | `expect "Настройки, Header"` | 16.4 | PASS |  |
| 13 | `expect "АДРЕС ТЕЛЕФОНА, Header"` | 14.3 | PASS |  |
| 14 | `tap 0.125 0.945` | 7.3 | · | 05-контейнеры-снова.png |
| 15 | `expect "Контейнеры, Header"` | 5.6 | PASS |  |
| 16 | `expect "Добавить сервис, Button"` | 5.6 | PASS |  |
| 17 | `api? /containers/json` | 7.1 | · | 06-контейнеры-api.png |
| 18 | `api? /images/json` | 40.0 | · | 07-образы-api.png |
| 19 | `log --grep "POST\|GET"` | 7.8 | · | 08-журнал.png |
| 20 | `press home` | 3.5 | · |  |
| 21 | `sleep 2` | 2.0 | · |  |
| 22 | `snap в-фоне` | 6.9 | · | 09-в-фоне.png |
| 23 | `launch` | 10.3 | · |  |
| 24 | `sleep 2` | 2.0 | · |  |
| 25 | `snap возврат` | 3.5 | · | 10-возврат.png |
| 26 | `expect "Контейнеры, Header"` | 6.5 | PASS |  |

**Провалов нет.** Все проверки `expect` прошли: снимки нужны только если проверяем визуальное, а не наличие и подпись.

## 4. `snap контейнеры`

Снимок: `01-контейнеры.png`

**дерево доступности**

```
Контейнеры, Header
Имя или образ, Search Field
среда загружается · 14 с
1, Updates Frequently
Можно пользоваться другими разделами: «Образы», «Тома», «Настройки».
nginx-7e217e
qa-busybox-2-copy
nginx:alpine
busybox:1.36.1
Запустить, Button, Среда загружается
остановлен
Запустить, Button, Среда загружается
остановлен
qa-busybox-2-m-qa02
busybox:1.36.1
Запустить, Button, Среда загружается
остановлен
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Добавить сервис, Button
Настройки контейнеров, Button
```

## 5. `tap 0.375 0.945`

Снимок: `02-образы.png`

**дерево доступности после «образы»**

```
Скачать образ, Button
Настройки образов, Button
Образы, Header
Имя образа, Search Field
busybox:1.36.1
nginx:alpine
6,1 MB
102,6 MB
73aaf090f3d8
15306c4d7466
python:3.12-alpine
79,6 MB
bc21b0346f53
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
IP, 10.161.109.147
Обновить, Button
СРЕДА, Header
Движок
Среда: загрузка · 76 с (попытка 15)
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
среда загружается · 112 с
1, Updates Frequently
Можно пользоваться другими разделами: «Образы», «Тома», «Настройки».
nginx-7e217e
qa-busybox-2-copy
nginx:alpine
busybox:1.36.1
Запустить, Button, Среда загружается
остановлен
Запустить, Button, Среда загружается
остановлен
qa-busybox-2-m-qa02
busybox:1.36.1
Запустить, Button, Среда загружается
остановлен
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
```

## 17. `api? /containers/json`

Снимок: `06-контейнеры-api.png`

**дерево доступности после «контейнеры-api»**

```
nginx-7e217e
qa-busybox-2-copy
nginx:alpine
busybox:1.36.1
Запустить, Button
остановлен
Запустить, Button
остановлен
qa-busybox-2-m-qa02
busybox:1.36.1
Запустить, Button
остановлен
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Добавить сервис, Button
Настройки контейнеров, Button
Контейнеры, Header
Имя или образ, Search Field
```

**docker API**

```
[]
```

## 18. `api? /images/json`

Снимок: `07-образы-api.png`

**дерево доступности после «образы-api»**

```
nginx:alpine
busybox:1.36.1
Запустить, Button
остановлен
Запустить, Button
остановлен
qa-busybox-2-m-qa02
busybox:1.36.1
Запустить, Button
остановлен
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Добавить сервис, Button
Настройки контейнеров, Button
Контейнеры, Header
Имя или образ, Search Field
nginx-7e217e
qa-busybox-2-copy
```

**заметка**

```
гость не ответил: гость не ответил за 1 попытки: TimeoutError: timed out
```

## 19. `log --grep "POST\|GET"`

Снимок: `08-журнал.png`

**дерево доступности после «журнал»**

```
busybox:1.36.1
Запустить, Button
остановлен
Запустить, Button
остановлен
qa-busybox-2-m-qa02
busybox:1.36.1
Запустить, Button
остановлен
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Добавить сервис, Button
Настройки контейнеров, Button
Контейнеры, Header
Имя или образ, Search Field
nginx-7e217e
qa-busybox-2-copy
nginx:alpine
```

## 22. `snap в-фоне`

Снимок: `09-в-фоне.png`

**дерево доступности**

```
Запустить, Button, Среда на паузе
среда на паузе
Запустить, Button, Среда на паузе
среда на паузе
qa-busybox-2-m-qa02
busybox:1.36.1
Запустить, Button, Среда на паузе
среда на паузе
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Связь folder, 13 apps, Updates Frequently
Shortcuts, Updates Frequently
Эффективность folder, 11 apps, 1 new item, Updates Frequently
Связь folder, 3 apps, Updates Frequently
AI folder, 9 apps, Updates Frequently
スベル folder, 6 apps, 14 new items, Updates Frequently
Passwords, Updates Frequently
KeeForge, Updates Frequently
All Inboxes, 10, Button
burmistery, 16:02, [burmistery/stead] PR run failed: Architect review - Ошибка запуска: карточка «Не удалось запустить», «Пересоздать» и «Сбросить состояние» (22caea9), Button
burmistery, 16:01, [burmistery/stead] PR run failed: Architect review - Ошибка запуска: карточка «Не удалось запустить», «Пересоздать» и «Сбросить состояние» (7def305), Button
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
среда загружается · 0 с
1, Updates Frequently
Можно пользоваться другими разделами: «Образы», «Тома», «Настройки».
nginx-7e217e
qa-busybox-2-copy
nginx:alpine
busybox:1.36.1
Запустить, Button, Среда загружается
остановлен
Запустить, Button, Среда загружается
остановлен
qa-busybox-2-m-qa02
busybox:1.36.1
Запустить, Button, Среда загружается
остановлен
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
```
