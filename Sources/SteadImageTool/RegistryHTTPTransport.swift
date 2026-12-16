import Foundation
import SteadCore
import OCIKit

/// Сетевой транспорт реестра для Linux-стенда (`steadimagetool oci-pull`).
///
/// На iPhone работает `URLSessionRegistryTransport`; на этой машине
/// `FoundationNetworking` слинкован со старой версией libcurl и не линкуется,
/// поэтому стенд использует системный `curl`. OCI-логика, параллельная
/// загрузка слоёв и проверка sha256 — те же, что в приложении.
struct LinuxRegistryTransport: RegistryTransport, @unchecked Sendable {
    func get(_ request: RegistryRequest) async throws -> RegistryResponse {
        try await perform(request, stream: false, onChunk: nil)
    }

    func download(
        _ request: RegistryRequest,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> RegistryResponse {
        try await perform(request, stream: true, onChunk: onChunk)
    }

    private func perform(
        _ request: RegistryRequest,
        stream: Bool,
        onChunk: (@Sendable (Data) -> Void)?
    ) async throws -> RegistryResponse {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("stead-registry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let headersURL = directory.appendingPathComponent("headers")
        let bodyURL = directory.appendingPathComponent("body")

        var arguments = [
            "-sS",
            "-L",
            "--max-time", "3600",
            "-D", headersURL.path,
            "-o", bodyURL.path,
            "-w", "%{http_code}",
        ]
        for (key, value) in request.headers.sorted(by: { $0.key < $1.key }) {
            arguments.append(contentsOf: ["-H", "\(key): \(value)"])
        }
        arguments.append(request.url.absoluteString)

        let (statusText, errorText) = try await runCurl(arguments)
        guard let status = Int(statusText.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw RegistryTransferInterrupted(reason: errorText.isEmpty ? "curl не вернул код ответа" : errorText)
        }
        let headers = parseHeaders(try? String(contentsOf: headersURL, encoding: .utf8))
        if stream, status == 200 {
            let handle = try FileHandle(forReadingFrom: bodyURL)
            defer { try? handle.close() }
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                onChunk?(chunk)
            }
            return RegistryResponse(status: status, headers: headers, body: Data())
        }
        let body = (try? Data(contentsOf: bodyURL)) ?? Data()
        return RegistryResponse(status: status, headers: headers, body: body)
    }

    private func parseHeaders(_ text: String?) -> [String: String] {
        guard let text else { return [:] }
        var result: [String: String] = [:]
        // Строки заголовков разделены CRLF: в Swift `\r\n` — один графемный
        // символ, поэтому режем по набору переводов строк, а не по `== "\n"`.
        for line in text.components(separatedBy: CharacterSet.newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let name = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
            result[name] = value
        }
        return result
    }

    private func runCurl(_ arguments: [String]) async throws -> (String, String) {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
            process.arguments = arguments
            let out = Pipe()
            let err = Pipe()
            process.standardOutput = out
            process.standardError = err
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: RegistryTransferInterrupted(reason: "curl: \(error)"))
                return
            }
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            let errData = err.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let stdout = String(decoding: outData, as: UTF8.self)
            let stderr = String(decoding: errData, as: UTF8.self)
            if process.terminationStatus != 0 {
                continuation.resume(
                    throwing: RegistryTransferInterrupted(
                        reason: stderr.isEmpty ? "curl завершился с кодом \(process.terminationStatus)" : stderr
                    )
                )
            } else {
                continuation.resume(returning: (stdout, stderr))
            }
        }
    }
}
