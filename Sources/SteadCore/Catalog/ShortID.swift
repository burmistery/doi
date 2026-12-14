// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Короткий идентификатор в имени контейнера: четыре знака, при коллизии —
/// длиннее.
///
/// Одно правило на весь проект. Раньше мест было три и они расходились: имя
/// нового контейнера брало **шесть** последних символов id
/// (`nginx-d2addb`), клон — четыре (`nginx-a3f1-copy`), а копия из группы — своё.
/// Владелец видел разные имена у одинаковых по смыслу контейнеров и просил одно:
/// **четыре** знака, расширять до пяти, шести, пока не свободно.
///
/// Почему хвост, а не начало id: у всех пользовательских сервисов общий префикс
/// `custom-`, поэтому первые четыре символа целого id — `cust` у каждого, и
/// различить контейнеры по ним нельзя.
public enum ShortID {
    /// Длина короткого идентификатора. Меньше четырёх знаков — уже не отличить
    /// при десятках контейнеров, больше — имя становится неудобным.
    public static let length = 4

    /// До какой длины токен расширяется при совпадении. Восемь знаков — это уже
    /// почти весь id; дальше честнее числовой резерв, чем шестнадцать знаков.
    public static let maxLength = 8

    /// Символы, годные для имени контейнера в docker.
    private static let tokenCharacters = Set("abcdefghijklmnopqrstuvwxyz0123456789")

    /// Хвост id: последний сегмент после `-`, только пригодные символы.
    ///
    /// `custom-a3f1abcd` → `a3f1abcd`. Пустой результат — у id нет ни одного
    /// годного символа (так не бывает у наших id, но имя всё равно должно
    /// остаться именем): тогда `0000`.
    public static func tail(of id: String) -> String {
        let cleaned = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let segment = cleaned.split(separator: "-").last.map(String.init) ?? cleaned
        let token = segment.filter { tokenCharacters.contains($0) }
        return token.isEmpty ? "0000" : token
    }

    /// Короткий идентификатор из id: `a3f1` (или короче, если хвост короче).
    public static func token(for id: String, length: Int = ShortID.length) -> String {
        let tail = tail(of: id)
        return String(tail.prefix(max(1, min(length, tail.count))))
    }

    /// Сколько знаков имеет смысл пробовать: от четырёх до восьми или до длины
    /// хвоста, если он короче.
    public static func lengths(for id: String) -> ClosedRange<Int> {
        let tailLength = tail(of: id).count
        let short = min(length, tailLength)
        let long = max(short, min(maxLength, tailLength))
        return short...long
    }
}
