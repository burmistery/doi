# Задачи

- [x] 1. Спека и §1.33/§2.29 `ui-requirements.md` записаны; `openspec validate` — valid.
- [x] 2. Проверены реальные ответы Docker Hub: `.data?page=N` (`page/pageSize/total`) и `/v2/search/repositories/?page=N` (`count/next/results`).
- [ ] 3. `dev`: постраничные `load`/`search` в `SteadCore/DockerHubCatalog.swift`, поля `page/hasMore/total` в результатах, тесты парсинга страниц и дедупликации; кэш первой страницы.
- [ ] 4. `dev`/UI: `EngineController` — `loadMoreCatalog(categoryID:)`, `loadMoreCatalogSearch()`, published `catalogHasMore`, `catalogLoadingMore`, `catalogMoreError`, `catalogSearchHasMore`, `catalogSearchLoadingMore`, `catalogSearchMoreError`.
- [ ] 5. `LibraryScreen`: сентинел в конце списка, автодогрузка категории и поиска, индикатор «Загружаю ещё…», ошибка + «Повторить», сброс при смене категории/запроса/refresh.
- [x] 6. `designer`: заметка о подгрузке в `docs/design/ui-concept.md` §5.7 и поясняющий комментарий в `stead-ui.html` перед `#s-library` (новых экранов/контролов нет, mockup-audit OK).
- [ ] 7. `./scripts/ios.sh build`, `./scripts/test.sh`, проверка на телефоне — прокрутка вниз показывает новые карточки.
