# registry-accounts-icons

## ADDED Requirements

### Requirement: Сохранённые входы в реестры
Приложение MUST хранить логин и токен реестра в Keychain (service
`dev.stead.app.registry`, account = канонический хост) и MUST отдавать
список сохранённых реестров без токена.

#### Scenario: Список без секретов
- **WHEN** в Keychain сохранены Docker Hub и `ghcr.io`
- **THEN** `registryAccounts` содержит `host`, `login`, `maskedToken`,
  `isDockerHub`, `allowInsecure`; Docker Hub идёт первым, токена в списке нет.

#### Scenario: Проверка и сохранение
- **WHEN** пользователь сохраняет вход в `ghcr.io` с неверным токеном
- **THEN** `saveRegistryCredential` возвращает «Неверный логин или токен» и
  запись не сохраняется; с верным — возвращает `nil`, пишет в Keychain и
  обновляет `registryAccounts`.

#### Scenario: Удаление
- **WHEN** пользователь удаляет вход для реестра
- **THEN** `removeRegistryCredential` удаляет запись из Keychain и список
  обновляется; отсутствие записи не ошибка.

### Requirement: Ошибка входа доходит до UI отдельным признаком
`EngineController.downloadImage` MUST заполнять `registrySignIn` с
`registry`, `displayHost`, `title`, `message`, `isDockerHub`, если
`RegistryError.needsRegistrySignIn` истинно.

#### Scenario: Закрытый образ без входа
- **WHEN** скачивание получает 401 от реестра
- **THEN** `operationError` содержит текст ошибки, а `registrySignIn.title` —
  «Войти в Docker Hub» или «Войти в реестр».

#### Scenario: Лимит Docker Hub
- **WHEN** анонимное скачивание с Docker Hub получает 429
- **THEN** `registrySignIn` заполнен с `isDockerHub=true` и заголовком
  «Войти в Docker Hub».

### Requirement: http для локальных реестров и «Без TLS»
`RegistryClient` MUST использовать http для локальных и приватных адресов
(`localhost`, `127.0.0.1`, `*.local`, `10.*`, `192.168.*`,
`172.16–31.*`), а также при явном переключателе «Без TLS».

#### Scenario: Локальный реестр
- **WHEN** ссылка `localhost:5000/team/app:1.0`
- **THEN** все запросы к реестру идут на `http://localhost:5000/v2/...`.

#### Scenario: Явный переключатель
- **WHEN** сохранён вход в `registry.example.test:5000` с `allowInsecure=true`
- **THEN** запросы идут по `http://registry.example.test:5000/v2/...`.

#### Scenario: Пользовательский реестр
- **WHEN** ссылка `ghcr.io/team/app:1.0` или `host:5000/app:1`
- **THEN** `RegistryReference.parse` выделяет хост, репозиторий и тег и образ
  скачивается.

### Requirement: Альтернативные иконки приложения
`Info.template.plist` MUST содержать `CFBundleAlternateIcons` в `CFBundleIcons`
и `CFBundleIcons~ipad` с единственным вариантом `SteadFirst`, а `xtool.yml`
MUST включать 4 его PNG-файла; основная иконка `AppIcon` MUST собираться из
финального SVG `docs/design/app-icons/final/icon-a-cosmos-gold.svg`, старые
варианты `SteadDark`, `SteadLight`, `SteadNeon` в первую версию не входят.

#### Scenario: Вариант в plist и ресурсах
- **WHEN** приложение собрано
- **THEN** в Info.plist обеих платформ есть вариант `SteadFirst` с
  `CFBundleIconFiles` (`SteadFirst60x60`, `SteadFirst76x76`,
  `SteadFirst83.5x83.5`), в `.app` лежат 4 PNG основной иконки и 4 PNG
  `SteadFirst`, а старых ключей нет.

#### Scenario: Чистая копия без PNG
- **WHEN** в `App/Resources` нет PNG вариантов
- **THEN** сборка сама рендерит их `scripts/make-appicon.sh` из
  `docs/design/app-icons/*.svg` без ошибок.
