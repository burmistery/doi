// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SafariServices
import SwiftUI
import SteadCore
import WebKit

/// Один текст и одно поведение на все выходы в Safari.
///
/// Внешний Safari вытесняет Stead из памяти, а вместе с ним останавливается
/// среда: об этом предупреждают и меню окна просмотра, и меню карточки сервиса.
/// Текст живёт в одном месте — иначе два предупреждения об одном и том же
/// постепенно разойдутся в словах.
enum SafariExit {
    static let title = "Открыть в Safari?"
    static let message = "Safari вытеснит приложение из памяти: сервис остановится, пока ты не вернёшься."
    static let confirm = "Открыть в Safari"
    static let cancel = "Остаться"
}

/// Что открываем в окне просмотра.
///
/// `id` — ключ сессии (id сервиса), `url` — адрес внутри приложения, он всегда
/// loopback: телефон может быть без Wi-Fi, а разрешение на локальную сеть для
/// собственного порта не нужно. `externalURL` — адрес для другого устройства,
/// он же уходит в «Поделиться».
struct BrowserTarget: Identifiable, Hashable {
    let id: String
    let title: String
    let url: URL
    let externalURL: URL?
}

/// Системный браузер внутри приложения — тот же, что в Telegram и Почте.
///
/// Это `SFSafariViewController`: своя адресная строка, «Готово», «Назад/Вперёд»,
/// «Поделиться», cookies и autofill от системного Safari. Тема, акцент и шрифты
/// приходят из системы, поэтому здесь ничего не настраивается. Приложение при
/// этом не уходит в фон — среда и контейнеры продолжают работать.
struct SystemBrowserPage: UIViewControllerRepresentable {
    let url: URL
    /// «Готово» — вернуться в приложение, ничего не теряя.
    let onDone: () -> Void
    /// Первая загрузка не удалась: сеть недоступна или сервис не отвечает.
    let onLoadFailed: () -> Void

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let configuration = SFSafariViewController.Configuration()
        // Читалку не навязываем: сервисы — это приложения, а не статьи.
        configuration.entersReaderIfAvailable = false
        // Панель прячется при прокрутке, как в Safari: экран отдаётся странице.
        configuration.barCollapsingEnabled = true

        let controller = SFSafariViewController(url: url, configuration: configuration)
        controller.delegate = context.coordinator
        controller.dismissButtonStyle = .done
        // Акцентный цвет не задаём: контроллер берёт системный, как остальные
        // приложения.
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(page: self)
    }

    /// Делегат держит само представление, а не замыкания: так не нужно
    /// передавать не-Sendable замыкания между контекстами.
    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        private let page: SystemBrowserPage

        init(page: SystemBrowserPage) {
            self.page = page
        }

        func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
            page.onDone()
        }

        func safariViewController(
            _ controller: SFSafariViewController,
            didCompleteInitialLoad didLoadSuccessfully: Bool
        ) {
            guard !didLoadSuccessfully else { return }
            page.onLoadFailed()
        }
    }
}

/// Одна открытая страница сервиса: `WKWebView` и его состояние.
///
/// Это резервный путь: по умолчанию страница открывается системным браузером
/// (``SystemBrowserPage``). `WKWebView` нужен там, где системный браузер не
/// справляется — например, страница с самоподписанным сертификатом, которую
/// `SFSafariViewController` отвергает.
///
/// Живёт дольше экрана: закрытие окна просмотра не разрушает страницу, поэтому
/// возврат к тому же сервису показывает её сразу, без новой загрузки. Это и
/// требование спецификации, и экономия: гость уже занимает около 2 ГБ.
@MainActor
final class BrowserSession: NSObject, ObservableObject {
    let target: BrowserTarget
    let webView: WKWebView

    @Published private(set) var title: String
    @Published private(set) var address: String
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?
    @Published private(set) var canGoBack = false
    @Published private(set) var canGoForward = false

    init(target: BrowserTarget) {
        self.target = target
        self.title = target.title
        self.address = target.url.absoluteString
        self.webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        super.init()
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.keyboardDismissMode = .interactive
        webView.load(URLRequest(url: target.url))
    }

    var shareURL: URL { target.externalURL ?? target.url }

    var currentURL: URL? { URL(string: address) }

    func reload() {
        errorText = nil
        isLoading = true
        webView.reload()
    }

    func retry() {
        errorText = nil
        isLoading = true
        if webView.url == nil {
            webView.load(URLRequest(url: target.url))
        } else {
            webView.reload()
        }
    }

    func goBack() {
        guard webView.canGoBack else { return }
        webView.goBack()
        sync()
    }

    func goForward() {
        guard webView.canGoForward else { return }
        webView.goForward()
        sync()
    }

    func stopLoading() {
        webView.stopLoading()
        webView.loadHTMLString("", baseURL: nil)
    }

    private func sync() {
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        if let url = webView.url?.absoluteString {
            address = url
        }
        if let pageTitle = webView.title, !pageTitle.isEmpty {
            title = pageTitle
        }
    }

    /// Текст ошибки — про действие, без доменов `NSURLError` и префиксов.
    static func message(for error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorCannotConnectToHost,
                 NSURLErrorCannotFindHost,
                 NSURLErrorTimedOut,
                 NSURLErrorNetworkConnectionLost,
                 NSURLErrorNotConnectedToInternet:
                return BrowserText.serviceUnavailable
            default:
                break
            }
        }
        return BrowserText.pageFailed
    }
}

/// Слова экрана просмотра: одни и те же на обоих путях, чтобы сообщение об
/// ошибке не разъезжалось в словах.
enum BrowserText {
    static let serviceUnavailable = "Сервис не отвечает: Docker приостановлен или контейнер остановлен."
    static let pageFailed = "Страница не открылась. Проверь, что сервис работает, и повтори."
    static let systemFailed = "Системный браузер не открыл страницу"
    static let retry = "Повторить"
    static let fallback = "Открыть во встроенном (резервном)"
    static let close = "Закрыть"
}

extension BrowserSession: WKNavigationDelegate {
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url else { return .allow }
        // Ограничения решаем только для основной страницы: iframe и подгрузки
        // внутри сервиса должны идти в окне просмотра как обычно.
        guard navigationAction.targetFrame?.isMainFrame ?? true else { return .allow }
        let scheme = url.scheme?.lowercased() ?? ""
        switch scheme {
        case "http", "https":
            if ServiceAddress.isLoopback(url.host) { return .allow }
            _ = await UIApplication.shared.open(url)
            return .cancel
        case "about", "data", "blob":
            return .allow
        default:
            // mailto:, tel:, приложение сервиса — это чужая территория.
            _ = await UIApplication.shared.open(url)
            return .cancel
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        errorText = nil
        sync()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        errorText = nil
        sync()
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        isLoading = false
        errorText = BrowserSession.message(for: error)
        sync()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        errorText = BrowserSession.message(for: error)
        sync()
    }
}

/// Открытые страницы резервного пути по ключу сервиса.
///
/// Держим не больше двух: каждая — отдельный процесс WebKit рядом с гостем на
/// 2 ГБ, и третий уже рискует попасть под jetsam. Лишняя сессия освобождается
/// целиком, вместе с историей.
@MainActor
final class BrowserSessionStore {
    private var sessions: [String: BrowserSession] = [:]
    private var order: [String] = []
    private let limit = 2

    func session(for target: BrowserTarget) -> BrowserSession {
        if let existing = sessions[target.id], existing.target.url == target.url {
            return existing
        }
        sessions[target.id]?.stopLoading()
        let session = BrowserSession(target: target)
        sessions[target.id] = session
        order.removeAll { $0 == target.id }
        order.append(target.id)
        while order.count > limit, let oldest = order.first {
            order.removeFirst()
            sessions[oldest]?.stopLoading()
            sessions[oldest] = nil
        }
        return session
    }

    func release(_ id: String) {
        sessions[id]?.stopLoading()
        sessions[id] = nil
        order.removeAll { $0 == id }
    }

    /// Перед уходом в фон страницы отпускаем: приложение и так приостановят, а
    /// память нужна гостю, чтобы пережить возврат.
    func releaseAll() {
        for id in sessions.keys {
            sessions[id]?.stopLoading()
        }
        sessions.removeAll()
        order.removeAll()
    }
}

/// Экран просмотра сервиса.
///
/// По умолчанию — системный браузер: владельцу он знаком по Telegram и Почте, и
/// настраивать в нём нечего. Своя обвязка на `WKWebView` осталась резервным
/// путём и открывается только по кнопке с экрана ошибки — там, где системный
/// браузер не смог (например, самоподписанный сертификат).
struct BrowserView: View {
    let target: BrowserTarget
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var path: BrowserPath
    /// Номер попытки: «Повторить» пересоздаёт контроллер, а не переиспользует
    /// тот, что уже показал ошибку.
    @State private var attempt = 0
    @State private var session: BrowserSession?
    @State private var confirmingSafari = false

    init(target: BrowserTarget) {
        self.target = target
        // Схема, которую системный браузер не принимает, роняет его в рантайме:
        // такой адрес показываем экраном ошибки, а не контроллером.
        _path = State(
            initialValue: ServiceAddress.canOpenInSystemBrowser(target.url)
                ? .system
                : .failure(BrowserText.pageFailed)
        )
    }

    var body: some View {
        Group {
            switch path {
            case .system:
                SystemBrowserPage(
                    url: target.url,
                    onDone: { dismiss() },
                    onLoadFailed: { path = .failure(BrowserText.serviceUnavailable) }
                )
                .id(attempt)
            case .fallback:
                if let session {
                    BrowserChrome(
                        session: session,
                        onClose: { dismiss() },
                        onOpenInSafari: { confirmingSafari = true },
                        onOpenSystem: { openSystem() }
                    )
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .failure(let text):
                failureState(text)
            }
        }
        .confirmationDialog(
            SafariExit.title,
            isPresented: $confirmingSafari,
            titleVisibility: .visible
        ) {
            Button(SafariExit.confirm) {
                if let url = session?.currentURL ?? Optional(target.url) {
                    UIApplication.shared.open(url)
                }
                dismiss()
            }
            Button(SafariExit.cancel, role: .cancel) {}
        } message: {
            Text(SafariExit.message)
        }
    }

    /// Системный браузер сообщил, что первая загрузка не удалась. Здесь не
    /// пытаемся чинить сами: показываем причину и два выхода — повторить или
    /// уйти в резервный путь.
    private func failureState(_ text: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "safari")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(BrowserText.systemFailed)
                .font(.headline)
                .multilineTextAlignment(.center)
            Text(text)
                .font(.callout)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button(BrowserText.retry) {
                attempt += 1
                path = .system
            }
            .buttonStyle(.borderedProminent)
            Button(BrowserText.fallback) { openFallback() }
                .buttonStyle(.bordered)
            Button(BrowserText.close) { dismiss() }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
    }

    private func openFallback() {
        if session == nil {
            session = model.browser.session(for: target)
        }
        path = .fallback
    }

    private func openSystem() {
        attempt += 1
        path = .system
    }
}

/// Резервный путь: своя обвязка над `WKWebView`.
///
/// Показывается только по кнопке с экрана ошибки, поэтому панель здесь своя —
/// иначе страницу с самоподписанным сертификатом не закрыть и не перезагрузить.
private struct BrowserChrome: View {
    @ObservedObject var session: BrowserSession
    let onClose: () -> Void
    let onOpenInSafari: () -> Void
    let onOpenSystem: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                addressBar
                Divider()
                ZStack {
                    WebContainer(session: session)
                    if session.isLoading {
                        ProgressView()
                            .padding(12)
                            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 10))
                    }
                    if let error = session.errorText {
                        errorState(error)
                    }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Закрыть") { onClose() }
                        .accessibilityLabel("Закрыть окно просмотра")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            onOpenSystem()
                        } label: {
                            Label("Системный браузер", systemImage: "safari")
                        }
                        Button {
                            onOpenInSafari()
                        } label: {
                            Label(SafariExit.confirm, systemImage: "arrow.up.right.square")
                        }
                        ShareLink(item: session.shareURL) {
                            Label("Поделиться адресом", systemImage: "square.and.arrow.up")
                        }
                        Button {
                            session.retry()
                        } label: {
                            Label("Открыть заново", systemImage: "arrow.clockwise")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .accessibilityLabel("Действия с сервисом")
                }
                ToolbarItem(placement: .bottomBar) {
                    HStack(spacing: 28) {
                        Button {
                            session.goBack()
                        } label: {
                            Image(systemName: "chevron.backward")
                        }
                        .disabled(!session.canGoBack)
                        .accessibilityLabel("Назад")

                        Button {
                            session.goForward()
                        } label: {
                            Image(systemName: "chevron.forward")
                        }
                        .disabled(!session.canGoForward)
                        .accessibilityLabel("Вперёд")

                        Button {
                            session.reload()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .accessibilityLabel("Обновить")
                    }
                }
            }
        }
    }

    private var addressBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock.open")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(session.title)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(session.address.replacingOccurrences(of: "http://", with: ""))
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private func errorState(_ text: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(.orange)
            Text(text)
                .font(.callout)
                .multilineTextAlignment(.center)
            Button(BrowserText.retry) { session.retry() }
                .buttonStyle(.borderedProminent)
            Button("Системный браузер") { onOpenSystem() }
                .buttonStyle(.bordered)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
    }
}

/// Как открыта страница сервиса.
private enum BrowserPath {
    /// Системный браузер — по умолчанию.
    case system
    /// Своя обвязка над `WKWebView` — только по кнопке с экрана ошибки.
    case fallback
    /// Открыть не удалось: причина и два выхода.
    case failure(String)
}

/// `WKWebView` живёт в сессии, а не в представлении: пересоздание окна не
/// должно терять страницу, поэтому здесь только адрес уже готового экземпляра.
private struct WebContainer: UIViewRepresentable {
    let session: BrowserSession

    func makeUIView(context: Context) -> WKWebView {
        session.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
