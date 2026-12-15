import Foundation
import SteadCore

/// Команда `stead-ext4apply`: дозаписывает непокрытые OCI-слои в ext4-образ (vdb)
/// по карте снапшотов `stead-snapshots.map`.
public enum Ext4ApplyCLI {
    public static let exitOK: Int32 = 0
    public static let exitUsage: Int32 = 1
    public static let exitData: Int32 = 2
    public static let exitImage: Int32 = 3
    public static let exitVerifyFailed: Int32 = 4

    struct Options {
        var image: String?
        var map: String?
        var oci: String?
        var ref: String?
        var layerIndex: Int?
        var verify = false
        var list = false
        var help = false
    }

    struct ParseFailure: Error, CustomStringConvertible {
        let description: String
    }

    static let usageText = """
    Использование:
      stead-ext4apply --image <vdb.img> --map <stead-snapshots.map> --oci <каталог OCI> --ref <image:tag> [--layer-index N] [--verify]
      stead-ext4apply --map <stead-snapshots.map> --ref <image:tag> --list

    Что делает:
      читает карту снапшотов v1, берёт строки по --ref и для каждого layer_index
      применяет слой-блоб из OCI-расклада (tar.gz, режим whiteout .native)
      в fs_path внутри ext4-образа. Образ монтируется lwext4 один раз.
      Слой пропускается, если fs_path уже существует и непуст (идемпотентность).

    Флаги:
      --image <файл>      образ диска данных vdb (ext4 без metadata_csum)
      --map <файл>        карта /var/lib/docker/stead-snapshots.map
      --oci <каталог>     OCI-расклад (oci-layout, index.json, blobs/sha256)
      --ref <image:tag>   образ; сравнение в канонической форме
      --layer-index N     обработать только слой с данным layer_index (0-based)
      --verify            только проверить, что слои записаны, не писать
      --list              показать план по карте, образ не трогать
      -h, --help          эта справка

    Коды выхода:
      0 — успех
      1 — ошибка аргументов
      2 — ошибка данных (карта, OCI, слой, diff_id)
      3 — ошибка образа/записи (нет образа, metadata_csum, lwext4)
      4 — --verify нашёл незаписанные слои
    """

    public static func run(arguments: [String]) -> Int32 {
        run(
            arguments: arguments,
            stdout: { line in FileHandle.standardOutput.write(Data((line + "\n").utf8)) },
            stderr: { line in FileHandle.standardError.write(Data((line + "\n").utf8)) }
        )
    }

    public static func run(
        arguments: [String],
        stdout: (String) -> Void,
        stderr: (String) -> Void
    ) -> Int32 {
        let options: Options
        do {
            options = try parse(arguments)
        } catch {
            stderr("ошибка аргументов: \(error)")
            stderr("")
            stderr(usageText)
            return exitUsage
        }

        if options.help {
            stdout(usageText)
            return exitOK
        }

        guard let mapPath = options.map else {
            stderr("ошибка аргументов: не указан --map")
            return exitUsage
        }
        guard let ref = options.ref, !ref.isEmpty else {
            stderr("ошибка аргументов: не указан --ref")
            return exitUsage
        }
        if !options.list {
            if options.image == nil {
                stderr("ошибка аргументов: не указан --image")
                return exitUsage
            }
            if options.oci == nil {
                stderr("ошибка аргументов: не указан --oci")
                return exitUsage
            }
        }
        if options.list && options.verify {
            stderr("ошибка аргументов: --list и --verify несовместимы")
            return exitUsage
        }

        let map: SnapshotMap
        do {
            map = try SnapshotMap.load(path: mapPath)
        } catch {
            stderr("ошибка карты: \(error)")
            return exitData
        }

        let canonicalRef = ImageName.parse(ref)?.canonical
            ?? ref.trimmingCharacters(in: .whitespacesAndNewlines)
        var rows = map.rows(forReference: ref)
        guard !rows.isEmpty else {
            stderr("в карте \(mapPath) нет строк для образа \(canonicalRef)")
            return exitData
        }
        if let layerIndex = options.layerIndex {
            guard let row = rows.first(where: { $0.layerIndex == layerIndex }) else {
                stderr("в карте для \(canonicalRef) нет слоя с layer_index \(layerIndex)")
                return exitData
            }
            rows = [row]
        }

        for row in rows {
            if row.fsPath == "-" || row.fsPath.trimmingCharacters(in: .whitespaces).isEmpty {
                stderr("у слоя \(row.layerIndex) образа \(canonicalRef) нет fs_path (снапшот не закоммичен)")
                return exitData
            }
        }

        if options.list {
            stdout("план для \(canonicalRef): слоёв \(rows.count)")
            for row in rows {
                let parent = row.parentChainID ?? "-"
                stdout("слой \(row.layerIndex): snapshot=\(row.snapshotID) fs_path=\(row.fsPath) diff_id=\(row.diffID) chain_id=\(row.chainID) parent=\(parent)")
            }
            stdout("итого к обработке: \(rows.count) (образ не трогается, --list)")
            return exitOK
        }

        guard let imagePath = options.image, let ociRoot = options.oci else {
            stderr("ошибка аргументов: не указан --image или --oci")
            return exitUsage
        }

        let layers: [ResolvedOCILayer]
        do {
            layers = try OCILayerResolver.resolve(layoutRoot: ociRoot, reference: canonicalRef)
        } catch {
            stderr("ошибка OCI: \(error)")
            return exitData
        }

        var jobs: [(row: SnapshotMapRow, blobURL: URL)] = []
        for row in rows {
            guard row.layerIndex < layers.count else {
                stderr("в образе \(canonicalRef) только \(layers.count) слоёв, а в карте layer_index=\(row.layerIndex)")
                return exitData
            }
            let layer = layers[row.layerIndex]
            guard layer.diffID == row.diffID else {
                stderr("diff_id слоя \(row.layerIndex) не совпадает: в карте \(row.diffID), в OCI \(layer.diffID)")
                return exitData
            }
            let blobURL: URL
            do {
                blobURL = try OCILayerResolver.blobURL(layoutRoot: ociRoot, digest: layer.blobDigest)
            } catch {
                stderr("ошибка OCI: \(error)")
                return exitData
            }
            jobs.append((row: row, blobURL: blobURL))
        }

        do {
            try Ext4ImageCheck.validate(path: imagePath)
        } catch {
            stderr("ошибка образа: \(error)")
            return exitImage
        }

        // Предварительная проверка — только на чтение: что уже записано.
        // Так повторный запуск и --verify гарантированно не пишут в образ
        // (lwext4 на rw-монтировании может тронуть журнал/суперблок).
        struct Preflight {
            let alreadyApplied: Bool
            let exists: Bool
            let entriesCount: Int
        }
        var preflight: [Preflight] = []
        do {
            let probe = try Ext4Volume(path: imagePath, readOnly: true)
            for job in jobs {
                let fsPath = normalizedVolumePath(job.row.fsPath)
                let exists = probe.exists(fsPath)
                var count = 0
                if exists {
                    guard probe.isDirectory(fsPath) else {
                        stderr("fs_path /\(job.row.fsPath) слоя \(job.row.layerIndex) существует, но это не каталог")
                        try? probe.unmount()
                        return exitImage
                    }
                    count = try probe.listDirectory(fsPath).count
                }
                preflight.append(Preflight(alreadyApplied: count > 0, exists: exists, entriesCount: count))
            }
            try probe.unmount()
        } catch {
            stderr("не удалось смонтировать образ \(imagePath) для чтения: \(describe(error))")
            return exitImage
        }

        if options.verify {
            var missing = 0
            for (job, state) in zip(jobs, preflight) {
                let row = job.row
                if state.alreadyApplied {
                    stdout("OK: слой \(row.layerIndex) уже записан: \(row.fsPath) (\(state.entriesCount) записей)")
                } else {
                    missing += 1
                    if state.exists {
                        stdout("НЕ ЗАПИСАН: слой \(row.layerIndex): каталог \(row.fsPath) пуст")
                    } else {
                        stdout("НЕ ЗАПИСАН: слой \(row.layerIndex): каталога \(row.fsPath) нет")
                    }
                }
            }
            stdout("проверка: готово \(jobs.count - missing) из \(jobs.count)")
            return missing > 0 ? exitVerifyFailed : exitOK
        }

        // Если всё уже записано — образ не монтируется на запись вовсе.
        if preflight.allSatisfy({ $0.alreadyApplied }) {
            for (job, state) in zip(jobs, preflight) {
                stdout("пропуск: слой \(job.row.layerIndex) уже записан: \(job.row.fsPath) (\(state.entriesCount) записей)")
            }
            stdout("итого: записано 0, пропущено \(jobs.count)")
            return exitOK
        }

        let volume: Ext4Volume
        do {
            volume = try Ext4Volume(path: imagePath, readOnly: false)
        } catch {
            stderr("не удалось смонтировать образ \(imagePath): \(describe(error))")
            return exitImage
        }

        var exitCode: Int32
        var applied = 0
        var skipped = 0

        do {
            for (job, state) in zip(jobs, preflight) {
                let row = job.row
                if state.alreadyApplied {
                    skipped += 1
                    stdout("пропуск: слой \(row.layerIndex) уже записан: \(row.fsPath) (\(state.entriesCount) записей)")
                    continue
                }
                let fsPath = normalizedVolumePath(row.fsPath)
                let writer = Ext4LayerWriter(volume: volume, root: fsPath)
                let report = try writer.apply(
                    layerAt: job.blobURL,
                    compression: .auto,
                    whiteoutMode: .native
                )
                applied += 1
                stdout("записан: слой \(row.layerIndex) \(row.fsPath): записей \(report.appliedEntries), удалено \(report.removedEntries), xattr \(report.xattrsApplied), предупреждений \(report.warnings.count)")
                for warning in report.warnings {
                    stdout("  предупреждение [\(warning.kind.rawValue)] \(warning.path): \(warning.detail)")
                }
            }

            try volume.unmount()

            stdout("итого: записано \(applied), пропущено \(skipped)")
            exitCode = exitOK
        } catch {
            try? volume.unmount()
            stderr("ошибка записи в образ \(imagePath): \(describe(error))")
            exitCode = exitImage
        }
        return exitCode
    }

    private static func parse(_ arguments: [String]) throws -> Options {
        var options = Options()
        var index = 0
        var sawLayerIndex = false

        func value(for flag: String, inline: String?) throws -> String {
            if let inline, !inline.isEmpty { return inline }
            index += 1
            guard index < arguments.count else {
                throw ParseFailure(description: "у флага \(flag) нет значения")
            }
            return arguments[index]
        }

        while index < arguments.count {
            let raw = arguments[index]
            var name = raw
            var inline: String?
            if raw.hasPrefix("--"), let equals = raw.firstIndex(of: "=") {
                name = String(raw[..<equals])
                inline = String(raw[raw.index(after: equals)...])
            }

            switch name {
            case "--image":
                options.image = try value(for: name, inline: inline)
            case "--map":
                options.map = try value(for: name, inline: inline)
            case "--oci":
                options.oci = try value(for: name, inline: inline)
            case "--ref":
                options.ref = try value(for: name, inline: inline)
            case "--layer-index":
                if sawLayerIndex {
                    throw ParseFailure(description: "--layer-index указан дважды")
                }
                sawLayerIndex = true
                let text = try value(for: name, inline: inline)
                guard let number = Int(text), number >= 0 else {
                    throw ParseFailure(description: "--layer-index ожидает неотрицательное число, получено «\(text)»")
                }
                options.layerIndex = number
            case "--verify":
                if inline != nil {
                    throw ParseFailure(description: "--verify не принимает значения")
                }
                options.verify = true
            case "--list":
                if inline != nil {
                    throw ParseFailure(description: "--list не принимает значения")
                }
                options.list = true
            case "--help", "-h":
                options.help = true
            default:
                if raw.hasPrefix("-") {
                    throw ParseFailure(description: "неизвестный флаг \(raw)")
                }
                throw ParseFailure(description: "лишний аргумент «\(raw)»")
            }
            index += 1
        }
        return options
    }

    private static func normalizedVolumePath(_ raw: String) -> String {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while path.hasSuffix("/") && path.count > 1 {
            path.removeLast()
        }
        return path.hasPrefix("/") ? path : "/" + path
    }

    private static func describe(_ error: Error) -> String {
        if let ext4 = error as? Ext4Error {
            return "\(ext4)"
        }
        return "\(error)"
    }
}
