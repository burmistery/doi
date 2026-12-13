// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Предложение скачать образ — то, что видит человек во вкладке «Образы».
///
/// Один образ — одна строка, даже если сервисов с ним пять: предложение
/// отвечает на вопрос «чего не хватает в госте», а не «у кого чего нет».
public struct ImageSuggestion: Identifiable, Equatable, Sendable {
    /// Ссылка на образ так, как её понимает docker (`nginx:alpine`).
    public var reference: String
    /// Первый сервис, которому этот образ нужен: остальные — то же самое.
    public var serviceTitle: String
    public var id: String { reference }

    public init(reference: String, serviceTitle: String) {
        self.reference = reference
        self.serviceTitle = serviceTitle
    }

    /// Строка опознаётся образом, а не сервисом: у двух сервисов с одним образом
    /// это одна и та же строка списка, и подпись второго не делает её другой.
    public static func == (lhs: ImageSuggestion, rhs: ImageSuggestion) -> Bool {
        lhs.reference == rhs.reference
    }
}

/// Пересчёт предложений скачать образ.
///
/// Ключевое решение: предложение — **производная от живого состояния**, а не
/// однажды случившееся событие. Сохраняемого флага «уже предлагали» нет и быть
/// не должно: иначе скачанный и снова удалённый образ не возвращался в список,
/// хотя контейнер его по-прежнему ждёт (`t_f41db789`, дефект 1).
///
/// Состояние здесь — две вещи, обе наблюдаемые:
/// - `present` — теги образов, которые демон подтвердил в последнем чтении
///   списка (или которые только что скачались);
/// - `downloading` — образы, которые качаются прямо сейчас.
///
/// Сервис без образа и без загрузки — единственный повод для предложения.
public enum ImageSuggestions {
    /// Сервис, которому нужен образ: ровно те три поля, которые участвуют в
    /// решении. Отдельный тип, чтобы правило не тянуло за собой весь каталог.
    public struct Service: Equatable, Sendable {
        public var id: String
        public var title: String
        public var reference: String

        public init(id: String, title: String, reference: String) {
            self.id = id
            self.title = title
            self.reference = reference
        }
    }

    /// Что предложить скачать.
    ///
    /// Порядок — как у сервисов в списке: человек ищет строку там же, где видел
    /// сервис. Дублей нет по построению (`seen`), а не по договорённости.
    public static func missing(
        services: [Service],
        present: Set<String>,
        downloading: Set<String> = []
    ) -> [ImageSuggestion] {
        var seen = Set<String>()
        var result: [ImageSuggestion] = []
        for service in services {
            let reference = service.reference
            guard !reference.isEmpty, !seen.contains(reference) else { continue }
            seen.insert(reference)
            guard !present.contains(reference), !downloading.contains(reference) else { continue }
            result.append(ImageSuggestion(reference: reference, serviceTitle: service.title))
        }
        return result
    }
}
