// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import Network
import Security

/// HTTPS-прокси приложения: TLS с сертификатом контейнера, дальше — обычный
/// http к `127.0.0.1:<порт контейнера>`.
///
/// Зачем прокси, а не HTTPS внутри контейнера: контейнеры ничего не знают о
/// нашем CA, и включать TLS в каждом образе нельзя. Прокси стоит на границе —
/// порт телефона остаётся опубликованным по http, а снаружи виден https.
///
/// Один слушатель — один контейнер: сертификат у каждого свой (CN — имя
/// контейнера), и порт свой, поэтому адрес не меняется от запуска к запуску.
final class HttpsProxy: @unchecked Sendable {
    let port: Int
    let upstreamPort: Int
    private let listener: NWListener
    private let queue = DispatchQueue(label: "dev.stead.https-proxy")
    /// Живые пары: соединение и его пара. Держим, иначе ARC закроет сокеты.
    private var connections: [ObjectIdentifier: (client: NWConnection, upstream: NWConnection)] = [:]
    private(set) var lastError: String?

    private init(listener: NWListener, port: Int, upstreamPort: Int) {
        self.listener = listener
        self.port = port
        self.upstreamPort = upstreamPort
    }

    /// Поднимает слушатель. Ошибка — честная причина, её видно на экране.
    static func start(port: Int, upstreamPort: Int, identity: SecIdentity) throws -> HttpsProxy {
        guard let identity = sec_identity_create(identity) else {
            throw Failure.identity
        }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.allowLocalEndpointReuse = true

        guard let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw Failure.badPort(port)
        }
        let listener: NWListener
        do {
            listener = try NWListener(using: parameters, on: endpointPort)
        } catch {
            throw Failure.listen(port)
        }
        let proxy = HttpsProxy(listener: listener, port: port, upstreamPort: upstreamPort)
        proxy.listen()
        return proxy
    }

    func stop() {
        listener.cancel()
        queue.async { [weak self] in
            guard let self else { return }
            for pair in connections.values {
                pair.client.cancel()
                pair.upstream.cancel()
            }
            connections.removeAll()
        }
    }

    enum Failure: LocalizedError {
        case identity
        case badPort(Int)
        case listen(Int)

        var errorDescription: String? {
            switch self {
            case .identity:
                return L("https.error.identity")
            case let .badPort(port):
                return L("https.error.bad.port", port)
            case let .listen(port):
                return L("https.error.port.busy", port)
            }
        }
    }

    // MARK: - Внутреннее

    private func listen() {
        listener.stateUpdateHandler = { [weak self] state in
            if case let .failed(error) = state {
                self?.lastError = "\(error)"
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)
    }

    private func accept(_ client: NWConnection) {
        guard let upstreamPort = NWEndpoint.Port(rawValue: UInt16(upstreamPort)) else {
            client.cancel()
            return
        }
        let upstream = NWConnection(host: "127.0.0.1", port: upstreamPort, using: .tcp)
        connections[ObjectIdentifier(client)] = (client, upstream)

        client.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.pumpUpstream(client, upstream)
            case .failed, .cancelled:
                self?.close(client)
            default:
                break
            }
        }
        upstream.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.pumpDownstream(client, upstream)
            case .failed, .cancelled:
                self?.close(client)
            default:
                break
            }
        }
        client.start(queue: queue)
        upstream.start(queue: queue)
    }

    /// Запрос клиента → контейнер.
    private func pumpUpstream(_ client: NWConnection, _ upstream: NWConnection) {
        client.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                upstream.send(content: data, completion: .contentProcessed { _ in })
            }
            if complete || error != nil {
                self.close(client)
                return
            }
            self.pumpUpstream(client, upstream)
        }
    }

    /// Ответ контейнера → клиент.
    private func pumpDownstream(_ client: NWConnection, _ upstream: NWConnection) {
        upstream.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                client.send(content: data, completion: .contentProcessed { _ in })
            }
            if complete || error != nil {
                self.close(client)
                return
            }
            self.pumpDownstream(client, upstream)
        }
    }

    private func close(_ client: NWConnection) {
        queue.async { [weak self] in
            guard let self, let pair = connections.removeValue(forKey: ObjectIdentifier(client)) else {
                return
            }
            pair.client.cancel()
            pair.upstream.cancel()
        }
    }
}
