// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Счётчик стартов гостя по консоли.
///
/// Запуск #126 (14.12) показал, что «повторная попытка» и цикл перезагрузки
/// выглядят в журнале одинаково: гость успевал несколько раз начать загрузку,
/// а сторож ждал три минуты и объявлял «нет прогресса». Поэтому строки начала
/// загрузки ядра (`Booting Linux on physical CPU`, `Linux version …`) и OpenRC
/// (`OpenRC … is starting up`) считаются здесь, а не читаются глазами.
///
/// В одной загрузке ядро печатает несколько строк-маркеров, а потом OpenRC
/// печатает свой: это один старт, а не три. Поэтому маркеры одной загрузки
/// схлопываются: первая строка ядра считает старт, следующие строки ядра и
/// первый старт OpenRC до следующей загрузки относятся к тому же старту.
public struct GuestBoots: Equatable, Sendable {
    /// Замеченный старт гостя: номер (с единицы) и строка-улика.
    public struct Start: Equatable, Sendable {
        public var index: Int
        public var line: String

        public init(index: Int, line: String) {
            self.index = index
            self.line = line
        }
    }

    /// Сколько раз гость начинал загрузку. Ноль — маркеров ещё не было.
    public private(set) var starts = 0

    /// В этой загрузке ядро уже отмечено: вторая строка ядра (`Linux version`)
    /// и первый OpenRC относятся к ней же и старт не увеличивают.
    private var kernelBannerSeenInBoot = false

    public init() {}

    /// Учитывает строку консоли. `nil` — строка не начало загрузки или
    /// продолжение уже посчитанной загрузки.
    @discardableResult
    public mutating func feed(_ line: String) -> Start? {
        // `Booting Linux on physical CPU` печатается ровно раз за загрузку:
        // даже если паника случилась до OpenRC, следующий `Booting Linux` —
        // уже новый старт и обязан быть посчитан.
        if GuestBoots.isBootingMarker(line) {
            kernelBannerSeenInBoot = true
            starts += 1
            return Start(index: starts, line: line)
        }
        if GuestBoots.isLinuxVersion(line) {
            guard !kernelBannerSeenInBoot else { return nil }
            kernelBannerSeenInBoot = true
            starts += 1
            return Start(index: starts, line: line)
        }
        if GuestBoots.isOpenRCStart(line) {
            if kernelBannerSeenInBoot {
                // Первый OpenRC этой загрузки: ядро уже посчитало её старт.
                kernelBannerSeenInBoot = false
                return nil
            }
            starts += 1
            return Start(index: starts, line: line)
        }
        return nil
    }

    /// Второй старт — это уже перезагрузка, а не продолжение загрузки.
    public var restarted: Bool { starts > 1 }

    /// Начало загрузки ядра по строке консоли.
    public static func isKernelStart(_ line: String) -> Bool {
        isBootingMarker(line) || isLinuxVersion(line)
    }

    private static func isBootingMarker(_ line: String) -> Bool {
        line.lowercased().contains("booting linux on physical cpu")
    }

    private static func isLinuxVersion(_ line: String) -> Bool {
        let text = line.lowercased()
        return text.contains("linux version ") && !text.contains("linux stead ")
    }

    /// Начало работы OpenRC по строке консоли.
    public static func isOpenRCStart(_ line: String) -> Bool {
        let text = line.lowercased()
        guard text.contains("openrc") else { return false }
        return text.contains("is starting up") || text.contains("starting up")
    }

    /// Причина перезагрузки по хвосту консоли: строка ядра, объясняющая
    /// падение или сброс. `nil` — в хвосте ничего объясняющего нет.
    public static func stopReason(in lines: [String]) -> String? {
        let markers = [
            "kernel panic", "end kernel panic", "unable to handle kernel",
            "bug: unable", "oops:", "watchdog: bug", "soft lockup", "hard lockup",
            "out of memory", "oom-killer", "killed process",
            "reboot: restarting system", "reboot: power down",
            "ext4-fs error", "i/o error"
        ]
        for line in lines.reversed() {
            let text = line.lowercased()
            if markers.contains(where: { text.contains($0) }) {
                return line.trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// Строка похожа на вывод ядра (printk с меткой времени или паника).
    /// Нужна, чтобы в журнал шёл хвост ядра, а не повтор строк OpenRC.
    public static func looksLikeKernel(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]"),
           trimmed[trimmed.index(after: trimmed.startIndex)..<close]
               .contains(where: { $0.isNumber || $0 == "." }) {
            return true
        }
        let text = trimmed.lowercased()
        let markers = [
            "kernel panic", "reboot:", "call trace", "cpu:", "pc :", "lr :", "sp :",
            "x29:", "code: ", "oops:", "bug:", "watchdog:", "soft lockup",
            "hard lockup", "out of memory", "oom-killer", "killed process",
            "ext4-fs error", "i/o error", "segfault at", "unable to handle kernel"
        ]
        return markers.contains(where: { text.contains($0) })
    }
}
