# Решения

- API Docker Hub (проверено запросами): `.data` категории принимает `?page=N`: `page`, `pageSize=30`, `total=22582`, в ответе 30 результатов на страницу; поиск `/v2/search/repositories/?query=…&page_size=50&page=N` отдаёт `count`, `next`, `results` (50 на страницу).
- `CatalogLoadResult`/`CatalogSearchResult` получают `page`, `hasMore`, `total` (дефолты сохраняют совместимость существующих вызовов и тестов). Категория `hasMore` — по `page * pageSize < total` (с учётом непустого сырого ответа), поиск — по `next != nil`/`count` и числу результатов.
- `EngineController` (движковая часть — `dev`):
  - `loadCatalog(categoryID:refresh:)`/`loadCatalog(category:)` грузят страницу 1 и сбрасывают накопленные страницы категории; `refresh: true` перезаписывает кэш страницы 1.
  - `loadMoreCatalog(categoryID:) async` запрашивает следующую страницу, дописывает только новые `reference` (дедуп) и обновляет `@Published var catalogHasMore: [String: Bool]`, `catalogLoadingMore: Bool`, `catalogMoreError: String?`.
  - `searchCatalog(query:refresh:)` грузит страницу 1 и сбрасывает страницу поиска; `loadMoreCatalogSearch() async` дописывает следующую страницу в `catalogSearchResults` без дублей, обновляет `catalogSearchHasMore`, `catalogSearchLoadingMore`, `catalogSearchMoreError`; при смене запроса/очистке старые ответы игнорируются по номеру последовательности.
  - Кэш остаётся для первой страницы и поиска; свежий кэш отдаёт `hasMore = true` для возможности догрузки из сети (лишний пустой запрос отсекается ответом Hub).
- UI (`LibraryScreen`):
  - В конце секции каталога (после карточек) сентинел: при `hasMore && !loadingMore && error == nil` и появлении на экране вызывает догрузку; показ `ProgressView` + «Загружаю ещё…».
  - При ошибке догрузки — строка `catalogMoreError` + кнопка «Повторить», уже загруженные карточки остаются.
  - Сортировка «официальные → pullCount → reference» применяется к показанному списку; новые страницы не удаляют и не переставляют уже показанные карточки выше (дописывание сохраняет порядок, если Hub уже отсортирован; при сортировке — стабильная вставка).
  - Догрузка работает только для реального списка Hub: не в «Только установленные», не для пустого поиска (популярные из кэша категорий).
- Дизайн новых элементов — стандартные компоненты Stead (`SteadFont.sub`, `ProgressView`, `SoftSmallButtonStyle`), без нового экрана; designer — короткая заметка в `ui-concept.md`/макете о подгрузке.
