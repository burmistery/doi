// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import Observation
import SteadCore

/// Контейнер, которому нужен https-адрес: имя для сертификата и порт http.
struct HttpsContainer: Identifiable, Equatable {
    let id: String
    let name: String
    let hostPort: Int
}

/// Состояние настройки «HTTPS для контейнеров»: профиль, прокси, проверка.
///
/// Отдельный объект, а не поля `AppModel`: здесь всё про TLS, и его видно
/// целиком. `AppModel` лишь зовёт ``sync(containers:)``, когда список
/// контейнеров обновился.
@MainActor
@Observable
final class HttpsController {
    /// Выключено по умолчанию: пока профиль не установлен, https только
    /// добавляет предупреждения браузера.
    var enabled: Bool

    /// Почему не вышло поднять прокси или выпустить сертификат. `nil` — всё в порядке.
    private(set) var error: String?

    /// Последняя проверка доверия; `nil` — ещё не проверяли.
    private(set) var probe: HttpsMode.Probe?

    /// Порт, который проверяли, — чтобы показать адрес рядом с результатом.
    private(set) var checkedPort: Int?

    /// Файл профиля для «Поделиться для другого устройства»: `ShareLink`
    /// отдаёт его в «Файлы» или на другое устройство.
    private(set) var profileURL: URL?

    /// Есть ли уже корневой CA: без него профиль устанавливать нечего.
    private(set) var profileReady = false

    /// Состояние профиля на телефоне: не проверено / не установлен /
    /// установлен без полного доверия / установлен и доверен.
    private(set) var trust: ProfileTrust = .unknown

    /// Контейнер → https-порт.
    private(set) var ports: [String: Int] = [:]

    private var proxies: [String: HttpsProxy] = [:]

    /// Раздача профиля на `127.0.0.1`: её адрес открывает кнопка «Установить
    /// профиль». Держится, пока экран открыт, — профиль забирает Safari.
    private var profileServer: ProfileServer?

    init() {
        enabled = UserDefaults.standard.bool(forKey: HttpsMode.defaultsKey)
    }

    /// Адрес https для контейнера.
    func address(for containerID: String) -> String? {
        guard let port = ports[containerID] else { return nil }
        return HttpsMode.loopback(port: port)
    }

    /// Адрес для другого устройства в локальной сети.
    func externalAddress(for containerID: String) -> String? {
        guard let port = ports[containerID] else { return nil }
        return HttpsMode.external(port: port, host: LocalNetwork.address())
    }

    /// Включение и выключение из настроек.
    func setEnabled(_ value: Bool, containers: [HttpsContainer]) {
        enabled = value
        UserDefaults.standard.set(value, forKey: HttpsMode.defaultsKey)
        probe = nil
        checkedPort = nil
        if value {
            createProfile()
        }
        sync(containers: containers)
    }

    /// Адрес профиля на loopback: его открывает кнопка «Установить профиль».
    var installURL: URL? { profileServer?.url }

    /// Экран открыт: поднять раздачу профиля и спросить систему о доверии.
    func refreshProfile() {
        guard enabled else { return }
        profileReady = HttpsAuthority.hasRootCertificate()
        if profileReady {
            if profileURL == nil { profileURL = try? HttpsAuthority.writeProfile() }
            startProfileServer()
        }
        checkTrust()
    }

    /// «Создать сертификат»: выпустить CA, собрать профиль и начать раздачу.
    func createProfile() {
        do {
            _ = try HttpsAuthority.rootCertificateDER()
            profileURL = try HttpsAuthority.writeProfile()
            profileReady = true
            startProfileServer()
            if error != nil { error = nil }
        } catch {
            self.error = error.localizedDescription
        }
        checkTrust()
    }

    /// Перепроверить доверие: после возврата из «Настроек» оно другое.
    func checkTrust() {
        trust = ProfileTrust.resolve(HttpsAuthority.trustEvaluation())
    }

    /// Приводит прокси в соответствие со списком запущенных контейнеров.
    func sync(containers: [HttpsContainer]) {
        guard enabled else {
            stopAll()
            return
        }
        if profileURL == nil { createProfile() }

        // Сначала снимаем то, что больше не нужно или ведёт не туда.
        let wanted = Dictionary(uniqueKeysWithValues: containers.map { ($0.id, $0) })
        for (id, proxy) in proxies {
            let target = wanted[id]
            if target == nil || target?.hostPort != proxy.upstreamPort {
                proxy.stop()
                proxies[id] = nil
                ports[id] = nil
            }
        }

        var taken = Set(containers.map(\.hostPort)).union(ports.values)
        for container in containers where proxies[container.id] == nil {
            do {
                let names = CertificateNames.names(
                    deviceName: container.name,
                    address: LocalNetwork.address()
                )
                let issued = try HttpsAuthority.issue(container: container.id, names: names)
                guard let port = HttpsMode.httpsPort(for: container.hostPort, taken: taken) else {
                    error = L("https.no.port", container.name)
                    continue
                }
                proxies[container.id] = try HttpsProxy.start(
                    port: port,
                    upstreamPort: container.hostPort,
                    identity: issued.identity
                )
                ports[container.id] = port
                taken.insert(port)
                error = nil
            } catch {
                self.error = "«\(container.name)»: \(error.localizedDescription)"
            }
        }
    }

    /// Проверка доверия: обычный запрос к https-адресу. Если сертификату не
    /// доверяют, `URLSession` вернёт ошибку -1202 — из неё и берётся подсказка.
    func check(containerID: String) async {
        guard let port = ports[containerID],
              let url = URL(string: HttpsMode.loopback(port: port)) else {
            probe = .proxyDown
            checkedPort = nil
            return
        }
        checkedPort = port
        probe = nil
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 8
        do {
            _ = try await URLSession.shared.data(for: request)
            probe = .trusted
        } catch let error as URLError {
            probe = HttpsMode.probe(errorCode: (error as NSError).code)
        } catch {
            probe = .failed(code: (error as NSError).code)
        }
    }

    /// Приложение уходит в фон: прокси ничего не стоит держать, а порт
    /// понадобится после возвращения — поднимем заново.
    func stopAll() {
        for proxy in proxies.values { proxy.stop() }
        proxies.removeAll()
        ports.removeAll()
        probe = nil
        checkedPort = nil
        profileServer?.stop()
        profileServer = nil
    }

    /// Раздача профиля: пока она жива, Safari может забрать `.mobileconfig`.
    private func startProfileServer() {
        guard profileServer == nil else { return }
        let server = ProfileServer {
            try? HttpsAuthority.profileData()
        }
        do {
            try server.start()
            profileServer = server
        } catch {
            self.error = coreText(error)
        }
    }
}
