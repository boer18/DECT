import Foundation
import Security

struct LocalizationLanguageColumn: Identifiable, Hashable {
    let code: String
    let displayName: String
    let columnIndex: Int

    var id: String { code }
}

struct LocalizationEntry: Identifiable, Hashable {
    let rowIndex: Int
    let key: String
    let translations: [String: String]

    var id: Int { rowIndex }
}

struct LocalizationWorkbook {
    let fileURL: URL
    let sheetName: String
    let languageColumns: [LocalizationLanguageColumn]
    let entries: [LocalizationEntry]
}

struct TranslationWorkItem {
    let entry: LocalizationEntry
    let sourceLanguage: String
    let sourceText: String
    let targetLanguages: [String]
}

struct TranslationConsistencyRequest: Encodable {
    let rowIndex: Int
    let key: String
    let sourceLanguage: String
    let sourceText: String
    let translations: [String: String]

    private enum CodingKeys: String, CodingKey {
        case rowIndex = "row"
        case key
        case sourceLanguage = "source_language"
        case sourceText = "source_text"
        case translations
    }
}

struct TranslationConsistencyFinding: Decodable, Hashable {
    let rowIndex: Int
    let languageCode: String
    let reason: String
    let suggestion: String?

    private enum CodingKeys: String, CodingKey {
        case rowIndex = "row"
        case languageCode = "language"
        case reason
        case suggestion
    }
}

struct TranslationConsistencyIssue: Identifiable, Hashable {
    let rowIndex: Int
    let key: String
    let sourceLanguage: String
    let sourceText: String
    let targetLanguage: String
    let targetLanguageName: String
    let currentTranslation: String
    let reason: String
    let suggestion: String?

    var id: String { "\(rowIndex)-\(targetLanguage)" }
}

struct LanguageWorkbookReaderError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

func localXMLName(_ qualifiedName: String) -> String {
    qualifiedName.split(separator: ":").last.map(String.init) ?? qualifiedName
}

/// Minimal XLSX reader for the TbLanguage/TbFrameLanguage contract. It deliberately reads
/// only the first worksheet, matching the existing TCST LanguageTool, and never
/// modifies the workbook. This keeps the desktop tool independent of Unity.
enum LanguageWorkbookReader {
    private static let languageCodesByHeader: [String: String] = [
        "english": "en",
        "chinesesimplified": "zh-CN",
        "chinesetraditional": "zh-TW",
        "german": "de",
        "spanish": "es",
        "portuguese": "pt",
        "french": "fr",
        "japanese": "ja",
        "korean": "ko",
        "russian": "ru",
        "italian": "it",
        "turkish": "tr",
        "indonesian": "id",
        "filipino": "fil"
    ]

    static func read(fileURL: URL) throws -> LocalizationWorkbook {
        let manager = FileManager.default
        guard manager.fileExists(atPath: fileURL.path) else {
            throw LanguageWorkbookReaderError(message: "找不到语言表：\(fileURL.path)")
        }

        let sharedStringsData = try? archiveEntry("xl/sharedStrings.xml", in: fileURL)
        let sharedStrings = sharedStringsData.map { SharedStringsParser.parse($0) } ?? []
        let sheetInfo = resolveFirstWorksheet(in: fileURL)
        let sheetData = try archiveEntry(sheetInfo.archivePath, in: fileURL)
        let rows = try SheetRowsParser.parse(sheetData, sharedStrings: sharedStrings)

        guard let header = rows[1] else {
            throw LanguageWorkbookReaderError(message: "\(fileURL.lastPathComponent) 的 Sheet1 缺少表头行。")
        }
        guard let keyColumn = header.first(where: {
            $0.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "key"
        })?.key else {
            throw LanguageWorkbookReaderError(message: "\(fileURL.lastPathComponent) 的 Sheet1 未找到 key 列。")
        }

        let languageColumns = header.compactMap { column, rawHeader -> LocalizationLanguageColumn? in
            let trimmedHeader = rawHeader.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = trimmedHeader
                .replacingOccurrences(of: "#", with: "")
                .replacingOccurrences(of: " ", with: "")
                .lowercased()
            guard let code = languageCodesByHeader[normalized] else { return nil }
            return LocalizationLanguageColumn(
                code: code,
                displayName: trimmedHeader.replacingOccurrences(of: "##", with: ""),
                columnIndex: column
            )
        }.sorted { $0.columnIndex < $1.columnIndex }

        guard languageColumns.count >= 2 else {
            throw LanguageWorkbookReaderError(message: "\(fileURL.lastPathComponent) 的 Sheet1 未识别出标准语言列。")
        }

        let entries = rows.keys.filter { $0 >= 3 }.sorted().compactMap { rowIndex -> LocalizationEntry? in
            guard let row = rows[rowIndex],
                  let rawKey = row[keyColumn]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawKey.isEmpty
            else { return nil }
            var translations: [String: String] = [:]
            for language in languageColumns {
                translations[language.code] = row[language.columnIndex] ?? ""
            }
            return LocalizationEntry(rowIndex: rowIndex, key: rawKey, translations: translations)
        }

        return LocalizationWorkbook(
            fileURL: fileURL,
            sheetName: sheetInfo.name,
            languageColumns: languageColumns,
            entries: entries
        )
    }

    static func resolveFirstWorksheet(in workbook: URL) -> (name: String, archivePath: String) {
        if let workbookData = try? archiveEntry("xl/workbook.xml", in: workbook),
           let relsData = try? archiveEntry("xl/_rels/workbook.xml.rels", in: workbook),
           let resolved = resolveFirstWorksheet(workbookData: workbookData, relsData: relsData) {
            return resolved
        }
        return ("Sheet1", "xl/worksheets/sheet1.xml")
    }

    static func resolveFirstWorksheet(inUnpackedRoot root: URL) -> (name: String, archivePath: String) {
        let workbookURL = root.appendingPathComponent("xl/workbook.xml")
        let relsURL = root.appendingPathComponent("xl/_rels/workbook.xml.rels")
        if let workbookData = try? Data(contentsOf: workbookURL),
           let relsData = try? Data(contentsOf: relsURL),
           let resolved = resolveFirstWorksheet(workbookData: workbookData, relsData: relsData) {
            return resolved
        }
        return ("Sheet1", "xl/worksheets/sheet1.xml")
    }

    private static func resolveFirstWorksheet(workbookData: Data, relsData: Data) -> (name: String, archivePath: String)? {
        guard let workbookDoc = try? XMLDocument(data: workbookData, options: []),
              let relsDoc = try? XMLDocument(data: relsData, options: []),
              let relsRoot = relsDoc.rootElement() else { return nil }
        var targetsByID: [String: String] = [:]
        for node in relsRoot.children ?? [] {
            guard let element = node as? XMLElement, element.localName == "Relationship",
                  let id = element.attribute(forName: "Id")?.stringValue,
                  let target = element.attribute(forName: "Target")?.stringValue,
                  element.attribute(forName: "TargetMode")?.stringValue != "External" else { continue }
            let normalized = URL(fileURLWithPath: target.hasPrefix("/") ? target : "/xl/" + target).standardizedFileURL.path
            if normalized.hasPrefix("/xl/worksheets/") {
                targetsByID[id] = String(normalized.dropFirst())
            }
        }
        guard let sheetNodes = try? workbookDoc.nodes(forXPath: "//*[local-name()='sheets']/*[local-name()='sheet']") else { return nil }
        for case let element as XMLElement in sheetNodes {
            guard let name = element.attribute(forName: "name")?.stringValue,
                  let relID = element.attributes?.first(where: { $0.localName == "id" })?.stringValue,
                  let path = targetsByID[relID] else { continue }
            return (name, path)
        }
        return nil
    }

    private static func archiveEntry(_ entryName: String, in workbook: URL) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-p", workbook.path, entryName]
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        try process.run()
        // Drain stdout before waiting. Large Sheet1 XML files otherwise fill the
        // pipe buffer and make unzip wait forever while this process waits for it.
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let details = String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw LanguageWorkbookReaderError(message: "无法读取 \(entryName)：\(details.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return data
    }
}

final class SharedStringsParser: NSObject, XMLParserDelegate {
    private var strings: [String] = []
    private var currentString = ""
    private var readingText = false

    static func parse(_ data: Data) -> [String] {
        let delegate = SharedStringsParser()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        return parser.parse() ? delegate.strings : []
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let localName = localXMLName(name)
        if localName == "si" { currentString = "" }
        if localName == "t" { readingText = true }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if readingText { currentString += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
        let localName = localXMLName(name)
        if localName == "t" { readingText = false }
        if localName == "si" { strings.append(currentString) }
    }
}

final class SheetRowsParser: NSObject, XMLParserDelegate {
    private let sharedStrings: [String]
    private(set) var rows: [Int: [Int: String]] = [:]
    private var currentRow = 0
    private var currentColumn: Int?
    private var currentCellType = ""
    private var currentCellValue = ""
    private var readingCellValue = false
    private var readingInlineText = false

    init(sharedStrings: [String]) {
        self.sharedStrings = sharedStrings
    }

    static func parse(_ data: Data, sharedStrings: [String]) throws -> [Int: [Int: String]] {
        let delegate = SheetRowsParser(sharedStrings: sharedStrings)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            throw LanguageWorkbookReaderError(message: "无法解析语言表的 Sheet1 数据。")
        }
        return delegate.rows
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        switch localXMLName(name) {
        case "row":
            currentRow = Int(attributeDict["r"] ?? "0") ?? 0
        case "c":
            currentColumn = Self.columnIndex(from: attributeDict["r"] ?? "")
            currentCellType = attributeDict["t"] ?? ""
            currentCellValue = ""
        case "v":
            readingCellValue = true
        case "t":
            if currentCellType == "inlineStr" { readingInlineText = true }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if readingCellValue || readingInlineText { currentCellValue += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
        switch localXMLName(name) {
        case "v":
            readingCellValue = false
        case "t":
            readingInlineText = false
        case "c":
            guard currentRow > 0, let currentColumn else { return }
            let value: String
            if currentCellType == "s", let index = Int(currentCellValue), sharedStrings.indices.contains(index) {
                value = sharedStrings[index]
            } else {
                value = currentCellValue
            }
            var row = rows[currentRow] ?? [:]
            row[currentColumn] = value
            rows[currentRow] = row
            self.currentColumn = nil
        default:
            break
        }
    }

    private static func columnIndex(from cellReference: String) -> Int? {
        let letters = cellReference.prefix { $0.isLetter }
        guard !letters.isEmpty else { return nil }
        return letters.uppercased().unicodeScalars.reduce(0) { partial, scalar in
            partial * 26 + Int(scalar.value - 64)
        } - 1
    }
}

struct LocalizationCellUpdate: Hashable {
    let rowIndex: Int
    let columnIndex: Int
    let languageCode: String
    let value: String
}

enum LanguageWorkbookWriter {
    /// Changes are first validated in a temporary workbook, then the original
    /// is replaced in one operation. The user requested no project-side backup,
    /// so this deliberately leaves no .bak file beside either language table.
    static func write(fileURL: URL, updates: [LocalizationCellUpdate]) throws -> LocalizationWorkbook {
        guard !updates.isEmpty else { return try LanguageWorkbookReader.read(fileURL: fileURL) }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw LanguageWorkbookReaderError(message: "找不到要写入的语言表：\(fileURL.path)")
        }

        return try ProjectWriteLock.withLock(for: fileURL) {
            let manager = FileManager.default
            let temporaryRoot = manager.temporaryDirectory
                .appendingPathComponent("OneClickTableExport-language-write-\(UUID().uuidString)", isDirectory: true)
            let unpackedRoot = temporaryRoot.appendingPathComponent("xlsx", isDirectory: true)
            let replacementURL = temporaryRoot.appendingPathComponent("Language.replacement.xlsx")
            defer { try? manager.removeItem(at: temporaryRoot) }

            // Translation services can occasionally return an XML 1.0 control
            // character. It is valid in a JSON response but invalid inside an xlsx
            // worksheet XML text node, causing the post-write reader to fail.
            // Normalize before both writing and validating so the in-app view always
            // reflects exactly what was persisted.
            let normalizedUpdates = updates.map {
                LocalizationCellUpdate(
                    rowIndex: $0.rowIndex,
                    columnIndex: $0.columnIndex,
                    languageCode: $0.languageCode,
                    value: normalizedXMLText($0.value)
                )
            }

            try manager.createDirectory(at: unpackedRoot, withIntermediateDirectories: true)
            try runArchiveTool("/usr/bin/unzip", arguments: ["-q", fileURL.path, "-d", unpackedRoot.path])

            let sheetInfo = LanguageWorkbookReader.resolveFirstWorksheet(inUnpackedRoot: unpackedRoot)
            let sheetURL = unpackedRoot.appendingPathComponent(sheetInfo.archivePath)
            let originalSheet = try String(contentsOf: sheetURL, encoding: .utf8)
            let revisedSheet = try rewriteSheetXML(originalSheet, updates: normalizedUpdates)
            try validateRevisedSheetXML(revisedSheet)
            try revisedSheet.write(to: sheetURL, atomically: true, encoding: .utf8)

            try runArchiveTool(
                "/usr/bin/zip",
                arguments: ["-q", "-r", replacementURL.path, "."],
                currentDirectoryURL: unpackedRoot
            )

            let validatedWorkbook = try LanguageWorkbookReader.read(fileURL: replacementURL)
            try verify(updates: normalizedUpdates, in: validatedWorkbook)
            _ = try manager.replaceItemAt(fileURL, withItemAt: replacementURL)
            return LocalizationWorkbook(
                fileURL: fileURL,
                sheetName: validatedWorkbook.sheetName,
                languageColumns: validatedWorkbook.languageColumns,
                entries: validatedWorkbook.entries
            )
        }
    }

    private static func runArchiveTool(
        _ executablePath: String,
        arguments: [String],
        currentDirectoryURL: URL? = nil
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectoryURL
        let error = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = error
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let details = String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw LanguageWorkbookReaderError(message: "无法更新语言表：\(details.isEmpty ? "归档工具执行失败" : details)")
        }
    }

    private static func verify(updates: [LocalizationCellUpdate], in workbook: LocalizationWorkbook) throws {
        for update in updates {
            guard let entry = workbook.entries.first(where: { $0.rowIndex == update.rowIndex }),
                  entry.translations[update.languageCode] == update.value
            else {
                throw LanguageWorkbookReaderError(message: "写入校验失败：第 \(update.rowIndex) 行的 \(update.languageCode) 未保留预期文本。")
            }
        }
    }

    /// Keep this validation immediately before packaging the temporary workbook.
    /// It prevents a malformed replacement from ever reaching the project file,
    /// while the location-only diagnostic makes a rare structural failure
    /// actionable without logging translated copy or credentials.
    private static func validateRevisedSheetXML(_ xml: String) throws {
        let parser = XMLParser(data: Data(xml.utf8))
        guard !parser.parse() else { return }

        let parserMessage = parser.parserError?.localizedDescription
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let location = "第 \(parser.lineNumber) 行、第 \(parser.columnNumber) 列"
        let details = (parserMessage?.isEmpty == false) ? "（\(parserMessage!)）" : ""
        throw LanguageWorkbookReaderError(
            message: "翻译结果无法写入 Sheet1：XML 结构校验失败，\(location)\(details)。原语言表未被修改。"
        )
    }

    private static let rowElementRegex = try! NSRegularExpression(
        pattern: #"<(?:[A-Za-z_][A-Za-z0-9_.-]*:)?row\b[^>]*\br\s*=\s*(?:"([0-9]+)"|'([0-9]+)')[^>]*(?:/\s*>|>(?s:.*?)</(?:[A-Za-z_][A-Za-z0-9_.-]*:)?row\s*>)"#
    )
    private static let typeAttributeRegex = try! NSRegularExpression(pattern: #"\s+t\s*=\s*(?:"[^"]*"|'[^']*')"#)
    private static let referenceAttributeRegex = try! NSRegularExpression(pattern: #"\br\s*=\s*(?:"[^"]*"|'[^']*')"#)
    private static let cellTagRegex = try! NSRegularExpression(
        pattern: #"<(?:[A-Za-z_][A-Za-z0-9_.-]*:)?c\b[^>]*\br\s*=\s*(?:"([A-Za-z]+)[0-9]+"|'([A-Za-z]+)[0-9]+')[^>]*>"#
    )

    /// Rewrites all target cells across `xml` in a single linear pass over `<row>`
    /// elements instead of copying the entire multi-MB worksheet string per cell.
    private static func rewriteSheetXML(_ xml: String, updates: [LocalizationCellUpdate]) throws -> String {
        let updatesByRow = Dictionary(grouping: updates, by: \.rowIndex)
        var remainingRows = Set(updatesByRow.keys)
        let nsXML = xml as NSString
        let matches = rowElementRegex.matches(in: xml, range: NSRange(location: 0, length: nsXML.length))
        var chunks: [String] = []
        chunks.reserveCapacity(matches.count * 2 + 1)
        var cursor = 0

        for match in matches {
            let numRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            guard numRange.location != NSNotFound,
                  let rowIndex = Int(nsXML.substring(with: numRange)),
                  let rowUpdates = updatesByRow[rowIndex] else { continue }
            if match.range.location > cursor {
                chunks.append(nsXML.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            }
            let rowText = nsXML.substring(with: match.range)
            let revisedRow = try rewritingRow(rowText, rowIndex: rowIndex, updates: rowUpdates)
            chunks.append(revisedRow)
            cursor = match.range.location + match.range.length
            remainingRows.remove(rowIndex)
            if remainingRows.isEmpty { break }
        }

        if let missingRow = remainingRows.min() {
            throw LanguageWorkbookReaderError(
                message: "写入失败：读取到第 \(missingRow) 行，但写入 XML 时无法定位对应 row 元素。请重新读取语言表后重试。"
            )
        }
        if cursor < nsXML.length {
            chunks.append(nsXML.substring(from: cursor))
        }
        return chunks.joined()
    }

    private static func rewritingRow(
        _ rowText: String,
        rowIndex: Int,
        updates: [LocalizationCellUpdate]
    ) throws -> String {
        let namespacePrefix = xmlPrefix(in: rowText, element: "row")
        var revisedRow = rowText
        // Process updates in ascending column order so multi-cell insertions keep Excel column ordering intact.
        for update in updates.sorted(by: { $0.columnIndex < $1.columnIndex }) {
            let cellReference = "\(columnName(for: update.columnIndex))\(rowIndex)"
            let cellPattern = "<(?:[A-Za-z_][A-Za-z0-9_.-]*:)?c\\b(?=[^>]*\\br\\s*=\\s*(?:\"\(cellReference)\"|'\(cellReference)'))([^>]*?)(?:\\s*/\\s*>|>(?s:.*?)</(?:[A-Za-z_][A-Za-z0-9_.-]*:)?c\\s*>)"
            let cellRegex = try NSRegularExpression(pattern: cellPattern)
            let cellTag = inlineStringCell(
                reference: cellReference,
                namespacePrefix: namespacePrefix,
                attributes: nil,
                value: update.value
            )
            let nsRow = revisedRow as NSString
            if let cellMatch = cellRegex.firstMatch(in: revisedRow, range: NSRange(location: 0, length: nsRow.length)) {
                let attributes = nsRow.substring(with: cellMatch.range(at: 1))
                let replacement = inlineStringCell(
                    reference: cellReference,
                    namespacePrefix: namespacePrefix,
                    attributes: attributes,
                    value: update.value
                )
                revisedRow = nsRow.replacingCharacters(in: cellMatch.range, with: replacement)
            } else if let emptyRowRange = revisedRow.range(of: "\\s*/\\s*>\\s*$", options: .regularExpression) {
                let openingRow = String(revisedRow[..<emptyRowRange.lowerBound]) + ">"
                revisedRow = openingRow + cellTag + "</\(namespacePrefix)row>"
            } else {
                revisedRow = try insertingCell(
                    cellTag,
                    columnIndex: update.columnIndex,
                    into: revisedRow,
                    namespacePrefix: namespacePrefix
                )
            }
        }
        return revisedRow
    }

    private static func inlineStringCell(
        reference: String,
        namespacePrefix: String,
        attributes: String?,
        value: String
    ) -> String {
        var keptAttributes = attributes ?? " r=\"\(reference)\""
        keptAttributes = typeAttributeRegex.stringByReplacingMatches(
            in: keptAttributes,
            range: NSRange(keptAttributes.startIndex..., in: keptAttributes),
            withTemplate: ""
        )
        let hasReferenceAttribute = referenceAttributeRegex.firstMatch(
            in: keptAttributes,
            range: NSRange(keptAttributes.startIndex..., in: keptAttributes)
        ) != nil
        if !hasReferenceAttribute {
            keptAttributes += " r=\"\(reference)\""
        }
        let escapedValue = escapeXML(value)
        return "<\(namespacePrefix)c\(keptAttributes) t=\"inlineStr\"><\(namespacePrefix)is><\(namespacePrefix)t xml:space=\"preserve\">\(escapedValue)</\(namespacePrefix)t></\(namespacePrefix)is></\(namespacePrefix)c>"
    }

    private static func insertingCell(
        _ cellTag: String,
        columnIndex targetColumnIndex: Int,
        into rowText: String,
        namespacePrefix: String
    ) throws -> String {
        let matches = cellTagRegex.matches(in: rowText, range: NSRange(rowText.startIndex..., in: rowText))
        let insertionLocation = matches.first(where: { match in
            let lettersRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            let letters = (rowText as NSString).substring(with: lettersRange)
            return columnIndex(fromLetters: letters) > targetColumnIndex
        })?.range.location ?? closingRowLocation(in: rowText, namespacePrefix: namespacePrefix)
        guard insertionLocation != NSNotFound else {
            throw LanguageWorkbookReaderError(message: "写入失败：无法定位 Excel 行结束位置。")
        }
        return (rowText as NSString).replacingCharacters(in: NSRange(location: insertionLocation, length: 0), with: cellTag)
    }

    private static func closingRowLocation(in rowText: String, namespacePrefix: String) -> Int {
        let escapedPrefix = NSRegularExpression.escapedPattern(for: namespacePrefix)
        guard let regex = try? NSRegularExpression(pattern: "</\(escapedPrefix)row\\s*>") else {
            return NSNotFound
        }
        return regex.firstMatch(in: rowText, range: NSRange(rowText.startIndex..., in: rowText))?.range.location ?? NSNotFound
    }

    private static func xmlPrefix(in text: String, element: String) -> String {
        let pattern = "<([A-Za-z_][A-Za-z0-9_.-]*:)?\(element)\\b"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.range(at: 1).location != NSNotFound
        else { return "" }
        return (text as NSString).substring(with: match.range(at: 1))
    }

    private static func escapeXML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func normalizedXMLText(_ value: String) -> String {
        let allowedScalars = value.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x9, 0xA, 0xD:
                return true
            case 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF:
                return true
            default:
                return false
            }
        }
        return String(String.UnicodeScalarView(allowedScalars))
    }

    private static func columnName(for index: Int) -> String {
        var value = index + 1
        var letters = ""
        while value > 0 {
            let remainder = (value - 1) % 26
            letters = String(UnicodeScalar(65 + remainder)!) + letters
            value = (value - 1) / 26
        }
        return letters
    }

    private static func columnIndex(fromLetters letters: String) -> Int {
        letters.uppercased().unicodeScalars.reduce(0) { partial, scalar in
            partial * 26 + Int(scalar.value - 64)
        } - 1
    }
}

struct TableContentImportPlan: Identifiable {
    let source: ProjectTable
    let destination: ProjectTable

    var id: String { "\(source.id)->\(destination.id)" }
}

enum WorkbookContentImporter {
    /// Imports only Sheet1's cell data into the target .xlsx. The target file,
    /// filename and its other workbook parts remain in place; no project-side
    /// backup is generated per the requested workflow.
    static func importSheet1Content(from sourceURL: URL, into targetURL: URL) throws {
        guard sourceURL.pathExtension.lowercased() == "xlsx",
              targetURL.pathExtension.lowercased() == "xlsx" else {
            throw LanguageWorkbookReaderError(message: "目前“导入表内容”仅支持 .xlsx 配置表。")
        }
        guard sourceURL.standardizedFileURL != targetURL.standardizedFileURL else {
            throw LanguageWorkbookReaderError(message: "源表和目标表不能是同一个文件。")
        }
        let manager = FileManager.default
        guard manager.fileExists(atPath: sourceURL.path), manager.fileExists(atPath: targetURL.path) else {
            throw LanguageWorkbookReaderError(message: "源表或目标表已不存在。")
        }

        try ProjectWriteLock.withLock(for: targetURL) {
            let temporaryRoot = manager.temporaryDirectory
                .appendingPathComponent("OneClickTableExport-content-import-\(UUID().uuidString)", isDirectory: true)
            let sourceRoot = temporaryRoot.appendingPathComponent("source", isDirectory: true)
            let targetRoot = temporaryRoot.appendingPathComponent("target", isDirectory: true)
            let replacementURL = temporaryRoot.appendingPathComponent("target.replacement.xlsx")
            defer { try? manager.removeItem(at: temporaryRoot) }

            try manager.createDirectory(at: sourceRoot, withIntermediateDirectories: true)
            try manager.createDirectory(at: targetRoot, withIntermediateDirectories: true)
            try runArchiveTool("/usr/bin/unzip", arguments: ["-q", sourceURL.path, "-d", sourceRoot.path])
            try runArchiveTool("/usr/bin/unzip", arguments: ["-q", targetURL.path, "-d", targetRoot.path])

            let sourceSheetInfo = LanguageWorkbookReader.resolveFirstWorksheet(inUnpackedRoot: sourceRoot)
            let targetSheetInfo = LanguageWorkbookReader.resolveFirstWorksheet(inUnpackedRoot: targetRoot)
            let sourceSheetURL = sourceRoot.appendingPathComponent(sourceSheetInfo.archivePath)
            let targetSheetURL = targetRoot.appendingPathComponent(targetSheetInfo.archivePath)
            let sourceSheet = try String(contentsOf: sourceSheetURL, encoding: .utf8)
            let sourceSharedStrings = (try? readArchiveEntry("xl/sharedStrings.xml", in: sourceURL)).map { SharedStringsParser.parse($0) } ?? []
            let sourceData = try sheetDataBlock(in: sourceSheet)
            let inlineSourceData = try replacingSharedStringCells(in: sourceData, sharedStrings: sourceSharedStrings)
            let targetSheet = try String(contentsOf: targetSheetURL, encoding: .utf8)
            let revisedTargetSheet = try replacingSheetData(in: targetSheet, with: inlineSourceData)
            guard XMLParser(data: Data(revisedTargetSheet.utf8)).parse() else {
                throw LanguageWorkbookReaderError(message: "导入后的目标 Sheet1 XML 无法解析。")
            }
            try revisedTargetSheet.write(to: targetSheetURL, atomically: true, encoding: .utf8)

            try runArchiveTool(
                "/usr/bin/zip",
                arguments: ["-q", "-r", replacementURL.path, "."],
                currentDirectoryURL: targetRoot
            )
            try runArchiveTool("/usr/bin/unzip", arguments: ["-tq", replacementURL.path])
            let validatedTargetSheet = try String(decoding: readArchiveEntry(targetSheetInfo.archivePath, in: replacementURL), as: UTF8.self)
            guard try sheetDataBlock(in: validatedTargetSheet) == inlineSourceData else {
                throw LanguageWorkbookReaderError(message: "导入内容校验失败，目标表没有写入预期的 Sheet1 数据。")
            }
            _ = try manager.replaceItemAt(targetURL, withItemAt: replacementURL)
        }
    }

    private static func runArchiveTool(
        _ executablePath: String,
        arguments: [String],
        currentDirectoryURL: URL? = nil
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectoryURL
        let error = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = error
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let details = String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw LanguageWorkbookReaderError(message: "无法导入表内容：\(details.isEmpty ? "归档工具执行失败" : details)")
        }
    }

    private static func readArchiveEntry(_ entryName: String, in workbook: URL) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-p", workbook.path, entryName]
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let details = String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw LanguageWorkbookReaderError(message: "无法读取工作簿内容：\(details.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return data
    }

    private static func sheetDataBlock(in sheetXML: String) throws -> String {
        let pattern = "<(?:[A-Za-z_][A-Za-z0-9_.-]*:)?sheetData\\b[^>]*>(?s:.*?)</(?:[A-Za-z_][A-Za-z0-9_.-]*:)?sheetData>"
        let regex = try NSRegularExpression(pattern: pattern)
        guard let match = regex.firstMatch(in: sheetXML, range: NSRange(sheetXML.startIndex..., in: sheetXML)) else {
            throw LanguageWorkbookReaderError(message: "工作簿 Sheet1 缺少 sheetData。")
        }
        return (sheetXML as NSString).substring(with: match.range)
    }

    private static func replacingSheetData(in sheetXML: String, with newSheetData: String) throws -> String {
        let pattern = "<(?:[A-Za-z_][A-Za-z0-9_.-]*:)?sheetData\\b[^>]*>(?s:.*?)</(?:[A-Za-z_][A-Za-z0-9_.-]*:)?sheetData>"
        let regex = try NSRegularExpression(pattern: pattern)
        guard let match = regex.firstMatch(in: sheetXML, range: NSRange(sheetXML.startIndex..., in: sheetXML)) else {
            throw LanguageWorkbookReaderError(message: "目标工作簿 Sheet1 缺少 sheetData。")
        }
        return (sheetXML as NSString).replacingCharacters(in: match.range, with: newSheetData)
    }

    private static func replacingSharedStringCells(in sheetData: String, sharedStrings: [String]) throws -> String {
        // Scan only opening <c> tags and move forward monotonically. A broad
        // cross-cell regex can backtrack badly on large generated worksheets.
        let openingCellRegex = try NSRegularExpression(pattern: "<([A-Za-z_][A-Za-z0-9_.-]*:)?c\\b")
        let typeRegex = try NSRegularExpression(pattern: "\\s+t\\s*=\\s*\\\"s\\\"")
        var cursor = sheetData.startIndex
        var revised = ""

        while let match = openingCellRegex.firstMatch(
            in: sheetData,
            range: NSRange(cursor..<sheetData.endIndex, in: sheetData)
        ), let matchRange = Range(match.range, in: sheetData) {
            revised += String(sheetData[cursor..<matchRange.lowerBound])
            guard let openingEnd = sheetData[matchRange.upperBound...].firstIndex(of: ">") else {
                revised += String(sheetData[matchRange.lowerBound...])
                break
            }
            let openingEndAfter = sheetData.index(after: openingEnd)
            let openingTag = String(sheetData[matchRange.lowerBound..<openingEndAfter])
            let prefix = match.range(at: 1).location == NSNotFound
                ? ""
                : (sheetData as NSString).substring(with: match.range(at: 1))
            let attributes = String(sheetData[matchRange.upperBound..<openingEnd])
            guard typeRegex.firstMatch(in: attributes, range: NSRange(attributes.startIndex..., in: attributes)) != nil else {
                revised += openingTag
                cursor = openingEndAfter
                continue
            }

            let closingTag = "</\(prefix)c>"
            guard let closingRange = sheetData.range(of: closingTag, range: openingEndAfter..<sheetData.endIndex) else {
                revised += openingTag
                cursor = openingEndAfter
                continue
            }
            let cellBody = String(sheetData[openingEndAfter..<closingRange.lowerBound])
            let valueStartTag = "<\(prefix)v>"
            let valueEndTag = "</\(prefix)v>"
            guard let valueStart = cellBody.range(of: valueStartTag),
                  let valueEnd = cellBody.range(of: valueEndTag, range: valueStart.upperBound..<cellBody.endIndex),
                  let index = Int(cellBody[valueStart.upperBound..<valueEnd.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)),
                  sharedStrings.indices.contains(index)
            else {
                revised += String(sheetData[matchRange.lowerBound..<closingRange.upperBound])
                cursor = closingRange.upperBound
                continue
            }
            let cleanAttributes = typeRegex.stringByReplacingMatches(
                in: attributes,
                range: NSRange(attributes.startIndex..., in: attributes),
                withTemplate: ""
            )
            let value = escapeXML(sharedStrings[index])
            revised += "<\(prefix)c\(cleanAttributes) t=\"inlineStr\"><\(prefix)is><\(prefix)t xml:space=\"preserve\">\(value)</\(prefix)t></\(prefix)is></\(prefix)c>"
            cursor = closingRange.upperBound
        }
        revised += String(sheetData[cursor...])
        return revised
    }

    private static func escapeXML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

struct TranslationAPIConfiguration {
    static let defaultEndpoint = "https://lumos.diandian.info/winky/gemini/v1/chat/completions"
    static let defaultModel = "gemini-helium"

    let apiKey: String
    let endpoint: String
    let model: String
    let keySourceDescription: String

    var hasAPIKey: Bool { !apiKey.isEmpty }
}

struct TranslationSettingsError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum TranslationSettingsStore {
    private static let apiKeyDefaultsKey = "translationAPIKey"
    private static let endpointDefaultsKey = "translationAPIEndpoint"
    private static let modelDefaultsKey = "translationAPIModel"
    private static let migrationVersionDefaultsKey = "translationAPIMigrationVersion"
    static let currentMigrationVersion = "gemini-helium-v1"

    /// One-time forced migration on upgrade: switches existing users' saved OpenAI/legacy
    /// endpoint & model to Winky Gemini (`gemini-helium`) while keeping their personal API Key intact.
    static func migrateIfNeeded(defaults: UserDefaults = .standard) {
        guard defaults.string(forKey: migrationVersionDefaultsKey) != currentMigrationVersion else { return }
        defaults.set(TranslationAPIConfiguration.defaultEndpoint, forKey: endpointDefaultsKey)
        defaults.set(TranslationAPIConfiguration.defaultModel, forKey: modelDefaultsKey)
        defaults.set(currentMigrationVersion, forKey: migrationVersionDefaultsKey)
    }

    static func load(defaults: UserDefaults = .standard) -> TranslationAPIConfiguration {
        migrateIfNeeded(defaults: defaults)
        // Store in app-local UserDefaults (not Keychain) so ad-hoc signed auto-updates
        // never invalidate Keychain ACLs or trigger password prompts on restart.
        let ownKey = defaults.string(forKey: apiKeyDefaultsKey).map(stripWhitespace)
        let endpoint = defaults.string(forKey: endpointDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = defaults.string(forKey: modelDefaultsKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let apiKey = ownKey ?? ""
        let keySource = apiKey.isEmpty ? "未配置" : "本机设置"
        return TranslationAPIConfiguration(
            apiKey: apiKey,
            endpoint: endpoint?.isEmpty == false ? endpoint! : TranslationAPIConfiguration.defaultEndpoint,
            model: model?.isEmpty == false ? model! : TranslationAPIConfiguration.defaultModel,
            keySourceDescription: keySource
        )
    }

    static func save(apiKeyInput: String, endpoint: String, model: String, defaults: UserDefaults = .standard) throws {
        let cleanEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard URL(string: cleanEndpoint)?.scheme?.hasPrefix("http") == true else {
            throw TranslationSettingsError(message: "请输入完整的 API URL（以 http:// 或 https:// 开头）。")
        }
        guard !cleanModel.isEmpty else {
            throw TranslationSettingsError(message: "请填写翻译模型名称。")
        }
        let cleanKey = stripWhitespace(apiKeyInput)
        if !cleanKey.isEmpty { defaults.set(cleanKey, forKey: apiKeyDefaultsKey) }
        defaults.set(cleanEndpoint, forKey: endpointDefaultsKey)
        defaults.set(cleanModel, forKey: modelDefaultsKey)
        defaults.set(currentMigrationVersion, forKey: migrationVersionDefaultsKey)
    }

    private static func stripWhitespace(_ value: String) -> String {
        value.filter { !$0.isWhitespace && !$0.isNewline }
    }

}

enum TranslationClient {
    private struct ChatRequest: Encodable {
        struct Message: Encodable { let role: String; let content: String }
        let model: String
        let messages: [Message]
        let temperature: Double?
    }

    private struct ChatResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message
        }
        let choices: [Choice]
    }

    private struct GeminiGenerateRequest: Encodable {
        struct Content: Encodable {
            struct Part: Encodable { let text: String }
            let role: String
            let parts: [Part]
        }
        struct GenerationConfig: Encodable { let temperature: Double }
        let contents: [Content]
        let generationConfig: GenerationConfig
    }

    private struct GeminiGenerateResponse: Decodable {
        struct Candidate: Decodable {
            struct Content: Decodable {
                struct Part: Decodable {
                    let text: String?
                    let thought: Bool?
                }
                let parts: [Part]?
            }
            let content: Content?
        }
        let candidates: [Candidate]?
    }

    /// Winky's Gemini OpenAI-compatible `/chat/completions` proxy routes via Vertex and requires
    /// `<publisher>/<model>` (e.g. `google/gemini-helium`), while allowing users to enter `gemini-helium`.
    static func resolvedOpenAIModel(endpoint: String, model: String) -> String {
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let requiresGooglePrefix = lowerEndpoint.contains("/gemini/") && lowerEndpoint.contains("/chat/completions")
        if requiresGooglePrefix && !cleanModel.contains("/") && !cleanModel.isEmpty {
            return "google/\(cleanModel)"
        }
        return cleanModel
    }

    static func translate(
        key: String,
        sourceText: String,
        sourceLanguage: String,
        targetLanguages: [String],
        configuration: TranslationAPIConfiguration
    ) async throws -> [String: String] {
        guard configuration.hasAPIKey else {
            throw TranslationSettingsError(message: "尚未配置本工具的 API Key，请在“翻译 API 设置”中填写。")
        }
        guard !targetLanguages.isEmpty else { return [:] }
        let prompt = translationPrompt(
            key: key,
            sourceText: sourceText,
            sourceLanguage: sourceLanguage,
            targetLanguages: targetLanguages
        )
        let content = try await request(prompt: prompt, configuration: configuration)
        let results = parse(content: content, targetLanguages: targetLanguages)
        guard !results.isEmpty else {
            throw TranslationSettingsError(message: "翻译服务没有返回可识别的语言代码，请检查模型或 API 设置。")
        }
        return results
    }

    static func test(configuration: TranslationAPIConfiguration) async throws {
        guard configuration.hasAPIKey else {
            throw TranslationSettingsError(message: "尚未配置本工具的 API Key，请在“翻译 API 设置”中填写。")
        }
        _ = try await request(prompt: "Reply with exactly one word: OK", configuration: configuration)
    }

    static func checkConsistency(
        requests: [TranslationConsistencyRequest],
        configuration: TranslationAPIConfiguration
    ) async throws -> [TranslationConsistencyFinding] {
        guard configuration.hasAPIKey else {
            throw TranslationSettingsError(message: "尚未配置本工具的 API Key，请在“翻译 API 设置”中填写。")
        }
        guard !requests.isEmpty else { return [] }
        let content = try await request(
            prompt: consistencyPrompt(requests: requests),
            configuration: configuration
        )
        return try parseConsistency(content: content)
    }

    private static func request(prompt: String, configuration: TranslationAPIConfiguration) async throws -> String {
        guard let url = URL(string: configuration.endpoint) else {
            throw TranslationSettingsError(message: "API URL 无效。")
        }
        let isNativeGemini = configuration.endpoint.lowercased().contains(":generatecontent")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 120
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        if isNativeGemini {
            request.setValue(configuration.apiKey, forHTTPHeaderField: "x-goog-api-key")
            let body = GeminiGenerateRequest(
                contents: [.init(role: "user", parts: [.init(text: prompt)])],
                generationConfig: .init(temperature: 0.3)
            )
            request.httpBody = try JSONEncoder().encode(body)
        } else {
            let wireModel = resolvedOpenAIModel(endpoint: configuration.endpoint, model: configuration.model)
            let modelName = wireModel.lowercased()
            let disallowsTemperature = modelName.hasPrefix("gpt-5") || modelName.hasPrefix("o1") || modelName.hasPrefix("o3") || modelName.hasPrefix("o4")
            let body = ChatRequest(
                model: wireModel,
                messages: [.init(role: "user", content: prompt)],
                temperature: disallowsTemperature ? nil : 0.3
            )
            request.setValue("Bearer \(configuration.apiKey)", forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONEncoder().encode(body)
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw TranslationSettingsError(message: "翻译服务未返回有效响应。")
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            let detail = extractErrorMessage(from: data)
            if let detail, !detail.isEmpty {
                throw TranslationSettingsError(message: "翻译服务请求失败（HTTP \(httpResponse.statusCode)：\(detail)）。")
            }
            throw TranslationSettingsError(message: "翻译服务请求失败（HTTP \(httpResponse.statusCode)）。")
        }

        if isNativeGemini {
            guard let parsed = try? JSONDecoder().decode(GeminiGenerateResponse.self, from: data),
                  let parts = parsed.candidates?.first?.content?.parts else {
                throw TranslationSettingsError(message: "翻译服务响应格式无法识别。")
            }
            let content = parts
                .filter { $0.thought != true }
                .compactMap(\.text)
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else {
                throw TranslationSettingsError(message: "翻译服务响应格式无法识别。")
            }
            return content
        } else {
            guard let parsed = try? JSONDecoder().decode(ChatResponse.self, from: data),
                  let content = parsed.choices.first?.message.content,
                  !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else {
                throw TranslationSettingsError(message: "翻译服务响应格式无法识别。")
            }
            return content
        }
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
        if let dict = obj as? [String: Any],
           let err = dict["error"] as? [String: Any],
           let msg = err["message"] as? String {
            return String(msg.prefix(160))
        }
        if let arr = obj as? [[String: Any]],
           let first = arr.first,
           let err = first["error"] as? [String: Any],
           let msg = err["message"] as? String {
            return String(msg.prefix(160))
        }
        return nil
    }

    private static func translationPrompt(
        key: String,
        sourceText: String,
        sourceLanguage: String,
        targetLanguages: [String]
    ) -> String {
        """
        你是游戏本地化翻译专家。请将游戏文案翻译成目标语言。

        规则：
        1. 保留 {0}、{1} 等占位符，不翻译、不改动。
        2. 保留 <color=#...>、</color>、<size>、</size> 等富文本标签，不翻译、不改动。
        3. 文案应简短自然，适合游戏 UI；参考 key 名推断使用场景。
        4. zh-TW 使用台湾地区习惯用语，不要只做简繁转换。
        5. 只返回每行“语言代码: 翻译结果”，不加引号、说明或 Markdown。

        Key: \(key)
        源语言: \(sourceLanguage)
        源文本: \(sourceText)
        目标语言: \(targetLanguages.joined(separator: ", "))
        """
    }

    private static func consistencyPrompt(requests: [TranslationConsistencyRequest]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let payload = String(data: (try? encoder.encode(requests)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
        return """
        你是资深游戏本地化 QA。请逐条核对下方 JSON 中的 source_text 与 translations 是否语义一致。

        检查范围：原意、游戏 UI 语境、数值/占位符（如 {0}）、富文本标签（如 <color>）、否定与时态、专有名词。仅报告明确有问题的译文；自然的措辞差异、标点或风格偏好不要报告。请不要因为原文本身为空或无法判断而臆测问题。

        只返回合法 JSON，不能加 Markdown、解释文字或代码围栏，格式必须完全是：
        {"issues":[{"row":3,"language":"ja","reason":"中文简洁说明","suggestion":"建议译文；若无需替换可为空字符串"}]}

        若没有问题，返回 {"issues":[]}。
        `row` 和 `language` 必须与输入一致。只检查输入中存在的 translations，不要为缺失翻译创建问题。

        输入：
        \(payload)
        """
    }

    private static func parseConsistency(content: String) throws -> [TranslationConsistencyFinding] {
        struct Payload: Decodable { let issues: [TranslationConsistencyFinding] }
        let trimmed = content
            .replacingOccurrences(of: "```json", with: "")
            .replacingOccurrences(of: "```JSON", with: "")
            .replacingOccurrences(of: "```", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"),
              let end = trimmed.lastIndex(of: "}")
        else {
            throw TranslationSettingsError(message: "一致性检查服务没有返回 JSON 结果。")
        }
        let json = String(trimmed[start...end])
        guard let payload = try? JSONDecoder().decode(Payload.self, from: Data(json.utf8)) else {
            throw TranslationSettingsError(message: "一致性检查服务返回的 JSON 格式无法识别。")
        }
        return payload.issues.filter {
            $0.rowIndex > 0
                && !$0.languageCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private static func parse(content: String, targetLanguages: [String]) -> [String: String] {
        var results: [String: String] = [:]
        for line in content.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let separator = trimmed.firstIndex(of: ":") else { continue }
            var code = String(trimmed[..<separator]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(trimmed[trimmed.index(after: separator)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if code.lowercased() == "zh_tw" || code.lowercased() == "zhtw" { code = "zh-TW" }
            if code.lowercased() == "zh_cn" || code.lowercased() == "zhcn" { code = "zh-CN" }
            guard !value.isEmpty,
                  let target = targetLanguages.first(where: { $0.caseInsensitiveCompare(code) == .orderedSame })
            else { continue }
            results[target] = value
        }
        return results
    }
}

