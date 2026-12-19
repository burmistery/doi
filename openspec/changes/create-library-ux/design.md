# Дизайн: создание, поиск, группы, расширенные настройки

- Создание: `ContainerFormScreen.submit()` сразу вызывает `createContainer`
  (локальная запись `pending`), затем `downloadImage`, если образа нет;
  список «Приложения» обновляется через `@Published localContainers`.
- Поиск: `LibraryScreen` совмещает кэш/`searchCatalog` (Hub) и
  `controller.imageRows` (установленные); дедупликация с приоритетом Hub;
  fallback-карточка только при отсутствии обоих.
- Рецепт: `RecipeText.make` кодирует `ContainerRecipe` в компактный `stead1:`
  через `encodeCompact()`; импорт в `EngineController.importRecipe` уже
  принимает этот формат.
- Расширенные настройки: `ContainerFormScreen` хранит `[AdvItem]` (опция,
  значение, второе значение); меню показывает доступные опции; одноразовые
  скрываются после добавления; строки удаляются свайпом (кастомный
  `SwipeDeleteRow`); `parseSettings` собирает значения из `advItems`.
- Парсер `docker run` (`DockerRunParser`): токенизация с кавычками, разбор
  `run`, флагов и образа в `ParsedRun`, заполнение формы и `advItems`.
