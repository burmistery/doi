#!/usr/bin/env python3
"""Единый генератор конфигурации Stead из config/stead.json."""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path


def swift_string(value: str) -> str:
    return json.dumps(value, ensure_ascii=False)


def main() -> int:
    root = Path(sys.argv[1])
    config = json.loads((root / "config/stead.json").read_text(encoding="utf-8"))
    app = config["app"]
    vm = config["vm"]
    ports = config["ports"]
    naming = config["naming"]
    logs = config["logs"]
    guest = config["guest"]

    # --- Swift: AppConfig.swift -------------------------------------------
    swift = f"""// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors
//
// СГЕНЕРИРОВАНО scripts/gen-config.sh из config/stead.json — не править руками.

import Foundation

public enum SteadConfig {{
    public enum App {{
        public static let displayName = {swift_string(app["displayName"])}
        public static let bundleID = {swift_string(app["bundleID"])}
        public static let supportDirectoryName = {swift_string(app["supportDirectoryName"])}
        public static let logsDirectoryName = {swift_string(app["logsDirectoryName"])}
        /// Конец окна «первой версии» (YYYY-MM-DD); пусто — окно закрыто
        /// (fail closed, иконка SteadFirst никому не выдаётся). Проставляется
        /// при отправке сборки в App Store = дата публикации + календарный месяц.
        public static let firstVersionWindowEnd = {swift_string(app.get("firstVersionWindowEnd", ""))}
    }}

    public enum VM {{
        public static let memoryMB = {to_int(vm["memoryMB"])}
        public static let cpus = {to_int(vm["cpus"])}
        public static let tbSizeMB = {to_int(vm["tbSizeMB"])}
        public static let stateNode = {swift_string(vm["stateNode"])}
        public static let coldTimeout: TimeInterval = {to_float(vm["coldTimeoutSeconds"])}
        public static let restoreTimeout: TimeInterval = {to_float(vm["restoreTimeoutSeconds"])}
    }}

    public enum Ports {{
        public static let hostDocker: UInt16 = {to_int(ports["hostDocker"])}
        public static let hostMonitor: UInt16 = {to_int(ports["hostMonitor"])}
        public static let hostControl: UInt16 = {to_int(ports["hostControl"])}
        public static let guestDocker: UInt16 = {to_int(ports["guestDocker"])}
        public static let guestControl: UInt16 = {to_int(ports["guestControl"])}
        public static let reserved: [UInt16] = [{", ".join(str(int(p)) for p in ports["reserved"])}]
        public static let reservedRange: String = "{ports["reserved"][0]}–{ports["reserved"][-1]}"
    }}

    public enum Naming {{
        public static let containerPrefix = {swift_string(naming["containerPrefix"])}
        public static let temporaryContainerPrefix = {swift_string(naming["temporaryContainerPrefix"])}
        public static let registryTempPrefix = {swift_string(naming["registryTempPrefix"])}
    }}

    public enum Logs {{
        public static let retentionDays = {to_int(logs["retentionDays"])}
        public static let maxTotalMB = {to_int(logs["maxTotalMB"])}
    }}

    public enum Guest {{
        public static let hostname = {swift_string(guest["hostname"])}
        public static let stateDir = {swift_string(guest["stateDir"])}
        public static let containerDir = {swift_string(guest["containerDir"])}
        public static let containerdDir = {swift_string(guest["containerdDir"])}
        public static let rootDevice = {swift_string(guest["rootDevice"])}
        public static let dataDevice = {swift_string(guest["dataDevice"])}
        public static let imagesDevice = {swift_string(guest["imagesDevice"])}
        public static let bridgeName = {swift_string(guest["bridgeName"])}
        public static let bridgeSubnet = {swift_string(guest["bridgeSubnet"])}
        public static let bridgeGateway = {swift_string(guest["bridgeGateway"])}
        public static let guestIP = {swift_string(guest["guestIP"])}
        public static let guestDNS = {swift_string(guest["guestDNS"])}
        public static let guestGateway = {swift_string(guest["guestGateway"])}
        public static let dockerListen = {swift_string(guest["dockerListen"])}
        public static let controlListen = {swift_string(guest["controlListen"])}
        public static let agentBinary = {swift_string(guest["agentBinary"])}
        public static let restoreWorkers = {to_int(guest["restoreWorkers"])}
        public static let fsckEpoch = {to_int(guest["fsckEpoch"])}
        public static let swapMB = {to_int(guest["swapMB"])}
    }}
}}
"""
    write(root / "Sources/SteadCore/SteadConfig.swift", swift)

    go_items = [
        ("configGuestHostname", json.dumps(guest["hostname"])),
        ("configGuestStateDir", json.dumps(guest["stateDir"])),
        ("configGuestContainerDir", json.dumps(guest["containerDir"])),
        ("configGuestContainerdDir", json.dumps(guest["containerdDir"])),
        ("configGuestRootDevice", json.dumps(guest["rootDevice"])),
        ("configGuestDataDevice", json.dumps(guest["dataDevice"])),
        ("configGuestImagesDevice", json.dumps(guest["imagesDevice"])),
        ("configBridgeName", json.dumps(guest["bridgeName"])),
        ("configBridgeSubnet", json.dumps(guest["bridgeSubnet"])),
        ("configBridgeGateway", json.dumps(guest["bridgeGateway"])),
        ("configGuestIP", json.dumps(guest["guestIP"])),
        ("configGuestDNS", json.dumps(guest["guestDNS"])),
        ("configDockerListen", json.dumps(guest["dockerListen"])),
        ("configControlListen", json.dumps(guest["controlListen"])),
        ("configGuestDockerPort", str(to_int(ports["guestDocker"]))),
        ("configGuestControlPort", str(to_int(ports["guestControl"]))),
        ("configContainerPrefix", json.dumps(naming["containerPrefix"])),
        ("configLogRetentionDays", to_int(logs["retentionDays"])),
        ("configLogMaxTotalMB", to_int(logs["maxTotalMB"])),
        ("configAgentBinary", json.dumps(guest["agentBinary"])),
        ("configRestoreWorkers", str(to_int(guest["restoreWorkers"]))),
        ("configGuestSwapMB", str(to_int(guest["swapMB"]))),
    ]
    width = max(len(name) for name, _ in go_items)
    go_consts = "\n".join(f"\t{name.ljust(width)} = {value}" for name, value in go_items)
    # --- Go: guest/agent/config_gen.go ------------------------------------
    go = f"""// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors
//
// Code generated by scripts/gen-config.sh from config/stead.json. DO NOT EDIT.

package main

const (
{go_consts}
)
"""
    write(root / "guest/agent/config_gen.go", go)

    # --- Shell: guest/init/stead.conf ------------------------------------
    def sh(value: str) -> str:
        return "'" + value.replace("'", "'\"'\"'") + "'"

    shell = f"""# СГЕНЕРИРОВАНО scripts/gen-config.sh из config/stead.json — не править руками.
STEAD_HOSTNAME={sh(guest["hostname"])}
STEAD_STATE_DIR={sh(guest["stateDir"])}
STEAD_CONTAINER_DIR={sh(guest["containerDir"])}
STEAD_CONTAINERD_DIR={sh(guest["containerdDir"])}
STEAD_ROOT_DEVICE={sh(guest["rootDevice"])}
STEAD_DATA_DEVICE={sh(guest["dataDevice"])}
STEAD_IMAGES_DEVICE={sh(guest["imagesDevice"])}
STEAD_AGENT_BINARY={sh(guest["agentBinary"])}
STEAD_GUEST_IP={sh(guest["guestIP"])}
STEAD_GUEST_DNS={sh(guest["guestDNS"])}
STEAD_GUEST_GATEWAY={sh(guest["guestGateway"])}
STEAD_GUEST_DOCKER_PORT={sh(str(ports["guestDocker"]))}
STEAD_GUEST_CONTROL_PORT={sh(str(ports["guestControl"]))}
STEAD_BRIDGE_NAME={sh(guest["bridgeName"])}
STEAD_BRIDGE_SUBNET={sh(guest["bridgeSubnet"])}
STEAD_BRIDGE_GATEWAY={sh(guest["bridgeGateway"])}
STEAD_AGENT_CONTROL_ARGS={sh("--control")}
STEAD_RESTORE_WORKERS={sh(str(guest["restoreWorkers"]))}
STEAD_FSCK_EPOCH={sh(str(guest["fsckEpoch"]))}
"""
    write(root / "guest/init/stead.conf", shell)

    # --- xtool.yml: bundleID ---------------------------------------------
    xtool = root / "App/xtool.yml"
    if xtool.exists():
        text = xtool.read_text(encoding="utf-8")
        text = re.sub(r"(?m)^bundleID:.*$", f"bundleID: {app['bundleID']}", text)
        xtool.write_text(text, encoding="utf-8")

    # --- Info.template.plist: display name -------------------------------
    plist = root / "App/Support/Info.template.plist"
    if plist.exists():
        text = plist.read_text(encoding="utf-8")
        text = re.sub(
            r"(<key>CFBundleDisplayName</key>\s*<string>)[^<]*(</string>)",
            lambda m: m.group(1) + app["displayName"] + m.group(2),
            text,
        )
        description = app["localNetworkUsageDescription"].replace("{name}", app["displayName"])
        text = re.sub(
            r"(<key>NSLocalNetworkUsageDescription</key>\s*<string>)[^<]*(</string>)",
            lambda m: m.group(1) + description + m.group(2),
            text,
        )
        plist.write_text(text, encoding="utf-8")

    return 0


def to_int(value) -> int:
    if not isinstance(value, int) or isinstance(value, bool):
        raise ValueError(f"expected integer, got {value!r}")
    return value


def to_float(value) -> str:
    if not isinstance(value, (int, float)) or isinstance(value, bool):
        raise ValueError(f"expected number, got {value!r}")
    return f"{float(value):g}"


def write(path: Path, content: str) -> None:
    if not path.parent.exists():
        raise FileNotFoundError(f"directory missing: {path.parent}")
    path.write_text(content, encoding="utf-8")


if __name__ == "__main__":
    raise SystemExit(main())
