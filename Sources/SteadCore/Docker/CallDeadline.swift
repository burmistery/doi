// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Вызов демона не уложился в срок.
///
/// Отдельный тип, а не `URLError.timedOut`: срок здесь ставят наши часы, и по
/// типу видно, что случилось именно «ответ не пришёл за N секунд», а не «сеть
/// отказала». Отказ демона (код ответа) остаётся `DockerClientError`.
public struct CallTimeout: Error, Equatable, Sendable, CustomStringConvertible {
    public let seconds: TimeInterval

    public init(seconds: TimeInterval) {
        self.seconds = seconds
    }

    /// Техническая строка для «Подробностей»: слова интерфейса живут в каталоге
    /// (`error.docker.call.timeout`), а не здесь.
    public var description: String {
        "docker call deadline: no answer within \(Int(seconds.rounded())) s"
    }
}

/// Жёсткий срок на один запрос к демону.
///
/// Зачем это нужно. Под TCI демон отвечает секундами, а зависший (`Removal In
/// Progress`, стоящий гость, отбитый `hostfwd`) не отвечает вовсе — при этом
/// срок запроса в ``LoopbackDockerTransport`` равен десяти минутам: он выбран
/// под скачивание крупных образов. В итоге нажатие «Остановить принудительно»
/// висело в ожидании ответа до десяти минут, следующий опрос статуса вставал в
/// ту же очередь, и приложение говорило «Docker не отвечает» уже без надежды
/// (`t_94b07ddc`).
///
/// Срок ставится двумя способами, и оба нужны:
///
/// 1. срок в самом запросе (`DockerRequest.deadline` → `URLRequest`), чтобы
///    настоящий транспорт закрыл соединение и отпустил сокет;
/// 2. гонка «работа против часов» — здесь, чтобы срок срабатывал и на
///    транспорте, который его игнорирует (проверки, будущие транспорты).
public enum CallDeadline {
    /// Что случится раньше: ответ или срок.
    public static func run<T: Sendable>(
        seconds: TimeInterval,
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await body() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw CallTimeout(seconds: seconds)
            }
            do {
                guard let result = try await group.next() else {
                    throw CallTimeout(seconds: seconds)
                }
                group.cancelAll()
                return result
            } catch {
                // Работа ещё может идти: отменяем её, чтобы зависший вызов не
                // дожил до конца и не занял соединение после нашего ответа.
                group.cancelAll()
                throw error
            }
        }
    }
}
