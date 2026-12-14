// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest
@testable import SteadCore

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Ответ сервера профиля: формат, который iOS понимает как `.mobileconfig`.
final class ProfileServingTests: XCTestCase {
    private let profile = Data("<?xml version=\"1.0\"?><plist/>".utf8)

    private func text(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
    }

    private func split(_ response: Data) -> (head: String, body: Data) {
        let marker = Data("\r\n\r\n".utf8)
        guard let range = response.range(of: marker) else { return (text(response), Data()) }
        let head = String(decoding: response[..<range.lowerBound], as: UTF8.self)
        return (head, response[range.upperBound...])
    }

    func testServesProfileWithAppleContentType() {
        let response = ProfileServing.response(
            requestLine: "GET /ca.mobileconfig HTTP/1.1",
            profile: profile
        )
        let (head, body) = split(response)
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 200 OK\r\n"))
        XCTAssertTrue(head.contains("Content-Type: application/x-apple-aspen-config\r\n"))
        XCTAssertTrue(head.contains("Content-Disposition: attachment; filename=\"\(MobileConfig.fileName)\""))
        XCTAssertTrue(head.contains("Content-Length: \(profile.count)\r\n"))
        XCTAssertTrue(head.contains("Cache-Control: no-store\r\n"))
        XCTAssertEqual(body, profile, "тело ответа — ровно профиль, без добавок")
    }

    func testHeadHasLengthButNoBody() {
        let response = ProfileServing.response(
            requestLine: "HEAD /ca.mobileconfig HTTP/1.1",
            profile: profile
        )
        let (head, body) = split(response)
        XCTAssertTrue(head.contains("HTTP/1.1 200 OK\r\n"))
        XCTAssertTrue(head.contains("Content-Length: \(profile.count)\r\n"))
        XCTAssertTrue(body.isEmpty)
    }

    func testOtherPathsAreMissing() {
        let response = ProfileServing.response(
            requestLine: "GET /favicon.ico HTTP/1.1",
            profile: profile
        )
        XCTAssertTrue(text(response).hasPrefix("HTTP/1.1 404 Not Found\r\n"))
        XCTAssertFalse(split(response).body.isEmpty)
    }

    func testMissingCAIsNotAnEmptyProfile() {
        let response = ProfileServing.response(
            requestLine: "GET /ca.mobileconfig HTTP/1.1",
            profile: nil
        )
        XCTAssertTrue(text(response).hasPrefix("HTTP/1.1 404 Not Found\r\n"),
                      "без CA нельзя отдавать пустой профиль")
    }

    func testPostIsRejected() {
        let response = ProfileServing.response(
            requestLine: "POST /ca.mobileconfig HTTP/1.1",
            profile: profile
        )
        let (head, _) = split(response)
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 405 Method Not Allowed\r\n"))
        XCTAssertTrue(head.contains("Allow: GET, HEAD\r\n"))
    }

    func testGarbageRequestIsBadRequest() {
        let response = ProfileServing.response(requestLine: nil, profile: profile)
        XCTAssertTrue(text(response).hasPrefix("HTTP/1.1 400 Bad Request\r\n"))
    }

    func testQueryStringDoesNotChangeRoute() {
        XCTAssertEqual(ProfileServing.route("GET /ca.mobileconfig?v=1 HTTP/1.1")?.path,
                       ProfileServing.path)
        XCTAssertEqual(ProfileServing.route("get /ca.mobileconfig HTTP/1.1")?.method, "GET")
        XCTAssertNil(ProfileServing.route(""))
    }

    func testRequestLineFromRawRequest() {
        let raw = Data("GET /ca.mobileconfig HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8)
        XCTAssertEqual(ProfileServing.requestLine(raw), "GET /ca.mobileconfig HTTP/1.1")
        XCTAssertNil(ProfileServing.requestLine(Data()))
    }

    func testURLIsLoopback() {
        XCTAssertEqual(ProfileServing.url(port: 18_765)?.absoluteString,
                       "http://127.0.0.1:18765/ca.mobileconfig")
    }
}

/// Живой слушатель: профиль действительно отдаётся по http, как его заберёт Safari.
final class ProfileServerTests: XCTestCase {
    /// Коробка для результата запроса: `URLSession` отвечает на другой нити.
    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: (data: Data?, response: URLResponse?, error: Error?)

        init(data: Data? = nil, response: URLResponse? = nil, error: Error? = nil) {
            stored = (data, response, error)
        }

        func set(data: Data?, response: URLResponse?, error: Error?) {
            lock.lock(); defer { lock.unlock() }
            stored = (data, response, error)
        }

        var value: (data: Data?, response: URLResponse?, error: Error?) {
            lock.lock(); defer { lock.unlock() }
            return stored
        }
    }

    private func fetch(_ url: URL, method: String = "GET") throws -> (Data?, HTTPURLResponse?, Error?) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 10
        let box = ResultBox()
        let done = expectation(description: "ответ сервера профиля")
        URLSession.shared.dataTask(with: request) { data, response, error in
            box.set(data: data, response: response, error: error)
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 15)
        let result = box.value
        return (result.data, result.response as? HTTPURLResponse, result.error)
    }

    func testServerServesProfileOverHTTP() throws {
        let profile = Data("<?xml version=\"1.0\"?><plist><dict/></plist>".utf8)
        let server = ProfileServer(profile: { profile })
        try server.start()
        defer { server.stop() }

        XCTAssertGreaterThan(server.port, 0)
        let url = try XCTUnwrap(server.url)
        XCTAssertEqual(url.host, "127.0.0.1")

        let (data, response, error) = try fetch(url)
        XCTAssertNil(error)
        XCTAssertEqual(response?.statusCode, 200)
        XCTAssertEqual(response?.value(forHTTPHeaderField: "Content-Type"),
                       ProfileServing.contentType)
        XCTAssertEqual(data, profile)
    }

    func testServerWaitsForCertificateAndThenServesIt() throws {
        // Слушатель поднимается до создания CA: пока профиля нет — 404,
        // после создания — тот же адрес отдаёт профиль.
        let box = ResultBox()
        let server = ProfileServer(profile: {
            box.value.data
        })
        try server.start()
        defer { server.stop() }
        let url = try XCTUnwrap(server.url)

        let (dataBefore, responseBefore, _) = try fetch(url)
        XCTAssertEqual(responseBefore?.statusCode, 404)
        XCTAssertNotEqual(dataBefore, Data("<plist/>".utf8))

        let profile = Data("<plist/>".utf8)
        box.set(data: profile, response: nil, error: nil)
        let (dataAfter, responseAfter, errorAfter) = try fetch(url)
        XCTAssertNil(errorAfter)
        XCTAssertEqual(responseAfter?.statusCode, 200)
        XCTAssertEqual(dataAfter, profile)
    }

    func testServerIgnoresOtherPathsOverHTTP() throws {
        let server = ProfileServer(profile: { Data("<plist/>".utf8) })
        try server.start()
        defer { server.stop() }
        let url = try XCTUnwrap(server.url).deletingLastPathComponent().appendingPathComponent("other")

        let (_, response, _) = try fetch(url)
        XCTAssertEqual(response?.statusCode, 404)
    }
}

/// Распознавание состояния доверия профиля.
final class ProfileTrustTests: XCTestCase {
    private func ru(_ message: LocalizedMessage) -> String {
        message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
    }

    func testEvaluationMapsToThreeStates() {
        XCTAssertEqual(ProfileTrust.resolve(.notChecked), .unknown)
        XCTAssertEqual(ProfileTrust.resolve(.anchorMissing), .notInstalled)
        XCTAssertEqual(ProfileTrust.resolve(.anchorPresent), .notTrusted)
        XCTAssertEqual(ProfileTrust.resolve(.trusted), .trusted)
    }

    func testInstalledFlag() {
        XCTAssertFalse(ProfileTrust.unknown.isInstalled)
        XCTAssertFalse(ProfileTrust.notInstalled.isInstalled)
        XCTAssertTrue(ProfileTrust.notTrusted.isInstalled)
        XCTAssertTrue(ProfileTrust.trusted.isInstalled)
    }

    func testTitlesAndGuidance() throws {
        XCTAssertEqual(ru(ProfileTrust.trusted.title), "профиль установлен и доверен")
        XCTAssertNil(ProfileTrust.trusted.guidance, "когда всё работает, объяснять нечего")

        XCTAssertEqual(ru(ProfileTrust.notInstalled.title), "профиль не установлен")
        let notInstalled = ru(try XCTUnwrap(ProfileTrust.notInstalled.guidance))
        XCTAssertTrue(notInstalled.contains("Установить профиль"))

        XCTAssertEqual(ru(ProfileTrust.notTrusted.title), "профиль установлен, но не доверен")
        let notTrusted = ru(try XCTUnwrap(ProfileTrust.notTrusted.guidance))
        XCTAssertTrue(notTrusted.contains("Полное доверие"))
        XCTAssertTrue(notTrusted.contains("VPN и управление устройством"))

        XCTAssertEqual(ru(ProfileTrust.unknown.title), "доверие не проверено")
        XCTAssertNotNil(ProfileTrust.unknown.guidance)
    }

    /// Честные подсказки: без «самоподписанных» обходов и «игнорируйте предупреждение».
    func testGuidanceNeverSuggestsBypassingTrust() {
        for trust in [ProfileTrust.unknown, .notInstalled, .notTrusted, .trusted] {
            guard let guidance = trust.guidance else { continue }
            let value = ru(guidance).lowercased()
            XCTAssertFalse(value.contains("игнорир"))
            XCTAssertFalse(value.contains("самоподпис"))
            XCTAssertFalse(value.contains("обойти"))
        }
    }
}
