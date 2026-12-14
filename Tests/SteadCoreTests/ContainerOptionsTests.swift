// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Проверка значений расширенных параметров: ошибка называет параметр, а
/// «не задано» не превращается в «задано нулём».
final class ContainerOptionsTests: XCTestCase {
    // MARK: - Процессор

    func testCPUsBecomeNanoCPUs() throws {
        XCTAssertEqual(ContainerOptions.nanoCPUs("0.5"), 500_000_000)
        XCTAssertEqual(ContainerOptions.nanoCPUs("2"), 2_000_000_000)
        XCTAssertEqual(ContainerOptions.nanoCPUs("1.5"), 1_500_000_000)

        let options = try ContainerOptions(cpus: "0.5").validated()
        XCTAssertEqual(options.cpus, "0.5")
    }

    func testBadCPUsIsRejectedWithParameterName() {
        XCTAssertNil(ContainerOptions.nanoCPUs("12xx"))
        XCTAssertNil(ContainerOptions.nanoCPUs("0"))
        XCTAssertNil(ContainerOptions.nanoCPUs("-1"))

        XCTAssertThrowsError(try ContainerOptions(cpus: "12xx").validated()) { error in
            guard case .badValue(let option, let value, let reason)? = error as? ContainerOptionError else {
                return XCTFail("ожидали отказ по параметру, пришло: \(error)")
            }
            XCTAssertEqual(option.key, "container.param.cpus.title")
            XCTAssertEqual(value, "12xx")
            XCTAssertEqual(reason.key, "container.option.cpus.error.number")
        }
    }

    /// Отказ вместе со значением — тоже сообщение: ключ и две подстановки
    /// (значение и причина), чтобы приложение сказало это на своём языке.
    func testErrorDetailCarriesValueAndReason() {
        XCTAssertThrowsError(try ContainerOptions(cpus: "12xx").validated()) { error in
            guard let option = error as? ContainerOptionError else {
                return XCTFail("ожидали отказ параметра, пришло: \(error)")
            }
            XCTAssertEqual(option.detail.key, "container.option.error.value")
            XCTAssertEqual(option.detail.values.first, .text("12xx"))
            guard case .message(let reason)? = option.detail.values.last else {
                return XCTFail("причина — вложенное сообщение: \(option.detail.values)")
            }
            XCTAssertEqual(reason.key, "container.option.cpus.error.number")
        }
    }

    // MARK: - Размеры и длительности

    func testMemoryAndShmSizesAreParsed() throws {
        XCTAssertEqual(ContainerOptions.bytes("256m"), 256 * 1024 * 1024)
        XCTAssertEqual(ContainerOptions.bytes("1g"), 1024 * 1024 * 1024)
        XCTAssertEqual(ContainerOptions.bytes("512k"), 512 * 1024)
        XCTAssertEqual(ContainerOptions.bytes("1048576"), 1_048_576)
        XCTAssertNil(ContainerOptions.bytes("12xx"))

        let options = try ContainerOptions(shmSize: "64m").validated()
        XCTAssertEqual(options.shmSize, "64m")
        XCTAssertThrowsError(try ContainerOptions(shmSize: "12xx").validated())
    }

    func testDurationsAreParsedIntoNanoseconds() {
        XCTAssertEqual(ContainerOptions.duration("30s"), 30_000_000_000)
        XCTAssertEqual(ContainerOptions.duration("1m"), 60_000_000_000)
        XCTAssertEqual(ContainerOptions.duration("500ms"), 500_000_000)
        XCTAssertNil(ContainerOptions.duration("30"))
        XCTAssertNil(ContainerOptions.duration("скоро"))
    }

    // MARK: - Списки

    func testDNSAddressesAreValidated() throws {
        let options = try ContainerOptions(dns: ["1.1.1.1", " 8.8.8.8 "]).validated()
        XCTAssertEqual(options.dns, ["1.1.1.1", "8.8.8.8"])

        XCTAssertThrowsError(try ContainerOptions(dns: ["localhost"]).validated()) { error in
            guard case .badValue(let option, _, let reason)? = error as? ContainerOptionError else {
                return XCTFail("ожидали отказ по параметру, пришло: \(error)")
            }
            XCTAssertEqual(option.key, "container.param.dns.title")
            XCTAssertEqual(reason.key, "container.option.dns.error.address")
        }
        XCTAssertThrowsError(try ContainerOptions(dns: ["999.1.1.1"]).validated())
    }

    func testExtraHostsNeedNameAndAddress() throws {
        let options = try ContainerOptions(extraHosts: ["db:192.168.1.10", "host.docker.internal:host-gateway"])
            .validated()
        XCTAssertEqual(options.extraHosts.count, 2)

        XCTAssertThrowsError(try ContainerOptions(extraHosts: ["db"]).validated())
        XCTAssertThrowsError(try ContainerOptions(extraHosts: ["db:не-адрес"]).validated())
    }

    func testSysctlAndUlimitAreParsed() throws {
        let options = try ContainerOptions(
            ulimits: ["nofile=1024:2048", "nproc=100"],
            sysctls: ["net.ipv4.ip_forward=1"]
        ).validated()
        XCTAssertEqual(options.sysctls, ["net.ipv4.ip_forward=1"])
        XCTAssertEqual(options.ulimits, ["nofile=1024:2048", "nproc=100"])

        XCTAssertThrowsError(try ContainerOptions(sysctls: ["без-точки=1"]).validated())
        XCTAssertThrowsError(try ContainerOptions(ulimits: ["nofile=2048:1024"]).validated())
        XCTAssertThrowsError(try ContainerOptions(ulimits: ["nofile"]).validated())
    }

    func testCapabilitiesAreUppercaseAndNotEmpty() throws {
        XCTAssertEqual(try ContainerOptions(capAdd: ["NET_ADMIN"]).validated().capAdd, ["NET_ADMIN"])
        // Список прав наизусть не проверяем: движок знает свои права лучше нас.
        XCTAssertNoThrow(try ContainerOptions(capAdd: ["SYS_PTRACE_2"]).validated())
        XCTAssertThrowsError(try ContainerOptions(capAdd: ["net_admin"]).validated())
        XCTAssertThrowsError(try ContainerOptions(capDrop: ["NET ADMIN"]).validated())
    }

    func testSecurityOptAcceptsFlagsAndPairs() throws {
        XCTAssertNoThrow(try ContainerOptions(securityOpt: ["no-new-privileges"]).validated())
        XCTAssertNoThrow(try ContainerOptions(securityOpt: ["seccomp=unconfined"]).validated())
        XCTAssertThrowsError(try ContainerOptions(securityOpt: ["просто так"]).validated())
    }

    // MARK: - Прочее

    func testHostnameUserAndWorkdir() throws {
        let options = try ContainerOptions(
            hostname: " mail.local ",
            user: "1000:1000",
            workdir: "/app"
        ).validated()
        XCTAssertEqual(options.hostname, "mail.local")
        XCTAssertEqual(options.user, "1000:1000")
        XCTAssertEqual(options.workdir, "/app")

        XCTAssertThrowsError(try ContainerOptions(hostname: "имя хоста").validated())
        XCTAssertThrowsError(try ContainerOptions(hostname: "-bad").validated())
        XCTAssertThrowsError(try ContainerOptions(workdir: "app").validated())
        XCTAssertThrowsError(try ContainerOptions(user: "пользователь с пробелом").validated())
    }

    func testStopSignalAndTmpfs() throws {
        XCTAssertNoThrow(try ContainerOptions(stopSignal: "SIGINT").validated())
        XCTAssertNoThrow(try ContainerOptions(stopSignal: "TERM").validated())
        XCTAssertNoThrow(try ContainerOptions(stopSignal: "15").validated())
        XCTAssertThrowsError(try ContainerOptions(stopSignal: "SIG INT").validated())

        XCTAssertNoThrow(try ContainerOptions(tmpfs: ["/tmp", "/run:size=64m"]).validated())
        XCTAssertThrowsError(try ContainerOptions(tmpfs: ["tmp"]).validated())
    }

    func testRestartPolicyAllowsOnlyNoAndOnFailure() throws {
        XCTAssertEqual(ContainerOptions.parseRestart("no")?.name, "no")
        XCTAssertEqual(ContainerOptions.parseRestart("on-failure")?.name, "on-failure")
        XCTAssertEqual(ContainerOptions.parseRestart("on-failure:3")?.retries, 3)
        XCTAssertNil(ContainerOptions.parseRestart("always"))
        XCTAssertNil(ContainerOptions.parseRestart("unless-stopped"))

        // Отказ объясняет причину: среда поднимала бы контейнер сама.
        XCTAssertThrowsError(try ContainerOptions(restart: "always").validated()) { error in
            guard case .badValue(_, let value, let reason)? = error as? ContainerOptionError else {
                return XCTFail("ожидали отказ по параметру, пришло: \(error)")
            }
            XCTAssertEqual(value, "always")
            XCTAssertEqual(reason.key, "container.option.restart.error.always")
        }
    }

    func testHealthcheckNeedsCommand() throws {
        let health = try ContainerOptions(
            health: .init(command: "curl -f http://localhost/", interval: "30s", timeout: "5s", retries: 3)
        ).validated().health
        XCTAssertEqual(health?.command, "curl -f http://localhost/")
        XCTAssertEqual(health?.interval, "30s")

        XCTAssertThrowsError(try ContainerOptions(health: .init(interval: "30s")).validated())
        XCTAssertThrowsError(try ContainerOptions(health: .init(command: "true", interval: "много")).validated())
        XCTAssertThrowsError(try ContainerOptions(health: .init(command: "true", retries: 0)).validated())
    }

    func testClearedFlagsAreNotStored() throws {
        let options = try ContainerOptions(privileged: false, readOnlyRootfs: false, initProcess: false).validated()
        XCTAssertNil(options.privileged)
        XCTAssertNil(options.readOnlyRootfs)
        XCTAssertNil(options.initProcess)
        XCTAssertTrue(options.isEmpty)
    }

    func testEmptyOptionsSaySo() {
        XCTAssertTrue(ContainerOptions().isEmpty)
        XCTAssertEqual(ContainerOptions().assignedKeys, [])
        XCTAssertFalse(ContainerOptions(dns: ["1.1.1.1"]).isEmpty)
        XCTAssertEqual(ContainerOptions(dns: ["1.1.1.1"]).assignedKeys, [.dns])
    }

    // MARK: - Хранение

    func testUnsetOptionsAreAbsentFromJSON() throws {
        let data = try JSONEncoder().encode(ContainerOptions(dns: ["1.1.1.1"]))
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertEqual(json["dns"] as? [String], ["1.1.1.1"])
        // «Не задано» — это отсутствие ключа, а не пустой список.
        XCTAssertNil(json["capAdd"])
        XCTAssertNil(json["privileged"])
        XCTAssertNil(json["cpus"])
    }

    func testRoundTripKeepsEveryField() throws {
        let options = ContainerOptions(
            hostname: "mail.local",
            user: "1000",
            workdir: "/app",
            entrypoint: "/bin/sh -c",
            cmd: "echo hello",
            health: .init(command: "true", interval: "30s", timeout: "5s", retries: 3),
            capAdd: ["NET_ADMIN"],
            capDrop: ["NET_RAW"],
            privileged: true,
            securityOpt: ["no-new-privileges"],
            readOnlyRootfs: true,
            dns: ["1.1.1.1"],
            dnsSearch: ["example.local"],
            dnsOptions: ["ndots:2"],
            extraHosts: ["db:192.168.1.10"],
            initProcess: true,
            stopSignal: "SIGINT",
            tmpfs: ["/tmp:size=64m"],
            ulimits: ["nofile=1024:2048"],
            sysctls: ["net.ipv4.ip_forward=1"],
            cpus: "0.5",
            pidsLimit: 200,
            shmSize: "256m",
            restart: "on-failure:3"
        )
        let data = try JSONEncoder().encode(options)
        let decoded = try JSONDecoder().decode(ContainerOptions.self, from: data)
        XCTAssertEqual(decoded, options)
    }

    func testOldRecordWithoutOptionsDecodes() throws {
        let data = Data(#"{"dns":["1.1.1.1"]}"#.utf8)
        let options = try JSONDecoder().decode(ContainerOptions.self, from: data)
        XCTAssertEqual(options.dns, ["1.1.1.1"])
        XCTAssertEqual(options.capAdd, [])
        XCTAssertNil(options.hostname)
    }

    func testShortLabelsDescribeOnlySetParameters() {
        let options = ContainerOptions(capAdd: ["NET_ADMIN"], dns: ["1.1.1.1"])
        // Подпись — ключ каталога и значение-аргумент: слова выберет приложение.
        XCTAssertEqual(options.shortLabel(for: .dns)?.key, "container.option.dns.label")
        XCTAssertEqual(options.shortLabel(for: .dns)?.placeholders, ["1.1.1.1"])
        XCTAssertEqual(options.shortLabel(for: .capAdd)?.key, "container.option.cap-add.label")
        XCTAssertEqual(options.shortLabel(for: .capAdd)?.placeholders, ["NET_ADMIN"])
        XCTAssertNil(options.shortLabel(for: .privileged))
    }

    /// У числа в подписи своя форма: `%d`, а не `%@`, — иначе «процессов 200»
    /// печаталось бы строкой.
    func testNumericLabelUsesNumberPlaceholder() {
        let label = ContainerOptions(pidsLimit: 200).shortLabel(for: .pidsLimit)
        XCTAssertEqual(label?.key, "container.option.pids-limit.label")
        XCTAssertEqual(label?.values, [.number(200)])
    }
}
