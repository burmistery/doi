# Прогон по маршруту `round3.route`

Начат 03:04:06, всего 228.2 с, шагов 43, снимков 22, провалов 1.

Этот файл — единственное, что нужно читать при разборе: деревья доступности уже внутри, снимки — по ссылкам. Разбирай провалы, а не все шаги подряд.

Контактный лист (все кадры одной картинкой): `sheet.png`

| № | шаг | сек | итог | снимок |
|---|---|---|---|---|
| 1 | `launch` | 4.1 | · |  |
| 2 | `tap 0.125 0.945` | 1.2 | · |  |
| 3 | `expect "Контейнеры, Header"` | 2.5 | PASS |  |
| 4 | `gone "среда загружается" 180` | 106.5 | PASS |  |
| 5 | `tap 0.875 0.945` | 2.6 | · | 01-настройки.png |
| 6 | `expect "Настройки, Header"` | 2.4 | PASS |  |
| 7 | `tap 0.5 0.79` | 2.5 | · | 02-диагностика.png |
| 8 | `expect "Диагностика, Header"` | 2.2 | PASS |  |
| 9 | `tap 0.5 0.184` | 2.7 | · | 03-состояние.png |
| 10 | `expect "Распаковка среды"` | 2.7 | PASS |  |
| 11 | `expect "Движок"` | 2.6 | PASS |  |
| 12 | `expect "Docker, отвечает"` | 2.7 | PASS |  |
| 13 | `snap состояние` | 1.5 | · | 04-состояние.png |
| 14 | `tap 0.09 0.09` | 2.6 | · | 05-назад-в-диагностику.png |
| 15 | `expect "Логи, Button"` | 2.4 | PASS |  |
| 16 | `tap 0.5 0.231` | 5.0 | · | 06-логи.png |
| 17 | `expect "Логи, Header"` | 5.6 | PASS |  |
| 18 | `tap 0.93 0.092` | 5.5 | · | 07-меню-логов.png |
| 19 | `snap меню-логов` | 1.6 | · | 08-меню-логов.png |
| 20 | `tap 0.85 0.14` | 3.0 | · | 09-пункт-очистки.png |
| 21 | `expect "Очистить логи?"` | 2.3 | PASS |  |
| 22 | `expect "Восстановить его нельзя"` | 2.4 | PASS |  |
| 23 | `snap диалог-очистки` | 1.9 | · | 10-диалог-очистки.png |
| 24 | `tap 0.5 0.933` | 5.7 | · | 11-отмена-очистки.png |
| 25 | `expect "Логи, Header"` | 5.8 | PASS |  |
| 26 | `tap 0.125 0.945` | 2.6 | · | 12-контейнеры.png |
| 27 | `expect "Контейнеры, Header"` | 2.6 | PASS |  |
| 28 | `tap 0.565 0.332` | 2.6 | · | 13-запустить-nginx-8e11dc.png |
| 29 | `sleep 2` | 2.0 | · |  |
| 30 | `tap 0.565 0.332` | 2.9 | · | 14-второй-тап-по-запуску.png |
| 31 | `expect "Отменить запуск?"` | 2.3 | PASS |  |
| 32 | `snap диалог-отмены-запуска` | 1.7 | · | 15-диалог-отмены-запуска.png |
| 33 | `tap 0.5 0.867` | 2.6 | · | 16-отменить-запуск.png |
| 34 | `expect "Запуск отменён"` | 5.6 | FAIL — нет в дереве доступности |  |
| 35 | `snap тост-отмены` | 1.9 | · | 17-тост-отмены.png |
| 36 | `tap 0.375 0.945` | 2.6 | · | 18-образы.png |
| 37 | `expect "Образы, Header"` | 2.4 | PASS |  |
| 38 | `hold 0.74 0.43 2.0` | 5.2 | · | 19-меню-занятого-образа.png |
| 39 | `expect "Удалить, Button"` | 2.2 | PASS |  |
| 40 | `tap 0.67 0.632` | 2.8 | · | 20-удалить-образ.png |
| 41 | `expect "Образ используют"` | 2.2 | PASS |  |
| 42 | `snap диалог-занятого-образа` | 1.5 | · | 21-диалог-занятого-образа.png |
| 43 | `tap 0.5 0.933` | 2.8 | · | 22-отмена-удаления.png |

**Провалов: 1.** Ниже — деревья доступности только тех шагов, где проверка упала или её не было.

## 5. `tap 0.875 0.945`

Снимок: `01-настройки.png`

**дерево доступности после «настройки»**

```
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Selected, Tab
Настройки, Header
АДРЕС ТЕЛЕФОНА, Header
IP, 100.94.115.183
Обновить, Button
СРЕДА, Header
Движок
Среда: готова
Ресурсы, Button
Перезапустить движок, Button
ФОН, Header
Сервисы работают, пока Stead открыт. При сворачивании система приостанавливает приложение вместе со средой, поэтому открывай сервисы в самом Stead, а не в Safari.
Уведомлять о приостановке, 0, Button, Toggle
ДИАГНОСТИКА, Header
Состояние и логи, Button
Контейнеры, Button, Tab
```

## 7. `tap 0.5 0.79`

Снимок: `02-диагностика.png`

**дерево доступности после «диагностика»**

```
Настройки, Button, Selected, Tab
Настройки, Button
Диагностика, Header
Состояние, Button
Логи, Button
Контейнеры, Button, Tab
Образы, Button, Tab
Тома, Button, Tab
```

## 9. `tap 0.5 0.184`

Снимок: `03-состояние.png`

**дерево доступности после «состояние»**

```
Диагностика, Header
СРЕДА, Header
Движок, Среда: готова, готова
Docker, отвечает, API 29.10.2
Распаковка среды, не подготовлена
Собрать заново, Button
Удалить распакованное, Button
Удаление заставляет приложение распаковать образ среды с нуля — это и есть повторная попытка.
ЧТО ВИДИТ ПРИЛОЖЕНИЕ, Header
— бандл —
vmlinuz: 11 МБ
guest.img.zlib: 171 МБ
data.img.zlib: 0 МБ
data.img.map.json: 0 МБ
— декодер —
первые 4194304 байт из потока
— qemu.log —
2026-12-13 03:04:08.988 Stead[3552:1090981] Stead: движок: гость загружен, жду docker
2026-12-13 03:04:44.659 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
2026-12-13 03:05:06.172 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
2026-12-13 03:05:16.151 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
 * containerd ... [ ok ]
2026-12-13 03:05:29.894 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
 * containerd ... [ ok ]
 * containerd готов (10 с)
 * dockerd (запуск, попытка 1 из 30) ... [ ok ]
2026-12-13 03:06:00.126 Stead[3552:1090981] Stead: docker: 29.10.2
Контейнеры, Button, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Selected, Tab
Диагностика, Button
Диагностика, Header
СРЕДА, Header
```

## 13. `snap состояние`

Снимок: `04-состояние.png`

**дерево доступности**

```
ЧТО ВИДИТ ПРИЛОЖЕНИЕ, Header
— бандл —
vmlinuz: 11 МБ
guest.img.zlib: 171 МБ
data.img.zlib: 0 МБ
data.img.map.json: 0 МБ
— декодер —
первые 4194304 байт из потока
— qemu.log —
2026-12-13 03:04:08.988 Stead[3552:1090981] Stead: движок: гость загружен, жду docker
2026-12-13 03:04:44.659 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
2026-12-13 03:05:06.172 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
2026-12-13 03:05:16.151 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
 * containerd ... [ ok ]
2026-12-13 03:05:29.894 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
 * containerd ... [ ok ]
 * containerd готов (10 с)
 * dockerd (запуск, попытка 1 из 30) ... [ ok ]
2026-12-13 03:06:00.126 Stead[3552:1090981] Stead: docker: 29.10.2
Контейнеры, Button, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Selected, Tab
Диагностика, Button
Диагностика, Header
СРЕДА, Header
Движок, Среда: готова, готова
Docker, отвечает, API 29.10.2
Распаковка среды, не подготовлена
Собрать заново, Button
Удалить распакованное, Button
Удаление заставляет приложение распаковать образ среды с нуля — это и есть повторная попытка.
ЧТО ВИДИТ ПРИЛОЖЕНИЕ, Header
```

## 14. `tap 0.09 0.09`

Снимок: `05-назад-в-диагностику.png`

**дерево доступности после «назад-в-диагностику»**

```
Настройки, Button
Диагностика, Header
Состояние, Button
Логи, Button
Контейнеры, Button, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Selected, Tab
```

## 16. `tap 0.5 0.231`

Снимок: `06-логи.png`

**дерево доступности после «логи»**

```
Движок, Button, Selected
Docker, Button
Шаги запуска, Header
каталог: 0 сервис(ов)
среда: уже распакована
среда: не подготовлена
движок: запуск…
движок: гость загружен, жду docker
гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]

гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]

гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
 * containerd ... [ ok ]

гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
 * containerd ... [ ok ]
 * containerd готов (10 с)
 * dockerd (запуск, попытка 1 из 30) ... [ ok ]

docker: 29.10.2
QEMU (stderr), Header
2026-12-13 03:04:08.988 Stead[3552:1090981] Stead: движок: гость загружен, жду docker
2026-12-13 03:04:44.659 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]
 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
2026-12-13 03:05:06.172 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]
 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
2026-12-13 03:05:16.151 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]
 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
 * containerd ... [ ok ]
2026-12-13 03:05:29.894 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]
 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
 * containerd ... [ ok ]
 * containerd готов (10 с)
 * dockerd (запуск, попытка 1 из 30) ... [ ok ]
2026-12-13 03:06:00.126 Stead[3552:1090981] Stead: docker: 29.10.2
Консоль гостя, Header
пусто
Контейнеры, Button, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Selected, Tab
Диагностика, Button
Обновить, Button
Ещё, Button
Логи, Header
```

## 18. `tap 0.93 0.092`

Снимок: `07-меню-логов.png`

**дерево доступности после «меню-логов»**

```
Шаги запуска, Header
каталог: 0 сервис(ов)
среда: уже распакована
среда: не подготовлена
движок: запуск…
движок: гость загружен, жду docker
гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]

гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]

гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
 * containerd ... [ ok ]

гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
 * containerd ... [ ok ]
 * containerd готов (10 с)
 * dockerd (запуск, попытка 1 из 30) ... [ ok ]

docker: 29.10.2
QEMU (stderr), Header
2026-12-13 03:04:08.988 Stead[3552:1090981] Stead: движок: гость загружен, жду docker
2026-12-13 03:04:44.659 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]
 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
2026-12-13 03:05:06.172 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]
 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
2026-12-13 03:05:16.151 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]
 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
 * containerd ... [ ok ]
2026-12-13 03:05:29.894 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]
 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
 * containerd ... [ ok ]
 * containerd готов (10 с)
 * dockerd (запуск, попытка 1 из 30) ... [ ok ]
2026-12-13 03:06:00.126 Stead[3552:1090981] Stead: docker: 29.10.2
Консоль гостя, Header
пусто
Контейнеры, Button, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Selected, Tab
Очистить логи…, Button
Dismiss context menu, Button
```

## 19. `snap меню-логов`

Снимок: `08-меню-логов.png`

**дерево доступности**

```
Dismiss context menu, Button
Очистить логи…, Button
```

## 20. `tap 0.85 0.14`

Снимок: `09-пункт-очистки.png`

**дерево доступности после «пункт-очистки»**

```
Очистить логи?
Журнал QEMU, консоли гостя и запросов к Docker будет стёрт. Восстановить его нельзя.
Очистить, Button
Отмена, Button
```

## 23. `snap диалог-очистки`

Снимок: `10-диалог-очистки.png`

**дерево доступности**

```
Отмена, Button
Очистить логи?
Журнал QEMU, консоли гостя и запросов к Docker будет стёрт. Восстановить его нельзя.
Очистить, Button
```

## 24. `tap 0.5 0.933`

Снимок: `11-отмена-очистки.png`

**дерево доступности после «отмена-очистки»**

```
Диагностика, Button
Обновить, Button
Ещё, Button
Логи, Header
Движок, Button, Selected
Docker, Button
Шаги запуска, Header
каталог: 0 сервис(ов)
среда: уже распакована
среда: не подготовлена
движок: запуск…
движок: гость загружен, жду docker
гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]

гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]

гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
 * containerd ... [ ok ]

гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]

 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
 * containerd ... [ ok ]
 * containerd готов (10 с)
 * dockerd (запуск, попытка 1 из 30) ... [ ok ]

docker: 29.10.2
QEMU (stderr), Header
2026-12-13 03:04:08.988 Stead[3552:1090981] Stead: движок: гость загружен, жду docker
2026-12-13 03:04:44.659 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]
 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
2026-12-13 03:05:06.172 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]
 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
2026-12-13 03:05:16.151 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]
 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
 * containerd ... [ ok ]
2026-12-13 03:05:29.894 Stead[3552:1090981] Stead: гость: 
   OpenRC 0.64.3 is starting up Linux 7.3.8-0-virt (aarch64) [PODMAN]
 * /proc is already mounted
 * Mounting /run ... [ ok ]
 * /run/openrc: creating directory
 * /run/lock: creating directory
 * /run/lock: correcting owner
Service 'hwdrivers' needs non existent service 'dev'
Service 'machine-id' needs non existent service 'dev'
 * Caching service dependencies ... [ ok ]
 * Checking local filesystems  ... [ ok ]
 * Remounting root filesystem read/write ... [ ok ]
 * Remounting filesystems ... [ ok ]
 * Mounting local filesystems ... [ ok ]
 * монтирую диск данных в /var/lib/docker ... [ ok ]
 * Starting stead-agent ... [ ok ]
 * Setting hostname to stead from /etc/hostname ... [ ok ]
 * Starting networking ... *   lo ... [ ok ]
 *   eth0 ...udhcpc: started, v1.38.0
udhcpc: broadcasting discover
udhcpc: broadcasting select for 10.0.2.15, server 10.0.2.2
udhcpc: lease of 10.0.2.15 obtained from 10.0.2.2, lease time 86400
 [ ok ]
 * containerd ... [ ok ]
 * containerd готов (10 с)
 * dockerd (запуск, попытка 1 из 30) ... [ ok ]
2026-12-13 03:06:00.126 Stead[3552:1090981] Stead: docker: 29.10.2
Консоль гостя, Header
пусто
Контейнеры, Button, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Selected, Tab
```

## 26. `tap 0.125 0.945`

Снимок: `12-контейнеры.png`

**дерево доступности после «контейнеры»**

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
Запустить, Button
остановлен
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button
остановлен
Запустить, Button
остановлен
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button
остановлен
Запустить, Button
остановлен
probe-scrub-3
nginx:alpine
Запустить, Button
остановлен
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
```

## 28. `tap 0.565 0.332`

Снимок: `13-запустить-nginx-8e11dc.png`

**дерево доступности после «запустить-nginx-8e11dc»**

```
Контейнеры, Header
Имя или образ, Search Field
nginx-6a04ae
nginx-8e11dc
nginx:alpine
nginx:alpine
Удалить контейнер, Button
остановлен
Отменить запуск, Button
запуск…
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button
остановлен
Запустить, Button
остановлен
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button
остановлен
Запустить, Button
остановлен
probe-scrub-3
nginx:alpine
Запустить, Button
остановлен
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Добавить сервис, Button
Настройки контейнеров, Button
```

## 30. `tap 0.565 0.332`

Снимок: `14-второй-тап-по-запуску.png`

**дерево доступности после «второй-тап-по-запуску»**

```
Имя или образ, Search Field
nginx-6a04ae
nginx-8e11dc
nginx:alpine
nginx:alpine
Удалить контейнер, Button
остановлен
Отменить запуск, Button
запуск…
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button
остановлен
Запустить, Button
остановлен
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button
остановлен
Запустить, Button
остановлен
probe-scrub-3
nginx:alpine
Запустить, Button
остановлен
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Отменить запуск?
Скачивание и создание остановятся. Уже созданный контейнер и его тома останутся в госте — убрать их можно отдельно.
Отменить запуск, Button
Продолжить, Button
```

## 32. `snap диалог-отмены-запуска`

Снимок: `15-диалог-отмены-запуска.png`

**дерево доступности**

```
Отменить запуск, Button
Продолжить, Button
Отменить запуск?
Скачивание и создание остановятся. Уже созданный контейнер и его тома останутся в госте — убрать их можно отдельно.
```

## 33. `tap 0.5 0.867`

Снимок: `16-отменить-запуск.png`

**дерево доступности после «отменить-запуск»**

```
Запуск отменён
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
Запустить, Button
остановлен
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button
остановлен
Запустить, Button
остановлен
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button
остановлен
Запустить, Button
остановлен
probe-scrub-3
nginx:alpine
Запустить, Button
остановлен
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
```

## 34. `expect "Запуск отменён"`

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
Запустить, Button
остановлен
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button
остановлен
Запустить, Button
остановлен
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button
остановлен
Запустить, Button
остановлен
probe-scrub-3
nginx:alpine
Запустить, Button
остановлен
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Добавить сервис, Button
```

**ошибка**

```
нет в дереве доступности
```

## 35. `snap тост-отмены`

Снимок: `17-тост-отмены.png`

**дерево доступности**

```
Контейнеры, Header
Имя или образ, Search Field
nginx-6a04ae
nginx-8e11dc
nginx:alpine
nginx:alpine
Удалить контейнер, Button
остановлен
Запустить, Button
остановлен
nginx-a38537
nginx-copy
nginx:alpine
nginx:alpine
Запустить, Button
остановлен
Запустить, Button
остановлен
nginx-copy-2
nginx-copy-copy
nginx:alpine
nginx:alpine
Запустить, Button
остановлен
Запустить, Button
остановлен
probe-scrub-3
nginx:alpine
Запустить, Button
остановлен
Контейнеры, Button, Selected, Tab
Образы, Button, Tab
Тома, Button, Tab
Настройки, Button, Tab
Добавить сервис, Button
Настройки контейнеров, Button
```

## 36. `tap 0.375 0.945`

Снимок: `18-образы.png`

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

## 38. `hold 0.74 0.43 2.0`

Снимок: `19-меню-занятого-образа.png`

**дерево доступности после «меню-занятого-образа»**

```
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
Создать контейнер, Button
Удалить, Button
Dismiss context menu, Button
```

## 40. `tap 0.67 0.632`

Снимок: `20-удалить-образ.png`

**дерево доступности после «удалить-образ»**

```
Образ используют 6 контейнеров
probe-scrub-3, nginx-a38537, nginx-8e11dc, nginx-copy-copy, nginx-copy, nginx-6a04ae. Они продолжат работать, но перезапустить их без образа не получится — образ скачается заново.
Всё равно удалить, Button
Отмена, Button
```

## 42. `snap диалог-занятого-образа`

Снимок: `21-диалог-занятого-образа.png`

**дерево доступности**

```
Всё равно удалить, Button
Отмена, Button
Образ используют 6 контейнеров
probe-scrub-3, nginx-a38537, nginx-8e11dc, nginx-copy-copy, nginx-copy, nginx-6a04ae. Они продолжат работать, но перезапустить их без образа не получится — образ скачается заново.
```

## 43. `tap 0.5 0.933`

Снимок: `22-отмена-удаления.png`

**дерево доступности после «отмена-удаления»**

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
