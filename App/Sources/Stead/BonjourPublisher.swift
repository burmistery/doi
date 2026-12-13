// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import SteadCore
import UIKit

/// Имя телефона так, как его видит человек: «iPhone vburmistrov».
///
/// iOS 16+ без отдельного разрешения отдаёт общее «iPhone» — тогда честно
/// публикуем «Stead», а не выдумываем имя.
enum DeviceName {
    @MainActor
    static func displayName() -> String {
        UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Публикация сервиса `_stead._tcp` в локальной сети через Bonjour.
///
/// Это то, что делает телефон видимым без настройки сервера: любой
/// Bonjour-браузер (`avahi-browse -rt _stead._tcp`, «Обзор сети» на Mac)
/// показывает имя экземпляра и порты из TXT-записей. Публикуется на переднем
/// плане; при уходе в фон система снимает запись сама.
@MainActor
final class BonjourPublisher {
    private var service: NetService?
    private(set) var published: BonjourRecord?

    /// Публикует запись, если она изменилась. Повторные вызовы с тем же
    /// составом портов ничего не делают: иначе сервис мигал бы в сети.
    func publish(_ record: BonjourRecord) {
        guard record != published else { return }
        stop()
        let service = NetService(
            domain: BonjourRecord.domain,
            type: BonjourRecord.serviceType + ".",
            name: record.instanceName,
            port: Int32(record.port)
        )
        service.setTXTRecord(record.txtData)
        service.publish()
        self.service = service
        published = record
    }

    func stop() {
        service?.stop()
        service = nil
        published = nil
    }
}
