// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что с образом, нужным для запуска контейнера, прямо сейчас.
///
/// Запуск не должен называть «не удалось запустить» то, что ещё готовится:
/// пока образ качается из реестра или подключается в Docker, карточка обязана
/// говорить о подготовке образа, а запуск — повториться сам после готовности.
public enum ImagePreparation: Equatable, Sendable {
    /// Образ уже в Docker — можно создавать контейнер.
    case ready
    /// Образ качается из реестра в хранилище iPhone.
    case downloading
    /// Образ импортируется в Docker (или подключается гостём из `oci.iso` при
    /// подъёме среды).
    case importing
    /// Образа в Docker нет, и никто его не готовит.
    case missing

    /// Идёт ли подготовка образа: запуск ждёт, а не падает.
    public var isPreparing: Bool {
        self == .downloading || self == .importing
    }

    /// Строка состояния на карточке, пока идёт подготовка.
    public var phase: LocalizedMessage? {
        switch self {
        case .downloading: return .text("status.downloading.image")
        case .importing: return .text("status.preparing.image")
        case .ready, .missing: return nil
        }
    }
}

/// Правила «что с образом» без приложения и движка: проверяются на Linux.
public enum ImagePreparationRules {
    /// Состояние образа по тому, что знают демон, хранилище и текущие задачи.
    ///
    /// Порядок важен: ответ демона — первый источник правды; затем идущая
    /// загрузка; затем идущий импорт. Образ, скачанный в хранилище, пока среда
    /// ещё поднимается, тоже «подключается»: гость подключает его из
    /// `oci.iso`. После ответа dockerd образы могут ещё импортироваться фоном
    /// (`backgroundImport`) — тогда запуск контейнера ждёт, а не падает с
    /// «нет образа».
    public static func state(
        reference: String,
        engine: Set<String>,
        stored: Set<String>,
        downloading: Bool,
        importing: Bool,
        engineReady: Bool,
        backgroundImport: Bool = false
    ) -> ImagePreparation {
        let wanted = ImageName.key(reference)
        if engine.contains(where: { ImageName.key($0) == wanted }) { return .ready }
        if downloading { return .downloading }
        if importing { return .importing }
        if stored.contains(where: { ImageName.key($0) == wanted }),
           !engineReady || backgroundImport {
            return .importing
        }
        return .missing
    }
}
