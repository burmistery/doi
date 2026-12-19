# Решения

## Честное состояние
`AppItem.engineReady = controller.status.isReady`. `isRunning = row.isRunning && engineReady`, `isBusyPending = row.isPending && engineReady && row.stateLabel != "ошибка"`. `statusText` возвращает локализованные «Работает» / «Создаётся…» / «Не запустилось» / «Остановлено». Групповые бейджи и детали приложения используют тот же `AppItem`, поэтому зелёная точка и секция «Работают» не появляются при `.idle`/`.busy`/`.failed`.

## Меню «+»
Ошибка была в порядке overlay-модификаторов: подложка `Color.black.opacity(0.001)` стояла после `plusMenu` и лежала поверх него, забирая тапы. Подложка перенесена перед меню. Пустой буфер: `showToast("Буфер пуст")` (ToastView снизу). Непустой текст буфера и QR идут в `importRecipe`, ручной пункт открывает `.create(image: "", name: "")`.

## Локализация
iOS показывает выбор языка в «Настройки → Stead → Язык», если в Info.plist есть `CFBundleLocalizations = [ru, en]` и в бандле лежат `ru.lproj`/`en.lproj`. `CFBundleDevelopmentRegion = ru` — fallback русский. Ключи `Localizable.strings` — русские строки исходников; `en.lproj` содержит английские значения, `ru.lproj` пустой (значение = ключ). Строки-литералы SwiftUI `Text/Button/Label` локализуются системой; динамические строки и параметры компонентов вызывают `loc(_:)`/`loc(_:_:)` из `Localization.swift`. `App/Localization` — новый отслеживаемый каталог (не `App/Resources`, он в `.gitignore`); `scripts/ios.sh` копирует `.lproj` в `.app` после сборки и в `.ipa`.

## О программе
`DeviceModel.fullName` определяет модель по `utsname.machine` (таблица `iPhoneNN,N` → маркетинговое имя), fallback — `UIDevice.current.model`. Для кастомного имени устройства возвращает `<имя> (<модель>)`, для стандартного «iPhone» — только модель.
