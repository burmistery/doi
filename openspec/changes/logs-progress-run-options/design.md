# Дизайн: logs-progress-run-options

## Журнал

- `LogRowView` рисует `Text`-конкатенацию: `время + прошедшее + уровень +
  категория + текст` в одну строку с переносом, без фиксированных колонок.
- Уровни: `D` — серый, `I` — зелёный, `W` — оранжевый, `E` — красный; текст
  окрашен по уровню; категория — свой цвет.
- `EngineLogScreen`: два выпадающих `Menu`-фильтра — категория (Все категории,
  Ядро, Linux, Снимок, Гость, Контейнеры) и уровень (Все уровни, Debug, Info,
  Warning, Error). Фильтры применяются вместе; неразобранные строки видны
  только без активных фильтров.
- `SteadCore.LogLevel` сейчас содержит только `I/W/E`; для реального фильтра
  `debug` нужен `LogLevel.debug` (`D`) и метод `SessionLog.debug` + debug-записи
  в движке — задача `dev`. UI уже понимает `D`.

## Прогресс скачивания

- `EngineController.pullProgress` (`DockerPullProgress`) уже обновляется в
  `downloadImage` (OCI, без Docker): `fraction`, `downloadedBytes`, `totalBytes`,
  `statusText`.
- В `ContainerFormScreen` (где запускается скачивание) и в баннере `LibraryScreen`
  при `totalBytes > 0` показывается `ProgressView(value: fraction)` и строка
  «скачано из всего · N%», плюс статус фазы. При неизвестном общем размере —
  только спиннер и статус.

## Расширенные настройки

- Используются существующие поля `LocalContainer`/`createContainer`: память
  (`--memory`), CPU (`--cpus`), пользователь (`--user`), privileged, метки
  (`--label`), `/dev/shm` (`--shm-size`), журнал (`--log-driver`,
  `--log-opt max-size/max-file`), тома (`-v`), дополнительные порты (`-p`).
- Формат строк: метки `KEY=value`; тома `имя:/путь[:ro]`; порты
  `хост:контейнер[/udp]` или `контейнер[/udp]`. Ошибки разбора показываются
  в форме до вызова движка.
- Остальные флаги `docker run` требуют расширения `LocalContainer`,
  `CreateRequest`/`CreateHostConfig`, гостевого агента и `dockerCreateRequest` —
  задача `dev`. UI добавляет поля после появления API.
