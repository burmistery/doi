// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import Observation
import SteadCore

/// Текущий каталог строк и язык — одно значение на процесс.
///
/// Функция `L("settings.title")` нужна не только вьюхам: тексты собирают и
/// модель (`AppModel`), и слои ниже, в том числе не на главном акторе.
/// Поэтому хранилище — потокобезопасный класс с замком, а не `@MainActor`
/// состояние: читать строку можно откуда угодно, менять язык — только через
/// ``Localization`` на главном акторе.
final class LocalizationStore: @unchecked Sendable {
    static let shared = LocalizationStore()

    private let lock = NSLock()
    private var catalog = StringsCatalog.bundled()
    private var language = StringsCatalog.sourceLanguage

    /// Язык, на котором сейчас собираются строки.
    var currentLanguage: String {
        lock.lock(); defer { lock.unlock() }
        return language
    }

    var strings: StringsCatalog {
        lock.lock(); defer { lock.unlock() }
        return catalog
    }

    func install(catalog: StringsCatalog) {
        lock.lock(); defer { lock.unlock() }
        self.catalog = catalog
    }

    func set(language: String) {
        lock.lock(); defer { lock.unlock() }
        guard catalog.languages.contains(language) || language == StringsCatalog.sourceLanguage else { return }
        self.language = language
    }

    func text(_ key: String) -> String {
        lock.lock()
        let catalog = self.catalog
        let language = self.language
        lock.unlock()
        return catalog.text(key, language: language)
    }

    func format(_ key: String, _ arguments: [Any]) -> String {
        lock.lock()
        let catalog = self.catalog
        let language = self.language
        lock.unlock()
        return catalog.format(key, language: language, arguments: arguments)
    }

    func plural(_ base: String, count: Int) -> String {
        lock.lock()
        let catalog = self.catalog
        let language = self.language
        lock.unlock()
        return catalog.plural(base, count: count, language: language)
    }
}

/// Строка интерфейса по ключу каталога.
///
/// Заменить литерал на `L("ключ")` — вся работа по выносу строк. Ключ, которого
/// нет в каталоге, показывается как есть: опечатку видно сразу и в приложении,
/// и в тесте.
func L(_ key: String) -> String {
    LocalizationStore.shared.text(key)
}

/// Строка с подстановками: `L("resources.memory.value", 2048)`.
///
/// Аргумент — `Any`, а не `CVarArg`: в шаблон часто уходит ошибка (`Error`),
/// а не число и не строка, и `CVarArg` заставлял бы оборачивать её в
/// `String(describing:)` на каждом вызове. Печатается так же, как печатала
/// прежняя склейка `"… \(x) …"`.
func L(_ key: String, _ arguments: Any...) -> String {
    LocalizationStore.shared.format(key, arguments)
}

/// Форма множественного числа: `LP("resources.cores", count: cpus)`.
///
/// Возвращает уже подставленную строку, потому что «3 ядра» и «3 cores» —
/// разные шаблоны, а не одно число в двух местах.
func LP(_ base: String, count: Int) -> String {
    let template = LocalizationStore.shared.plural(base, count: count)
    return StringsCatalog.substitute(template, arguments: [count])
}

/// Выбранный язык и его применение к каталогу.
///
/// Экран настроек пишет сюда выбор, приложение наблюдает `generation` и
/// пересобирает дерево вьюх — так язык меняется без перезапуска.
@MainActor
@Observable
final class Localization {
    static let preferenceKey = "steadLanguage"

    /// Выбор пользователя: «как в системе» или конкретный язык.
    var preference: AppLanguage {
        didSet { apply() }
    }

    /// Язык, на котором приложение говорит сейчас (код каталога).
    private(set) var language: String

    /// Счётчик смен языка: на него вешается `.id(...)`, чтобы тексты
    /// пересобрались целиком, а не ждали, пока вьюха перерисуется сама.
    private(set) var generation = 0

    private let defaults: UserDefaults
    private let systemLanguages: @MainActor () -> [String]

    init(
        defaults: UserDefaults = .standard,
        systemLanguages: @escaping @MainActor () -> [String] = { Locale.preferredLanguages }
    ) {
        self.defaults = defaults
        self.systemLanguages = systemLanguages
        let stored = defaults.string(forKey: Self.preferenceKey)
        let preference = stored.flatMap(AppLanguage.init(rawValue:)) ?? .system
        self.preference = preference
        self.language = StringsCatalog.sourceLanguage
        apply(announce: false)
    }

    /// Языки, между которыми можно выбирать: «как в системе» + языки каталога.
    var options: [AppLanguage] {
        let catalog = LocalizationStore.shared.strings
        var result: [AppLanguage] = [.system]
        for code in catalog.languages {
            if let known = AppLanguage(rawValue: code) { result.append(known) }
        }
        return result
    }

    /// Название языка для строки переключателя — всегда на текущем языке
    /// интерфейса, чтобы список не выглядел наполовину переведённым.
    func title(for option: AppLanguage) -> String { L(option.titleKey) }

    private func apply(announce: Bool = true) {
        let catalog = LocalizationStore.shared.strings
        let resolved = LanguageResolver.resolve(
            preference: preference,
            systemLanguages: systemLanguages(),
            available: catalog.languages
        )
        LocalizationStore.shared.set(language: resolved)
        defaults.set(preference.rawValue, forKey: Self.preferenceKey)
        if announce {
            language = resolved
            generation += 1
        } else {
            language = resolved
        }
    }
}
