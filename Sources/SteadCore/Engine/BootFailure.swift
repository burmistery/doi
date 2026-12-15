// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Почему среда не поднялась — словами, которые можно показать сразу.
///
/// Владелец сформулировал требование дословно: «ошибки ловились сразу, и если
/// есть критичные ошибки, то запуск среды останавливался и писалось типа
/// перезапустите». До этой правки экран крутил «среда загружается · N с» дольше
/// десяти минут: `BootWatch` ждал пятнадцать минут до первого вердикта, а смерть
/// процесса движка и повреждённый образ не проверялись вовсе — снаружи «медленно»
/// и «умерло» выглядели одинаково.
///
/// Поэтому причина отказа — не строка в логе, а тип. По типу экран знает три
/// вещи: что случилось (``headline``), что делать (``advice``) и сырую деталь для
/// «Подробнее» (``detail``). Все перечисленные причины критичные: продолжать
/// ожидание бессмысленно, попытку надо останавливать.
public struct BootFailure: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// Поток движка завершился сам: `exit()` внутри QEMU, падение, сигнал.
        case engineExited(code: Int32?, signal: Int32?)
        /// Файла образа нет там, где его ждёт движок.
        case imageMissing(String)
        /// Файл образа есть, но пустой или огрызок недокачанной распаковки.
        case imageEmpty(String)
        /// Образ есть, но это не файловая система: испорченные байты.
        case imageCorrupt(String)
        /// Гость не смог импортировать образы с ro-диска (`ctr import` rc≠0).
        case imageImportFailed(String)
        /// Диск данных существует, но блоки не читаются.
        case dataDiskUnreadable(String)
        /// Свободного места меньше, чем нужно на распаковку и диски.
        case noSpace(freeMB: Int, neededMB: Int)
        /// QEMU не отвечает на управляющие команды (QMP) или не загрузился.
        case acceleratorUnavailable(String)
        /// Гость не смог смонтировать образ: отказ монтирования в логе.
        case mountFailed(String)
        /// Признаков прогресса нет дольше предела.
        case progressTimeout(seconds: Int)
        /// Загрузка не сдвинулась с этапа: движок жив и грузится, но встал.
        ///
        /// Отдельный род, а не ``progressTimeout``: слова разные. В запуске
        /// #118 отказ звучал «Docker упал», хотя демон не падал — гость ещё
        /// поднимал containerd. Экран и журнал обязаны называть этап.
        case stageTimeout(stage: BootStage, seconds: Int)
        /// Среда подавала признаки жизни, но так и не стала готова.
        case tookTooLong(seconds: Int)
        /// Не хватает памяти: прошлый подъём прерван системой (jetsam) или
        /// выбранная RAM гостя не помещается в бюджет приложения.
        case outOfMemory(peakMB: Int, guestMB: Int)
        /// Гость перезагрузился по кругу: стартов два и больше.
        case guestRebootLoop(starts: Int)
        /// Паника ядра гостя: строка паники как есть.
        case guestKernelPanic(String)
        /// Причину установить не удалось: остаётся хвост лога.
        case unknown(String)
    }

    public var kind: Kind
    /// Техническая деталь: строка лога, код выхода, путь. Живёт за «Подробнее»,
    /// но всегда попадает в журнал запуска — её можно показать и скопировать.
    public var detail: String?

    public init(kind: Kind, detail: String? = nil) {
        self.kind = kind
        self.detail = detail
    }

    /// Одна строка: что случилось. Без точки в конце — её ставит ``message``.
    ///
    /// Текст не собирается здесь: ядро не знает языка приложения, поэтому отдаёт
    /// ключ и аргументы (`LocalizedMessage`), а слова выбирает экран.
    public var headline: LocalizedMessage {
        switch kind {
        case .engineExited(let code, let signal):
            if let signal {
                return .number("boot.failure.process.signal", Int(signal))
            }
            if let code {
                return .number("boot.failure.process.code", Int(code))
            }
            return .text("boot.failure.process.exited")
        case .imageMissing:
            return .text("boot.failure.image.missing")
        case .imageEmpty:
            return .text("boot.failure.image.empty")
        case .imageCorrupt:
            return .text("boot.failure.image.corrupt")
        case .imageImportFailed:
            return .text("boot.failure.image.import")
        case .dataDiskUnreadable:
            return .text("boot.failure.data.disk")
        case .noSpace(let freeMB, let neededMB):
            return LocalizedMessage(
                "boot.failure.no.space",
                .number(freeMB),
                .number(neededMB)
            )
        case .acceleratorUnavailable:
            return .text("boot.failure.accelerator")
        case .mountFailed:
            return .text("boot.failure.mount")
        case .progressTimeout(let seconds):
            return LocalizedMessage("boot.failure.progress.timeout", .message(Self.duration(seconds)))
        case .stageTimeout(let stage, let seconds):
            return LocalizedMessage(
                "boot.failure.stage.timeout",
                .message(stage.title),
                .message(Self.duration(seconds))
            )
        case .tookTooLong(let seconds):
            return LocalizedMessage("boot.failure.too.long", .message(Self.duration(seconds)))
        case .outOfMemory(let peakMB, let guestMB):
            return LocalizedMessage(
                "boot.failure.out.of.memory",
                .number(peakMB),
                .number(guestMB)
            )
        case .guestRebootLoop(let starts):
            return LocalizedMessage("boot.failure.guest.reboot.loop", .number(starts))
        case .guestKernelPanic:
            return .text("boot.failure.kernel.panic")
        case .unknown:
            return .text("boot.failure.unknown")
        }
    }

    /// Что сделать человеку. Коротко и по делу: без этого текст ошибки — тупик.
    public var advice: LocalizedMessage {
        switch kind {
        case .engineExited, .acceleratorUnavailable, .mountFailed, .progressTimeout,
             .stageTimeout, .tookTooLong, .guestRebootLoop, .guestKernelPanic,
             .imageImportFailed:
            return .text("boot.advice.restart")
        case .imageMissing, .imageEmpty, .imageCorrupt:
            return .text("boot.advice.reset")
        case .dataDiskUnreadable:
            return .text("boot.advice.data.disk")
        case .noSpace:
            return .text("boot.advice.space")
        case .outOfMemory:
            return .text("boot.advice.restart")
        case .unknown:
            return .text("boot.advice.unknown")
        }
    }

    /// Чем закончился запуск для журнала.
    ///
    /// «Docker упал» — только когда движок действительно перестал быть: это
    /// единственная причина, по которой человек ищет падение. Всё остальное
    /// (сторож сдался, `dockerd` не ответил, образ не смонтировался) — запуск,
    /// который не доехал до готовности, и слова о нём другие: «Docker не
    /// поднялся». Иначе журнал называет падением то, что падением не было.
    public var endReason: RunEndReason {
        if case .engineExited = kind { return .crashed }
        return .notReady
    }

    /// Готовая строка для экрана и журнала: причина и совет одним сообщением.
    public var message: LocalizedMessage {
        LocalizedMessage("boot.failure.message", .message(headline), .message(advice))
    }

    private static func duration(_ seconds: Int) -> LocalizedMessage {
        if seconds % 60 == 0, seconds >= 60 {
            return .plural("boot.duration.minutes", count: seconds / 60)
        }
        return .number("boot.duration.seconds", seconds)
    }
}

/// Как завершился поток движка.
public enum EngineExit: Equatable, Sendable {
    case code(Int32)
    case signal(Int32)

    public var description: String {
        switch self {
        case .code(let value): return "код \(value)"
        case .signal(let value): return "сигнал \(value)"
        }
    }
}

/// Разбор лога движка и консоли гостя на известные отказы.
///
/// QEMU при фатальной ошибке вызывает `exit()` — процесс приложения исчезает без
/// крэш-лога, и единственный след остаётся в `qemu.log`. Поэтому причины
/// вытаскиваем из текста: и из живого лога (пока грузимся), и из прошлого
/// запуска (сразу после открытия приложения).
public enum EngineLogScan {
    /// Строка лога → причина отказа. `nil` — обычная строка загрузки.
    public static func failure(in line: String) -> BootFailure? {
        let text = line.lowercased()

        if text.contains("no space left on device") || text.contains("disk quota exceeded") {
            return BootFailure(kind: .noSpace(freeMB: 0, neededMB: 0), detail: line)
        }
        // Импорт образов с ro-диска упал в госте (`ctr import` rc≠0): причина
        // и вывод ctr — в самой строке, её показываем в «Подробнее».
        if text.contains("образы: ошибка импорта") {
            return BootFailure(kind: .imageImportFailed(line), detail: line)
        }
        // Паника из-за корня/образа — это по-прежнему повреждённый образ;
        // остальные паники (память, драйвер, чужой модуль) называем паникой
        // ядра, а не образом: с 14.12 консоль ядра больше не подавлена.
        if text.contains("kernel panic") {
            if text.contains("unable to mount root") || text.contains("vfs:") {
                return BootFailure(kind: .imageCorrupt(path(from: line)), detail: line)
            }
            return BootFailure(kind: .guestKernelPanic(line), detail: line)
        }
        if text.contains("unable to mount root")
            || text.contains("vfs: cannot open root") || text.contains("bad magic")
            || text.contains("invalid or unsupported") || text.contains("unknown image format")
            || text.contains("input/output error") || text.contains("i/o error")
            || text.contains("corrupted") {
            return BootFailure(kind: .imageCorrupt(path(from: line)), detail: line)
        }
        if text.contains("no such file or directory") || text.contains("does not exist") {
            if text.contains(".img") {
                return BootFailure(kind: .imageMissing(path(from: line)), detail: line)
            }
        }
        if text.contains("not a directory") || text.contains("is a directory") {
            return BootFailure(kind: .imageCorrupt(path(from: line)), detail: line)
        }
        // Акселератор и монитор проверяем раньше прав доступа: строка
        // «KVM: not available: permission denied» — про движок, а не про образ.
        if text.contains("kvm") && (text.contains("unavailable") || text.contains("permission")
            || text.contains("error") || text.contains("not available")) {
            return BootFailure(kind: .acceleratorUnavailable("KVM"), detail: line)
        }
        if (text.contains("qmp") || text.contains("connection refused") || text.contains("monitor not"))
            && (text.contains("error") || text.contains("refused") || text.contains("unavailable")
                || text.contains("not") || text.contains("connection")) {
            return BootFailure(kind: .acceleratorUnavailable("QMP"), detail: line)
        }
        if text.contains("permission denied") || text.contains("lockfile")
            || text.contains("failed to lock") || text.contains("could not get write") {
            return BootFailure(kind: .mountFailed(path(from: line)), detail: line)
        }
        return nil
    }

    /// Первая (с конца) известная причина в хвосте лога: последняя строка важнее
    /// предыдущих. `lines` — уже прочитанные строки в порядке файла.
    public static func firstFailure(in lines: [String]) -> BootFailure? {
        for line in lines.reversed() where !line.isEmpty {
            if let failure = failure(in: line) { return failure }
        }
        return nil
    }

    /// Путь из строки вида `Could not open '/path/to/guest.img': …`.
    /// Без путей в сообщении остаётся имя файла из середины строки.
    private static func path(from line: String) -> String {
        if let start = line.firstIndex(where: { $0 == "/" }) {
            let tail = line[start...]
            let stop = tail.firstIndex(where: { $0 == ":" || $0 == "'" || $0 == "\"" || $0 == " " })
            let end = stop ?? tail.endIndex
            let candidate = String(tail[tail.startIndex..<end])
            if candidate.count > 1 { return candidate }
        }
        if let range = line.range(of: "[A-Za-z0-9_.-]+\\.img", options: .regularExpression) {
            return String(line[range])
        }
        return line
    }
}

/// Проверки «до запуска»: файл на месте, он не пустой, он похож на файловую
/// систему, места хватает.
///
/// Это не паранойя, а единственный способ показать причину: QEMU при плохом
/// образе вызывает `exit()` и уносит с собой всё приложение. Проверка перед
/// стартом — то место, где отказ ещё можно объяснить словами на экране.
public enum GuestImageCheck {
    /// Магия ext4 в суперблоке (`s_magic` = 0xEF53, little-endian).
    public static let ext4Magic: [UInt8] = [0x53, 0xEF]
    /// Смещение суперблока ext4 от начала файловой системы.
    public static let superblockOffset = 1024
    /// Смещение `s_magic` внутри суперблока.
    public static let magicOffsetInSuperblock = 56
    /// Меньше этого образ среды быть не может (2 ГиБ rootfs, сжатый — сотни МБ).
    public static let minimumImageSize: UInt64 = 32 << 20

    public struct Snapshot: Equatable, Sendable {
        public var path: String
        public var exists: Bool
        public var logicalSize: UInt64
        /// Первые 1088 байт файла: нужно для проверки магии, больше не требуется.
        public var header: Data?

        public init(path: String, exists: Bool, logicalSize: UInt64, header: Data? = nil) {
            self.path = path
            self.exists = exists
            self.logicalSize = logicalSize
            self.header = header
        }
    }

    /// `nil` — образ годится для запуска.
    public static func failure(for snapshot: Snapshot) -> BootFailure? {
        guard snapshot.exists else {
            return BootFailure(kind: .imageMissing(snapshot.path))
        }
        guard snapshot.logicalSize >= minimumImageSize else {
            return BootFailure(
                kind: .imageEmpty(snapshot.path),
                detail: "размер \(snapshot.logicalSize) байт"
            )
        }
        if let header = snapshot.header, header.count >= superblockOffset + magicOffsetInSuperblock + 2 {
            let start = superblockOffset + magicOffsetInSuperblock
            let magic = Array(header[start..<(start + 2)])
            if magic != ext4Magic {
                let shown = magic.map { String(format: "%02X", $0) }.joined()
                return BootFailure(
                    kind: .imageCorrupt(snapshot.path),
                    detail: "ожидалась файловая система ext4, в суперблоке \(shown)"
                )
            }
        }
        return nil
    }

    /// Место под распаковку: если свободных байт меньше `needed`, запуск
    /// прекращаем сразу. Полураспакованный образ на полном телефоне — это
    /// `No space left on device` через десять минут, а не понятная причина.
    public static func spaceFailure(freeBytes: Int64, neededBytes: Int64) -> BootFailure? {
        guard freeBytes < neededBytes else { return nil }
        return BootFailure(
            kind: .noSpace(
                freeMB: Int(freeBytes / 1_000_000),
                neededMB: Int(neededBytes / 1_000_000)
            )
        )
    }

    /// Сколько места нужно на распаковку при данных размерах файлов среды.
    /// Образ среды пишется целиком (2 ГиБ), диск данных — разреженный и
    /// занимает только занятые участки, поэтому в расчёт идёт малая доля.
    public static func spaceNeeded(imageBytes: UInt64, dataDiskUsedBytes: UInt64) -> Int64 {
        Int64(imageBytes) + Int64(dataDiskUsedBytes) / 4
    }
}
