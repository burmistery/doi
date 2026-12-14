# Design

## Контекст

Скачивание сейчас идёт через `dockerd`: `downloadImage`
(`App/Sources/Stead/AppModel.swift:2293`) → `host.pullImage`
(`App/Sources/Stead/QEMUEngineHost.swift:442`) → `POST /images/create`
(`Sources/SteadCore/Docker/Client.swift:178`). Без движка клиента нет, поэтому
`connectedClient()` бросает `HostError.engineMissing`
(`QEMUEngineHost.swift:367-378`). Список образов — снимок последнего ответа демона
(`images.cache.json`, `AppModel.swift:1070-1088`), записывается только при
`engineState == .ready` (`AppModel.swift:1542-1543`).

Решение о трёх уровнях хранения и его границы — `docs/iphone-side-data.md` §3 и
`docs/decisions/0003-three-data-layers.md`.

## Решения

### Слои: сеть — за протоколом, `SteadCore` без `URLSession`

`SteadCore` не получает ни SwiftUI, ни `URLSession`: реестр, как и docker, ходит
через протокол (`docs/iphone-side-data.md` §5:242-252, `docs/architecture.md`
«Правило слоёв»). Транспорт-протокол и клиент — в ядре, `URLSession` — только в
приложении:

- `Sources/SteadCore/OCI/RegistryTransport.swift` — `protocol RegistryTransport`
  с `get` (статус, заголовки, тело) и `download` (поток в файл с колбэком
  прогресса), как `DockerTransport` в `Sources/SteadCore/Docker/Client.swift:40`;
- `App/Sources/Stead/URLSessionRegistryTransport.swift` — реализация на
  `URLSession` под `#if canImport(Darwin)` (как `LoopbackDockerTransport`,
  `Sources/SteadCore/Docker/Client.swift:443`), с таймаутами скачивания крупных
  слоёв.

Тесты ядра гоняются на Linux (`./scripts/test.sh`) на фейковом транспорте; сборка
приложения добавляет реализацию, ядро от неё не зависит.

### Клиент реестра — в приложении, по OCI Distribution API

Новый код — `Sources/SteadCore/OCI/` (путь совпадает с §5:242-249):

- `RegistryClient` — `GET {registry}/v2/`, разбор `WWW-Authenticate`, получение
  токена (`realm`, `service`, `scope`), повтор запроса; поверх `RegistryTransport`;
- `RegistryManifest` — выбор `linux/arm64`: при `manifest.list` берётся элемент с
  `platform.architecture == "arm64"` и `os == "linux"`, иначе отказ с причиной;
- `BlobDownloader` — поток в файл через `RegistryTransport.download`,
  инкрементальный SHA-256, `.part`-файл, переименование только после совпадения
  digest;
- `ImageLayout` — чтение/запись OCI image layout (`oci-layout`, `index.json`,
  `blobs/sha256/*`), атомарная запись индекса (tmp + rename);
- `ImageCatalog` — список образов для UI из `index.json` + `images.json`.

Docker CLI не вызывается: `docker pull` — это тот же HTTP, но внутри гостя.

### Хранилище — OCI image layout в песочнице

`Library/Application Support/Store/`:

```
oci/oci-layout            {"imageLayoutVersion": "1.0.0"}
oci/index.json            manifests[] с аннотацией org.opencontainers.image.ref.name
oci/blobs/sha256/<hex>    слои и конфиги как пришли из реестра (сжатые)
index.json                плоский список для UI: ссылка, digest, размер, платформа, когда скачан
```

Дедупликация бесплатна: имя файла слоя — его digest. `images.json` (плоский
список) — производная от `index.json`; при расхождении пересобирается. Каталоги
`Store/` и свободное место — `App/Sources/Stead/ImageStore.swift`.

### Список образов не спрашивает демон

`AppModel.loadCachedImages()` / обновление из `refreshEngineState` читают
`Store/index.json` первым; ответ демона (`GET /images/json`) только дополняет
список отметкой «есть в Docker». Кэш `images.cache.json` перестаёт быть источником
правды для списка и не читается вовсе: переноса данных нет, новых установок —
единственный вариант (`docs/decisions/0009-no-transfer-from-docker-data-image.md`).

### Отмена

Отмена — это отмена задачи транспорта (`RegistryTransport`), а не `URLSession`:
задача `Task` вокруг скачивания отменяется, `.part`-файлы текущего слоя удаляются.
Уже подтверждённые по digest блобы не трогаются: повтор продолжает с недостающих.

### Архитектура образа проверяется манифестом

Проверка через `GET /distribution/{name}/json` (`ensureImageRunsOnPhone`,
`AppModel.swift:2359`, клиент — `Sources/SteadCore/Docker/Client.swift:119`) при
выключенном движке невозможна; после этой правки она и не нужна — манифест уже
получен при скачивании.

## Риски

| Риск | Что делаем |
|---|---|
| Лимит Docker Hub для анонимов (порядка 100 скачиваний за 6 часов на IP) | `429` от реестра — человеческий текст «реестр ограничил скачивания, повторите позже или укажите свой реестр», кнопка «Повторить»; учётки остаются отдельной карточкой и в этап 1 не входят |
| Приватные реестры с нестандартной авторизацией | поддерживаем `Basic`-challenge и Bearer-токен; при отказе — честный текст «требует авторизации», а не «движок не готов» |
| Размер хранилища и место на телефоне | перед скачиванием сверяем свободное место, при нехватке — отказ с числом свободных МБ (как `BootFailure.noSpace`) |
| Дубль между `Store/oci` и `docker-data.img` | переноса нет (ADR №9): образы из `docker-data.img` в `Store/oci` не попадают, поэтому дубль возможен и принят; место в диске данных освобождает только явное удаление образа в движке. Список образов — объединение с честным источником у строки |
| Отмена на середине слоя | `.part`-файл + проверка digest только после полной записи; частичный файл не попадает в `blobs/` |
| Прокси и корпоративные сети | ошибки сети переводятся в человеческий текст; путей обхода прокси не добавляем |

## Проверка

- Юнит-тесты `RegistryClient` на зафиксированных ответах и фейковом
  `RegistryTransport`: `401`+токен, `manifest.list` с arm64 и без, `404`, `429`,
  обрыв соединения на середине слоя.
- Тест дедупликации: два манифеста с общим слоем → один файл.
- На устройстве: скачать `postgres:17` при остановленном движке, увидеть список с
  digest и размером, отменить на середине и повторить.
