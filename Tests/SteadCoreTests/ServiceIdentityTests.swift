// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Чей контейнер и как называется новый: правила, из-за которых два сервиса с
/// одним образом показывали одно имя и одинаково на него действовали.
final class ServiceIdentityTests: XCTestCase {
    // MARK: - Помощники

    private func service(
        id: String,
        title: String = "nginx",
        image: String = "nginx:alpine",
        containerName: String? = nil
    ) -> CatalogService {
        CatalogService(
            id: id,
            title: title,
            summary: image,
            image: image,
            category: .web,
            ports: ["80:80"],
            memoryLimitMB: 128,
            origin: .custom,
            containerName: containerName
        )
    }

    private func container(
        id: String,
        name: String,
        image: String = "nginx:alpine",
        labels: [String: String] = [:],
        state: ContainerStatus = .running
    ) -> ContainerSummary {
        ContainerSummary(id: id, names: ["/\(name)"], image: image, state: state, labels: labels)
    }

    // MARK: - Принадлежность

    func testTwoServicesWithSameImageGetDifferentContainers() {
        let first = service(id: "custom-aaa111")
        let second = service(id: "custom-bbb222")
        let firstContainer = container(id: "c1", name: first.resolvedName, labels: ["stead.service": first.id])
        let secondContainer = container(id: "c2", name: second.resolvedName, labels: ["stead.service": second.id])

        let resolution = ContainerOwnership.resolve(
            services: [first, second],
            containers: [firstContainer, secondContainer]
        )

        XCTAssertEqual(resolution.containerByService[first.id], "c1")
        XCTAssertEqual(resolution.containerByService[second.id], "c2")
        XCTAssertEqual(resolution.serviceByContainer["c1"], first.id)
        XCTAssertEqual(resolution.serviceByContainer["c2"], second.id)
    }

    func testLabelBeatsMatchingName() {
        let first = service(id: "custom-aaa111")
        let second = service(id: "custom-bbb222")
        // Контейнер назван как у первого, но помечен вторым: имя — слабее метки.
        let owned = container(id: "c1", name: first.resolvedName, labels: ["stead.service": second.id])

        let resolution = ContainerOwnership.resolve(services: [first, second], containers: [owned])

        XCTAssertEqual(resolution.containerByService[second.id], "c1")
        XCTAssertNil(resolution.containerByService[first.id])
    }

    func testBindingBeatsLabel() {
        let first = service(id: "custom-aaa111")
        let second = service(id: "custom-bbb222")
        let owned = container(id: "c1", name: "shared", labels: ["stead.service": second.id])

        let resolution = ContainerOwnership.resolve(
            services: [first, second],
            containers: [owned],
            bindings: [first.id: "c1"]
        )

        XCTAssertEqual(resolution.containerByService[first.id], "c1")
        XCTAssertNil(resolution.containerByService[second.id])
    }

    func testUnlabeledContainerGoesToOneServiceOnly() {
        let first = service(id: "custom-aaa111")
        let second = service(id: "custom-bbb222")
        // Контейнер прошлой сборки: без метки и с другим именем.
        let legacy = container(id: "c1", name: "old-nginx")

        let resolution = ContainerOwnership.resolve(services: [first, second], containers: [legacy])

        XCTAssertEqual(resolution.serviceByContainer["c1"], first.id, "контейнер прошлой сборки достаётся ровно одному сервису")
        XCTAssertNil(resolution.containerByService[second.id], "второй сервис с тем же образом не получает тот же контейнер")
    }

    func testLabeledContainerIsNotSharedByImage() {
        let stranger = container(id: "c1", name: "someone-else", labels: ["stead.service": "deleted-service"])
        let resolution = ContainerOwnership.resolve(
            services: [service(id: "custom-aaa111")],
            containers: [stranger]
        )

        XCTAssertTrue(resolution.serviceByContainer.isEmpty, "контейнер с чужой меткой не достаётся сервису по образу")
    }

    func testHistoricalNameIsRecognized() {
        let target = service(id: "nginx")
        let legacy = container(id: "c1", name: "stead-nginx")

        let resolution = ContainerOwnership.resolve(services: [target], containers: [legacy])

        XCTAssertEqual(resolution.containerByService["nginx"], "c1")
    }

    // MARK: - Имена

    func testUniqueKeepsFreeName() {
        XCTAssertEqual(ContainerName.unique("nginx", taken: []), "nginx")
        XCTAssertEqual(ContainerName.unique("nginx", taken: ["redis"]), "nginx")
    }

    func testUniqueAddsNumberWhenTaken() {
        XCTAssertEqual(ContainerName.unique("nginx", taken: ["nginx"]), "nginx-2")
        XCTAssertEqual(ContainerName.unique("nginx", taken: ["nginx", "nginx-2"]), "nginx-3")
    }

    func testUniqueFitsDockerLimit() {
        let base = String(repeating: "a", count: 63)
        let name = ContainerName.unique(base, taken: [base])
        XCTAssertLessThanOrEqual(name.count, ContainerName.maxLength)
        XCTAssertTrue(ServiceDraft.isValidName(name))
    }

    func testCloneNamesAreDistinctForThreeCopies() {
        var taken: Set<String> = []
        var names: [String] = []
        for _ in 0..<3 {
            let name = ContainerName.clone(of: "nginx", taken: taken)
            names.append(name)
            taken.insert(name)
        }

        XCTAssertEqual(names, ["nginx-copy", "nginx-2", "nginx-3"])
        XCTAssertEqual(Set(names).count, 3)
    }

    func testCloneOfUserNamedServiceKeepsBase() {
        XCTAssertEqual(ContainerName.clone(of: "my-nginx", taken: ["my-nginx"]), "my-nginx-copy")
        XCTAssertEqual(ContainerName.clone(of: "my-nginx", taken: ["my-nginx-copy"]), "my-nginx-2")
    }

    func testConflictingServiceFindsOwner() {
        let catalog = service(id: "nginx", title: "Nginx")
        let clone = service(id: "custom-aaa111", title: "nginx", containerName: "nginx-copy")

        let conflict = ContainerName.conflictingService(
            for: "nginx-copy",
            among: [catalog, clone]
        )
        XCTAssertEqual(conflict?.id, "custom-aaa111")

        let own = ContainerName.conflictingService(for: "nginx-copy", among: [catalog, clone], ignoringID: "custom-aaa111")
        XCTAssertNil(own, "сервис не спорит сам с собой при правке")

        XCTAssertNil(ContainerName.conflictingService(for: "   ", among: [catalog, clone]))
        XCTAssertNil(ContainerName.conflictingService(for: "free", among: [catalog, clone]))
    }
}
