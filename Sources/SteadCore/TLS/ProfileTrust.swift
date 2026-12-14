// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что показала система о профиле с нашим корневым CA.
///
/// iOS не отдаёт приложению список установленных профилей. Но доверие к CA
/// проверяется через `SecTrust`: пока профиль не установлен, цепочка не
/// доходит до нашего корня; если профиль установлен, а «Полное доверие» не
/// включено, цепочка доходит до корня, но доверие восстановимо только
/// человеком в настройках. Приложение переводит это в `TrustEvaluation`, а
/// правила и тексты живут здесь и проверяются тестами.
public enum TrustEvaluation: Equatable, Sendable {
    /// Ещё не проверяли.
    case notChecked
    /// Профиля нет: цепочка не доходит до нашего CA.
    case anchorMissing
    /// Профиль установлен, но «Полное доверие» для сертификата выключено.
    case anchorPresent
    /// Профиль установлен и сертификату доверяют.
    case trusted
}

/// Состояние профиля на экране «HTTPS для контейнеров»: три честных исхода.
public enum ProfileTrust: Equatable, Sendable {
    /// Ещё не проверяли — показываем, что проверки не было.
    case unknown
    /// Профиль не установлен.
    case notInstalled
    /// Профиль установлен, но полного доверия нет.
    case notTrusted
    /// Профиль установлен и доверен.
    case trusted

    /// Как назвать состояние на экране.
    public var title: LocalizedMessage {
        switch self {
        case .unknown: return .text("https.trust.title.unknown")
        case .notInstalled: return .text("https.trust.title.not.installed")
        case .notTrusted: return .text("https.trust.title.not.trusted")
        case .trusted: return .text("https.trust.title.trusted")
        }
    }

    /// Что делать человеку. `nil` — всё уже работает, объяснять нечего.
    public var guidance: LocalizedMessage? {
        switch self {
        case .trusted:
            return nil
        case .unknown:
            return .text("https.trust.guidance.unknown")
        case .notInstalled:
            return .text("https.trust.guidance.not.installed")
        case .notTrusted:
            return .text("https.trust.guidance.not.trusted")
        }
    }

    /// Установлен ли профиль (с доверием или без — уже установлен).
    public var isInstalled: Bool {
        self == .notTrusted || self == .trusted
    }

    /// Перевод результата системной проверки в состояние экрана.
    public static func resolve(_ evaluation: TrustEvaluation) -> ProfileTrust {
        switch evaluation {
        case .notChecked: return .unknown
        case .anchorMissing: return .notInstalled
        case .anchorPresent: return .notTrusted
        case .trusted: return .trusted
        }
    }
}
