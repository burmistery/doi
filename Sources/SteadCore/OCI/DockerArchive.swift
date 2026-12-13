// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

public enum DockerArchiveError: Error, Equatable, CustomStringConvertible {
    /// Образ есть в списке, но его манифеста/конфига/слоя нет на диске.
    case imageNotStored(String)
    case manifestUnreadable(String)
    case badReference(String)

    public var description: String {
        switch self {
        case .imageNotStored(let reference):
            return "образа \(reference) нет в хранилище на iPhone"
        case .manifestUnreadable(let reason):
            return "манифест образа не разбирается: \(reason)"
        case .badReference(let reference):
            return "непонятная ссылка на образ «\(reference)»"
        }
    }
}

/// Docker-archive `tar` из OCI-layout — то, что ждёт `POST /images/load`.
///
/// Оба формата хранят одни и те же байты, отличается только оглавление:
///
///     OCI layout                    docker-archive
///     index.json                    manifest.json   (Config + RepoTags + Layers)
///     blobs/sha256/<manifest>       repositories    (репозиторий → тег → слой)
///     blobs/sha256/<config>         <config hex>.json
///     blobs/sha256/<layer>          <layer hex>/layer.tar
///
/// Поэтому архив собирается на лету: заголовки tar и два маленьких файла
/// собираются в памяти, а блобы читаются с диска кусками по 64 КиБ и уходят в
/// поток. Копии на диск и образа целиком в памяти нет: слой бывает в сотни
/// мегабайт, а на телефоне это половина свободного места.
///
/// Слои кладутся ровно теми байтами, что скачал реестр (gzip), — `docker load`
/// распаковывает их сам. Распаковать и заново упаковать `layer.tar` значило бы
/// прогнать сотни мегабайт через CPU телефона без пользы.
public struct DockerArchive: Sendable {
    /// Размер куска при чтении блоба с диска.
    public static let chunkSize = 64 * 1024
    /// Два нулевых блока — конец архива.
    public static let endOfArchive: Int64 = 1024

    public let layout: ImageLayout

    public init(layout: ImageLayout) {
        self.layout = layout
    }

    /// Сколько байт займёт архив целиком. Нужно для `Content-Length`: по нему
    /// видно прогресс, и транспорт не гадает о размере тела.
    public func size(of reference: String) throws -> Int64 {
        try entries(for: reference).reduce(Int64(0)) { $0 + 512 + Self.padded($1.size) }
            + Self.endOfArchive
    }

    /// Поток кусков архива: заголовок tar, данные, хвост из двух нулевых блоков.
    /// Блобы читаются по мере запроса, а не при создании потока.
    public func stream(for reference: String) throws -> Stream {
        Stream(entries: try entries(for: reference), chunkSize: Self.chunkSize)
    }

    /// Тело запроса для `POST /images/load`: тот же поток кусков, с известной
    /// длиной — по ней считается прогресс и видно, сколько осталось.
    public func body(for reference: String) throws -> DockerBody {
        let stream = try stream(for: reference)
        return DockerBody(
            contentLength: stream.totalBytes,
            next: { try stream.next() },
            close: { stream.close() }
        )
    }

    /// Записи архива в порядке следования. Внутри — только ссылки на файлы:
    /// блобы отсюда в память не читаются, размеры берутся из индекса.
    func entries(for reference: String) throws -> [Entry] {
        guard let descriptor = try layout.image(reference: reference) else {
            throw DockerArchiveError.imageNotStored(reference)
        }
        let manifestData: Data
        do {
            manifestData = try layout.blob(descriptor.digest)
        } catch {
            throw DockerArchiveError.imageNotStored(reference)
        }
        // Манифест — сотни байт на образ: его прочитать целиком дешевле, чем
        // угадывать конфиг и слои по именам файлов.
        let manifest: StoredManifest
        do {
            manifest = try JSONDecoder().decode(StoredManifest.self, from: manifestData)
        } catch {
            throw DockerArchiveError.manifestUnreadable(String(describing: error))
        }

        let configHex = try Self.hex(of: manifest.config.digest)
        let configURL = try existingBlob(manifest.config.digest)

        var layers: [(hex: String, url: URL, size: Int64)] = []
        for layer in manifest.layers {
            let hex = try Self.hex(of: layer.digest)
            let url = try existingBlob(layer.digest)
            guard let size = layout.blobSize(layer.digest) else {
                throw ImageLayoutError.blobMissing(layer.digest)
            }
            layers.append((hex, url, size))
        }

        let split = DockerClient.ImageReference.split(reference)
        guard !split.repository.isEmpty else {
            throw DockerArchiveError.badReference(reference)
        }
        let tag = split.tag.isEmpty ? "latest" : split.tag

        var entries: [Entry] = []
        let manifestJSON = try Self.manifestJSON(
            config: "\(configHex).json",
            repoTag: "\(split.repository):\(tag)",
            layers: layers.map { "\($0.hex)/layer.tar" }
        )
        entries.append(Entry(name: "manifest.json", size: Int64(manifestJSON.count), source: .inline(manifestJSON)))

        let repositoriesJSON = Self.repositoriesJSON(
            repository: split.repository,
            tag: tag,
            topLayer: layers.last?.hex ?? configHex
        )
        entries.append(
            Entry(name: "repositories", size: Int64(repositoriesJSON.count), source: .inline(repositoriesJSON))
        )

        let configSize = layout.blobSize(manifest.config.digest) ?? 0
        entries.append(Entry(name: "\(configHex).json", size: configSize, source: .file(configURL)))
        for layer in layers {
            // Каталог слоя — отдельной записью: docker раскладывает архив во
            // временный каталог и на самосоздание подкаталогов не полагается.
            entries.append(Entry(name: "\(layer.hex)/", size: 0, source: .inline(Data()), isDirectory: true))
            entries.append(Entry(name: "\(layer.hex)/layer.tar", size: layer.size, source: .file(layer.url)))
        }
        return entries
    }

    private func existingBlob(_ digest: String) throws -> URL {
        guard let url = try? layout.blobURL(for: digest),
              FileManager.default.fileExists(atPath: url.path) else {
            throw ImageLayoutError.blobMissing(digest)
        }
        return url
    }

    private static func hex(of digest: String) throws -> String {
        guard let hex = ImageLayout.hex(from: digest) else {
            throw ImageLayoutError.badDigest(digest)
        }
        return hex
    }

    static func manifestJSON(config: String, repoTag: String, layers: [String]) throws -> Data {
        let item: [String: Any] = [
            "Config": config,
            "RepoTags": [repoTag],
            "Layers": layers,
        ]
        return try JSONSerialization.data(
            withJSONObject: [item],
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
    }

    static func repositoriesJSON(repository: String, tag: String, topLayer: String) -> Data {
        // Собираем руками: репозиторий приходит из пользовательского ввода, а
        // `JSONSerialization` для двух ключей тянет лишний разбор.
        let repo = jsonEscaped(repository)
        let tagText = jsonEscaped(tag)
        return Data("{\"\(repo)\":{\"\(tagText)\":\"\(topLayer)\"}}".utf8)
    }

    /// Строка, готовая к подстановке внутрь JSON-кавычек.
    static func jsonEscaped(_ text: String) -> String {
        var result = ""
        for character in text {
            switch character {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default: result.append(character)
            }
        }
        return result
    }

    static func padded(_ size: Int64) -> Int64 {
        (size + 511) / 512 * 512
    }

    struct StoredManifest: Decodable {
        var config: Descriptor
        var layers: [Descriptor]

        struct Descriptor: Decodable {
            var digest: String
        }
    }

    struct Entry: Sendable, Equatable {
        var name: String
        /// Размер данных записи (без заголовка и выравнивания).
        var size: Int64
        var source: Source
        var isDirectory: Bool = false

        enum Source: Sendable, Equatable {
            case inline(Data)
            case file(URL)
        }
    }

    /// Читает архив по кускам: очередной вызов `next()` отдаёт не больше
    /// `chunkSize` байт. Файл блоба открывается на время записи и закрывается
    /// сразу после неё.
    public final class Stream: @unchecked Sendable {
        public let totalBytes: Int64
        private let entries: [Entry]
        private let chunkSize: Int

        private var entryIndex = 0
        private var phase: Phase = .header
        private var handle: FileHandle?
        private var remaining: Int64 = 0
        private var padding: Int64 = 0
        private var inline = Data()
        private var finished = false

        private enum Phase {
            case header
            case data
            case padding
        }

        init(entries: [Entry], chunkSize: Int) {
            self.entries = entries
            self.chunkSize = chunkSize
            self.totalBytes = entries.reduce(Int64(0)) { $0 + 512 + DockerArchive.padded($1.size) }
                + DockerArchive.endOfArchive
        }

        deinit { try? handle?.close() }

        /// Следующий кусок архива. `nil` — архив закончился и был отдан целиком.
        public func next() throws -> Data? {
            if finished { return nil }
            while true {
                guard entryIndex < entries.count else {
                    finished = true
                    closeEntry()
                    return Data(count: Int(DockerArchive.endOfArchive))
                }
                let entry = entries[entryIndex]
                switch phase {
                case .header:
                    try open(entry)
                    phase = entry.size > 0 ? .data : .padding
                    return Tar.header(name: entry.name, size: entry.size, isDirectory: entry.isDirectory)
                case .data:
                    if let chunk = try readChunk() { return chunk }
                    phase = .padding
                case .padding:
                    let tail = padding
                    closeEntry()
                    entryIndex += 1
                    phase = .header
                    if tail > 0 { return Data(count: Int(tail)) }
                }
            }
        }

        /// Закрыть недописанный файл: отмена отправки не должна держать
        /// дескриптор открытым до конца жизни объекта.
        public func close() {
            closeEntry()
            finished = true
        }

        private func open(_ entry: Entry) throws {
            remaining = entry.size
            padding = DockerArchive.padded(entry.size) - entry.size
            switch entry.source {
            case .inline(let data):
                inline = data
                handle = nil
            case .file(let url):
                inline = Data()
                do {
                    handle = try FileHandle(forReadingFrom: url)
                } catch {
                    throw ImageLayoutError.io(
                        "не удалось открыть \(url.lastPathComponent): \(error.localizedDescription)"
                    )
                }
            }
        }

        /// Кусок данных текущей записи или `nil`, если запись кончилась.
        private func readChunk() throws -> Data? {
            guard remaining > 0 else { return nil }
            let want = Int(min(Int64(chunkSize), remaining))
            let chunk: Data?
            if let handle {
                chunk = try? handle.read(upToCount: want)
            } else if !inline.isEmpty {
                let take = min(want, inline.count)
                chunk = inline.prefix(take)
                inline.removeFirst(take)
            } else {
                chunk = nil
            }
            guard let chunk, !chunk.isEmpty else {
                // Так быть не может: размер записи взят из того же файла, что
                // читаем. Если всё же случилось — лучше ошибка, чем архив,
                // который демон отвергнет на середине.
                throw ImageLayoutError.io("блоб кончился раньше объявленного размера")
            }
            remaining -= Int64(chunk.count)
            return chunk
        }

        private func closeEntry() {
            try? handle?.close()
            handle = nil
            inline = Data()
        }
    }
}

/// Минимальный `ustar`: только то, что нужно docker-архиву, — имена до 100
/// символов, обычные файлы и каталоги. PAX-расширения не нужны: длиннее имени
/// в архиве не бывает (`<64 hex>/layer.tar`).
enum Tar {
    static func header(name: String, size: Int64, isDirectory: Bool) -> Data {
        var block = [UInt8](repeating: 0, count: 512)
        write(name, into: &block, at: 0, width: 100)
        write(octal(isDirectory ? 0o755 : 0o644, width: 8), into: &block, at: 100, width: 8)
        write(octal(0, width: 8), into: &block, at: 108, width: 8) // uid
        write(octal(0, width: 8), into: &block, at: 116, width: 8) // gid
        write(octal(size, width: 12), into: &block, at: 124, width: 12)
        write(octal(0, width: 12), into: &block, at: 136, width: 12) // mtime
        // Контрольная сумма считается по заголовку, в котором поле chksum —
        // восемь пробелов. Без этого демон считает архив битым.
        for index in 148..<156 { block[index] = 0x20 }
        block[156] = isDirectory ? 0x35 : 0x30 // '5' | '0'
        write("ustar", into: &block, at: 257, width: 6)
        write("00", into: &block, at: 263, width: 2)
        let sum = block.reduce(0) { $0 + Int($1) }
        write(checksum(sum), into: &block, at: 148, width: 8)
        return Data(block)
    }

    /// `<octal>\0` — поле ustar всегда заканчивается нулём, а не пробелом.
    static func octal(_ value: Int64, width: Int) -> String {
        let text = String(value, radix: 8)
        guard text.count < width else { return String(text.suffix(width - 1)) + "\0" }
        return String(repeating: "0", count: width - 1 - text.count) + text + "\0"
    }

    /// Шесть восьмеричных цифр, ноль и пробел — так поле chksum пишут `tar` и
    /// docker. Разборщики принимают и другие варианты, но не наоборот.
    static func checksum(_ value: Int) -> String {
        let text = String(value, radix: 8)
        let digits = String(repeating: "0", count: max(0, 6 - text.count)) + text.suffix(6)
        return digits + "\0 "
    }

    private static func write(_ text: String, into block: inout [UInt8], at offset: Int, width: Int) {
        let bytes = Array(text.utf8.prefix(width))
        for (index, byte) in bytes.enumerated() {
            block[offset + index] = byte
        }
    }
}
