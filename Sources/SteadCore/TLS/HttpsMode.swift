// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Настройка «HTTPS для контейнеров»: порт прокси, адреса и что показать
/// пользователю, если доверия нет.
///
/// Здесь только правила. Сам HTTPS-прокси и Keychain живут в приложении, а
/// решение — какой порт занять, по какому адресу открывать и как объяснить
/// ошибку — записано тут и проверяется тестами.
public enum HttpsMode {
    /// Ключ в `UserDefaults`: по умолчанию HTTPS выключен.
    public static let defaultsKey = "https.containers.enabled"

    /// HTTPS-порт ставится рядом с http-портом контейнера: `8080 → 28080`.
    /// Так адрес контейнера остаётся узнаваемым и не зависит от порядка
    /// запуска. Если номер не помещается в диапазон, берём первый свободный
    /// после `fallbackBase`.
    public static let portOffset = 20_000
    public static let fallbackBase = 40_000
    public static let searchSpan = 200

    /// Порт HTTPS-прокси для контейнера с опубликованным http-портом.
    /// `nil` — свободного номера нет (тогда честно говорим, что не вышло).
    public static func httpsPort(for hostPort: Int, taken: Set<Int>) -> Int? {
        guard hostPort > 0, hostPort <= 65_535 else { return nil }
        let mirrored = hostPort + portOffset
        if mirrored <= 65_535, !taken.contains(mirrored) { return mirrored }
        let limit = min(fallbackBase + searchSpan, 65_535)
        var port = fallbackBase
        while port <= limit {
            if !taken.contains(port) { return port }
            port += 1
        }
        return nil
    }

    public static func loopback(port: Int) -> String {
        "https://127.0.0.1:\(port)"
    }

    /// Адрес для другого устройства: `<ip телефона>:<порт>`.
    public static func external(port: Int, host: String?) -> String {
        guard let host, !host.isEmpty else { return loopback(port: port) }
        return "https://\(host):\(port)"
    }

    /// Что вернула проверка доверия.
    public enum Probe: Equatable, Sendable {
        /// TLS-соединение прошло: сертификату доверяют.
        case trusted
        /// iOS увидела сертификат, но не доверяет ему — профиль не установлен
        /// или не включено «Полное доверие».
        case certificateUntrusted
        /// Прокси не слушает: HTTPS выключен или контейнер не запущен.
        case proxyDown
        /// Что-то другое; текст ошибки — для журнала, не для экрана.
        case failed(String)
    }

    /// Разбор кода ошибки `URLSession`.
    public static func probe(errorCode: Int?) -> Probe {
        guard let errorCode else { return .trusted }
        switch errorCode {
        case -1202, -1203, -1205, -1206:
            return .certificateUntrusted
        case -1001, -1004, -1005, -1009:
            return .proxyDown
        default:
            return .failed("код \(errorCode)")
        }
    }

    /// Что сказать под кнопкой «Проверить». `nil` — всё хорошо, объяснять нечего.
    public static func guidance(_ probe: Probe) -> String? {
        switch probe {
        case .trusted:
            return nil
        case .certificateUntrusted:
            return """
            Сертификату не доверяют. Установите профиль Stead и включите \
            «Полное доверие»: Настройки → Основные → VPN и управление устройством → \
            профиль Stead → Сертификат → «Полное доверие».
            """
        case .proxyDown:
            return """
            HTTPS-прокси не отвечает: проверьте, что переключатель включён и \
            контейнер запущен. Контейнеры работают, только пока Stead открыт.
            """
        case .failed:
            return "Проверка не удалась. Подробности — в журнале Stead."
        }
    }

    /// Честный текст на экране: что это за сертификат и для чего он.
    public static let honestyText = """
    Сертификат подписан вашим локальным CA. Он действует только для ваших \
    контейнеров: ни один браузер за пределами этих устройств ему не поверит.
    """

    /// Три шага установки. Ровно три: больше на экране не читают.
    public static let installSteps = [
        "Нажмите «Установить профиль» и разрешите загрузку.",
        "Настройки → Основные → VPN и управление устройством → профиль Stead → Установить.",
        "Откройте тот же профиль ещё раз и включите «Полное доверие» для сертификата.",
    ]

    /// Инструкция для второго устройства.
    public static let otherDeviceText = """
    Чтобы открыть контейнер с другого устройства, установите на нём этот же \
    профиль и включите «Полное доверие». Профиль можно передать через AirDrop \
    или сохранить в Файлы.
    """
}
