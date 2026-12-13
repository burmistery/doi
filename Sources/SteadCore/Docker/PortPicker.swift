// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Подбор порта на телефоне — только арифметика, без запросов к движку.
///
/// Раньше на каждое нажатие в поле порта приложение спрашивало у демона список
/// контейнеров (запрос через сеть гостя), и на «80» это выглядело как «слишком
/// долго ищет свободные порты». Здесь занятость приходит готовым множеством из
/// снимка контейнеров: ответ — единицы микросекунд, и его видно сразу.
///
/// Правило владельца (14.12): номер ниже 1024 на телефоне не выдаётся никогда —
/// там порты системы, а привилегии приложению недоступны. Поэтому «80» — это
/// порт **внутри контейнера**, а на устройстве ему достаётся первый свободный от
/// 1024 и выше. Номер выше порога уважаем как есть, а занятый получает
/// следующий свободный (`8080` занят → `8081`).
public enum PortPicker {
    /// Порты, которые вообще можно публиковать.
    public static let validPorts = 1...65_535

    /// Порог телефона: ниже него порт не достаётся сервису ни при каком вводе.
    public static let deviceFloor = 1024

    /// Сколько номеров пробуем выше занятого, прежде чем взять далёкий порт.
    /// Предел нужен, чтобы полностью забитый отрезок отвечал мгновенно.
    public static let probeSpan = 100

    /// Порты, которые держит сам процесс приложения, а не контейнер:
    /// `hostfwd` Docker API в гостя, API демона в loopback приложения и
    /// QMP-монитор движка (`shim.c`: `monitor_port = docker_port + 1`).
    /// Значения — источник правды для `QEMUEngineHost` и `AppModel`.
    public static let guestDockerAPI = 2375
    public static let appDockerAPI = 23_750
    public static let qmpMonitor = appDockerAPI + 1
    public static let appReservedPorts: Set<Int> = [guestDockerAPI, appDockerAPI, qmpMonitor]

    /// Порт на устройстве для сервиса, который хочет `preferred`.
    ///
    /// 1. `preferred < 1024` — наименьший свободный от 1024 и выше;
    /// 2. `preferred >= 1024` и свободен — он же, ввод не подменяем;
    /// 3. занят — `preferred+1`, `preferred+2` … до первого свободного, но не
    ///    дальше `probeSpan` шагов: `nil` значит «рядом свободного нет».
    public static func devicePort(preferred: Int, taken: Set<Int>) -> Int? {
        if preferred < deviceFloor {
            // Ниже порога номер не значит ничего: ищем от самого порога вверх.
            var port = deviceFloor
            while port <= validPorts.upperBound {
                if taken.contains(port) {
                    port += 1
                    continue
                }
                return port
            }
            return nil
        }
        if !taken.contains(preferred) { return preferred }
        let limit = min(preferred + probeSpan, validPorts.upperBound)
        var port = preferred + 1
        while port <= limit {
            if taken.contains(port) {
                port += 1
                continue
            }
            return port
        }
        return nil
    }

    /// Занятые порты устройства одним множеством: опубликованные порты
    /// работающих контейнеров, закреплённые порты наших сервисов (кроме своего —
    /// сервис перезапускают на том же номере) и порты самого приложения.
    ///
    /// Считается по кэшу в памяти, без запроса к демону: это и есть ответ
    /// «меньше 100 мс» на ввод порта.
    public static func occupied(
        containers: [ContainerSummary],
        services: [String: Int] = [:],
        ignoring serviceID: String? = nil,
        extra: Set<Int> = []
    ) -> Set<Int> {
        PortOccupancy(
            containers: containers,
            claims: services.map {
                PortOccupancy.Claim(serviceID: $0.key, title: $0.key, port: $0.value)
            },
            ignoring: serviceID,
            extra: extra
        ).occupiedPorts
    }

    /// Готовый порт для публикации: правило выше, а если рядом всё занято —
    /// первый свободный из пула 8000–9999, затем вверх до 60 000. Ниже порога
    /// телефона не возвращается ни при каком раскладе.
    public static func choose(preferred: Int, taken: Set<Int>) -> Int {
        if let port = devicePort(preferred: preferred, taken: taken) { return port }
        for port in 8000...9999 where !taken.contains(port) {
            return port
        }
        var port = 10_000
        while taken.contains(port) && port < 60_000 { port += 1 }
        return port
    }

    /// То же, но занятость собирается из снимка контейнеров и настроек сервисов.
    public static func choose(
        preferred: Int,
        containers: [ContainerSummary],
        services: [String: Int] = [:],
        ignoring serviceID: String? = nil,
        extra: Set<Int> = []
    ) -> Int {
        choose(
            preferred: preferred,
            taken: occupied(
                containers: containers,
                services: services,
                ignoring: serviceID,
                extra: extra
            )
        )
    }
}
