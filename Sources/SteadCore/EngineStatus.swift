import Foundation

/// Откуда пришёл готовый Docker: из золотого снапшота или с холодной загрузки.
public enum ReadySource: String, Sendable, Equatable {
    case golden
    case cold
}

public enum EnginePhase: String, Sendable, Equatable {
    case idle
    case preparing
    case restoring
    case booting
    case waitingDocker
    case savingGolden
    case ready
    case failed
}

/// Индикатор для интерфейса (цвет/вид точки).
public enum Indicator: String, Sendable, Equatable {
    case idle
    case busy
    case ready
    case failed
}

/// Чистое состояние движка для экрана: фаза, подробность, источник готовности.
public struct EngineStatus: Equatable, Sendable {
    public var phase: EnginePhase
    public var detail: String
    public var source: ReadySource?
    public var dockerPort: UInt16

    public init(
        phase: EnginePhase = .idle,
        detail: String = "",
        source: ReadySource? = nil,
        dockerPort: UInt16 = EngineStatus.defaultDockerPort
    ) {
        self.phase = phase
        self.detail = detail
        self.source = source
        self.dockerPort = dockerPort
    }

    public static let defaultDockerPort: UInt16 = 23750
    /// Порт QMP-монитора QEMU: всегда следующий за Docker-портом.
    public static var defaultMonitorPort: UInt16 { defaultDockerPort + 1 }

    public var isReady: Bool { phase == .ready }

    public var isBusy: Bool {
        switch phase {
        case .preparing, .restoring, .booting, .waitingDocker, .savingGolden:
            return true
        case .idle, .ready, .failed:
            return false
        }
    }

    public var indicator: Indicator {
        switch phase {
        case .idle: return .idle
        case .preparing, .restoring, .booting, .waitingDocker, .savingGolden: return .busy
        case .ready: return .ready
        case .failed: return .failed
        }
    }

    public var title: String {
        switch phase {
        case .idle: return "Остановлено"
        case .preparing: return "Подготовка образа"
        case .restoring: return "Поднимаю золотой снапшот"
        case .booting: return "Холодная загрузка виртуалки"
        case .waitingDocker: return "Жду Docker"
        case .savingGolden: return "Сохраняю золотой снапшот"
        case .ready:
            switch source {
            case .golden: return "Docker работает (из снапшота)"
            case .cold: return "Docker работает (с нуля)"
            case nil: return "Docker работает"
            }
        case .failed: return "Ошибка"
        }
    }

    /// Остановить ВМ после сброса снапшота: состояние не ошибка, а ожидание
    /// нового запуска приложения.
    public static func afterReset() -> EngineStatus {
        EngineStatus(
            phase: .idle,
            detail: "снапшот и диск данных сброшены — закройте и откройте Stead"
        )
    }

    public mutating func markReady(_ source: ReadySource) {
        phase = .ready
        self.source = source
        detail = ""
    }

    public mutating func fail(_ reason: String) {
        phase = .failed
        detail = reason
    }
}
