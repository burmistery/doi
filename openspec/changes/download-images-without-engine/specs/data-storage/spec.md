# Spec Delta: data-storage

## ADDED Requirements

### Requirement: Слои хранятся один раз — OCI image layout

Приложение MUST хранить слои и конфиги в одном OCI image layout (`Store/oci/`:
`oci-layout`, `index.json` с аннотацией `org.opencontainers.image.ref.name`,
`blobs/sha256/<hex>`), MUST дедуплицировать слои по digest и MUST NOT копировать
один слой дважды. Источник правды о составе образов — `index.json`; плоский список
`images.json` MUST пересобираться из него при расхождении. Чтение этого хранилища
MUST работать без запущенного движка.

#### Scenario: Два образа с общим базовым слоем

- **WHEN** скачаны `postgres:17` и `redis:7` с одинаковым базовым слоем
- **THEN** слой лежит одним файлом, суммарный размер хранилища меньше суммы размеров
  образов, и `index.json` ссылается на один и тот же digest из двух манифестов

#### Scenario: Расхождение списка и layout

- **WHEN** `images.json` расходится с `index.json`
- **THEN** приложение пересобирает `images.json` из `index.json` и показывает список
  по источнику правды

#### Scenario: Движок не запущен

- **WHEN** пользователь открывает список образов при остановленном движке
- **THEN** список собран из `Store/oci/index.json` и `Store/index.json` — сломанный
  `index.json` даёт ошибку, а не пустой список
