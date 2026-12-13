# Design

## Контекст

Скачивание сейчас идёт через `dockerd`: `downloadImage` (`AppModel.swift:2198`) →
`host.pullImage` (`QEMUEngineHost.swift:423`) → `POST /images/create`
(`Sources/SteadCore/Docker/Client.swift:175`). Без движка клиента нет, поэтому
`connectedClient()` бросает `HostError.engineMissing` (`QEMUEngineHost.swift:348-359`).
Список образов — кэш последнего ответа демона (`images.cache.json`,
`AppModel.swift:1087-1093`), записывается только при `engineState == .ready`
(`AppModel.swift:1509-1510`).

Решение о трёх уровнях хранения и его границы — `docs/iphone-side-data.md` §3 и
`docs/decisions/ADR-0003-data-on-iphone.md`.

## Решения

### Клиент реестра — в приложении, по OCI Distribution API

Новый код в `Sources/SteadCore/Registry/`:

- `RegistryClient` — `GET {registry}/v2/`, разбор `WWW-Authenticate`, получение
  токена (`realm`, `service`, `scope`), повтор запроса;
- `RegistryManifest` — выбор `linux/arm64`: при `manifest.list` берётся элемент с
  `platform.architecture == "arm64"` и `os == "linux"`, иначе отказ с причиной;
- `BlobDownloader` — поток в файл, инкрементальный SHA-256, `.part`-файл,
  переименование только после совпадения digest.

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
список) — производная от `index.json`; при расхождении пересобирается.

### Список образов не спрашивает демон

`AppModel.loadImages()` читает `Store/index.json` первым; ответ демона
(`GET /images/json`) только дополняет список отметкой «есть в Docker». Кэш
`images.cache.json` перестаёт быть источником правды для списка и остаётся только
для совместимости до миграции (этап 5).

### Отмена

Отмена — это отмена `URLSession`-задачи и удаление `.part`-файлов текущего слоя.
Уже подтверждённые по digest блобы не трогаются: повтор продолжает с недостающих.

### Архитектура образа проверяется манифестом

Проверка через `GET /distribution/{name}/json` (`ensureImageRunsOnPhone`,
`AppModel.swift:2251`) при выключенном движке невозможна; после этой правки она и не
нужна — манифест уже получен при скачивании.

## Риски

| Риск | Что делаем |
|---|---|
| Приватные реестры с нестандартной авторизацией | поддерживаем `Basic`-challenge и Bearer-токен; при отказе — честный текст «требует авторизации», а не «движок не готов» |
| Размер хранилища и место на телефоне | перед скачиванием сверяем свободное место, при нехватке — отказ с числом свободных МБ (как `BootFailure.noSpace`) |
| Дубль между `Store/oci` и `docker-data.img` | до этапа 5 хранилище только растёт; место освобождает миграция, отдельная карточка `t_25c8f6ee` |
| Отмена на середине слоя | `.part`-файл + проверка digest только после полной записи; частичный файл не попадает в `blobs/` |
| Прокси и корпоративные сети | ошибки сети переводятся в человеческий текст; путей обхода прокси не добавляем |

## Проверка

- Юнит-тесты `RegistryClient` на зафиксированных ответах: `401`+токен, `manifest.list`
  с arm64 и без, `404`, обрыв соединения на середине слоя.
- Тест дедупликации: два манифеста с общим слоем → один файл.
- На устройстве: скачать `postgres:17` при остановленном движке, увидеть список с
  digest и размером, отменить на середине и повторить.
