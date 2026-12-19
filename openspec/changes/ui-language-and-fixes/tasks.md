# Задачи

- [x] 1. Спека и требования (§1.30, §2.28), change `ui-language-and-fixes`.
- [x] 2. Честное состояние приложений: `AppItem.engineReady` в `AppsScreen`, `GroupFolderView`, `GroupsScreen`, `AppDetailScreen`.
- [x] 3. Меню «+»: подложка под меню; клик по «Сканировать QR», «Из буфера», «Вручную» работает; пустой буфер — toast «Буфер пуст».
- [x] 4. Локализация: `Localization.swift`, `App/Localization/{ru,en}.lproj/{Localizable,InfoPlist}.strings`, локализация компонентов и динамических строк, `DeviceModel.fullName` в «О программе».
- [x] 5. Бэкенд-обвязка (dev `f9ff3f7`): `CFBundleDevelopmentRegion`/`CFBundleLocalizations`, копирование `.lproj` в `.app` и `.ipa`.
- [x] 6. Обновить макет (`designer`): строка «Устройство» в «О программе», заметка о языках в `ui-concept.md` (коммит `0232e10`).
- [x] 7. `./scripts/ios.sh build`, `./scripts/test.sh`, `openspec validate`, коммит и push в `develop`.
