# images-storage

## ADDED Requirements

### Requirement: Отдельный диск образов
Приложение SHALL монтировать в госте отдельный ext4-диск `images.img` как
`/dev/vdc` в `/var/lib/containerd`; этот диск не входит в золотой снапшот, а
его шаблон заранее содержит каталоги `steady-oci`, `content`, `metadata`,
`snapshots`.

#### Scenario: Диск образов подключён и смонтирован
- **WHEN** гость загружается с тремя дисками (`root`, `data`, `images`)
- **THEN** служба `stead-images` проверяет `e2fsck -p /dev/vdc` и монтирует его
  в `/var/lib/containerd`, а золотой снапшот упаковывает только `data.img`

#### Scenario: Золотой снапшот не содержит образов
- **WHEN** приложение снимает золотой снапшот
- **THEN** в упаковку попадает `data.img` (`/var/lib/docker`), а изменения
  файлов и слоёв в `images.img` сохраняются на отдельном диске и переживают
  восстановление снапшота

### Requirement: Нативная установка OCI-образа без Docker
Пока гости остановлен и `/dev/vdc` размонтирован, iPhone-код SHALL читать OCI-расклад
(`oci-layout`, `index.json`, `blobs/sha256/*`) и записывать слои в `fs` снапшотов
containerd, указанных в `stead-snapshots.map`, преобразуя whiteout в нативный
маркер overlayfs и не используя `dockerd` или `containerd`.

#### Scenario: Слои записаны силами iPhone
- **WHEN** ВМ на паузе и выполняется `TestImageInstaller.apply`
- **THEN** каждый слой из архива распаковывается в соответствующий
  `/io.containerd.snapshotter.v1.overlayfs/snapshots/<id>/fs`, а после установки
  создаётся файл-маркер `/stead-test-image.ready`

#### Scenario: Повторная установка не дублируется
- **WHEN** маркер `/stead-test-image.ready` уже существует
- **THEN** установка пропускается, а содержимое уже наполненного `fs` снапшота
  очищается перед повторной записью слоя

### Requirement: Заморозка и разморозка гостя
Гость SHALL по команде `freeze` останавливать `stead-api`, `dockerd` и
`containerd`, сбрасывать кэши и размонтировать `/var/lib/containerd`, а по
`thaw` — проверять ext4, монтировать диск обратно, запускать `containerd`,
службу импорта образов, `dockerd` и `stead-api`.

#### Scenario: Чистая заморозка
- **WHEN** приложение отправляет `freeze`
- **THEN** демоны остановлены, `/dev/vdc` размонтирован, в консоль выведено
  `stead: freeze: ready`, а команда отвечает `ok`

#### Scenario: Разморозка возвращает Docker
- **WHEN** после правки диска приложение снимает паузу ВМ и отправляет `thaw`
- **THEN** гость монтирует `/dev/vdc`, поднимает сервисы и выводит
  `stead: thaw: ready`, а Docker API снова отвечает и запускает контейнеры

### Requirement: Автоматическое обнаружение образа Docker
Служба `stead-images-import` SHALL до запуска `dockerd` регистрировать OCI-образ
из `/steady-oci` через `ctr images import --no-unpack` и синхронизировать
снапшоты с картой, чтобы Docker видел образ без ручных команд и костылей.

#### Scenario: Docker видит установленный образ
- **WHEN** `dockerd` стартует после `thaw` или холодной загрузки
- **THEN** `GET /images/json` содержит `docker.io/library/stead-test:latest`, а
  контейнер из этого образа запускается и видит файлы всех слоёв с учётом
  whiteout

#### Scenario: Уже зарегистрированный образ не импортируется заново
- **WHEN** `stead-images-import` запускается повторно, а образ уже есть в
  `ctr images ls`
- **THEN** импорт пропускается, существующие снапшоты не пересоздаются и карта
  остаётся согласованной
