// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Гость сам сказал, что его ядро не получало процессор: `soft lockup`.
///
/// Запуск #110, 14.12, консоль гостя:
///
/// ```
/// 01:30:37 watchdog: BUG: soft lockup - CPU#1 stuck for 81s! [containerd]
/// 01:30:37 watchdog: BUG: soft lockup - CPU#0 stuck for 81s! [containerd]
/// ```
///
/// Два ядра сразу и одинаковое время — это не «тормоза» гостя, а остановка
/// **всего** движка: у нас `-accel tcg,thread=single`, оба vCPU живут в одном
/// потоке хоста, и когда этот поток не получает процессор (приложение
/// приостановлено системой, главный поток движка занят), встают оба. Ядро гостя
/// честно пишет об этом в watchdog.
///
/// Поэтому строка разбирается и попадает в журнал запусков названным дефектом,
/// а не тонет в хвосте консоли: по ней видно, был ли это `soft lockup` во время
/// загрузки образа (дефект) или гость стоял, пока приложение спало.
public struct GuestStall: Equatable, Sendable {
    /// Ядро гостя, которое стояло (`CPU#1` → 1).
    public var cpu: Int?
    /// Сколько секунд ядро не получало процессор — как сказало само ядро.
    public var seconds: Int?
    /// Кто именно стоял: `[containerd]`, `[kworker/0:2]`. Ядро печатает это в
    /// квадратных скобках в конце строки.
    public var process: String?
    /// Строка консоли как есть: она улика, её копируют в разбор.
    public var line: String

    public init(cpu: Int? = nil, seconds: Int? = nil, process: String? = nil, line: String) {
        self.cpu = cpu
        self.seconds = seconds
        self.process = process
        self.line = line
    }

    /// Строка журнала запусков: что стояло, сколько и кто.
    public var journalLine: String {
        var parts: [String] = []
        if let cpu { parts.append("CPU#\(cpu)") }
        if let seconds { parts.append("\(seconds) с") }
        if let process { parts.append("[\(process)]") }
        let what = parts.isEmpty ? line : parts.joined(separator: ", ")
        return "гость: soft lockup — \(what); ядро гостя не получало процессор"
    }

    /// Строка консоли — про `soft lockup` или про застой RCU: обе означают одно
    /// и то же (ядро не получало процессор), и обе приходят от watchdog.
    public static func stall(in line: String) -> GuestStall? {
        let text = line.lowercased()
        let isLockup = text.contains("soft lockup")
        let isRCUStall = text.contains("rcu") && text.contains("stall")
        guard isLockup || isRCUStall else { return nil }

        return GuestStall(
            cpu: number(after: "cpu#", in: line),
            seconds: number(after: "stuck for ", in: line) ?? number(after: "stall on cpu ", in: line),
            process: bracketed(in: line),
            line: line.trimmingCharacters(in: .whitespaces)
        )
    }

    /// Последний застой в хвосте консоли: свежая строка важнее прежних.
    public static func last(in lines: [String]) -> GuestStall? {
        for line in lines.reversed() {
            if let stall = stall(in: line) { return stall }
        }
        return nil
    }

    /// Число сразу после префикса (`CPU#1` → 1, `stuck for 81s` → 81).
    private static func number(after prefix: String, in line: String) -> Int? {
        let lower = line.lowercased()
        guard let range = lower.range(of: prefix) else { return nil }
        let tail = lower[range.upperBound...]
        let digits = tail.prefix { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return Int(digits)
    }

    /// Имя процесса в последних квадратных скобках строки.
    private static func bracketed(in line: String) -> String? {
        guard let close = line.lastIndex(of: "]") else { return nil }
        guard let open = line[line.startIndex..<close].lastIndex(of: "[") else { return nil }
        let name = line[line.index(after: open)..<close]
            .split(separator: ":")
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespaces)
        guard let name, !name.isEmpty else { return nil }
        return name
    }
}
