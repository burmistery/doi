# Задачи

- [x] 1. Спека и §1.33/§2.29 `ui-requirements.md` записаны; `openspec validate` — valid.
- [x] 2. Проверены реальные ответы Docker Hub: `.data?page=N` (`page/pageSize/total`) и `/v2/search/repositories/?page=N` (`count/next/results`).
- [x] 3. `dev` (`cca318c`): постраничные `load`/`search` в `SteadCore/DockerHubCatalog.swift`, `page/hasMore/total` в результатах, `CatalogPaging.merge`, тесты парсинга страниц и дедупликации; кэш первой страницы.
- [x] 4. `dev` (`cca318c`): `EngineController` — `loadMoreCatalog(categoryID:)`, `loadMoreCatalogSearch()`, published `catalogHasMore`, `catalogLoadingMore`, `catalogMoreError`, `catalogSearchHasMore`, `catalogSearchLoadingMore`, `catalogSearchMoreError`.
- [x] 5. `LibraryScreen`: сентинел в конце `LazyVStack`, автодогрузка категории и поиска, индикатор «Загружаю ещё…», ошибка + «Повторить», сброс при смене категории/запроса/refresh; строки en-локализации добавлены.
- [x] 6. `designer`: заметка о подгрузке в `docs/design/ui-concept.md` §5.7 и поясняющий комментарий в `stead-ui.html` перед `#s-library` (новых экранов/контролов нет, mockup-audit OK).
- [x] 8. `LibraryScreen`: мгновенная реакция поиска (старые результаты скрываются сразу, «Ищу на Docker Hub…», запрос после debounce 350 мс), постепенная подгрузка по одной странице через `onScrollGeometryChange` (без автоподряда), сортировка по популярности `pullCount` по умолчанию.
- [ ] 7. Проверка: чистая `./scripts/ios.sh build` — зелёная (в `LibraryScreen` предупреждений нет; остаются старые warning в `LocalVolumes.swift`/`DeviceModel.swift` — зона `dev`), `./scripts/test.sh` — 98/98; на телефоне — прокрутка вниз показывает новые карточки и не дублирует их.
