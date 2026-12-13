# Docker на Android: кто это уже делает, возможен ли наш подход без root и стоит ли идти Android-first

Дата проверки источников: **13.12.2026**. Всё, что ниже, помечено ссылкой и датой; где
источника нет — написано «не подтверждено». Никаких оценок установок и рейтингов «по
памяти»: цифры взяты из страниц, которые открывались из этой сети, ссылка рядом.

> Ограничение доступа, важное для чтения: **Google Play из этой сети недоступен**
> (`play.google.com` — таймаут соединения, проверено 13.12.2026 17:0x MSK). Поэтому
> рейтинги/установки ниже — из Uptodown и F-Droid (они открываются) и из снимков
> поисковой выдачи, где цифра Play была видна на дату снимка. Где цифра только из
> снимка — это сказано прямо. Прямой доступ к Play нужен от владельца (VPN), см.
> раздел «Чего не удалось проверить».

## Вердикт

**Android-first делать не стоит. Нет.**

1. **Наш подход (своя ВМ внутри приложения) на Android без root либо требует AVF, либо
   повторяет iOS-путь с интерпретатором — и оба варианта хуже, чем кажется.**
   AVF (аппаратная виртуализация Android) есть только на части устройств и только на
   некоторых сборках (`Linux development environment` в настройках разработчика), а
   штатное гостевое ядро Google **не содержит** конфигов, нужных `dockerd`
   (`PID_NS`, `IPC_NS`, `CGROUP_DEVICE`, `CGROUP_PIDS`, `POSIX_MQUEUE`) — Docker там
   поднимается только с самосборным ядром гостя. Источник: README `ExTV/avf-android`
   (https://github.com/ExTV/avf-android, проверено 13.12.2026), AOSP «Use cases»
   (https://source.android.com/docs/core/virtualization/usecases, обновлено 01.12.2026).
2. **Эмулятор Android не даёт того, ради чего он нужен.** Главный аргумент владельца —
   «быстрее проверять в эмуляторе» — не работает для нашей архитектуры: AVD не
   предоставляет приложению ни `/dev/kvm`, ни AVF; ARM-образ на x86-хосте не получает
   аппаратного ускорения вообще (официальная документация Google; мой замер в разделе 3
   это подтвердил: `/dev/kvm` нет, флагов `vmx`/`svm` нет, `VirtualizationService` не
   запущен — при этом Terminal app в образе AVD есть). То есть внутри AVD
   наш QEMU будет интерпретатором поверх интерпретатора, а поведение реального
   телефона (Doze, убийство foreground-сервисов производителем, троттлинг) в AVD не
   воспроизводится.
3. **Рынок Android уже занят дешёвыми и бесплатными решениями, а наш продукт там
   менее уникален.** Termux — 6,2 млн загрузок на Uptodown (13.12.2026); ThothTerm •
   ThothDock с Docker-совместимым движком без root — бесплатно в F-Droid, версия от
   10.12.2026; UserLAnd Pro уже продаёт «ВМ с Docker через AVF». При этом iOS-версия
   почти работает, а перенос — второй UI, второй кодбилд QEMU и второй магазин.

## Что бы это дало по срокам

Честно: **выигрыша по срокам не будет, будет проигрыш**. Числа из нашего репозитория
(`git log`, 13.12.2026):

| Факт | Значение |
|---|---|
| Коммитов всего | 198 |
| Календарных дней работы | 4 (10–13.12.2026) |
| Вставлено/удалено строк | 44 116 / 4 799 |
| `SteadCore` (Swift, ядро) | 5 204 строки, 33 файла |
| `App` (SwiftUI) | 8 526 строк, 16 файлов |
| `App/Sources/QEMUShim/shim.c` | 599 строк |
| Тесты | 2 546 строк, 208 тестовых функций |

Что из этого переносится на Android:

- **Переносится как есть:** гостовый образ (`guest/build.sh`, 173 строки, сборка в
  контейнере `--arch arm64`), гостевая Alpine + `dockerd` + init-скрипты, идея
  QMP-управления, формат артефактов бандла (`vmlinuz`, `initramfs`, `guest.img.zlib`).
- **Переносится частично:** `shim.c` — это C, но он зовёт `qemu_main_loop` из
  xcframework и POSIX-API; под Android нужен второй кодбилд QEMU через NDK и второй
  путь к `dlopen`. Оценка: **новый вид работ**, в репозитории такого опыта нет.
- **Не переносится:** весь Swift — ни `SteadCore` (5,2 тыс. строк), ни SwiftUI
  (8,5 тыс. строк). Kotlin/Native не потребляет Swift-модули; переиспользовать можно
  только C-часть или переписать ядро на Kotlin.

Итоговая оценка в человеко-неделях **не выводится из наших данных**: у нас есть
скорость агентской работы (≈50 коммитов в день, но это не человеко-дни), и нет ни
одного замера сборки QEMU под Android NDK. Диапазон, который я готова защищать:
первый спайк «QEMU + dockerd в APK на одном телефоне» — **2–4 дня агентской работы**,
полный второй продукт (UI, ядро на Kotlin, CI, Play Console, устройство) — **не
меньше срока, за который сделан весь iOS-продукт** (4 дня агентской работы, 198
коммитов), потому что переиспользуется меньше половины. Любая цифра точнее — гадание.

Риск, который перевешивает арифметику: iOS-версия уже поднимает `dockerd` на телефоне
(21–22 Мбит/с на nginx, холодная загрузка 1 мин 50 с — `docs/benchmarks/spike-tci.md`).
Перенос откладывает релиз, не принося новых знаний.

## 1. Кто на Android реально запускает Docker (или контейнеры Linux)

| Продукт | Что делает | root | Настоящий Docker? | Скорость | Магазин, цифры (дата проверки) |
|---|---|---|---|---|---|
| **Termux** | терминал + пакеты Debian-типа | нет для shell; `docker` только из `root-repo` | нет (в root-repo, и там ломается) | — | F-Droid 0.119.0-beta.3, добавлена 29.05.2025; Uptodown: 4,4 / 780 отзывов / **6,2 млн загрузок**, версия googleplay.2026.10.09 (13.12.2026) |
| **proot-distro** (внутри Termux) | chroot-подобный Linux через `ptrace` | нет | **нет**: нет namespaces, cgroups, нет systemd; `iptables`/`mount` не работают | близко к нативной (трансляция путей, не кода) | GitHub `termux/proot-distro` README (13.12.2026) |
| **ThothTerm • ThothDock** | Debian 13 под PRoot + «Docker-совместимый движок»: `docker pull/run/compose` | нет | **нет dockerd**: контейнеры — userspace-окружения, «не граница безопасности, нет namespaces и лимитов» | не измерено | F-Droid 0.5.9, добавлена **10.12.2026**, 19 MiB, arm64 (13.12.2026) |
| **Andronix** | установка дистрибутивов «в один тап», без root | нет | нет (Linux-юзерленд, не Docker) | не измерено | Play `studio.com.techriz.andronix`; 3,22/5 при 6 908 оценках — **снимок выдачи от 08.10.2026**, прямой доступ к Play недоступен; цена 4,99–6,99 $ разово (`cosyra.com/guides/cosyra-vs-andronix.html`, 23.07.2026) |
| **UserLAnd** | дистрибутивы без root; **UserLAnd Pro** — «ВМ с Docker через AVF» | нет | Pro: **да**, своё ядро в ВМ (AVF), «Docker и другие kernel-dependent tools» | не измерено | F-Droid 2.8.3 добавлена 20.11.2021 (устарела); Uptodown: 4,2 / 6 отзывов / 16,2 тыс. загрузок, 26.12.07 (10.12.2026); pro-режим — `userland.tech/linux/virtual-machine-on-android/` (13.12.2026) |
| **Linux Deploy** | chroot-контейнеры с root | **да, root обязателен** | нет (chroot, не dockerd по умолчанию) | нативная | Uptodown: 4,5 / 6 отзывов / 142,8 тыс. загрузок, 2.6.0 (18.07.2025) |
| **VMOS / VMOS Pro** | «Android в Android» (полная вторая ОС) | нет | нет (это Android, не Linux с dockerd) | ниже нативной, не измерено | Uptodown: VMOS Pro 4,2 / 115 отзывов / **1,5 млн загрузок** (1 528 927), 3.1.8 (24.09.2026) |
| **Limbo x86 PC Emulator** | QEMU-эмулятор ПК (x86 на ARM) | нет; KVM только на телефонах с Intel Atom | технически можно внутри гостя, но софт-эмуляция | «современные ОС с приемлемой скоростью — вряд ли» (цитата F-Droid) | F-Droid 6.0.1-x86 добавлена 24.03.2022 (13.12.2026) |
| **AVF / Terminal (Android 15/16+)** | системная ВМ Debian на crosvm/pKVM | нет | **только с самосборным ядром гостя** | нативная виртуализация | AOSP «Use cases» (01.12.2026); сборка ядра с Docker: `ExTV/avf-android` (13.12.2026) |
| **QEMU в Termux (VM-менеджер)** | Debian 12 в QEMU, настоящий `dockerd` + compose | нет | **да** | «10–25× накладных расходов TCG» (`sulthonzh/android-docker-qemu`, `dev.to`, 13.12.2026); запрос на пакет — `termux-packages#30165`, открыт 13.06.2026 | не в магазине: скрипты и инструкции |
| **ChromeOS / Crostini** (ориентир, не Android) | Linux-контейнеры, официально поддерживаемые Google | нет | да (LXD/контейнеры) | нативная | `chromeos.dev/en/linux` (13.12.2026) — показывает, как это выглядит, когда ОС сама даёт контейнеры; к Android не применимо |

Что важно из этой таблицы:

- **Настоящий `dockerd` без root на Android сегодня — это всегда ВМ** (UserLAnd Pro
  через AVF, ручной QEMU в Termux, мы на iOS). Всё остальное — PRoot/udocker/chroot:
  «Docker-совместимый CLI», но без namespaces и cgroups.
- **AVF — не универсальная замена.** Доступность зависит от сборки производителя:
  переключатель `Linux development environment` есть не везде. Подтверждено на Pixel 6
  и Pixel 10 Pro; для Snapdragon первый reported-случай — Redmagic 12 Pro на Android 17
  (анонс 04.11.2026), для Exynos — Galaxy S26/S26+ с One UI 8.5; это **сообщения, не
  первичная проверка** (`claude-code-android/docs/avf-guide.md`, 13.12.2026). Владелец
  Galaxy S25 Ultra в бете Android 16 сообщает об **отсутствии AVF** (community-тред
  Samsung, 03.03.2026).
- **Внутри AVF-ВМ нет `/dev/kvm`** — значит ни наша ВМ внутри ВМ, ни тесты вложенной
  виртуализации там невозможны (там же, подтверждено на Pixel 6, 12.12.2026).

## 2. Техническая выполнимость без root

Что нужно `dockerd` (по документации Docker и по нашему гостю):

| Возможность | Зачем | Что даёт Android обычному приложению |
|---|---|---|
| mount/pid/ipc/net namespaces + `pivot_root` | изоляция контейнера | **ничего**: приложение — это UID `u0_aXXX` в SELinux-домене `untrusted_app` без `CAP_SYS_ADMIN` |
| cgroups v2 (cpu, memory, pids, devices) | лимиты, счётчики, `--cpus` | **ничего**: делегирования cgroup приложениям нет |
| overlayfs (или fuse-overlayfs) | слои образов | без прав на `mount` — только fuse-overlayfs, и то как обход, а не решение |
| netfilter (`iptables`/`nft`) или отказ от него | bridge-сеть, публикация портов | нет: правило про `iptables` в PRoot описано прямо — «программы, которым нужен настоящий root, упадут» (`termux/proot-distro` README) |
| unix-сокет `/var/run/docker.sock` | доступ клиента к демону | приложение может открыть свой сокет в приватном каталоге — это единственное, что доступно |

Формальный ответ: **на Android без root наш подход невозможен «как docker в
приложении», и возможен только «как ВМ внутри приложения», потому что `dockerd`
требует привилегий ядра, которых песочница не даёт.** Это ровно тот же путь, что на
iOS, и он же единственный, который даёт настоящий Docker на Android (Termux+QEMU,
UserLAnd Pro, Terminal+самосборное ядро).

Обходы и их цена:

- **proot / udocker / ThothDock**: `ptrace`-перехват syscall’ов, подменённые пути,
  фальшивый root. Даёт `apt`, компиляторы, часть демонов. **Не даёт** namespaces,
  cgroups, `systemd` (systemd не может быть PID 1 внутри proot), настоящую сеть между
  контейнерами, лимиты ресурсов. Для «Docker-совместимого CLI» хватает, для честных
  контейнеров — нет.
- **QEMU/TCG в приложении**: настоящий `dockerd`, цена — интерпретация. Наш замер на
  iPhone 16 Pro Max: nginx 21–22 Мбит/с, 4 потока — 16 Мбит/с суммарно (не
  масштабируется), холодная загрузка 1 мин 50 с (`docs/benchmarks/spike-tci.md`).
  Для Android сообщество даёт тот же порядок: «10–25× накладных расходов TCG»
  (`sulthonzh/android-docker-qemu`).
- **AVF (аппаратная виртуализация)**: скорость почти нативная, но нужно: (а) устройство
  со сборкой, где включён `Linux development environment`; (б) своё гостевое ядро с
  `PID_NS`/`IPC_NS`/`CGROUP_*` — штатное ядро Google Docker не поддерживает
  (`ExTV/avf-android`). Плюс API не-защищённых ВМ ограничен: стороннее приложение
  получает доступ через системный диалог разрешения (модель UserLAnd Pro: отдельный
  компонент «UserLAnd VM», которому пользователь выдаёт разрешение). Точный список
  разрешений и совместимость с Play-политикой **не подтверждены** — это надо
  выяснять отдельным спайком на живом Pixel.

Чем это отличается от iOS: у нас там App Store разрешает только интерпретатор (JIT и
гипервизор закрыты), поэтому цена TCI уже оплачена и измерена. На Android у нас был бы
выбор «дорого, но везде» (TCI) против «быстро, но на трёх телефонах» (AVF) — и это не
упрощение, а **вторая архитектура** вместо одной.

## 3. Можно ли отлаживать в эмуляторе Android вместо телефона

Факты:

1. **Вложенной виртуализации в AVD нет.** Google в документации по ускорению
   эмулятора пишет прямо: «You can't run a VM-accelerated emulator inside another VM…
   You must run a VM-accelerated emulator directly on your host computer»
   (https://developer.android.com/studio/run/emulator-acceleration, 13.12.2026). Тот
   же документ: «AVDs that don't follow the requirements, such as ARM- or MIPS-based
   system images on Intel or AMD CPUs, can't use the VM acceleration».
2. **AVF в эмуляторе нет.** AOSP относит AVF к устройствам с поддержкой
   гипервизора; сторонние разборы фиксируют: «Cuttlefish and x86_64 support non
   protected VMs only. Protected VMs need a supported ARM64 device»
   (`safeguard.sh`, 25.10.2026). Практический признак — отсутствие переключателя
   `Linux development environment` на сборке: если его нет, путь через Terminal
   недоступен (`claude-code-android/docs/avf-guide.md`).
3. **Внутри AVF-ВМ нет `/dev/kvm`** (там же, Pixel 6, 12.12.2026) — то есть даже на
   живом телефоне «ВМ внутри ВМ» не поднять; в AVD тем более.
4. **Смешанные архитектуры не ускоряются**: ARM-образ на x86-хосте — софт-эмуляция
   целиком; x86-образ на ARM-хосте (Apple Silicon) — то же самое, нужны arm64-образы.

Что это значит для нас практически: наш QEMU-путь **запустится** в AVD (это просто
приложение с нативной библиотекой), но:

- он будет интерпретатором внутри уже эмулированного (или KVM-ускоренного, но
  x86_64) гостя — то есть замер скорости в AVD **ничего не говорит** о скорости на
  телефоне, и наоборот;
- AVF-путь (единственный быстрый на Android) в AVD не проверяется вообще;
- поведение платформы, которое нас ломает на iOS и сломает на Android — пауза в фоне,
  убийство сервиса, лимиты памяти, троттлинг — в AVD отсутствует или отличается
  (у AVD нет реального Doze и реального OEM-киллера).

**Вывод: эмулятор годится для UI-итераций и юнит-тестов, но не для проверки нашего
ядра. Главный аргумент «быстрее проверять в эмуляторе» для этого продукта отпадает.**

Оговорка, чтобы не соврать в обе стороны: вложенная виртуализация *внешнего* уровня
(эмулятор внутри KVM-хоста) технически бывает — Google-инженер в issue
`google/android-emulator-hypervisor-driver#20` (15–16.06.2020) подтверждает запуск в
некоторых конфигурациях. Это про «эмулятор внутри ВМ на компьютере», а не про «KVM
внутри AVD для нашего приложения» — второе не подтверждено нигде.

### Мой замер: AVD Android 16 (x86_64), 13.12.2026

Не полагаясь на документацию, я подняла эмулятор и посмотрела внутрь. Стенд: Fedora,
AMD SVM, 24 ядра, 23 ГБ; `emulator 37.3.10`, образ `system-images;android-36;google_apis;x86_64`
(Android 16, ядро `6.6.66-android15-8`), AVD `a36` (Pixel 6, 1536 МБ, 2 ядра, `-gpu off`).
Холодная загрузка до `sys.boot_completed=1` — **105 с**. Результаты:

| Проверка (adb shell) | Результат |
|---|---|
| `ls -l /dev/kvm` | `No such file or directory` — **KVM внутри AVD нет** |
| `grep -cE "vmx\|svm" /proc/cpuinfo` | **0** — флагов виртуализации гостю не отдают |
| `cmd virtualization` | `Can't find service: virtualization` — **VirtualizationService не запущен** |
| `service list \| grep -i virtual` | только `virtualdevice` (Companion Device Manager), не AVF |
| `pm list features \| grep -i virtual` | `android.software.virtualization_framework` **объявлен** |
| `pm list packages \| grep -i virt` | `com.android.virtualization.terminal`, `com.android.virtualmachine.res` — **приложение Terminal в образе есть** |
| `unshare --user --map-root-user true` | `Invalid argument`, exit 1 — **user namespaces в госте недоступны** |
| `/proc/sys/user/max_user_namespaces` | файла нет |

Что это значит буквально: в AVD **есть** Terminal app и объявлена фича
`android.software.virtualization_framework`, но **нет ни гипервизора, ни
VirtualizationService, ни флагов CPU** — то есть системная ВМ Android в эмуляторе не
запустится, и наш AVF-путь там не проверить. Дополнительно: `unshare --user` в гостевом
ядре отказывает, поэтому даже rootless-`dockerd` (которому нужны user namespaces,
`newuidmap`/`newgidmap` и 65 536 subordinate UID/GID —
<https://docs.docker.com/engine/security/rootless/>) внутри AVD не поднять. Остаётся
только QEMU-TCI: интерпретатор внутри эмулированного Android.

## 4. Цена переноса iOS → Android

Что означает «продублировать»:

| Работа | Объём | Комментарий |
|---|---|---|
| Второй UI | 8 526 строк SwiftUI → Kotlin/Compose | переписывание, не перенос |
| Второе ядро | 5 204 строки `SteadCore` (compose-парсер, Docker-клиент, бюджет памяти, политика снапшотов) | либо переписать на Kotlin, либо вынести в C — второй вариант дороже ядра, но дешевле двух ядер |
| Второй кодбилд QEMU | xcframework → NDK/arm64 | **новый вид работ**, опыта в репозитории нет; QEMU под Android собирают (Termux, Limbo), но это отдельный проект сборки |
| `shim.c` | 599 строк C | логика переносится, окружение (dlopen, сокеты, потоки) — нет |
| Гостовый образ | `guest/build.sh` + init-скрипты | **переносится почти как есть** (arm64, Alpine, `dockerd`) |
| CI и подпись | GitHub Actions + Play Console | второй магазин, второй keystore, вторая политика ревью |
| Устройство для тестов | реальный Android-телефон с AVF, если идти путём AVF | эмулятор не заменит (см. раздел 3) |

Переиспользование `SteadCore` (Swift) напрямую невозможно: Kotlin/Native не
импортирует Swift-модули, а Swift on Android не является поддерживаемым путём для
продукта. Реально переиспользуются: C-код (`shim.c`), гостовый образ и скрипты,
знание API Docker. Не переиспользуются: SwiftUI, `SteadCore`, `project.yml`,
iOS-специфика (background-пауза, WKWebView, App Store-правило 2.5.2).

Риск: iOS-версия уже почти работает; перенос откладывает релиз на срок, за который
сделан весь текущий продукт.

## 5. Рынок и деньги

- **Спрос есть, но он обслуживается бесплатно.** Termux — 6,2 млн загрузок на
  Uptodown (13.12.2026), 66,9 тыс. звёзд на GitHub (`termux/termux-app`, 13.12.2026).
  Linux Deploy — 142,8 тыс. загрузок, но **требует root** и последняя версия 2.6.0 от
  18.07.2025. VMOS Pro — 1,5 млн загрузок (24.09.2026) при 4,2/5 и 115 отзывах.
- **«Docker без root в два тапа» уже продаётся и раздаётся.** ThothDock — бесплатно,
  версия 0.5.9 от 10.12.2026, специально про `docker pull/run/compose` без root.
  UserLAnd Pro — платный режим «ВМ с Docker» через AVF. Andronix — 4,99–6,99 $ разово
  за готовые десктопы.
- **На что жалуются.** По отзывам, доступным без Play: у VMOS Pro частая жалоба —
  «приложение не открывается, сразу закрывается» (сводка Uptodown, 24.09.2026); у
  PRoot-решений — ограничения, а не баги: «контейнеры — не граница безопасности, нет
  namespaces и лимитов, контейнеры останавливаются при закрытии приложения»
  (описание ThothDock, F-Droid); у Termux-пути — необходимость ручных шагов,
  phantom-process killer Android 12+ и сборка QEMU руками (`sulthonzh`, 13.12.2026).
  Рейтинг Andronix 3,22/5 (снимок 08.10.2026) — признак недовольства, но **проверить
  свежие отзывы без Play я не могу**.
- **Соотношение с iOS.** На iOS у нас уникальность выше: App Store не пропускает JIT,
  поэтому «Docker в телефоне без хоста» там делают единицы, и путь через
  интерпретатор — редкость. На Android тот же продукт конкурирует с бесплатным Termux
  и с PRoot-«Docker» вроде ThothDock, а «быстро» достигается только на части устройств
  через AVF.

## Чего не удалось проверить и что нужно от владельца

1. **Play Store недоступен из этой сети** (`play.google.com` — таймаут, 13.12.2026).
   Не проверены: точные рейтинги/установки Termux, UserLAnd, Andronix, VMOS в Play,
   свежие отзывы (последние 3 месяца), цена подписок внутри приложений. Нужен VPN или
   скриншоты листингов от владельца.
2. **Эмпирическая проверка AVD: сделана частично.** Я скачала Android SDK и образ
   `system-images;android-36;google_apis;x86_64`, подняла AVD и сняла замер (раздел 3):
   `/dev/kvm` нет, флагов `vmx`/`svm` нет, `VirtualizationService` не запущен,
   `unshare --user` отказывает — при этом Terminal app в образе **есть**. Что осталось
   непроверенным на живом железе: запускается ли наша QEMU-библиотека внутри такого
   AVD и с какой скоростью (это требует сборки APK под Android — отдельная работа).
3. **Права стороннего приложения на AVF** (какое разрешение, требуется ли одобрение
   пользователя, допускает ли Play) — не подтверждено; проверяется только на живом
   Pixel с включённым `Linux development environment`.
4. **Скорость QEMU-TCI на Android** — не измерялась; все цифры скорости у нас с
   iPhone 16 Pro Max и из отчётов сообщества («10–25×»).
5. **Цены и наличие Pro-режимов** (UserLAnd Pro, Andronix Modded Pass) — из вторичных
   источников, Play-цены не подтверждены.

## Источники (дата проверки — 13.12.2026, если не указано иное)

- F-Droid: Termux <https://f-droid.org/packages/com.termux/> (0.119.0-beta.3, 29.05.2025);
  UserLAnd <https://f-droid.org/en/packages/tech.ula/> (2.8.3, 20.11.2021);
  Limbo <https://f-droid.org/en/packages/com.limbo.emu.main/> (6.0.1-x86, 24.03.2022);
  ThothTerm • ThothDock <https://f-droid.org/en/packages/com.thothterm.debian/> (0.5.9, 10.12.2026).
- Uptodown: Termux <https://termux.en.uptodown.com/android>; UserLAnd
  <https://userland.en.uptodown.com/android>; Linux Deploy
  <https://linux-deploy.en.uptodown.com/android>; VMOS Pro <https://vmos-pro.en.uptodown.com/android>.
- GitHub: `termux/termux-app` (Play-сборка экспериментальная), `termux/proot-distro`
  (PRoot: нет настоящего root, namespaces нет), `ExTV/avf-android` (ядро гостя для
  Docker в Terminal), `sulthonzh/android-docker-qemu` (QEMU-путь, накладные расходы TCG).
- AOSP: <https://source.android.com/docs/core/virtualization> (обновлено 01.12.2026),
  <https://source.android.com/docs/core/virtualization/usecases> (Terminal/Linux dev
  environment «on select devices», 01.12.2026).
- Android Developers: <https://developer.android.com/studio/run/emulator-acceleration>
  (запрет на эмулятор внутри ВМ; ARM-образы на Intel/AMD без ускорения).
- Docker: <https://docs.docker.com/engine/security/rootless/> (rootless требует
  `newuidmap`/`newgidmap` и 65 536 subordinate UID/GID).
- Вторичные (помечены в тексте): `userland.tech/linux/virtual-machine-on-android/`,
  `cosyra.com/guides/run-docker-on-termux.html`, `cosyra.com/guides/cosyra-vs-andronix.html`
  (23.07.2026), `safeguard.sh` разбор AVF (25.10.2026),
  `claude-code-android/docs/avf-guide.md` (устройства, отсутствие `/dev/kvm` в AVF-ВМ,
  12.12.2026), community-тред Samsung про S25 Ultra без AVF (03.03.2026),
  `google/android-emulator-hypervisor-driver#20` (15–16.06.2020).
- Наш репозиторий: `docs/benchmarks/spike-tci.md`, `docs/architecture.md`,
  `docs/qemu.md`, `guest/build.sh`, `git log` (198 коммитов, 10–13.12.2026).
