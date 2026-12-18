// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors
//
// СГЕНЕРИРОВАНО scripts/gen-config.sh из config/stead.json — не править руками.

import Foundation

public enum SteadConfig {
    public enum App {
        public static let displayName = "Stead"
        public static let bundleID = "dev.stead.app"
        public static let supportDirectoryName = "Stead"
        public static let logsDirectoryName = "SteadLogs"
        /// Конец окна «первой версии» (YYYY-MM-DD); пусто — окно закрыто
        /// (fail closed, иконка SteadFirst никому не выдаётся). Проставляется
        /// при отправке сборки в App Store = дата публикации + календарный месяц.
        public static let firstVersionWindowEnd = ""
    }

    public enum VM {
        public static let memoryMB = 1536
        public static let cpus = 4
        public static let tbSizeMB = 256
        public static let stateNode = "qemukitstate"
        public static let coldTimeout: TimeInterval = 480
        public static let restoreTimeout: TimeInterval = 480
    }

    public enum Ports {
        public static let hostDocker: UInt16 = 23750
        public static let hostMonitor: UInt16 = 23751
        public static let hostControl: UInt16 = 23752
        public static let guestDocker: UInt16 = 2375
        public static let guestControl: UInt16 = 2376
        public static let reserved: [UInt16] = [2375, 2376, 2377]
        public static let reservedRange: String = "2375–2377"
    }

    public enum Naming {
        public static let containerPrefix = "stead-"
        public static let temporaryContainerPrefix = "stead-"
        public static let registryTempPrefix = "stead-registry-"
    }

    public enum Logs {
        public static let retentionDays = 7
        public static let maxTotalMB = 200
    }

    public enum Guest {
        public static let hostname = "stead"
        public static let stateDir = "/var/lib/stead"
        public static let containerDir = "/var/lib/stead/containers"
        public static let containerdDir = "/var/lib/containerd"
        public static let rootDevice = "/dev/vda"
        public static let dataDevice = "/dev/vdb"
        public static let imagesDevice = "/dev/vdc"
        public static let bridgeName = "stead0"
        public static let bridgeSubnet = "172.18.0.0/16"
        public static let bridgeGateway = "172.18.0.1"
        public static let guestIP = "10.0.2.15"
        public static let guestDNS = "10.0.2.3"
        public static let guestGateway = "10.0.2.2"
        public static let dockerListen = "0.0.0.0:2375"
        public static let controlListen = "0.0.0.0:2376"
        public static let agentBinary = "stead-agent"
        public static let restoreWorkers = 4
        public static let fsckEpoch = 1
        public static let swapMB = 4096
    }
}
