// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import XCTest

@testable import SteadCore

/// Страж словаря интерфейса (ADR 0006, `openspec/specs/ui-terminology`).
///
/// Гостевая среда называется «Docker». Пользователь не должен встретить
/// «движок», «среда» и их падежи ни в одном месте: ни в баннере, ни в журнале
/// запусков, ни в алерте, ни в подсказке. Словарь уже дважды откатывался
/// назад — правка меняла строки по памяти и забывала те, что собираются в
/// рантайме («Docker загружается · 12 с»). Поэтому проверка ищет слова в
/// исходниках интерфейса и отдельно — в готовых строках, которые ядро отдаёт
/// экрану.
final class TerminologyTests: XCTestCase {
    // MARK: - Что ищем

    /// Формы, которых не должно быть в пользовательских строках.
    ///
    /// Шаблон, а не список: падежи и склейки («движка», «движком», «движке»,
    /// «среды», «среду», «средой») — это одно и то же слово, и список из
    /// шести слов пропустит седьмую форму. `сред[аыуеё]` не задевает
    /// «средство» и «средний»; «переменные среды» — другое слово (environment),
    /// такие строки помечаются в коде явно (см. ``exceptionMarker``).
    ///
    /// «том» — по границам слова, иначе шаблон ловил бы «потом», «автоматически»
    /// и «в этом процессе». Технические места (экспорт/импорт compose), где
    /// человек ждёт docker-слово, помечаются меткой, а не вычёркиваются из
    /// проверки (ADR 0006).
    static let forbiddenPattern = #"движ(?:ок|к)[\p{Cyrillic}]*|сред[аыуеё][\p{Cyrillic}]*|(?<![\p{Cyrillic}])том(?:а|у|ом|е|ы|ов|ам|ами|ах)?(?![\p{Cyrillic}])"#

    /// Метка строки-исключения: слово подходит по форме, но пользователю его
    /// не показывают (технический журнал) либо это другое слово («переменные
    /// среды» — environment, а не Docker). Метка живёт в комментарии на той же
    /// строке или строкой выше, поэтому в разбор литералов не попадает.
    static let exceptionMarker = "ui-ok:"

    /// Где искать: только то, что видит человек. C-шов (`QEMUShim`) входит в
    /// проверку отдельно: его `set_error("…")` доезжает до экрана как текст
    /// отказа, и словарь там такой же.
    static let scannedRoots = ["App/Sources", "Sources/SteadCore"]

    /// Файлы, в которых бывают пользовательские строки.
    static let scannedSuffixes = [".swift", ".c", ".h"]

    // MARK: - Страж исходников

    /// Ни одного запрещённого слова в пользовательских строках исходников.
    func testNoForbiddenWordsInUserFacingStrings() throws {
        let root = Self.repositoryRoot
        var violations: [String] = []
        var scanned = 0

        for directory in Self.scannedRoots {
            let base = root.appendingPathComponent(directory)
            guard let files = try? FileManager.default.subpathsOfDirectory(atPath: base.path) else {
                XCTFail("нет каталога \(base.path): проверка не может пройти молча")
                return
            }
            for relative in files.sorted() where Self.scannedSuffixes.contains(where: relative.hasSuffix) {
                let url = base.appendingPathComponent(relative)
                guard let source = try? String(contentsOf: url, encoding: .utf8) else {
                    XCTFail("не читается \(url.path)")
                    continue
                }
                scanned += 1
                let path = "\(directory)/\(relative)"
                for literal in StringLiteralScanner.literals(in: source) {
                    guard let hit = Self.forbiddenWord(in: literal.text) else { continue }
                    let line = literal.line + literal.text.prefix(upTo: hit.range.lowerBound)
                        .reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
                    if Self.isExempt(line: line, source: source) { continue }
                    let text = literal.text.replacingOccurrences(of: "\n", with: " ⏎ ")
                    violations.append("\(path):\(line): «\(hit.word)» → Docker: \(text.prefix(160))")
                }
            }
        }

        XCTAssertGreaterThan(scanned, 20, "сканировать нечего — проверка сломана, а не код")
        XCTAssertTrue(
            violations.isEmpty,
            """
            В пользовательских строках остался внутренний жаргон (ADR 0006): «движок»/ \
            «среда» вместо «Docker», «том» вместо «папки с данными». Найдено \(violations.count):
            \(violations.prefix(40).joined(separator: "\n"))
            """
        )
    }

    // MARK: - Коды только в «Подробностях»

    /// ADR 0006, п. 3: код не выбрасывается, но и не стоит в заголовке записи.
    ///
    /// Проверка идёт по готовым строкам: заголовок собирает `RunRecord.line`,
    /// техническую строку — `detailsLine`, а экран журнала прячет её под
    /// раскрытие «Подробности». Перебираются все коды: новый код без своего
    /// места в «Подробностях» — это код, который снова поедет в заголовок.
    func testJournalHeadlineHasNoMachineCode() {
        /// Заголовок на языке-источнике: человек читает именно его.
        func rendered(_ record: RunRecord) -> String {
            record.line { $0.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage) }
        }
        var violations: [String] = []
        for code in RunEventCode.allCases {
            let record = RunRecord(
                code: code,
                message: .text("journal.end.crashed"),
                causeKey: "boot.failure.process.exited",
                source: "qemu.log",
                detail: .untranslated("сырая деталь")
            )
            let headline = rendered(record)
            if headline.contains(code.rawValue) {
                violations.append("код \(code.rawValue) в заголовке: \(headline)")
            }
            if headline.contains("source=") || headline.contains("detail=") {
                violations.append("улика в заголовке: \(headline)")
            }
            let details = record.detailsLine()
            if !details.contains("code=\(code.rawValue)") {
                violations.append("кода \(code.rawValue) нет в «Подробностях»: \(details)")
            }
            if !details.contains("source=qemu.log") {
                violations.append("улики нет в «Подробностях»: \(details)")
            }
        }
        XCTAssertTrue(
            violations.isEmpty,
            "коды и улики живут в «Подробностях», а не в заголовке записи (ADR 0006):\n"
                + violations.joined(separator: "\n")
        )
    }

    /// Заголовок записи узнаётся на любом языке: подпись берётся из каталога,
    /// поэтому журнал, записанный при другом языке интерфейса, остаётся
    /// читаемым (иначе после переключения языка строки перестали бы быть
    /// заголовками, а «Подробности» — подробностями).
    func testJournalHeadlineIsRecognisedInEveryLanguage() {
        let catalog = StringsCatalog.bundled()
        var violations: [String] = []
        for language in catalog.languages {
            let record = RunRecord(code: .start, message: .text("run.start.title"))
            let line = "#1 11:00:00 " + record.line { $0.text(using: catalog, language: language) }
            if !RunRecord.isHeadline(line) {
                violations.append("заголовок на «\(language)» не узнан: \(line)")
            }
            if RunRecord.isDetailsLine(line) {
                violations.append("заголовок на «\(language)» принят за «Подробности»: \(line)")
            }
        }
        let details = "#1 11:00:00 " + RunRecord(code: .start, message: .text("run.start.title")).detailsLine()
        if !RunRecord.isDetailsLine(details) {
            violations.append("машинная строка не узнана: \(details)")
        }
        XCTAssertTrue(violations.isEmpty, violations.joined(separator: "\n"))
    }

    // MARK: - Строки, собираемые в рантайме

    /// Готовые строки ядра: их не видно в исходнике целиком, их собирает код.
    func testRuntimeStringsUseDocker() {
        var texts: [(String, String)] = []

        /// Текст сообщения ядра на языке-источнике: проверяется то, что человек
        /// прочтёт на русском экране.
        func render(_ message: LocalizedMessage) -> String {
            message.text(using: StringsCatalog.bundled(), language: StringsCatalog.sourceLanguage)
        }

        for state in [EngineState.preparing, .booting, .paused, .failed, .stopped] {
            if let hint = StartBlock.of(state).hint { texts.append(("подсказка кнопки \(state)", hint)) }
        }
        texts.append(("остановка по таймауту", render(EngineStop.timeoutMessage())))
        texts.append(("перезапуск после отказа", BootResume.AutoRestart().label(attempt: 1)))
        for reason in RunEndReason.allCases {
            texts.append(("итог запуска \(reason.rawValue)", render(reason.label)))
        }
        for reason in [ColdBootReason.noSnapshot, .appUpdated, .qemuChanged, .guestImageChanged, .resourcesChanged] {
            texts.append(("причина холодного старта \(reason.rawValue)", render(reason.message)))
        }
        texts.append(("пояснение про уведомления", render(NotifySwitch.deniedExplanation)))

        let failures: [BootFailure.Kind] = [
            .engineExited(code: 1, signal: nil),
            .engineExited(code: nil, signal: 9),
            .imageMissing("/tmp/guest.img"),
            .imageEmpty("/tmp/guest.img"),
            .imageCorrupt("/tmp/guest.img"),
            .dataDiskUnreadable("/tmp/docker-data.img"),
            .noSpace(freeMB: 10, neededMB: 900),
            .acceleratorUnavailable("QMP молчит"),
            .mountFailed("mount: отказано"),
            .progressTimeout(seconds: 600),
            .stageTimeout(stage: .containerd, seconds: 300),
            .tookTooLong(seconds: 900),
            .outOfMemory(peakMB: 1500, guestMB: 1024),
            .unknown("причина неизвестна"),
        ]
        for kind in failures {
            let failure = BootFailure(kind: kind)
            texts.append(("баннер об отказе \(kind)", render(failure.message)))
            texts.append(("заголовок отказа \(kind)", render(failure.headline)))
            texts.append(("совет отказа \(kind)", render(failure.advice)))
            texts.append(("журнал об отказе \(kind)", render(RunRecord.failure(failure).message)))
            texts.append((
                "журнал об отказе \(kind) (деталь)",
                RunRecord.failure(failure).detail.map(render) ?? ""
            ))
        }

        for parameter in ContainerParameterCatalog.all {
            texts.append(("параметр \(parameter.id): название", render(parameter.title)))
            texts.append(("параметр \(parameter.id): подсказка", render(parameter.help)))
            texts.append(("параметр \(parameter.id): подсказка с припиской", render(parameter.helpWithHint)))
        }
        for group in ContainerParameter.Group.allCases {
            texts.append(("группа параметров \(group.rawValue)", render(group.title)))
        }

        let urlErrors = [
            URLError(.timedOut),
            URLError(.cannotConnectToHost),
            URLError(.networkConnectionLost),
        ]
        for error in urlErrors {
            texts.append((
                "причина удаления \(error.code.rawValue)",
                render(ContainerRemovalRules.reason(for: error))
            ))
        }

        var violations: [String] = []
        for (what, text) in texts {
            guard let hit = Self.forbiddenWord(in: text) else { continue }
            violations.append("\(what): «\(hit.word)» → Docker: \(text)")
        }

        XCTAssertTrue(
            violations.isEmpty,
            """
            Строки, собираемые в рантайме, говорят «движок»/«среда» вместо «Docker» — \
            исходник их не выдаёт. Найдено \(violations.count):
            \(violations.joined(separator: "\n"))
            """
        )
    }

    // MARK: - Сам разбор

    /// Слово ищется в литерале, а не в комментарии: комментарий — не интерфейс.
    func testScannerSeesLiteralsOnly() {
        let source = """
        // комментарий: «среда загружается» — это документация, не строка
        /* и тут движок: блочный комментарий */
        let ok = "Docker загружается · 12 с"
        let bad = "Среда загружается · 12 с"
        let url = "https://example.com//путь"
        """

        let literals = StringLiteralScanner.literals(in: source)
        let found = literals.compactMap { literal -> (String, Int)? in
            guard let hit = Self.forbiddenWord(in: literal.text) else { return nil }
            return (hit.word, literal.line + literal.text.prefix(upTo: hit.range.lowerBound)
                .reduce(0) { $1 == "\n" ? $0 + 1 : $0 })
        }

        XCTAssertEqual(literals.count, 3, "три литерала: ok, bad и url — \(literals.map(\.text))")
        XCTAssertEqual(found.count, 1, "ловится только строка, не комментарий: \(found)")
        XCTAssertEqual(found.first?.0.lowercased(), "среда")
        XCTAssertEqual(found.first?.1, 4, "строка нарушения, а не начала файла")
    }

    /// «Том» ловится в любом падеже и в начале фразы, а похожие слова — нет.
    func testGuardCatchesVolumeWord() {
        for text in ["Создать том", "Удалить тома?", "Имя тома", "Томов нет", "Данные в томе", "Настройки томов"] {
            XCTAssertNotNil(Self.forbiddenWord(in: text), "не поймано: \(text)")
        }
        XCTAssertEqual(Self.forbiddenWord(in: "Тома")?.word, "Тома")
        // Слова с «том» внутри — не про хранилище: шаблон смотрит на границы слова.
        for text in ["потом", "автоматически", "в этом процессе", "в этом запуске", "Папка с данными пуста"] {
            XCTAssertNil(Self.forbiddenWord(in: text), "ложное срабатывание: \(text)")
        }
    }

    /// Литерал с интерполяцией и многострочная строка разбираются целиком —
    /// иначе часть строк просто выпадет из проверки.
    func testScannerHandlesMultilineAndInterpolation() {
        let source = """
        let a = "Docker не отвечает: \\(state ?? "неизвестно"), движок молчит"
        let b = \"\"\"
            Вторая строка: среда приостановлена.
            \"\"\"
        """

        let literals = StringLiteralScanner.literals(in: source)
        let texts = literals.map(\.text).joined(separator: "\n")

        XCTAssertTrue(texts.contains("движок молчит"), "интерполяция не должна съедать остаток строки")
        XCTAssertTrue(texts.contains("среда приостановлена"), "многострочная строка должна попасть в разбор")
        XCTAssertFalse(texts.contains("среда приостановлена.\n            \"\"\""), "конец литерала не склеивается")
    }

    // MARK: - Вспомогательное

    static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // SteadCoreTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // корень пакета
    }

    struct Hit {
        let word: String
        let range: Range<String.Index>
    }

    /// Первое запрещённое слово в тексте.
    static func forbiddenWord(in text: String) -> Hit? {
        guard let regex = try? NSRegularExpression(pattern: forbiddenPattern, options: [.caseInsensitive]) else {
            return nil
        }
        let full = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: full),
              let range = Range(match.range, in: text) else { return nil }
        return Hit(word: String(text[range]), range: range)
    }

    /// Строка помечена как исключение? Метка — в комментарии на той же строке
    /// или строкой выше: литерал начинается со следующей строки, и метка над
    /// ним читается естественнее всего.
    static func isExempt(line: Int, source: String) -> Bool {
        let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
        for candidate in [line - 1, line] where candidate >= 1 && candidate <= lines.count {
            if lines[candidate - 1].contains(exceptionMarker) { return true }
        }
        return false
    }

    /// Исключение работает только по метке и не прячет соседние строки.
    func testExceptionMarkerIsLocal() {
        let source = """
        let bad = "Среда загружается"
        // ui-ok: технический журнал, не UI — «среда» пришла из C-слоя
        let log = "консоль: среда выгружена"
        let again = "Среда упала"
        """

        let violations = StringLiteralScanner.literals(in: source).filter { literal in
            guard let hit = Self.forbiddenWord(in: literal.text) else { return false }
            let line = literal.line + literal.text.prefix(upTo: hit.range.lowerBound)
                .reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
            return !Self.isExempt(line: line, source: source)
        }

        XCTAssertEqual(violations.count, 2, "метка снимает одну строку, а не весь файл: \(violations.map(\.text))")
        XCTAssertFalse(violations.contains { $0.text.contains("консоль") }, "помеченная строка пропущена")
    }
}

/// Вынимает из Swift-исходника строковые литералы.
///
/// Свой разбор, а не поиск `"` в тексте: «//» внутри литерала — не
/// комментарий, а `\(…)` — это код, где бывают свои литералы и комментарии.
/// Без этого «https://…» обрывал бы строку, и хвост файла выпадал из проверки.
enum StringLiteralScanner {
    struct Literal {
        /// Строка, где литерал начался (1-индексация).
        let line: Int
        /// Содержимое без кавычек; интерполяция `\(…)` вырезана.
        let text: String
    }

    /// Кадр разбора: код (верхний уровень или интерполяция) либо литерал.
    private enum Frame {
        /// `depth == nil` — верхний уровень файла.
        case code(depth: Int?)
        case string(multiline: Bool, startLine: Int, depth: Int?)
    }

    static func literals(in source: String) -> [Literal] {
        var out: [Literal] = []
        let characters = Array(source)
        var index = 0
        var line = 1
        var stack: [Frame] = [.code(depth: nil)]
        var literalText = ""

        while index < characters.count {
            let character = characters[index]
            let next = index + 1 < characters.count ? characters[index + 1] : nil

            switch stack[stack.count - 1] {
            case .code(let depth):
                if character == "\n" {
                    line += 1
                    index += 1
                } else if character == "/", next == "/" {
                    while index < characters.count, characters[index] != "\n" { index += 1 }
                } else if character == "/", next == "*" {
                    index += 2
                    var nested = 1
                    while index < characters.count, nested > 0 {
                        if characters[index] == "\n" { line += 1 }
                        if characters[index] == "/", index + 1 < characters.count, characters[index + 1] == "*" {
                            nested += 1
                            index += 2
                        } else if characters[index] == "*", index + 1 < characters.count, characters[index + 1] == "/" {
                            nested -= 1
                            index += 2
                        } else {
                            index += 1
                        }
                    }
                } else if character == "\"" {
                    let multiline = next == "\"" && index + 2 < characters.count
                        && characters[index + 2] == "\""
                    literalText = ""
                    stack.append(.string(multiline: multiline, startLine: line, depth: depth))
                    index += multiline ? 3 : 1
                } else if character == "(", let depth {
                    stack[stack.count - 1] = .code(depth: depth + 1)
                    index += 1
                } else if character == ")", let depth {
                    if depth <= 1 {
                        stack.removeLast()
                    } else {
                        stack[stack.count - 1] = .code(depth: depth - 1)
                    }
                    index += 1
                } else {
                    index += 1
                }

            case .string(let multiline, let startLine, let depth):
                if character == "\\", next == "(" {
                    stack.append(.code(depth: 1))
                    index += 2
                } else if character == "\\", let next {
                    literalText.append(character)
                    literalText.append(next)
                    if next == "\n" { line += 1 }
                    index += 2
                } else if multiline, character == "\"", next == "\"",
                          index + 2 < characters.count, characters[index + 2] == "\"" {
                    out.append(Literal(line: startLine, text: literalText))
                    stack.removeLast()
                    index += 3
                } else if !multiline, character == "\"" {
                    out.append(Literal(line: startLine, text: literalText))
                    stack.removeLast()
                    index += 1
                } else if character == "\n" {
                    line += 1
                    if multiline {
                        literalText.append(character)
                        index += 1
                    } else {
                        // Незакрытая строка в Swift не компилируется; закрываем,
                        // чтобы разбор не съел остаток файла.
                        out.append(Literal(line: startLine, text: literalText))
                        stack.removeLast()
                        index += 1
                    }
                } else {
                    literalText.append(character)
                    index += 1
                }
                _ = depth
            }
        }

        return out
    }
}
