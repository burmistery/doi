// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SafariServices
import SteadCore
import SwiftUI

/// Что открываем: адрес сервиса и ключ покрытия.
///
/// `url` — тот же адрес, который человек набрал бы в Safari: адрес телефона в
/// локальной сети, а без сети — loopback. Своего адреса «для внутреннего окна»
/// больше нет: страницу показывает системный `SFSafariViewController`, и второй
/// адрес только разводил бы поведение с Safari.
struct BrowserTarget: Identifiable, Hashable {
    let id: String
    let title: String
    let url: URL
}

/// Единственный путь открытия сервиса — системный `SFSafariViewController`.
///
/// Почему не `WKWebView`: это своя сессия, своя адресная строка и свои кнопки, а
/// поведение Safari (авторизация, cookies, autofill, «Поделиться»,
/// масштабирование, читалка) приходилось повторять руками — с расхождениями, и
/// на другом устройстве этих костылей нет вовсе. Почему не `UIApplication.open`:
/// системный Safari вытесняет Stead из памяти, и среда с контейнерами
/// останавливается. `SFSafariViewController` показывается поверх приложения:
/// страница ведёт себя как в Safari, а контейнеры продолжают работать.
struct SafariView: UIViewControllerRepresentable {
    let url: URL

    /// «Готово» закрывает окно само по себе, но SwiftUI об этом не знает: без
    /// явного сигнала покрытие осталось бы «показанным», и следующий тап по
    /// «Открыть» не делал бы ничего.
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(dismiss: dismiss)
    }

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.delegate = context.coordinator
        controller.dismissButtonStyle = .close
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}

    /// Делегат нужен только ради «Готово». Протокол в SDK не изолирован, а
    /// закрывать покрытие обязан главный актор — отсюда `@preconcurrency` и
    /// `@MainActor` у метода: переход остаётся проверяемым во время работы.
    final class Coordinator: NSObject, @preconcurrency SFSafariViewControllerDelegate {
        private let dismiss: DismissAction

        init(dismiss: DismissAction) {
            self.dismiss = dismiss
        }

        @MainActor
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
            dismiss()
        }
    }
}
