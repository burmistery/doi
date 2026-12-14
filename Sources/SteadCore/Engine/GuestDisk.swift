// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Судьба файлов среды: что снимает «Удалить распакованное» и что делать с
/// диском данных, если он есть, но не читается.
///
/// Правила появились после потери данных 13.12.2026: кнопка «Удалить
/// распакованное» снимала каталог `Guest` целиком, и вместе с `guest.img`
/// уходил `docker-data.img` — 64 ГиБ контейнеров, образов и томов владельца.
/// Вторая половина той же ошибки — тихая: при `allocatedSize == 0` диск данных
/// считался отсутствующим, удалялся и разворачивался из шаблона заново.
///
/// Отсюда два инварианта, которые держит этот файл:
///
/// 1. Сброс «распакованного» — это только производные файлы: rootfs из бандла и
///    штамп сборки. Диск данных неприкосновенен.
/// 2. Диск данных, у которого есть содержимое, но нет занятых блоков, — сбой
///    чтения, а не «пусто». Такой файл не удаляют и не пересоздают, а сообщают
///    об ошибке: иначе один неудачный `stat` стирает всё, что в нём лежало.
public enum GuestDisk {
    public static let diskFileName = "guest.img"
    public static let dataFileName = "docker-data.img"
    public static let stampFileName = "image.stamp"

    /// Что сброс «распакованного» снимает с диска.
    ///
    /// `guest.img.part` — недописанный образ от прерванной распаковки.
    public static let unpackedNames = [diskFileName, diskFileName + ".part", stampFileName]

    /// Что сброс не имеет права трогать, даже если попадёт в список выше.
    public static let protectedNames = [dataFileName]

    /// Состояние диска данных по его размерам.
    public enum State: Equatable {
        /// Диск на месте и занимает блоки — монтировать можно как есть.
        case ready
        /// Файла нет вовсе: это первый запуск, шаблон разворачивается.
        case missing
        /// Файл есть, но пуст (0 байт): недоделанная запись, содержимого нет.
        /// Заполняется на месте, без удаления.
        case empty
        /// Файл есть и с содержимым, но занятых блоков нет: сбой чтения.
        /// Не трогать, сообщить об ошибке.
        case unreadable
    }

    public enum Failure: Error, CustomStringConvertible, Equatable {
        case dataDiskUnreadable(String)

        public var description: String {
            switch self {
            case .dataDiskUnreadable(let path):
                return "диск данных \(path) есть, но его блоки не читаются — файл не тронут"
            }
        }
    }

    /// Почему явный сброс диска контейнеров не выполнен.
    public enum ResetFailure: Error, CustomStringConvertible, Equatable, LocalizedMessageError {
        case notConfirmed
        case engineRunning
        case dataDiskUnreadable(String)
        case removeFailed(String)

        public var message: LocalizedMessage {
            switch self {
            case .notConfirmed:
                return .text("containers.reset.error.confirm")
            case .engineRunning:
                return .text("containers.reset.error.running")
            case .dataDiskUnreadable(let path):
                return LocalizedMessage("containers.reset.error.unreadable", .text(path))
            case .removeFailed(let path):
                return LocalizedMessage("containers.reset.error.remove", .text(path))
            }
        }

        public var description: String { message.logText }
    }

    /// Явный сброс rw-слоя контейнеров: удаляет только `docker-data.img`.
    ///
    /// Отдельный вход, а не исключение из `protectedNames`: диск данных
    /// по-прежнему неприкосновенен для «Удалить распакованное». Здесь же
    /// требуются оба явных условия — подтверждение человека и остановленный
    /// движок, — иначе файл не трогается. Определения (`custom-services.json`,
    /// `bindings.json`, `ports.json`, `adopted-volumes.json`) и `Store/volumes`
    /// лежат вне каталога среды/диска и остаются на месте.
    ///
    /// Возвращает `true`, если файл был удалён, и `false`, если его уже нет:
    /// повторный сброс идемпотентен.
    @discardableResult
    public static func resetDataDisk(
        in directory: URL,
        confirmed: Bool,
        engineStopped: Bool,
        fileManager: FileManager = .default
    ) throws -> Bool {
        guard confirmed else { throw ResetFailure.notConfirmed }
        guard engineStopped else { throw ResetFailure.engineRunning }
        let url = directory.appendingPathComponent(dataFileName)
        guard fileManager.fileExists(atPath: url.path) else { return false }
        if state(of: url, fileManager: fileManager) == .unreadable {
            throw ResetFailure.dataDiskUnreadable(url.path)
        }
        do {
            try fileManager.removeItem(at: url)
            return true
        } catch {
            throw ResetFailure.removeFailed(url.path)
        }
    }

    /// Решение по размерам: логический размер и занятые блоки.
    ///
    /// Отдельная чистая функция, потому что именно она — место, где раньше
    /// принималось роковое «0 блоков значит пусто».
    public static func classify(logicalSize: Int64, allocatedSize: Int64) -> State {
        if logicalSize <= 0 && allocatedSize <= 0 { return .empty }
        if allocatedSize <= 0 { return .unreadable }
        return .ready
    }

    /// Решение по файлу на диске. Отсутствие файла — `.missing`; ошибка чтения
    /// атрибутов при существующем файле — `.unreadable`, то есть «не трогать».
    public static func state(of url: URL, fileManager: FileManager = .default) -> State {
        guard fileManager.fileExists(atPath: url.path) else { return .missing }
        guard let values = try? url.resourceValues(forKeys: [
            .fileSizeKey, .fileAllocatedSizeKey, .totalFileAllocatedSizeKey
        ]) else {
            return .unreadable
        }
        let logical = Int64(values.fileSize ?? 0)
        let allocated = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        return classify(logicalSize: logical, allocatedSize: allocated)
    }

    /// Снимает только распакованные файлы, перечисляя то, что удалось убрать.
    ///
    /// Диск данных остаётся на месте при любом раскладе: он отфильтрован по
    /// `protectedNames`, а не «по памяти вызывающего». Ошибки удаления не
    /// прерывают сброс — неубранный `guest.img` пересоберётся сам, а вот
    /// недосмотр в другую сторону стоил бы всех контейнеров.
    @discardableResult
    public static func resetUnpacked(
        in directory: URL,
        fileManager: FileManager = .default
    ) -> [String] {
        unpackedNames.filter { !protectedNames.contains($0) }.filter { name in
            let url = directory.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: url.path) else { return false }
            do {
                try fileManager.removeItem(at: url)
                return true
            } catch {
                return false
            }
        }
    }
}
