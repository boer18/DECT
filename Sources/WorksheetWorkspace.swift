import AppKit
import Combine
import CryptoKit
import Foundation
import SwiftUI

struct GridAddress: Hashable, Codable, Sendable {
    let row: Int
    let column: Int
    var reference: String { "\(Self.columnName(column))\(row + 1)" }
    static func columnName(_ column: Int) -> String {
        var n = column + 1, result = ""
        while n > 0 { n -= 1; result = String(UnicodeScalar(65 + n % 26)!) + result; n /= 26 }
        return result
    }
    init(row: Int, column: Int) { self.row = row; self.column = column }
    init?(_ reference: String) {
        let letters = reference.prefix { $0.isASCII && $0.isLetter }
        guard !letters.isEmpty, let row = Int(reference.dropFirst(letters.count)), row > 0 else { return nil }
        self.row = row - 1
        self.column = letters.uppercased().unicodeScalars.reduce(0) { $0 * 26 + Int($1.value) - 64 } - 1
    }
}

struct GridCell {
    let text: String
    let formula: Bool
    var formulaText: String? = nil
    var valueKind: String = ""
}
struct GridSheet: Identifiable, Hashable {
    let name: String
    let archivePath: String
    var id: String { archivePath }
}
struct GridSnapshot {
    let fileURL: URL
    let fingerprint: Data
    let sheets: [GridSheet]
    let sheet: GridSheet
    let cells: [GridAddress: GridCell]
    let rowCount: Int
    let columnCount: Int
    var estimatedCacheBytes: Int = 0
    var estimatedPaneCacheBytes: Int {
        if estimatedCacheBytes > 0 { return estimatedCacheBytes }
        return max(1_048_576, cells.count * 128 + columnCount * 2_048 + min(rowCount, 1_048_576) * 16)
    }
}
enum GridFillMode: Equatable {
    case copy
    case sequence
}
struct GridFillRecord: Identifiable {
    let id = UUID()
    let sourceRows: ClosedRange<Int>
    let sourceColumns: ClosedRange<Int>
    let row: Int
    let column: Int
    let mode: GridFillMode
}
enum GridInsertAxis: String, Equatable {
    case rows
    case columns
}
enum GridStructureKind: Equatable {
    case insert
    case delete
}
struct GridInsertOperation: Equatable {
    let axis: GridInsertAxis
    /// Zero-based position in the worksheet as it exists when this operation
    /// is applied. Keeping operations in order lets later structural changes
    /// refer to the coordinates the user actually sees.
    let index: Int
    let count: Int
    let kind: GridStructureKind

    init(axis: GridInsertAxis, index: Int, count: Int) {
        self.init(axis: axis, index: index, count: count, kind: .insert)
    }

    init(axis: GridInsertAxis, index: Int, count: Int, kind: GridStructureKind) {
        self.axis = axis
        self.index = index
        self.count = count
        self.kind = kind
    }
}
struct GridSearchEntry: Sendable {
    let address: GridAddress
    let searchableText: String
}
struct WorkspaceError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The workbook stays at its original project path. Only edited cells in the
/// selected sheet change; all other ZIP members are carried over byte for byte.
final class SheetCellsParser: NSObject, XMLParserDelegate {
    struct ParsedSheet {
        let cells: [GridAddress: GridCell]
        let maxRow: Int
        let maxColumn: Int
        let cachedTextBytes: Int
    }

    private let sharedStrings: [String]
    private let includeFormulaXML: Bool
    private var cells: [GridAddress: GridCell] = [:]
    private var maxRow = 0
    private var maxColumn = 0
    private var cachedTextBytes = 0

    private var inSheetData = false
    private var currentAddress: GridAddress?
    private var currentType = "n"
    private var currentValue = ""
    private var hasFormula = false
    private var currentFormula = ""
    private var currentFormulaAttrs: [String: String] = [:]
    private var inFormula = false
    private var inValue = false
    private var inInlineString = false
    private var inInlineText = false
    private var inPhonetic = false

    private init(sharedStrings: [String], includeFormulaXML: Bool) {
        self.sharedStrings = sharedStrings
        self.includeFormulaXML = includeFormulaXML
    }

    static func parse(_ data: Data, sharedStrings: [String], includeFormulaXML: Bool = false) throws -> ParsedSheet {
        let delegate = SheetCellsParser(sharedStrings: sharedStrings, includeFormulaXML: includeFormulaXML)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else {
            throw WorkspaceError(message: "无法解析工作表 XML：\(parser.parserError?.localizedDescription ?? "格式无效")")
        }
        return ParsedSheet(
            cells: delegate.cells,
            maxRow: delegate.maxRow,
            maxColumn: delegate.maxColumn,
            cachedTextBytes: delegate.cachedTextBytes
        )
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        switch localXMLName(name) {
        case "sheetData":
            inSheetData = true
        case "c" where inSheetData:
            if let reference = attributeDict["r"], let address = GridAddress(reference) {
                currentAddress = address
                currentType = attributeDict["t"] ?? "n"
                currentValue = ""
                hasFormula = false
                currentFormula = ""
                currentFormulaAttrs = [:]
                inFormula = false
                inValue = false
                inInlineString = false
                inInlineText = false
                inPhonetic = false
            } else {
                currentAddress = nil
            }
        case "f" where currentAddress != nil:
            hasFormula = true
            inFormula = true
            currentFormula = ""
            if includeFormulaXML { currentFormulaAttrs = attributeDict }
        case "v" where currentAddress != nil:
            inValue = true
        case "is" where currentAddress != nil:
            inInlineString = true
        case "rPh" where inInlineString:
            inPhonetic = true
        case "t" where currentAddress != nil && (inInlineString || currentType == "inlineStr") && !inPhonetic:
            inInlineText = true
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inFormula {
            currentFormula += string
        } else if inValue || inInlineText {
            currentValue += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
        switch localXMLName(name) {
        case "rPh":
            inPhonetic = false
        case "f":
            inFormula = false
        case "v":
            inValue = false
        case "t":
            inInlineText = false
        case "is":
            inInlineString = false
        case "c":
            guard let address = currentAddress else { return }
            let text: String
            if currentType == "s" {
                let index = Int(currentValue.trimmingCharacters(in: .whitespacesAndNewlines))
                text = index.flatMap { sharedStrings.indices.contains($0) ? sharedStrings[$0] : nil } ?? ""
            } else {
                text = currentValue
            }
            if !text.isEmpty || hasFormula {
                let valueKind = ["s", "inlineStr", "str"].contains(currentType) ? "text" : currentType
                let formulaText: String?
                if !hasFormula {
                    formulaText = nil
                } else if includeFormulaXML {
                    let attrs = currentFormulaAttrs.sorted { $0.key < $1.key }
                        .map { " \($0.key)=\"\($0.value)\"" }.joined()
                    formulaText = currentFormula.isEmpty ? "<f\(attrs)/>" : "<f\(attrs)>\(currentFormula)</f>"
                } else {
                    formulaText = currentFormula
                }
                cells[address] = GridCell(text: text, formula: hasFormula, formulaText: formulaText, valueKind: valueKind)
                cachedTextBytes += text.utf8.count + (formulaText?.utf8.count ?? 0)
                if address.row > maxRow { maxRow = address.row }
                if address.column > maxColumn { maxColumn = address.column }
            }
            currentAddress = nil
            inFormula = false
            inValue = false
            inInlineString = false
            inInlineText = false
            inPhonetic = false
        case "sheetData":
            inSheetData = false
        default:
            break
        }
    }
}

enum GridWorkbookIO {
    static func capture(_ executable: String, _ arguments: [String], directory: URL? = nil) throws -> Data {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw WorkspaceError(message: "无法读取或更新工作簿，请确认文件可访问且未被其他应用锁定。") }
        return data
    }
    static func entry(_ path: String, in file: URL) throws -> Data {
        let literal = path.map { "*?[]".contains($0) ? "\\" + String($0) : String($0) }.joined()
        return try capture("/usr/bin/unzip", ["-p", file.path, literal])
    }
    static func fingerprint(_ file: URL) throws -> Data { Data(SHA256.hash(data: try Data(contentsOf: file))) }
    static func document(_ data: Data) throws -> XMLDocument {
        try XMLDocument(data: data, options: [.nodePreserveAll])
    }
    static func elements(_ node: XMLNode, _ name: String) -> [XMLElement] {
        (node.children ?? []).compactMap { $0 as? XMLElement }.filter { $0.localName == name || $0.name == name }
    }
    static func read(_ file: URL, sheetPath: String? = nil) throws -> GridSnapshot {
        guard file.pathExtension.lowercased() == "xlsx" else {
            throw WorkspaceError(message: "内置编辑支持 .xlsx；此格式请使用“外部打开”。")
        }
        let before = try fingerprint(file)
        let workbook = try document(entry("xl/workbook.xml", in: file))
        let relationships = try document(entry("xl/_rels/workbook.xml.rels", in: file))
        var targets: [String: String] = [:]
        for relation in elements(relationships.rootElement()!, "Relationship") {
            guard let id = relation.attribute(forName: "Id")?.stringValue,
                  let target = relation.attribute(forName: "Target")?.stringValue,
                  relation.attribute(forName: "TargetMode")?.stringValue != "External" else { continue }
            let path = target.hasPrefix("/") ? String(target.dropFirst()) : "xl/" + target
            let normalized = URL(fileURLWithPath: "/" + path).standardizedFileURL.path.dropFirst()
            if normalized.hasPrefix("xl/worksheets/") { targets[id] = String(normalized) }
        }
        let sheetNodes = try workbook.nodes(forXPath: "//*[local-name()='sheets']/*[local-name()='sheet']")
        let sheets = sheetNodes.compactMap { node -> GridSheet? in
            guard let element = node as? XMLElement, let name = element.attribute(forName: "name")?.stringValue,
                  let id = element.attributes?.first(where: { $0.localName == "id" || $0.name == "r:id" })?.stringValue,
                  let path = targets[id] else { return nil }
            return GridSheet(name: name, archivePath: path)
        }
        guard let sheet = sheets.first(where: { $0.archivePath == sheetPath }) ?? sheets.first else {
            throw WorkspaceError(message: "工作簿中没有可读取的工作表。")
        }
        let shared = (try? entry("xl/sharedStrings.xml", in: file)).map(SharedStringsParser.parse) ?? []
        let sheetData = try entry(sheet.archivePath, in: file)
        let parsed = try SheetCellsParser.parse(sheetData, sharedStrings: shared)
        guard try fingerprint(file) == before else { throw WorkspaceError(message: "读取期间文件发生变化，请重新读取。") }
        let rowCount = parsed.maxRow + 1, columnCount = parsed.maxColumn + 1
        let estimatedCacheBytes = 1_048_576 + parsed.cells.count * 128 + parsed.cachedTextBytes
            + columnCount * 2_048 + min(rowCount, 1_048_576) * 16
        return GridSnapshot(fileURL: file, fingerprint: before, sheets: sheets, sheet: sheet, cells: parsed.cells,
                            rowCount: rowCount, columnCount: columnCount,
                            estimatedCacheBytes: estimatedCacheBytes)
    }

    /// Convert a source worksheet coordinate to the visible coordinate after
    /// the recorded structural changes have been applied. A nil result means
    /// that the source cell was removed by a later deletion.
    static func addressAfterOperations(_ address: GridAddress,
                                       operations: [GridInsertOperation]) -> GridAddress? {
        var result = address
        for operation in operations {
            switch (operation.kind, operation.axis) {
            case (.insert, .rows) where result.row >= operation.index:
                result = GridAddress(row: result.row + operation.count, column: result.column)
            case (.insert, .columns) where result.column >= operation.index:
                result = GridAddress(row: result.row, column: result.column + operation.count)
            case (.delete, .rows):
                if result.row < operation.index { continue }
                if result.row < operation.index + operation.count { return nil }
                result = GridAddress(row: result.row - operation.count, column: result.column)
            case (.delete, .columns):
                if result.column < operation.index { continue }
                if result.column < operation.index + operation.count { return nil }
                result = GridAddress(row: result.row, column: result.column - operation.count)
            default:
                break
            }
        }
        return result
    }

    /// Convert a visible coordinate back to the coordinate before the recorded
    /// structural changes. A nil result means that the visible cell belongs to
    /// a newly inserted blank row/column.
    static func addressBeforeOperations(_ address: GridAddress,
                                        operations: [GridInsertOperation]) -> GridAddress? {
        var result = address
        for operation in operations.reversed() {
            switch (operation.kind, operation.axis) {
            case (.insert, .rows):
                if result.row >= operation.index + operation.count {
                    result = GridAddress(row: result.row - operation.count, column: result.column)
                } else if result.row >= operation.index {
                    return nil
                }
            case (.insert, .columns):
                if result.column >= operation.index + operation.count {
                    result = GridAddress(row: result.row, column: result.column - operation.count)
                } else if result.column >= operation.index {
                    return nil
                }
            case (.delete, .rows) where result.row >= operation.index:
                result = GridAddress(row: result.row + operation.count, column: result.column)
            case (.delete, .columns) where result.column >= operation.index:
                result = GridAddress(row: result.row, column: result.column + operation.count)
            default:
                break
            }
        }
        return result
    }

    // Keep the old names as source-compatible helpers for insertion-only
    // callers and existing smoke tests.
    static func addressAfterInsertions(_ address: GridAddress,
                                       insertions: [GridInsertOperation]) -> GridAddress {
        addressAfterOperations(address, operations: insertions) ?? address
    }

    static func addressBeforeInsertions(_ address: GridAddress,
                                        insertions: [GridInsertOperation]) -> GridAddress? {
        addressBeforeOperations(address, operations: insertions)
    }

    static func save(_ snapshot: GridSnapshot, changes: [GridAddress: String], formulaAddresses: Set<GridAddress> = [], insertions: [GridInsertOperation] = []) throws -> GridSnapshot {
        guard !changes.isEmpty || !insertions.isEmpty else { return snapshot }
        guard try fingerprint(snapshot.fileURL) == snapshot.fingerprint else {
            throw WorkspaceError(message: "原表已被其他操作修改。当前编辑已保留，请复制需要的内容后重新读取，再核对保存。")
        }
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("TableWorkspace-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        let unpacked = root.appendingPathComponent("xlsx"), replacement = root.appendingPathComponent("replacement.xlsx")
        try manager.createDirectory(at: unpacked, withIntermediateDirectories: true)
        _ = try capture("/usr/bin/unzip", ["-q", snapshot.fileURL.path, "-d", unpacked.path])
        let sheetURL = unpacked.appendingPathComponent(snapshot.sheet.archivePath)
        // Reparse the sheet without preserving entity nodes. Re-serializing a
        // document parsed with nodePreserveAll can turn already escaped text
        // such as '&lt;' and '&amp;' into malformed XML on a second save.
        let xml = try XMLDocument(data: Data(contentsOf: sheetURL), options: [])
        guard let sheetData = try xml.nodes(forXPath: "//*[local-name()='sheetData']").first as? XMLElement else {
            throw WorkspaceError(message: "工作表缺少单元格数据区。")
        }
        let prefix = sheetData.prefix.flatMap { $0.isEmpty ? nil : $0 + ":" } ?? ""
        func node(_ name: String) -> XMLElement { XMLElement(name: prefix + name) }
        func textNode(_ element: XMLElement, _ value: String) {
            element.addChild(XMLNode.text(withStringValue: value) as! XMLNode)
        }
        func attribute(_ element: XMLElement, _ name: String, _ value: String) {
            element.removeAttribute(forName: name)
            element.addAttribute(XMLNode.attribute(withName: name, stringValue: value) as! XMLNode)
        }
        func rowNumber(_ row: XMLElement) -> Int? {
            guard let value = row.attribute(forName: "r")?.stringValue else { return nil }
            return Int(value)
        }
        func updateCellReferences(in row: XMLElement, axis: GridInsertAxis, index: Int,
                                  count: Int, kind: GridStructureKind) {
            for cell in elements(row, "c") {
                guard let reference = cell.attribute(forName: "r")?.stringValue,
                      let address = GridAddress(reference) else { continue }
                let shifted: GridAddress?
                switch (kind, axis) {
                case (.insert, .rows):
                    shifted = address.row >= index
                        ? GridAddress(row: address.row + count, column: address.column)
                        : address
                case (.insert, .columns):
                    shifted = address.column >= index
                        ? GridAddress(row: address.row, column: address.column + count)
                        : address
                case (.delete, .rows):
                    if address.row >= index && address.row < index + count {
                        shifted = nil
                    } else if address.row >= index + count {
                        shifted = GridAddress(row: address.row - count, column: address.column)
                    } else {
                        shifted = address
                    }
                case (.delete, .columns):
                    if address.column >= index && address.column < index + count {
                        shifted = nil
                    } else if address.column >= index + count {
                        shifted = GridAddress(row: address.row, column: address.column - count)
                    } else {
                        shifted = address
                    }
                }
                if let shifted {
                    if shifted != address { attribute(cell, "r", shifted.reference) }
                } else {
                    cell.detach()
                }
            }
        }
        func shiftedFormula(_ value: String, axis: GridInsertAxis, index: Int,
                            count: Int, kind: GridStructureKind) -> String {
            guard let regex = try? NSRegularExpression(
                pattern: "(?<![A-Za-z0-9_])(\\$?)([A-Za-z]{1,3})(\\$?)([0-9]+)") else { return value }
            let original = value as NSString
            let fullRange = NSRange(location: 0, length: original.length)
            var result = value
            for match in regex.matches(in: value, range: fullRange).reversed() {
                let prefix = original.substring(with: NSRange(location: 0, length: match.range.location))
                if prefix.filter({ $0 == "\"" }).count % 2 == 1 { continue }
                let letters = original.substring(with: match.range(at: 2)).uppercased()
                guard let row = Int(original.substring(with: match.range(at: 4))) else { continue }
                let column = letters.unicodeScalars.reduce(0) { $0 * 26 + Int($1.value) - 64 } - 1
                let replacement: String
                switch (kind, axis) {
                case (.insert, .rows):
                    let shiftedRow = row - 1 >= index ? row + count : row
                    replacement = "\(original.substring(with: match.range(at: 1)))\(GridAddress.columnName(column))\(original.substring(with: match.range(at: 3)))\(shiftedRow)"
                case (.insert, .columns):
                    let shiftedColumn = column >= index ? column + count : column
                    replacement = "\(original.substring(with: match.range(at: 1)))\(GridAddress.columnName(shiftedColumn))\(original.substring(with: match.range(at: 3)))\(row)"
                case (.delete, .rows):
                    if row - 1 >= index && row - 1 < index + count {
                        replacement = "#REF!"
                    } else {
                        let shiftedRow = row - 1 >= index + count ? row - count : row
                        replacement = "\(original.substring(with: match.range(at: 1)))\(GridAddress.columnName(column))\(original.substring(with: match.range(at: 3)))\(shiftedRow)"
                    }
                case (.delete, .columns):
                    if column >= index && column < index + count {
                        replacement = "#REF!"
                    } else {
                        let shiftedColumn = column >= index + count ? column - count : column
                        replacement = "\(original.substring(with: match.range(at: 1)))\(GridAddress.columnName(shiftedColumn))\(original.substring(with: match.range(at: 3)))\(row)"
                    }
                }
                guard let stringRange = Range(match.range, in: result) else { continue }
                result.replaceSubrange(stringRange, with: replacement)
            }
            return result
        }
        func updateFormulaReferences(axis: GridInsertAxis, index: Int, count: Int,
                                     kind: GridStructureKind) {
            guard let formulaNodes = try? xml.nodes(forXPath: "//*[local-name()='f']") else { return }
            for case let formula as XMLElement in formulaNodes {
                let old = formula.stringValue ?? ""
                let updated = shiftedFormula(old, axis: axis, index: index, count: count, kind: kind)
                guard updated != old else { continue }
                for child in (formula.children ?? []).reversed() { child.detach() }
                textNode(formula, updated)
            }
        }
        func insertRows(at index: Int, count: Int) throws {
            guard count > 0, index >= 0, index + count <= 1_048_576 else {
                throw WorkspaceError(message: "插入行超出了 Excel 支持的范围。")
            }
            let insertionRow = index + 1
            let existingRows = elements(sheetData, "row")
            for row in existingRows.reversed() {
                guard let number = rowNumber(row), number >= insertionRow else { continue }
                attribute(row, "r", String(number + count))
                updateCellReferences(in: row, axis: .rows, index: index, count: count, kind: .insert)
            }
            let insertionIndex = elements(sheetData, "row")
                .first(where: { (rowNumber($0) ?? Int.max) >= insertionRow })?.index ?? sheetData.childCount
            for offset in 0..<count {
                let row = node("row")
                attribute(row, "r", String(insertionRow + offset))
                sheetData.insertChild(row, at: min(insertionIndex + offset, sheetData.childCount))
            }
            updateFormulaReferences(axis: .rows, index: index, count: count, kind: .insert)
        }
        func deleteRows(at index: Int, count: Int) throws {
            guard count > 0, index >= 0, index + count <= 1_048_576 else {
                throw WorkspaceError(message: "删除行超出了 Excel 支持的范围。")
            }
            let firstRow = index + 1
            let lastRow = index + count
            for row in elements(sheetData, "row").reversed() {
                guard let number = rowNumber(row) else { continue }
                if number >= firstRow && number <= lastRow {
                    row.detach()
                } else if number > lastRow {
                    attribute(row, "r", String(number - count))
                    updateCellReferences(in: row, axis: .rows, index: index, count: count, kind: .delete)
                }
            }
            updateFormulaReferences(axis: .rows, index: index, count: count, kind: .delete)
        }
        func rewriteColumnFormattingAfterDeletion(at index: Int, count: Int) {
            guard let cols = elements(xml.rootElement()!, "cols").first else { return }
            let firstColumn = index + 1
            let lastColumn = index + count
            var replacement: [XMLElement] = []

            func copyColumn(_ column: XMLElement, min: Int, max: Int) -> XMLElement {
                let copy = XMLElement(name: column.name ?? "col")
                for attributeNode in column.attributes ?? [] {
                    let name = attributeNode.name ?? attributeNode.localName ?? ""
                    guard !name.isEmpty, name != "min", name != "max" else { continue }
                    copy.addAttribute(XMLNode.attribute(
                        withName: name,
                        stringValue: attributeNode.stringValue ?? "") as! XMLNode)
                }
                attribute(copy, "min", String(min))
                attribute(copy, "max", String(max))
                return copy
            }

            for column in elements(cols, "col") {
                guard let minValue = Int(column.attribute(forName: "min")?.stringValue ?? ""),
                      let maxValue = Int(column.attribute(forName: "max")?.stringValue ?? "") else {
                    replacement.append(column)
                    continue
                }
                if maxValue < firstColumn {
                    replacement.append(column)
                } else if minValue > lastColumn {
                    attribute(column, "min", String(minValue - count))
                    attribute(column, "max", String(maxValue - count))
                    replacement.append(column)
                } else {
                    if minValue < firstColumn {
                        replacement.append(copyColumn(column, min: minValue, max: firstColumn - 1))
                    }
                    if maxValue > lastColumn {
                        replacement.append(copyColumn(column, min: lastColumn + 1 - count,
                                                     max: maxValue - count))
                    }
                }
            }
            for column in elements(cols, "col").reversed() { column.detach() }
            for column in replacement { cols.addChild(column) }
        }
        func insertColumns(at index: Int, count: Int) throws {
            guard count > 0, index >= 0, index + count <= 16_384 else {
                throw WorkspaceError(message: "插入列超出了 Excel 支持的范围。")
            }
            for row in elements(sheetData, "row") {
                updateCellReferences(in: row, axis: .columns, index: index, count: count, kind: .insert)
            }
            // Keep existing column formatting ranges covering the inserted
            // columns. This matches Excel's useful visual behavior for blank
            // inserted columns without rebuilding the workbook's styles.
            if let cols = elements(xml.rootElement()!, "cols").first {
                for column in elements(cols, "col") {
                    guard let minValue = Int(column.attribute(forName: "min")?.stringValue ?? ""),
                          let maxValue = Int(column.attribute(forName: "max")?.stringValue ?? "") else { continue }
                    let insertionColumn = index + 1
                    if minValue >= insertionColumn {
                        attribute(column, "min", String(minValue + count))
                        attribute(column, "max", String(maxValue + count))
                    } else if maxValue >= insertionColumn {
                        attribute(column, "max", String(maxValue + count))
                    }
                }
            }
            updateFormulaReferences(axis: .columns, index: index, count: count, kind: .insert)
        }
        func deleteColumns(at index: Int, count: Int) throws {
            guard count > 0, index >= 0, index + count <= 16_384 else {
                throw WorkspaceError(message: "删除列超出了 Excel 支持的范围。")
            }
            for row in elements(sheetData, "row") {
                updateCellReferences(in: row, axis: .columns, index: index, count: count, kind: .delete)
            }
            rewriteColumnFormattingAfterDeletion(at: index, count: count)
            updateFormulaReferences(axis: .columns, index: index, count: count, kind: .delete)
        }
        for operation in insertions {
            switch (operation.kind, operation.axis) {
            case (.insert, .rows): try insertRows(at: operation.index, count: operation.count)
            case (.insert, .columns): try insertColumns(at: operation.index, count: operation.count)
            case (.delete, .rows): try deleteRows(at: operation.index, count: operation.count)
            case (.delete, .columns): try deleteColumns(at: operation.index, count: operation.count)
            }
        }
        var rows: [Int: XMLElement] = [:]
        for row in elements(sheetData, "row") {
            if let value = row.attribute(forName: "r")?.stringValue, let number = Int(value) { rows[number - 1] = row }
        }
        for (address, rawText) in changes.sorted(by: { ($0.key.row, $0.key.column) < ($1.key.row, $1.key.column) }) {
            guard address.row >= 0, address.row < 1_048_576, address.column >= 0, address.column < 16_384 else {
                throw WorkspaceError(message: "粘贴内容超出了 Excel 支持的范围。")
            }
            let row: XMLElement
            if let existing = rows[address.row] { row = existing }
            else {
                row = node("row"); attribute(row, "r", String(address.row + 1))
                let next = elements(sheetData, "row").first { (Int($0.attribute(forName: "r")?.stringValue ?? "0") ?? 0) > address.row + 1 }
                sheetData.insertChild(row, at: next?.index ?? sheetData.childCount); rows[address.row] = row
            }
            let cell: XMLElement
            if let existing = elements(row, "c").first(where: { $0.attribute(forName: "r")?.stringValue == address.reference }) { cell = existing }
            else {
                cell = node("c"); attribute(cell, "r", address.reference)
                let next = elements(row, "c").first { (GridAddress($0.attribute(forName: "r")?.stringValue ?? "")?.column ?? -1) > address.column }
                row.insertChild(cell, at: next?.index ?? row.childCount)
            }
            for child in (cell.children ?? []).reversed() { child.detach() }
            let value = cleanText(rawText)
            let sourceAddress = addressBeforeOperations(address, operations: insertions)
            if (formulaAddresses.contains(address) || sourceAddress.flatMap({ snapshot.cells[$0]?.formula }) == true), let formula = formulaBody(value) {
                // XLSX stores formulas without the leading '='. Keep a string
                // result type when the original formula used one; otherwise
                // let Excel treat the recalculated result as numeric/general.
                if cell.attribute(forName: "t")?.stringValue == "str" {
                    attribute(cell, "t", "str")
                } else {
                    cell.removeAttribute(forName: "t")
                }
                let formulaNode = node("f")
                textNode(formulaNode, formula)
                let cachedValue = node("v")
                textNode(cachedValue, "")
                cell.addChild(formulaNode); cell.addChild(cachedValue)
            } else {
                // Preserve obvious numerical values as numbers. Leading-zero
                // IDs and text beginning with '=' stay literal strings unless
                // the edited cell was already a formula cell.
                let numeric = value.range(of: "^-?(?:0|[1-9][0-9]*)(?:\\.[0-9]+)?$", options: .regularExpression) != nil
                    && value.filter(\.isNumber).count <= 15
                if numeric {
                    cell.removeAttribute(forName: "t")
                    let v = node("v"); textNode(v, value); cell.addChild(v)
                } else {
                    attribute(cell, "t", "inlineStr")
                    let inline = node("is"), t = node("t")
                    attribute(t, "xml:space", "preserve"); textNode(t, value)
                    inline.addChild(t); cell.addChild(inline)
                }
            }
        }
        if let dimension = elements(xml.rootElement()!, "dimension").first {
            var dimensionRowCount = max(1, snapshot.rowCount)
            var dimensionColumnCount = max(1, snapshot.columnCount)
            for operation in insertions {
                switch (operation.kind, operation.axis) {
                case (.insert, .rows): dimensionRowCount += operation.count
                case (.insert, .columns): dimensionColumnCount += operation.count
                case (.delete, .rows) where operation.index < dimensionRowCount:
                    dimensionRowCount = max(1, dimensionRowCount - min(operation.count, dimensionRowCount - operation.index))
                case (.delete, .columns) where operation.index < dimensionColumnCount:
                    dimensionColumnCount = max(1, dimensionColumnCount - min(operation.count, dimensionColumnCount - operation.index))
                default: break
                }
            }
            let maxRow = max(dimensionRowCount - 1, changes.keys.map(\.row).max() ?? 0)
            let maxColumn = max(dimensionColumnCount - 1, changes.keys.map(\.column).max() ?? 0)
            attribute(dimension, "ref", "A1:\(GridAddress(row: maxRow, column: maxColumn).reference)")
        }
        let data = xml.xmlData(options: [.nodePreserveAll])
        let parser = XMLParser(data: data)
        guard parser.parse() else {
            throw WorkspaceError(message: "单元格校验失败：\(parser.parserError?.localizedDescription ?? "XML 格式无效")，原表未修改。")
        }
        try data.write(to: sheetURL, options: .atomic)
        _ = try capture("/usr/bin/zip", ["-q", "-r", replacement.path, "."], directory: unpacked)
        let validated = try read(replacement, sheetPath: snapshot.sheet.archivePath)
        for (address, text) in changes {
            let clean = cleanText(text)
            let sourceAddress = addressBeforeOperations(address, operations: insertions)
            if (formulaAddresses.contains(address) || sourceAddress.flatMap({ snapshot.cells[$0]?.formula }) == true), let expectedFormula = formulaBody(clean) {
                guard validated.cells[address]?.formula == true,
                      validated.cells[address]?.formulaText == expectedFormula else {
                    throw WorkspaceError(message: "\(address.reference) 公式写入核验失败，原表未修改。")
                }
            } else {
                guard (validated.cells[address]?.text ?? "") == clean,
                      validated.cells[address]?.formula != true else {
                    throw WorkspaceError(message: "\(address.reference) 写入核验失败，原表未修改。")
                }
            }
        }
        for (sourceAddress, cell) in snapshot.cells {
            guard let address = addressAfterOperations(sourceAddress, operations: insertions) else { continue }
            guard changes[address] == nil else { continue }
            guard validated.cells[address]?.text == cell.text, validated.cells[address]?.formula == cell.formula else {
                throw WorkspaceError(message: "相邻单元格核验失败，原表未修改。")
            }
        }
        return try ProjectWriteLock.withLock(for: snapshot.fileURL) {
            guard try fingerprint(snapshot.fileURL) == snapshot.fingerprint else {
                throw WorkspaceError(message: "保存期间原表发生变化，编辑已保留，请重新核对。")
            }
            _ = try manager.replaceItemAt(snapshot.fileURL, withItemAt: replacement)
            let updatedFingerprint = try fingerprint(snapshot.fileURL)
            return GridSnapshot(
                fileURL: snapshot.fileURL,
                fingerprint: updatedFingerprint,
                sheets: validated.sheets,
                sheet: validated.sheet,
                cells: validated.cells,
                rowCount: validated.rowCount,
                columnCount: validated.columnCount,
                estimatedCacheBytes: validated.estimatedCacheBytes
            )
        }
    }
    static func formulaBody(_ value: String) -> String? {
        let clean = cleanText(value)
        guard clean.first == "=" else { return nil }
        let body = String(clean.dropFirst())
        return body.isEmpty ? nil : body
    }
    static func cleanText(_ value: String) -> String {
        String(String.UnicodeScalarView(value.unicodeScalars.filter {
            [9, 10, 13].contains($0.value) || (0x20...0xD7FF).contains($0.value)
                || (0xE000...0xFFFD).contains($0.value) || (0x10000...0x10FFFF).contains($0.value)
        })).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }
}

/// Excel-compatible quoted TSV, including tabs/newlines inside a single cell.
enum GridClipboard {
    static func encode(_ rows: [[String]]) -> String {
        rows.map { $0.map { value in
            value.contains(where: { $0 == "\t" || $0 == "\n" || $0 == "\r" || $0 == "\"" })
                ? "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : value
        }.joined(separator: "\t") }.joined(separator: "\n")
    }
    static func decode(_ text: String) -> [[String]] {
        decode(text, separator: "\t")
    }

    static func decode(_ text: String, separator: Character) -> [[String]] {
        let characters = Array(text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n"))
        var rows: [[String]] = []
        var row: [String] = []
        var index = 0
        repeat {
            if index < characters.count, characters[index] == "\"",
               let (value, next) = quotedField(in: characters, startingAt: index, separator: separator) {
                row.append(value)
                index = next
            } else {
                let start = index
                while index < characters.count, characters[index] != separator, characters[index] != "\n" { index += 1 }
                row.append(String(characters[start..<index]))
            }
            if index == characters.count || characters[index] == "\n" {
                rows.append(row)
                row = []
            }
            if index == characters.count { break }
            let followsSeparator = characters[index] == separator
            index += 1
            if index == characters.count && !followsSeparator { break }
        } while true
        return rows
    }

    private static func quotedField(in characters: [Character], startingAt start: Int,
                                    separator: Character) -> (String, Int)? {
        var value = ""
        var index = start + 1
        while index < characters.count {
            let character = characters[index]
            index += 1
            if character == "\"" {
                if index == characters.count || characters[index] == separator || characters[index] == "\n" {
                    return (value, index)
                }
                guard characters[index] == "\"" else { return nil }
                index += 1
            }
            value.append(character)
        }
        return nil
    }
}

struct TableHealthIssue: Identifiable {
    let id: String
    let address: GridAddress
    let kind: String
    let detail: String
}

@MainActor
final class GridEditorModel: ObservableObject {
    struct SheetPendingDraft {
        let changes: [GridAddress: String]
        let formulaAddresses: Set<GridAddress>
        let insertions: [GridInsertOperation]
        let history: [EditorState]
        let redoHistory: [EditorState]
    }
    @Published var snapshot: GridSnapshot? { didSet { rowHeights.removeAll() } }
    @Published var changes: [GridAddress: String] = [:] { didSet { rowHeights.removeAll() } }
    @Published var insertions: [GridInsertOperation] = [] { didSet { rowHeights.removeAll() } }
    @Published private(set) var sheetDrafts: [String: SheetPendingDraft] = [:]
    @Published var anchor = GridAddress(row: 0, column: 0)
    @Published var extent = GridAddress(row: 0, column: 0)
    @Published var isBusy = false
    @Published var message: String?
    @Published var isError = false
    static let maxColumns = 2_048
    @Published var revision = 0
    @Published var selectionRevision = 0
    @Published var frozenRows = 0
    @Published var frozenColumns = 0
    @Published var showingFullContent = false
    @Published var showsReplaceBar = false
    @Published var replaceText = ""
    @Published var showsHealthCheck = false
    @Published private(set) var healthIssues: [TableHealthIssue] = []
    @Published var lastFill: GridFillRecord?
    @Published var zoom: CGFloat = 1
    @Published var searchText = ""
    @Published private(set) var searchMatches: [GridAddress] = []
    @Published private(set) var activeSearchIndex = -1
    @Published private(set) var isSearching = false
    var fillPreviewTarget: GridAddress?
    private var searchGeneration = 0
    private var searchDebounce: DispatchWorkItem?
    private(set) var searchMatchSet = Set<GridAddress>()
    private(set) var searchRequest = 0
    func setZoom(_ value: CGFloat) { zoom = min(2.5, max(0.5, value)); revision += 1 }
    var columnWidths: [Int: CGFloat] = [:] { didSet { rowHeights.removeAll() } }
    @Published var adaptiveRows = false { didSet { rowHeights.removeAll(); revision += 1 } }
    private var rowHeights: [Int: CGFloat] = [:]
    func displayRowHeight(_ row: Int) -> CGFloat {
        guard adaptiveRows, row < usedRowCount else { return 29 }
        if let cached = rowHeights[row] { return cached }
        var height: CGFloat = 29
        for column in 0..<usedColumnCount {
            let value = String(text(GridAddress(row: row, column: column)).prefix(1024))
            guard !value.isEmpty else { continue }
            let size = (value as NSString).boundingRect(
                with: NSSize(width: max(30, (columnWidths[column] ?? 140) - 8), height: 96),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: NSFont.systemFont(ofSize: 12)])
            height = min(96, max(height, ceil(size.height) + 8))
            if height == 96 { break }
        }
        rowHeights[row] = height
        return height
    }
    func fitColumns() {
        // Uniformly sample the sheet plus its headers; selection never triggers this scan.
        let count = usedRowCount
        let sample = Set(Array(0..<min(12, count)) + (0..<min(240, count)).map { $0 * max(1, count - 1) / max(1, min(240, count) - 1) }).sorted()
        var widths: [Int: CGFloat] = [:]
        for column in 0..<usedColumnCount {
            var measured: [CGFloat] = []
            for row in sample {
                let value = String(text(GridAddress(row: row, column: column)).prefix(256))
                guard !value.isEmpty else { continue }
                let width = value.components(separatedBy: .newlines).map {
                    ($0 as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width
                }.max() ?? 0
                measured.append(width + 16)
            }
            measured.sort()
            widths[column] = min(360, max(120, measured.isEmpty ? 160 : measured[min(measured.count - 1, Int(Double(measured.count - 1) * 0.92))]))
        }
        columnWidths = widths; revision += 1
    }
    func resetCellLayout() { columnWidths = [:]; adaptiveRows = false; revision += 1 }
    var onActivate: (() -> Void)?
    private var axisSelection: String?
    var hasCurrentSheetChanges: Bool { !changes.isEmpty || !insertions.isEmpty }
    var hasPendingChanges: Bool { hasCurrentSheetChanges || !sheetDrafts.isEmpty }
    var dirtySheetCount: Int { sheetDrafts.count + (hasCurrentSheetChanges ? 1 : 0) }
    func hasDraft(forSheet archivePath: String) -> Bool {
        if snapshot?.sheet.archivePath == archivePath { return hasCurrentSheetChanges }
        return sheetDrafts[archivePath] != nil
    }
    private func structuralRowCount() -> Int {
        var count = snapshot?.rowCount ?? 0
        for operation in insertions where operation.axis == .rows {
            switch operation.kind {
            case .insert: count += operation.count
            case .delete: count = max(1, count - min(operation.count, max(0, count - operation.index)))
            }
        }
        return max(1, count)
    }
    private func structuralColumnCount() -> Int {
        var count = snapshot?.columnCount ?? 0
        for operation in insertions where operation.axis == .columns {
            switch operation.kind {
            case .insert: count += operation.count
            case .delete: count = max(1, count - min(operation.count, max(0, count - operation.index)))
            }
        }
        return max(1, count)
    }
    var usedRowCount: Int {
        let sourceCount = structuralRowCount()
        let editedCount = (changes.keys.map(\.row).max() ?? -1) + 1
        return max(1, max(sourceCount, editedCount))
    }
    var usedColumnCount: Int {
        let sourceCount = structuralColumnCount()
        let editedCount = (changes.keys.map(\.column).max() ?? -1) + 1
        return min(Self.maxColumns, max(1, max(sourceCount, editedCount)))
    }
    private static func roundedUp(_ value: Int, toMultiple multiple: Int) -> Int {
        guard value > 0 else { return 0 }
        return ((value + multiple - 1) / multiple) * multiple
    }
    func selectRows(_ row: Int, extending: Bool) {
        let start = extending && axisSelection == "row" ? anchor.row : row
        anchor = GridAddress(row: start, column: 0)
        extent = GridAddress(row: row, column: usedColumnCount - 1)
        axisSelection = "row"; selectionRevision += 1
    }
    func selectColumns(_ column: Int, extending: Bool) {
        let start = extending && axisSelection == "column" ? anchor.column : column
        anchor = GridAddress(row: 0, column: start)
        extent = GridAddress(row: usedRowCount - 1, column: column)
        axisSelection = "column"; selectionRevision += 1
    }
    func selectRowsForContextMenu(_ row: Int) -> ClosedRange<Int> {
        if axisSelection != "row" || !rows.contains(row) { selectRows(row, extending: false) }
        return rows
    }
    func selectColumnsForContextMenu(_ column: Int) -> ClosedRange<Int> {
        if axisSelection != "column" || !columns.contains(column) { selectColumns(column, extending: false) }
        return columns
    }
    func configureFreeze() {
        let alert = NSAlert()
        alert.messageText = "冻结行与列"
        alert.informativeText = "填写固定在顶部的行数和左侧的列数。0 表示不冻结；只影响当前工具视图，不修改源文件。"
        let view = NSStackView(); view.orientation = .vertical; view.spacing = 10
        let rowField = NSTextField(string: String(frozenRows))
        let colField = NSTextField(string: String(frozenColumns))
        for (label, field) in [("前几行", rowField), ("前几列", colField)] {
            let line = NSStackView(views: [NSTextField(labelWithString: label), field])
            field.widthAnchor.constraint(equalToConstant: 120).isActive = true
            view.addArrangedSubview(line)
        }
        view.frame = NSRect(x: 0, y: 0, width: 220, height: 70); alert.accessoryView = view
        alert.addButton(withTitle: "应用"); alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let r = Int(rowField.stringValue), let c = Int(colField.stringValue),
              r >= 0, c >= 0, r < rowCount, c < columnCount else {
            message = "冻结数量须为非负整数，且至少保留一行和一列可滚动区域。"; isError = true; return
        }
        frozenRows = r; frozenColumns = c; revision += 1
    }
    func promptInsert(axis: GridInsertAxis, at index: Int, title: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = axis == .rows
            ? "请输入要插入的行数，默认 1 行。"
            : "请输入要插入的列数，默认 1 列。"
        let field = NSTextField(string: "1")
        field.alignment = .right
        field.widthAnchor.constraint(equalToConstant: 100).isActive = true
        alert.accessoryView = field
        alert.addButton(withTitle: "插入")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let count = Int(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)), count > 0 else {
            message = "插入数量必须是正整数。"; isError = true; return
        }
        insert(axis: axis, at: index, count: count)
    }
    func insert(axis: GridInsertAxis, at index: Int, count: Int) {
        guard !isBusy, snapshot != nil else { return }
        let limit = axis == .rows ? 1_048_576 : Self.maxColumns
        let currentLimit = axis == .rows ? rowCount : columnCount
        guard count > 0, index >= 0, index <= currentLimit, index + count <= limit else {
            message = axis == .rows
                ? "插入行超出了 Excel 支持的范围。"
                : "内置表格最多显示 \(Self.maxColumns) 列，请减少插入数量。"
            isError = true
            return
        }
        history.append(EditorState(changes: changes, formulaAddresses: formulaAddresses, insertions: insertions))
        if history.count > 50 { history.removeFirst() }
        redoHistory = []
        func shifted(_ address: GridAddress) -> GridAddress {
            switch axis {
            case .rows where address.row >= index:
                return GridAddress(row: address.row + count, column: address.column)
            case .columns where address.column >= index:
                return GridAddress(row: address.row, column: address.column + count)
            default:
                return address
            }
        }
        changes = Dictionary(uniqueKeysWithValues: changes.map { (shifted($0.key), $0.value) })
        formulaAddresses = Set(formulaAddresses.map(shifted))
        insertions.append(GridInsertOperation(axis: axis, index: index, count: count))
        lastFill = nil; fillPreviewTarget = nil
        switch axis {
        case .rows:
            anchor = GridAddress(row: index, column: 0)
            extent = GridAddress(row: index + count - 1, column: usedColumnCount - 1)
            axisSelection = "row"
        case .columns:
            anchor = GridAddress(row: 0, column: index)
            extent = GridAddress(row: usedRowCount - 1, column: index + count - 1)
            axisSelection = "column"
        }
        revision += 1; message = "已插入 \(count) \(axis == .rows ? "行" : "列")，可用 ⌘Z 撤销。"; isError = false
        refreshSearch()
    }
    func remove(axis: GridInsertAxis, at index: Int, count: Int) {
        guard !isBusy, snapshot != nil else { return }
        let currentLimit = axis == .rows ? usedRowCount : usedColumnCount
        let excelLimit = axis == .rows ? 1_048_576 : 16_384
        guard count > 0, index >= 0, index + count <= currentLimit, index + count <= excelLimit else {
            message = axis == .rows
                ? "删除行超出了当前表格范围。"
                : "删除列超出了当前表格范围。"
            isError = true
            return
        }
        history.append(EditorState(changes: changes, formulaAddresses: formulaAddresses, insertions: insertions))
        if history.count > 50 { history.removeFirst() }
        redoHistory = []

        func remainingAddress(_ address: GridAddress) -> GridAddress? {
            switch axis {
            case .rows:
                if address.row >= index && address.row < index + count { return nil }
                if address.row >= index + count {
                    return GridAddress(row: address.row - count, column: address.column)
                }
            case .columns:
                if address.column >= index && address.column < index + count { return nil }
                if address.column >= index + count {
                    return GridAddress(row: address.row, column: address.column - count)
                }
            }
            return address
        }
        changes = changes.reduce(into: [:]) { result, entry in
            if let address = remainingAddress(entry.key) { result[address] = entry.value }
        }
        formulaAddresses = Set(formulaAddresses.compactMap(remainingAddress))
        insertions.append(GridInsertOperation(axis: axis, index: index, count: count, kind: .delete))
        lastFill = nil; fillPreviewTarget = nil
        switch axis {
        case .rows:
            let lastVisibleRow = max(0, usedRowCount - 1)
            anchor = GridAddress(row: min(index, lastVisibleRow), column: 0)
            extent = GridAddress(row: min(index, lastVisibleRow), column: usedColumnCount - 1)
            axisSelection = "row"
        case .columns:
            let lastVisibleColumn = max(0, usedColumnCount - 1)
            anchor = GridAddress(row: 0, column: min(index, lastVisibleColumn))
            extent = GridAddress(row: usedRowCount - 1, column: min(index, lastVisibleColumn))
            axisSelection = "column"
        }
        revision += 1; message = "已删除 \(count) \(axis == .rows ? "行" : "列")，可用 ⌘Z 撤销。"; isError = false
        refreshSearch()
    }
    struct EditorState {
        let changes: [GridAddress: String]
        let formulaAddresses: Set<GridAddress>
        let insertions: [GridInsertOperation]
    }
    private var history: [EditorState] = []
    private var redoHistory: [EditorState] = []
    private(set) var formulaAddresses: Set<GridAddress> = []
    private var observedStamp: String?
    private var checkingExternal = false
    private static func stamp(_ url: URL) -> String {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return "missing" }
        return "\(a[.modificationDate] ?? "")/\(a[.size] ?? "")/\(a[.systemFileNumber] ?? "")"
    }
    func refreshIfChanged() {
        guard !isBusy, !checkingExternal, let snapshot else { return }
        let stamp = Self.stamp(snapshot.fileURL)
        guard let previous = observedStamp else { observedStamp = stamp; return }
        guard stamp != previous else { return }
        guard !hasPendingChanges else {
            message = "原文件已变化；当前编辑仍保留，自动刷新已暂停。请先复制需要的内容，再重新读取。"; isError = true; return
        }
        // Do not reload underneath an active in-cell or formula-bar editor.
        if NSApp.keyWindow?.firstResponder is NSTextView { return }
        checkingExternal = true
        DispatchQueue.global(qos: .utility).async {
            let result = Result { try GridWorkbookIO.read(snapshot.fileURL, sheetPath: snapshot.sheet.archivePath) }
            DispatchQueue.main.async {
                self.checkingExternal = false
                guard !self.hasPendingChanges, self.snapshot?.fingerprint == snapshot.fingerprint,
                      self.snapshot?.sheet == snapshot.sheet, !self.isBusy else { return }
                switch result {
                case .success(let updated):
                    self.snapshot = updated; self.insertions = []; self.observedStamp = Self.stamp(updated.fileURL)
                    self.history = []; self.redoHistory = []; self.formulaAddresses = []; self.revision += 1
                    self.refreshSearch()
                    self.message = "已自动刷新外部修改"; self.isError = false
                case .failure(let error): self.message = error.localizedDescription; self.isError = true
                }
            }
        }
    }
    var rows: ClosedRange<Int> { min(anchor.row, extent.row)...max(anchor.row, extent.row) }
    var columns: ClosedRange<Int> { min(anchor.column, extent.column)...max(anchor.column, extent.column) }
    var selectionLabel: String { "\(GridAddress(row: rows.lowerBound, column: columns.lowerBound).reference):\(GridAddress(row: rows.upperBound, column: columns.upperBound).reference)" }
    var activeSearchAddress: GridAddress? {
        guard searchMatches.indices.contains(activeSearchIndex) else { return nil }
        return searchMatches[activeSearchIndex]
    }
    var searchSummary: String {
        guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        if isSearching { return "搜索中…" }
        guard !searchMatches.isEmpty else { return "无匹配" }
        return "\(activeSearchIndex + 1)/\(searchMatches.count)"
    }

    private func searchEntries() -> [GridSearchEntry] {
        guard let snapshot else { return [] }
        let sourceAddresses = snapshot.cells.keys.compactMap(displayAddress)
        let addresses = Set(sourceAddresses).union(changes.keys).sorted {
            ($0.row, $0.column) < ($1.row, $1.column)
        }
        return addresses.compactMap { address in
            let visible = text(address)
            let input = inputText(address)
            let searchable = Array(Set([visible, input].filter { !$0.isEmpty })).joined(separator: "\n")
            return searchable.isEmpty ? nil : GridSearchEntry(address: address, searchableText: searchable)
        }
    }

    nonisolated static func matchingSearchAddresses(query: String, in entries: [GridSearchEntry]) -> [GridAddress] {
        let normalized = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return [] }
        return entries.filter { $0.searchableText.localizedCaseInsensitiveContains(normalized) }
            .map { $0.address }
            .sorted { ($0.row, $0.column) < ($1.row, $1.column) }
    }

    func refreshSearch() {
        searchGeneration += 1
        let generation = searchGeneration
        searchDebounce?.cancel()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, snapshot != nil else {
            searchMatches = []
            searchMatchSet = []
            activeSearchIndex = -1
            isSearching = false
            searchRequest += 1
            revision += 1
            return
        }

        searchMatches = []
        searchMatchSet = []
        activeSearchIndex = -1
        isSearching = true
        revision += 1
        // Debounce fast typing BEFORE building search entries so typing in a
        // large workbook never stalls the main thread on every keystroke.
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.searchGeneration == generation, let snapshot = self.snapshot else { return }
            let snapshotCells = snapshot.cells
            let currentChanges = self.changes
            let currentInsertions = self.insertions
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let entries = Self.buildSearchEntries(cells: snapshotCells, changes: currentChanges, insertions: currentInsertions)
                let matches = Self.matchingSearchAddresses(query: query, in: entries)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.searchGeneration == generation else { return }
                    self.searchMatches = matches
                    self.searchMatchSet = Set(matches)
                    self.activeSearchIndex = matches.isEmpty ? -1 : 0
                    self.isSearching = false
                    self.searchRequest += 1
                    if let first = matches.first {
                        self.anchor = first; self.extent = first; self.axisSelection = nil
                    }
                    self.revision += 1
                }
            }
        }
        searchDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    nonisolated private static func buildSearchEntries(
        cells: [GridAddress: GridCell],
        changes: [GridAddress: String],
        insertions: [GridInsertOperation]
    ) -> [GridSearchEntry] {
        var displayCells: [GridAddress: (visible: String, input: String)] = [:]
        displayCells.reserveCapacity(cells.count + changes.count)
        for (sourceAddr, cell) in cells {
            guard let displayAddr = insertions.isEmpty
                ? sourceAddr
                : GridWorkbookIO.addressAfterOperations(sourceAddr, operations: insertions) else { continue }
            let input = cell.formula ? "=\(cell.formulaText ?? "")" : cell.text
            displayCells[displayAddr] = (cell.text, input)
        }
        for (addr, value) in changes {
            displayCells[addr] = (value, value)
        }
        var entries: [GridSearchEntry] = []
        entries.reserveCapacity(displayCells.count)
        for (addr, pair) in displayCells {
            if pair.visible.isEmpty && pair.input.isEmpty { continue }
            let searchable = pair.visible == pair.input ? pair.visible : "\(pair.visible)\n\(pair.input)"
            entries.append(GridSearchEntry(address: addr, searchableText: searchable))
        }
        return entries
    }

    func nextSearchMatch() { moveSearchMatch(by: 1) }
    func previousSearchMatch() { moveSearchMatch(by: -1) }

    func jumpTo(_ address: GridAddress) {
        let clamped = GridAddress(
            row: max(0, min(rowCount - 1, address.row)),
            column: max(0, min(columnCount - 1, address.column))
        )
        anchor = clamped
        extent = clamped
        axisSelection = nil
        pendingRevealAddress = clamped
        searchRequest += 1
        selectionRevision += 1
    }

    private(set) var pendingRevealAddress: GridAddress?
    func consumePendingRevealAddress() -> GridAddress? {
        let addr = pendingRevealAddress ?? activeSearchAddress
        pendingRevealAddress = nil
        return addr
    }

    func replaceCurrentMatch() {
        guard !isBusy, snapshot != nil else { return }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        let target = activeSearchAddress ?? searchMatches.first
        guard let target else { message = "没有可替换的匹配单元格。"; isError = false; return }
        let current = inputText(target)
        let updated = current.replacingOccurrences(of: query, with: replaceText, options: [.caseInsensitive])
        if updated != current {
            edit([target: updated])
            message = "已替换 \(target.reference)，可用 ⌘Z 撤销。"; isError = false
        }
        nextSearchMatch()
    }

    func replaceAllMatches() {
        guard !isBusy, snapshot != nil else { return }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        guard !searchMatches.isEmpty else { message = "当前没有可替换的匹配项。"; isError = false; return }
        var updates: [GridAddress: String] = [:]
        for address in searchMatches {
            let current = inputText(address)
            let updated = current.replacingOccurrences(of: query, with: replaceText, options: [.caseInsensitive])
            if updated != current { updates[address] = updated }
        }
        guard !updates.isEmpty else { message = "没有需要变更的内容。"; isError = false; return }
        edit(updates)
        message = "已批量替换 \(updates.count) 个单元格，可用 ⌘Z 撤销。"; isError = false
    }

    func lubanHeaderRowCount() -> Int {
        guard snapshot != nil else { return 0 }
        let limit = min(10, usedRowCount)
        var lastHeaderRow = -1
        for row in 0..<limit {
            let firstCell = text(GridAddress(row: row, column: 0)).trimmingCharacters(in: .whitespacesAndNewlines)
            if firstCell.hasPrefix("##") {
                lastHeaderRow = row
            } else if lastHeaderRow >= 0 {
                break
            }
        }
        return lastHeaderRow + 1
    }

    func freezeLubanHeaders() {
        let headers = lubanHeaderRowCount()
        let rowsToFreeze = headers > 0 ? headers : min(1, max(0, rowCount - 1))
        let colsToFreeze = min(headers > 0 ? 2 : 1, max(0, columnCount - 1))
        frozenRows = min(rowsToFreeze, max(0, rowCount - 1))
        frozenColumns = colsToFreeze
        revision += 1
        message = headers > 0
            ? "已按 Luban 表头冻结前 \(frozenRows) 行、前 \(frozenColumns) 列。"
            : "未检测到 ## 表头行，已默认冻结首行首列。"
        isError = false
    }

    func runHealthCheck() {
        guard snapshot != nil else { healthIssues = []; return }
        var issues: [TableHealthIssue] = []
        let maxIssues = 200
        let headerCount = lubanHeaderRowCount()
        var typeByColumn: [Int: String] = [:]
        var varByColumn: [Int: String] = [:]
        for row in 0..<headerCount {
            let tag = text(GridAddress(row: row, column: 0)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if tag == "##var" || tag == "##" {
                for col in 0..<usedColumnCount {
                    let name = text(GridAddress(row: row, column: col)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !name.isEmpty { varByColumn[col] = name }
                }
            } else if tag == "##type" {
                for col in 0..<usedColumnCount {
                    let raw = text(GridAddress(row: row, column: col)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !raw.isEmpty { typeByColumn[col] = raw }
                }
            }
        }
        let keyColumn: Int = {
            if let explicit = varByColumn.first(where: { $0.value.lowercased() == "id" || $0.value.lowercased() == "key" })?.key {
                return explicit
            }
            return headerCount > 0 ? min(1, usedColumnCount - 1) : 0
        }()
        let formulaErrorTokens: Set<String> = ["#REF!", "#NAME?", "#VALUE!", "#DIV/0!", "#N/A", "#NUM!", "#NULL!"]
        var seenKeys: [String: Int] = [:]
        let dataStart = max(headerCount, headerCount == 0 && usedRowCount > 1 ? 1 : 0)

        for row in dataStart..<usedRowCount {
            if issues.count >= maxIssues { break }
            let col0 = text(GridAddress(row: row, column: 0)).trimmingCharacters(in: .whitespacesAndNewlines)
            if col0.hasPrefix("#") { continue }
            var rowHasContent = false
            for col in 0..<usedColumnCount {
                let addr = GridAddress(row: row, column: col)
                let val = text(addr).trimmingCharacters(in: .whitespacesAndNewlines)
                if val.isEmpty { continue }
                rowHasContent = true
                if formulaErrorTokens.contains(val.uppercased()) {
                    issues.append(TableHealthIssue(id: "err-\(addr.reference)", address: addr, kind: "公式错误", detail: "\(addr.reference) 计算结果为 \(val)"))
                    if issues.count >= maxIssues { break }
                }
                if let expectedType = typeByColumn[col], !isFormula(addr) {
                    let baseType = expectedType.split(separator: "#").first.map(String.init) ?? expectedType
                    let invalid: Bool
                    switch baseType {
                    case "int", "long", "short", "byte": invalid = Int64(val) == nil
                    case "float", "double": invalid = Double(val) == nil
                    case "bool": invalid = !["true", "false", "0", "1"].contains(val.lowercased())
                    default: invalid = false
                    }
                    if invalid {
                        let colName = varByColumn[col] ?? GridAddress.columnName(col)
                        issues.append(TableHealthIssue(id: "type-\(addr.reference)", address: addr, kind: "类型不匹配", detail: "\(addr.reference)（\(colName): \(baseType)）填入了「\(val)」"))
                        if issues.count >= maxIssues { break }
                    }
                }
            }
            if rowHasContent, keyColumn < usedColumnCount {
                let keyAddr = GridAddress(row: row, column: keyColumn)
                let keyVal = text(keyAddr).trimmingCharacters(in: .whitespacesAndNewlines)
                if !keyVal.isEmpty {
                    if let firstRow = seenKeys[keyVal] {
                        issues.append(TableHealthIssue(id: "dup-\(keyAddr.reference)", address: keyAddr, kind: "重复主键", detail: "\(keyAddr.reference) 主键「\(keyVal)」与第 \(firstRow + 1) 行重复"))
                    } else {
                        seenKeys[keyVal] = row
                    }
                }
            }
        }
        healthIssues = issues
        showsHealthCheck = true
        message = issues.isEmpty ? "表格体检通过：未发现重复主键、类型不匹配或公式错误。" : "表格体检发现 \(issues.count) 处待核查项。"
        isError = false
    }

    func sortColumn(_ column: Int, ascending: Bool) {
        guard !isBusy, snapshot != nil, column >= 0, column < usedColumnCount else { return }
        let headerCount = lubanHeaderRowCount()
        let startRow = headerCount > 0 ? headerCount : (usedRowCount > 1 ? 1 : 0)
        guard startRow < usedRowCount else { return }
        let colCount = usedColumnCount
        var dataRows: [(originalRow: Int, key: String, values: [String])] = []
        for row in startRow..<usedRowCount {
            var values: [String] = []
            values.reserveCapacity(colCount)
            var nonEmpty = false
            for c in 0..<colCount {
                let val = inputText(GridAddress(row: row, column: c))
                if !val.isEmpty { nonEmpty = true }
                values.append(val)
            }
            if nonEmpty {
                dataRows.append((row, values[column], values))
            }
        }
        guard dataRows.count > 1 else { message = "可排序数据行不足。"; isError = false; return }
        let sorted = dataRows.sorted { lhs, rhs in
            if lhs.key.isEmpty != rhs.key.isEmpty { return !lhs.key.isEmpty }
            if let a = Double(lhs.key), let b = Double(rhs.key), a != b {
                return ascending ? a < b : a > b
            }
            let cmp = lhs.key.localizedStandardCompare(rhs.key)
            if cmp == .orderedSame { return lhs.originalRow < rhs.originalRow }
            return ascending ? cmp == .orderedAscending : cmp == .orderedDescending
        }
        var updates: [GridAddress: String] = [:]
        var formulas: Set<GridAddress> = []
        for (offset, item) in sorted.enumerated() {
            let destRow = startRow + offset
            for c in 0..<colCount {
                let addr = GridAddress(row: destRow, column: c)
                let newVal = item.values[c]
                if inputText(addr) != newVal {
                    updates[addr] = newVal
                    if newVal.hasPrefix("=") { formulas.insert(addr) }
                }
            }
        }
        guard !updates.isEmpty else { message = "当前列已按\(ascending ? "升序" : "降序")排列。"; isError = false; return }
        edit(updates, formulaAddresses: formulas)
        message = "已按 \(GridAddress.columnName(column)) 列\(ascending ? "升序" : "降序")排序（跳过前 \(startRow) 行表头），可用 ⌘Z 撤销。"; isError = false
    }

    func columnQuickValues(for column: Int, limit: Int = 60) -> [(value: String, count: Int)] {
        guard snapshot != nil, column >= 0, column < usedColumnCount else { return [] }
        let startRow = max(lubanHeaderRowCount(), lubanHeaderRowCount() == 0 && usedRowCount > 1 ? 1 : 0)
        var counts: [String: Int] = [:]
        for row in startRow..<usedRowCount {
            let value = text(GridAddress(row: row, column: column)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { counts[value, default: 0] += 1 }
        }
        return counts
            .sorted { $0.value == $1.value ? $0.key.localizedStandardCompare($1.key) == .orderedAscending : $0.value > $1.value }
            .prefix(limit)
            .map { ($0.key, $0.value) }
    }

    private func moveSearchMatch(by offset: Int) {
        guard !searchMatches.isEmpty else { return }
        let current = searchMatches.indices.contains(activeSearchIndex) ? activeSearchIndex : (offset > 0 ? -1 : 0)
        let next = (current + offset + searchMatches.count) % searchMatches.count
        activeSearchIndex = next
        let address = searchMatches[next]
        anchor = address; extent = address; axisSelection = nil
        searchRequest += 1
        revision += 1
    }

    var canUndo: Bool { !history.isEmpty }
    var canRedo: Bool { !redoHistory.isEmpty }
    // Keep a stable virtual editing buffer around the source sheet. Growing
    // this count for every first edit in the buffer rebuilds the AppKit table
    // and loses the direct-typing session between two keystrokes (notably
    // when entering B201 in a sheet whose source ends at row 200). Expand in
    // fixed blocks only after the user reaches the current buffer boundary.
    var rowCount: Int {
        let sourceCount = usedRowCount
        let baseline = max(40, Self.roundedUp(sourceCount + 20, toMultiple: 20))
        let required = Self.roundedUp(sourceCount, toMultiple: 20)
        return max(baseline, required)
    }
    var columnCount: Int {
        let sourceCount = usedColumnCount
        let baseline = max(12, Self.roundedUp(sourceCount + 2, toMultiple: 8))
        let required = Self.roundedUp(sourceCount, toMultiple: 8)
        return min(Self.maxColumns, max(baseline, required))
    }
    private func sourceAddress(_ address: GridAddress) -> GridAddress? {
        GridWorkbookIO.addressBeforeOperations(address, operations: insertions)
    }
    private func displayAddress(_ address: GridAddress) -> GridAddress? {
        GridWorkbookIO.addressAfterOperations(address, operations: insertions)
    }
    func sourceText(_ address: GridAddress) -> String {
        guard let source = sourceAddress(address), let cell = snapshot?.cells[source] else { return "" }
        return cell.formula ? "=\(cell.formulaText ?? "")" : cell.text
    }
    func inputText(_ address: GridAddress) -> String { changes[address] ?? sourceText(address) }
    func text(_ address: GridAddress) -> String {
        changes[address] ?? sourceAddress(address).flatMap { snapshot?.cells[$0]?.text } ?? ""
    }
    func load(_ file: URL, sheetPath: String? = nil) {
        guard !isBusy else { return }
        let isSameWorkbookSwitch: Bool = {
            guard let current = snapshot,
                  current.fileURL.standardizedFileURL == file.standardizedFileURL,
                  let target = sheetPath, target != current.sheet.archivePath else { return false }
            return true
        }()
        if isSameWorkbookSwitch, let current = snapshot {
            if hasCurrentSheetChanges {
                sheetDrafts[current.sheet.archivePath] = SheetPendingDraft(
                    changes: changes,
                    formulaAddresses: formulaAddresses,
                    insertions: insertions,
                    history: history,
                    redoHistory: redoHistory
                )
            } else {
                sheetDrafts.removeValue(forKey: current.sheet.archivePath)
            }
        } else {
            guard !hasPendingChanges else { message = "当前表有未保存修改，请先保存或撤销后切换。"; isError = true; return }
        }
        isBusy = true; message = nil; isError = false
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try GridWorkbookIO.read(file, sheetPath: sheetPath) }
            DispatchQueue.main.async {
                self.isBusy = false
                switch result {
                case .success(let value):
                    self.snapshot = value
                    if isSameWorkbookSwitch, let restored = self.sheetDrafts.removeValue(forKey: value.sheet.archivePath) {
                        self.changes = restored.changes
                        self.formulaAddresses = restored.formulaAddresses
                        self.insertions = restored.insertions
                        self.history = restored.history
                        self.redoHistory = restored.redoHistory
                    } else {
                        self.changes = [:]
                        self.insertions = []
                        self.history = []
                        self.redoHistory = []
                        self.formulaAddresses = []
                        if !isSameWorkbookSwitch { self.sheetDrafts = [:] }
                    }
                    self.lastFill = nil; self.fillPreviewTarget = nil
                    self.observedStamp = Self.stamp(value.fileURL)
                    self.anchor = GridAddress(row: 0, column: 0); self.extent = self.anchor; self.revision += 1
                    self.refreshSearch()
                case .failure(let error): self.message = error.localizedDescription; self.isError = true
                }
            }
        }
    }
    func select(row: Int, column: Int, extending: Bool) {
        axisSelection = nil
        lastFill = nil; fillPreviewTarget = nil
        let address = GridAddress(row: max(0, min(rowCount - 1, row)), column: max(0, min(columnCount - 1, column)))
        if !extending { anchor = address }; extent = address; selectionRevision += 1
    }
    func edit(_ updates: [GridAddress: String], formulaAddresses newFormulaAddresses: Set<GridAddress> = []) {
        guard !isBusy, snapshot != nil else { return }
        let hasChange = updates.contains { address, value in
            let clean = GridWorkbookIO.cleanText(value)
            return inputText(address) != clean ||
                (newFormulaAddresses.contains(address) && !formulaAddresses.contains(address) && !isFormula(address))
        }
        guard hasChange else { return }
        lastFill = nil; fillPreviewTarget = nil
        history.append(EditorState(changes: changes, formulaAddresses: formulaAddresses, insertions: insertions))
        if history.count > 50 { history.removeFirst() }
        redoHistory = []
        for (address, value) in updates {
            let clean = GridWorkbookIO.cleanText(value)
            if clean == sourceText(address) {
                changes.removeValue(forKey: address); formulaAddresses.remove(address)
            } else {
                changes[address] = clean
                if newFormulaAddresses.contains(address) ||
                    (formulaAddresses.contains(address) && GridWorkbookIO.formulaBody(clean) != nil) {
                    formulaAddresses.insert(address)
                } else if !isFormula(address) {
                    formulaAddresses.remove(address)
                }
            }
        }
        revision += 1; message = nil; isError = false
        refreshSearch()
    }
    private func isFormula(_ address: GridAddress) -> Bool {
        formulaAddresses.contains(address) || sourceAddress(address).flatMap { snapshot?.cells[$0]?.formula } == true
    }
    private static func numberValue(_ value: String) -> Double? {
        guard value.range(of: "^-?(?:0|[1-9][0-9]*)(?:\\.[0-9]+)?$", options: .regularExpression) != nil,
              !(value.hasPrefix("-") && value.dropFirst().hasPrefix("0") && value.count > 2 && !value.hasPrefix("-0.")),
              !(!value.hasPrefix("-") && value.hasPrefix("0") && value.count > 1 && !value.hasPrefix("0.")) else { return nil }
        return Double(value)
    }
    private static func numberString(_ value: Double) -> String {
        if value.rounded() == value { return String(format: "%.0f", locale: Locale(identifier: "en_US_POSIX"), value) }
        return String(format: "%.15g", locale: Locale(identifier: "en_US_POSIX"), value)
    }
    private static let fillDateFormats = ["yyyy-MM-dd", "yyyy/MM/dd", "MM/dd/yyyy", "dd/MM/yyyy"]
    private static let fillDateFormatters: [String: DateFormatter] = {
        var map: [String: DateFormatter] = [:]
        for format in fillDateFormats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            formatter.isLenient = false
            map[format] = formatter
        }
        return map
    }()
    private static let formulaCellRefRegex = try! NSRegularExpression(
        pattern: "(?<![A-Za-z0-9_])(\\$?)([A-Za-z]{1,3})(\\$?)([0-9]+)"
    )
    private static let textSequenceRegex = try! NSRegularExpression(pattern: "(?<![0-9])-?[0-9]+")

    private static func dateValue(_ value: String) -> (date: Date, format: String)? {
        for format in fillDateFormats {
            if let date = fillDateFormatters[format]?.date(from: value) { return (date, format) }
        }
        return nil
    }
    private static func dateString(_ date: Date, format: String) -> String {
        if let cached = fillDateFormatters[format] { return cached.string(from: date) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        return formatter.string(from: date)
    }
    private static func shiftedFormula(_ value: String, rowDelta: Int, columnDelta: Int) -> String {
        let regex = formulaCellRefRegex
        let nsValue = value as NSString
        let fullRange = NSRange(location: 0, length: nsValue.length)
        var result = value
        for match in regex.matches(in: value, range: fullRange).reversed() {
            let prefix = nsValue.substring(with: NSRange(location: 0, length: match.range.location))
            // Do not rewrite cell-looking text inside a quoted Excel string.
            if prefix.filter({ $0 == "\"" }).count % 2 == 1 { continue }
            let columnAbsolute = nsValue.substring(with: match.range(at: 1)) == "$"
            let letters = nsValue.substring(with: match.range(at: 2)).uppercased()
            let rowAbsolute = nsValue.substring(with: match.range(at: 3)) == "$"
            guard let row = Int(nsValue.substring(with: match.range(at: 4))) else { continue }
            let column = letters.unicodeScalars.reduce(0) { $0 * 26 + Int($1.value) - 64 } - 1
            let shiftedRow = rowAbsolute ? row : row + rowDelta
            let shiftedColumn = columnAbsolute ? column : column + columnDelta
            let replacement: String
            if shiftedRow < 1 || shiftedColumn < 0 || shiftedColumn >= 16_384 {
                replacement = "#REF!"
            } else {
                replacement = "\(columnAbsolute ? "$" : "")\(GridAddress.columnName(shiftedColumn))\(rowAbsolute ? "$" : "")\(shiftedRow)"
            }
            let stringRange = Range(match.range, in: result)!
            result.replaceSubrange(stringRange, with: replacement)
        }
        return result
    }
    private struct TextSequencePart {
        let prefix: String
        let number: Int
        let suffix: String
        let width: Int
    }

    private static func textSequenceParts(_ value: String) -> [TextSequencePart] {
        guard !value.hasPrefix("=") else { return [] }
        let regex = textSequenceRegex
        let nsValue = value as NSString
        let fullRange = NSRange(location: 0, length: nsValue.length)
        return regex.matches(in: value, range: fullRange).compactMap { match in
            let token = nsValue.substring(with: match.range)
            guard let number = Int(token) else { return nil }
            let prefix = nsValue.substring(with: NSRange(location: 0, length: match.range.location))
            let suffixStart = match.range.location + match.range.length
            let suffix = nsValue.substring(with: NSRange(location: suffixStart, length: nsValue.length - suffixStart))
            let digits = token.hasPrefix("-") ? String(token.dropFirst()) : token
            let width = digits.count > 1 && digits.first == "0" ? digits.count : 0
            // A plain number is already handled by numberValue; requiring
            // surrounding text keeps leading-zero numeric cells unchanged.
            guard !prefix.isEmpty || !suffix.isEmpty else { return nil }
            return TextSequencePart(prefix: prefix, number: number, suffix: suffix, width: width)
        }
    }

    static func textSequenceValue(_ value: String, previous: String?, offset: Int) -> String? {
        let lastParts = textSequenceParts(value)
        guard !lastParts.isEmpty else { return nil }
        let selectedIndex: Int
        var step = 1
        if let previous {
            let firstParts = textSequenceParts(previous)
            guard firstParts.count == lastParts.count else { return nil }
            let matching = lastParts.indices.filter {
                lastParts[$0].prefix == firstParts[$0].prefix &&
                lastParts[$0].suffix == firstParts[$0].suffix
            }
            guard !matching.isEmpty else { return nil }
            selectedIndex = matching.first(where: { lastParts[$0].number != firstParts[$0].number }) ?? matching.last!
            let difference = lastParts[selectedIndex].number.subtractingReportingOverflow(firstParts[selectedIndex].number)
            guard !difference.overflow else { return nil }
            step = difference.partialValue
        } else {
            // With one starting value, the rightmost number is the least
            // surprising choice for values such as v1.2 or reward-1-level.
            selectedIndex = lastParts.count - 1
        }
        let delta = step.multipliedReportingOverflow(by: offset)
        let result = lastParts[selectedIndex].number.addingReportingOverflow(delta.partialValue)
        guard !delta.overflow, !result.overflow else { return nil }
        let part = lastParts[selectedIndex]
        let digits = String(result.partialValue.magnitude)
        let replacement = (result.partialValue < 0 ? "-" : "") +
            String(repeating: "0", count: max(0, part.width - digits.count)) + digits
        return part.prefix + replacement + part.suffix
    }

    private func scalarSequenceValue(last: String, previous: String?, offset: Int) -> String? {
        if let number = Self.numberValue(last) {
            if let previous, let first = Self.numberValue(previous) {
                return Self.numberString(number + (number - first) * Double(offset))
            }
            if previous == nil { return Self.numberString(number + Double(offset)) }
            return nil
        }
        if let date = Self.dateValue(last) {
            if let previous, let first = Self.dateValue(previous), date.format == first.format {
                var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
                let step = calendar.dateComponents([.day], from: first.date, to: date.date).day ?? 0
                let shifted = calendar.date(byAdding: .day, value: step * offset, to: date.date) ?? date.date
                return Self.dateString(shifted, format: date.format)
            }
            if previous == nil {
                var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
                let shifted = calendar.date(byAdding: .day, value: offset, to: date.date) ?? date.date
                return Self.dateString(shifted, format: date.format)
            }
            return nil
        }
        return Self.textSequenceValue(last, previous: previous, offset: offset)
    }

    private func sequenceValue(at target: GridAddress, rows sourceRows: ClosedRange<Int>, columns sourceColumns: ClosedRange<Int>) -> String? {
        guard !sourceRows.isEmpty, !sourceColumns.isEmpty else { return nil }
        // A downward fill is evaluated independently for every source column.
        // This is what makes a rectangular selection such as A1:B2 continue
        // A's series and B's series separately.
        if target.row > sourceRows.upperBound {
            let sourceColumn = sourceColumns.contains(target.column)
                ? target.column
                : sourceColumns.lowerBound + (target.column - sourceColumns.lowerBound) % sourceColumns.count
            let last = GridAddress(row: sourceRows.upperBound, column: sourceColumn)
            let previous = sourceRows.count >= 2
                ? GridAddress(row: sourceRows.upperBound - 1, column: sourceColumn) : nil
            let offset = target.row - sourceRows.upperBound
            return scalarSequenceValue(last: inputText(last), previous: previous.map(inputText), offset: offset)
        }
        // A rightward fill is evaluated independently for every source row.
        if target.column > sourceColumns.upperBound {
            let sourceRow = sourceRows.contains(target.row)
                ? target.row
                : sourceRows.lowerBound + (target.row - sourceRows.lowerBound) % sourceRows.count
            let last = GridAddress(row: sourceRow, column: sourceColumns.upperBound)
            let previous = sourceColumns.count >= 2
                ? GridAddress(row: sourceRow, column: sourceColumns.upperBound - 1) : nil
            let offset = target.column - sourceColumns.upperBound
            return scalarSequenceValue(last: inputText(last), previous: previous.map(inputText), offset: offset)
        }
        return nil
    }
    private func automaticFillMode(rows sourceRows: ClosedRange<Int>, columns sourceColumns: ClosedRange<Int>) -> GridFillMode {
        if sourceRows.contains(where: { row in sourceColumns.contains(where: { isFormula(GridAddress(row: row, column: $0)) }) }) {
            return .sequence
        }
        for column in sourceColumns {
            let probe = GridAddress(row: sourceRows.upperBound + 1, column: column)
            if sequenceValue(at: probe, rows: sourceRows, columns: sourceColumns) != nil { return .sequence }
        }
        for row in sourceRows {
            let probe = GridAddress(row: row, column: sourceColumns.upperBound + 1)
            if sequenceValue(at: probe, rows: sourceRows, columns: sourceColumns) != nil { return .sequence }
        }
        return .copy
    }
    @discardableResult
    func fillFromHandle(to targetRow: Int, targetColumn: Int) -> Bool {
        let sourceRows = rows, sourceColumns = columns
        let mode = automaticFillMode(rows: sourceRows, columns: sourceColumns)
        let didFill = fillSelection(to: targetRow, targetColumn: targetColumn, mode: mode)
        if didFill {
            lastFill = GridFillRecord(sourceRows: sourceRows, sourceColumns: sourceColumns,
                                      row: targetRow, column: targetColumn, mode: mode)
        }
        return didFill
    }
    @discardableResult
    func autoFillDownFromHandle() -> Bool {
        guard !isBusy, snapshot != nil else { return false }
        let sourceRows = rows, sourceColumns = columns
        let firstTargetRow = sourceRows.upperBound + 1
        guard firstTargetRow < usedRowCount else { return false }

        let adjacentColumns = [sourceColumns.lowerBound - 1, sourceColumns.upperBound + 1]
            .filter { $0 >= 0 && $0 < usedColumnCount }
        var targetRow = sourceRows.upperBound
        for column in adjacentColumns {
            var row = firstTargetRow
            while row < usedRowCount,
                  !inputText(GridAddress(row: row, column: column)).isEmpty {
                targetRow = max(targetRow, row)
                row += 1
            }
        }
        guard targetRow > sourceRows.upperBound else { return false }
        return fillFromHandle(to: targetRow, targetColumn: sourceColumns.upperBound)
    }
    func reapplyLastFill(_ mode: GridFillMode) {
        guard let record = lastFill, !isBusy, !history.isEmpty else { return }
        lastFill = nil; fillPreviewTarget = nil
        undo()
        anchor = GridAddress(row: record.sourceRows.lowerBound, column: record.sourceColumns.lowerBound)
        extent = GridAddress(row: record.sourceRows.upperBound, column: record.sourceColumns.upperBound)
        guard fillSelection(to: record.row, targetColumn: record.column, mode: mode) else { return }
        lastFill = GridFillRecord(sourceRows: record.sourceRows, sourceColumns: record.sourceColumns,
                                  row: record.row, column: record.column, mode: mode)
    }
    func cancelLastFillOptions() {
        lastFill = nil; fillPreviewTarget = nil; revision += 1
    }
    func fillSelection(to targetRow: Int, targetColumn: Int, mode: GridFillMode = .sequence) -> Bool {
        guard !isBusy, snapshot != nil else { return false }
        let sourceRows = rows, sourceColumns = columns
        let endRow = max(sourceRows.upperBound, min(rowCount - 1, targetRow))
        let endColumn = max(sourceColumns.upperBound, min(columnCount - 1, targetColumn))
        guard endRow > sourceRows.upperBound || endColumn > sourceColumns.upperBound else { return false }
        let total = (endRow - sourceRows.lowerBound + 1) * (endColumn - sourceColumns.lowerBound + 1)
            - sourceRows.count * sourceColumns.count
        guard total <= 50_000 else {
            message = "填充范围过大，单次最多填充 50,000 个单元格。"; isError = true; return false
        }
        var updates: [GridAddress: String] = [:], formulas: Set<GridAddress> = []
        for row in sourceRows.lowerBound...endRow {
            for column in sourceColumns.lowerBound...endColumn {
                guard !sourceRows.contains(row) || !sourceColumns.contains(column) else { continue }
                let target = GridAddress(row: row, column: column)
                let source = GridAddress(
                    row: sourceRows.lowerBound + (row - sourceRows.lowerBound) % sourceRows.count,
                    column: sourceColumns.lowerBound + (column - sourceColumns.lowerBound) % sourceColumns.count)
                let value: String
                if mode == .sequence, let sequence = sequenceValue(at: target, rows: sourceRows, columns: sourceColumns) {
                    value = sequence
                } else if isFormula(source), let formula = GridWorkbookIO.formulaBody(inputText(source)) {
                    value = Self.shiftedFormula("=\(formula)", rowDelta: row - source.row, columnDelta: column - source.column)
                    formulas.insert(target)
                } else {
                    value = inputText(source)
                }
                updates[target] = value
            }
        }
        edit(updates, formulaAddresses: formulas)
        guard !updates.isEmpty, !isError else { return false }
        anchor = sourceRows.lowerBound <= endRow ? GridAddress(row: sourceRows.lowerBound, column: sourceColumns.lowerBound) : anchor
        extent = GridAddress(row: endRow, column: endColumn)
        revision += 1
        return true
    }
    func copy() {
        let values = rows.map { row in columns.map { inputText(GridAddress(row: row, column: $0)) } }
        NSPasteboard.general.clearContents()
        let text = GridClipboard.encode(values)
        NSPasteboard.general.setString(text, forType: .string)
        NSPasteboard.general.setString(text, forType: .tabularText)
        message = "已复制 \(rows.count) 行 × \(columns.count) 列"; isError = false
    }
    func paste(from pasteboard: NSPasteboard = .general) {
        guard !isBusy, snapshot != nil else { return }
        let values: [[String]]
        do {
            guard let contents = try GridClipboard.values(from: pasteboard) else { return }
            values = contents
        } catch {
            message = error.localizedDescription; isError = true; return
        }
        let count = values.reduce(0) { $0 + $1.count }
        guard count <= 50_000, columns.lowerBound + (values.map(\.count).max() ?? 0) <= Self.maxColumns,
              rows.lowerBound + values.count <= 1_048_576 else {
            message = "单次最多粘贴 50,000 个单元格，内置视图支持前 \(Self.maxColumns) 列。"; isError = true; return
        }
        var updates: [GridAddress: String] = [:]
        for (r, row) in values.enumerated() { for (c, text) in row.enumerated() {
            updates[GridAddress(row: rows.lowerBound + r, column: columns.lowerBound + c)] = text
        } }
        let start = GridAddress(row: rows.lowerBound, column: columns.lowerBound)
        edit(updates)
        axisSelection = nil
        anchor = start
        let width = values.map(\.count).max() ?? 1
        extent = GridAddress(row: start.row + values.count - 1, column: start.column + width - 1)
        message = "已粘贴 \(values.count) 行 × \(width) 列"
        isError = false
        revision += 1
    }
    func clearSelection() { edit(Dictionary(uniqueKeysWithValues: rows.flatMap { row in columns.map { (GridAddress(row: row, column: $0), "") } })) }
    func undo() {
        guard !isBusy, let previous = history.popLast() else { return }
        redoHistory.append(EditorState(changes: changes, formulaAddresses: formulaAddresses, insertions: insertions))
        changes = previous.changes; formulaAddresses = previous.formulaAddresses; insertions = previous.insertions
        lastFill = nil; fillPreviewTarget = nil; revision += 1
        refreshSearch()
    }
    func redo() {
        guard !isBusy, let next = redoHistory.popLast() else { return }
        history.append(EditorState(changes: changes, formulaAddresses: formulaAddresses, insertions: insertions))
        changes = next.changes; formulaAddresses = next.formulaAddresses; insertions = next.insertions
        lastFill = nil; fillPreviewTarget = nil; revision += 1
        refreshSearch()
    }
    func save(afterSave: (() -> Void)? = nil) {
        guard !isBusy, let snapshot else { return }
        guard hasPendingChanges else { afterSave?(); return }
        let updates = changes, formulaUpdates = formulaAddresses, pendingInsertions = insertions
        let otherDrafts = sheetDrafts
        let totalCells = updates.count + otherDrafts.values.reduce(0) { $0 + $1.changes.count }
        let totalOps = pendingInsertions.count + otherDrafts.values.reduce(0) { $0 + $1.insertions.count }
        let totalSheets = dirtySheetCount
        isBusy = true
        message = totalSheets > 1
            ? "正在保存 \(totalSheets) 张工作表（共 \(totalCells) 个单元格及 \(totalOps) 次结构调整）…"
            : "正在保存 \(updates.count) 个单元格及 \(pendingInsertions.count) 次结构调整…"
        isError = false
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result<GridSnapshot, Error> {
                try ProjectWriteLock.withLock(for: snapshot.fileURL) {
                    var currentSnapshot = snapshot
                    if !updates.isEmpty || !pendingInsertions.isEmpty {
                        currentSnapshot = try GridWorkbookIO.save(
                            currentSnapshot,
                            changes: updates,
                            formulaAddresses: formulaUpdates,
                            insertions: pendingInsertions
                        )
                    }
                    if !otherDrafts.isEmpty {
                        for (archivePath, draft) in otherDrafts.sorted(by: { $0.key < $1.key }) {
                            guard !draft.changes.isEmpty || !draft.insertions.isEmpty else { continue }
                            let targetSnap = try GridWorkbookIO.read(snapshot.fileURL, sheetPath: archivePath)
                            _ = try GridWorkbookIO.save(
                                targetSnap,
                                changes: draft.changes,
                                formulaAddresses: draft.formulaAddresses,
                                insertions: draft.insertions
                            )
                        }
                        currentSnapshot = try GridWorkbookIO.read(snapshot.fileURL, sheetPath: snapshot.sheet.archivePath)
                    }
                    return currentSnapshot
                }
            }
            DispatchQueue.main.async {
                self.isBusy = false
                switch result {
                case .success(let saved):
                    self.snapshot = saved; self.changes = [:]; self.insertions = []; self.sheetDrafts = [:]
                    self.history = []; self.redoHistory = []; self.formulaAddresses = []
                    self.lastFill = nil; self.fillPreviewTarget = nil; self.revision += 1
                    self.observedStamp = Self.stamp(saved.fileURL)
                    self.refreshSearch()
                    self.message = totalSheets > 1
                        ? "已保存 \(totalSheets) 张工作表（\(totalCells) 个单元格及 \(totalOps) 次结构调整）"
                        : "已保存 \(updates.count) 个单元格及 \(pendingInsertions.count) 次结构调整"
                    afterSave?()
                case .failure(let error): self.message = error.localizedDescription; self.isError = true
                }
            }
        }
    }
}

final class GridInsertMenuRowView: NSView, NSTextFieldDelegate {
    weak var presentingMenu: NSMenu?
    private let titleButton: NSButton
    private let countField: NSTextField
    private let stepper: NSStepper
    private let maximumCount: Int
    private let actionVerb: String
    private let action: (Int) -> Void
    private let fixedCount: Int?

    init(title: String, systemImage: String, defaultCount: Int = 1,
         maximumCount: Int, fixedCount: Int? = nil,
         actionVerb: String = "插入", iconColor: NSColor = .systemGreen,
         action: @escaping (Int) -> Void) {
        let clampedMaximum = max(1, maximumCount)
        let clampedFixedCount = fixedCount.map { min(max(1, $0), clampedMaximum) }
        self.maximumCount = clampedMaximum
        self.actionVerb = actionVerb
        self.action = action
        self.fixedCount = clampedFixedCount
        titleButton = NSButton(title: title, target: nil, action: nil)
        countField = NSTextField(string: String(min(max(1, clampedFixedCount ?? defaultCount), clampedMaximum)))
        stepper = NSStepper()
        super.init(frame: NSRect(x: 0, y: 0, width: 232, height: 28))

        let imageView = NSImageView()
        imageView.image = Self.symbolImage(named: systemImage)
        imageView.imageScaling = .scaleProportionallyDown
        imageView.contentTintColor = iconColor
        imageView.setAccessibilityLabel(title)
        addSubview(imageView)

        titleButton.isBordered = false
        titleButton.bezelStyle = .inline
        titleButton.setButtonType(.momentaryPushIn)
        titleButton.alignment = .left
        titleButton.font = .systemFont(ofSize: 13)
        titleButton.contentTintColor = .labelColor
        titleButton.target = self
        titleButton.action = #selector(insertFromMenu(_:))
        titleButton.setAccessibilityLabel(title)
        addSubview(titleButton)

        countField.alignment = .right
        countField.controlSize = .small
        countField.font = .systemFont(ofSize: 12)
        countField.bezelStyle = .roundedBezel
        countField.focusRingType = .none
        countField.delegate = self
        countField.target = self
        countField.action = #selector(normalizeCountField(_:))
        countField.setAccessibilityLabel("\(actionVerb)数量")

        stepper.minValue = 1
        stepper.maxValue = Double(self.maximumCount)
        stepper.integerValue = countField.integerValue
        stepper.increment = 1
        stepper.valueWraps = false
        stepper.autorepeat = true
        stepper.controlSize = .small
        stepper.target = self
        stepper.action = #selector(stepperChanged(_:))
        stepper.setAccessibilityLabel("调整\(actionVerb)数量")

        imageView.translatesAutoresizingMaskIntoConstraints = false
        titleButton.translatesAutoresizingMaskIntoConstraints = false
        var constraints = [
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            imageView.widthAnchor.constraint(equalToConstant: 16),
            imageView.heightAnchor.constraint(equalToConstant: 16),
            titleButton.leadingAnchor.constraint(equalTo: imageView.trailingAnchor, constant: 7),
            titleButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleButton.heightAnchor.constraint(equalToConstant: 22)
        ]
        if fixedCount == nil {
            addSubview(countField)
            addSubview(stepper)
            countField.translatesAutoresizingMaskIntoConstraints = false
            stepper.translatesAutoresizingMaskIntoConstraints = false
            constraints += [
                stepper.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
                stepper.centerYAnchor.constraint(equalTo: centerYAnchor),
                stepper.widthAnchor.constraint(equalToConstant: 22),
                stepper.heightAnchor.constraint(equalToConstant: 19),
                countField.trailingAnchor.constraint(equalTo: stepper.leadingAnchor, constant: -2),
                countField.centerYAnchor.constraint(equalTo: centerYAnchor),
                countField.widthAnchor.constraint(equalToConstant: 45),
                countField.heightAnchor.constraint(equalToConstant: 20),
                titleButton.trailingAnchor.constraint(equalTo: countField.leadingAnchor, constant: -6)
            ]
        } else {
            constraints.append(titleButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9))
        }
        NSLayoutConstraint.activate(constraints)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { NSSize(width: 232, height: 28) }

    private static func symbolImage(named name: String) -> NSImage {
        let candidates = [name, "rectangle.insert.row.above", "plus.rectangle"]
        for candidate in candidates {
            if let image = NSImage(systemSymbolName: candidate, accessibilityDescription: nil) {
                image.isTemplate = true
                return image
            }
        }
        return NSImage(size: NSSize(width: 16, height: 16))
    }

    private func normalizedCount() -> Int {
        let parsed = Int(countField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1
        let count = min(max(1, parsed), maximumCount)
        countField.stringValue = String(count)
        stepper.integerValue = count
        return count
    }

    @objc private func normalizeCountField(_ sender: Any?) {
        _ = normalizedCount()
    }

    @objc private func stepperChanged(_ sender: NSStepper) {
        countField.stringValue = String(min(max(1, sender.integerValue), maximumCount))
    }

    @objc private func insertFromMenu(_ sender: Any?) {
        let count = fixedCount ?? normalizedCount()
        presentingMenu?.cancelTracking()
        action(count)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        _ = normalizedCount()
    }
}

private struct GridInsertMenuItem {
    let title: String
    let systemImage: String
    let maximumCount: Int
    let fixedCount: Int?
    let actionVerb: String
    let iconColor: NSColor
    let action: (Int) -> Void

    init(title: String, systemImage: String, maximumCount: Int, fixedCount: Int? = nil,
         actionVerb: String = "插入", iconColor: NSColor = .systemGreen,
         action: @escaping (Int) -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.maximumCount = maximumCount
        self.fixedCount = fixedCount
        self.actionVerb = actionVerb
        self.iconColor = iconColor
        self.action = action
    }
}

private func popUpGridInsertMenu(at point: NSPoint, in view: NSView,
                                 items: [GridInsertMenuItem]) {
    let menu = NSMenu()
    menu.autoenablesItems = false
    for item in items {
        let menuItem = NSMenuItem()
        let row = GridInsertMenuRowView(title: item.title,
                                        systemImage: item.systemImage,
                                        maximumCount: item.maximumCount,
                                        fixedCount: item.fixedCount,
                                        actionVerb: item.actionVerb,
                                        iconColor: item.iconColor,
                                        action: item.action)
        menuItem.view = row
        menu.addItem(menuItem)
        row.presentingMenu = menu
    }
    menu.popUp(positioning: nil, at: point, in: view)
}

/// The default NSTextField field editor treats Return as “finish editing”.
/// A spreadsheet cell also needs a way to insert a line break without leaving
/// that editing session. This shared policy is used by the field-editor event
/// monitor, while the actual editor remains AppKit's normal NSTextView so
/// Chinese and other IMEs keep their native marked-text pipeline.
enum GridCellEditingSupport {
    static func shouldInsertLineBreak(for event: NSEvent, hasMarkedText: Bool) -> Bool {
        let blocked: NSEvent.ModifierFlags = [.command, .control, .option]
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        return isReturn
            && event.modifierFlags.contains(.shift)
            && event.modifierFlags.intersection(blocked).isEmpty
            && !hasMarkedText
    }
}

final class CellGridTable: NSTableView, NSTextInputClient {
    weak var editor: GridEditorModel?
    var rowOffset = 0
    var draggingRows = false
    private var filling = false
    private var fillDragStarted = false
    private var fillDragStart = NSPoint.zero
    private var directTypingAddress: GridAddress?
    private var markedInput = NSMutableAttributedString()
    private var markedSelection = NSRange(location: 0, length: 0)
    private var markedAddress: GridAddress?
    private var markedBase = ""
    private var handledTextInputEvent = false
    private var lineBreakMonitor: Any?
    private var expandedCellEditing: ExpandedCellEditingSession?

    override func currentEditor() -> NSText? {
        if editedRow >= 0, let expandedCellEditing { return expandedCellEditing.textView }
        return super.currentEditor()
    }

    override func editColumn(_ column: Int, row: Int, with event: NSEvent?, select: Bool) {
        super.editColumn(column, row: row, with: event, select: select)
        guard editedRow >= 0, expandedCellEditing == nil,
              let textView = super.currentEditor() as? NSTextView else { return }
        var ancestor = superview
        while let view = ancestor {
            if let host = view as? FrozenGridView {
                expandedCellEditing = ExpandedCellEditingSession(table: self, textView: textView, host: host)
                break
            }
            ancestor = view.superview
        }
    }

    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        expandedCellEditing?.resize()
        DispatchQueue.main.async { [weak self] in self?.expandedCellEditing?.resize() }
    }

    override func textDidEndEditing(_ notification: Notification) {
        expandedCellEditing?.restore()
        expandedCellEditing = nil
        super.textDidEndEditing(notification)
    }

    override func abortEditing() -> Bool {
        // Native abort does not send textDidEndEditing. Restore the hierarchy
        // here as well so a discarded edit cannot leave an empty overlay.
        expandedCellEditing?.restore()
        expandedCellEditing = nil
        return super.abortEditing()
    }

    func resizeCellEditor() { expandedCellEditing?.resize() }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        installLineBreakMonitor()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        installLineBreakMonitor()
    }

    deinit {
        if let lineBreakMonitor { NSEvent.removeMonitor(lineBreakMonitor) }
    }

    private func installLineBreakMonitor() {
        lineBreakMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if self.handleGridUndoRedo(event) { return nil }
            guard
                  let window = self.window,
                  event.windowNumber == window.windowNumber,
                  self.editedRow >= 0,
                  let fieldEditor = window.firstResponder as? NSTextView,
                  fieldEditor.isFieldEditor,
                  GridCellEditingSupport.shouldInsertLineBreak(for: event, hasMarkedText: fieldEditor.hasMarkedText())
            else { return event }
            fieldEditor.insertText("\n", replacementRange: fieldEditor.selectedRange())
            self.resizeCellEditor()
            return nil
        }
    }

    private func handleGridUndoRedo(_ event: NSEvent) -> Bool {
        let blockedModifiers: NSEvent.ModifierFlags = [.control, .option]
        guard let editor, !editor.isBusy,
              event.modifierFlags.contains(.command),
              event.modifierFlags.intersection(blockedModifiers).isEmpty,
              event.charactersIgnoringModifiers?.lowercased() == "z",
              let window,
              event.windowNumber == window.windowNumber else { return false }

        let firstResponder = window.firstResponder
        guard !((firstResponder as? NSTextView)?.hasMarkedText() ?? false) else { return false }
        let isGridFocused = (firstResponder as? CellGridTable) === self
        let isCellEditorFocused = editedRow >= 0 &&
            (firstResponder as? NSTextView).map { $0.isFieldEditor && (currentEditor() as? NSTextView) === $0 } == true
        guard isGridFocused || isCellEditorFocused else { return false }

        // Intercept before AppKit routes ⌘Z to its default undo manager, which
        // does not know about worksheet edit transactions. Commit an active
        // field editor first so the newest cell edit is part of that history.
        if isCellEditorFocused, !window.makeFirstResponder(self) { return false }
        endDirectTyping()
        if event.modifierFlags.contains(.shift) { editor.redo() }
        else { editor.undo() }
        window.makeFirstResponder(self)
        return true
    }

    func endDirectTyping() {
        directTypingAddress = nil
        clearMarkedInput()
    }

    private func enterDirectText(_ typed: String, editor: GridEditorModel) {
        let address = GridAddress(row: editor.anchor.row, column: editor.anchor.column)
        let value = directTypingAddress == address ? editor.inputText(address) + typed : typed
        editor.edit([address: value])
        directTypingAddress = address
    }

    private func beginLineBreakEditing(editor: GridEditorModel) {
        let row = editor.extent.row
        let column = editor.extent.column
        let localColumn = tableColumns.firstIndex { $0.identifier.rawValue == String(column) }
        guard let localColumn,
              row >= rowOffset,
              row - rowOffset < numberOfRows else { return }
        endDirectTyping()
        editColumn(localColumn, row: row - rowOffset, with: nil, select: false)
        // AppKit installs the field editor during editColumn. The next run
        // loop is the first point at which it is safe to insert the requested
        // newline while keeping the editor active.
        DispatchQueue.main.async { [weak self] in
            guard let fieldEditor = self?.window?.firstResponder as? NSTextView,
                  fieldEditor.isFieldEditor,
                  !fieldEditor.hasMarkedText() else { return }
            fieldEditor.insertText("\n", replacementRange: fieldEditor.selectedRange())
            self?.resizeCellEditor()
        }
    }

    private func inputString(_ value: Any) -> String {
        if let attributed = value as? NSAttributedString { return attributed.string }
        return value as? String ?? ""
    }

    private func isASCIIInteger(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }

    private func markedCellAddress() -> GridAddress? {
        markedAddress ?? editor.map { GridAddress(row: $0.anchor.row, column: $0.anchor.column) }
    }

    private func refreshMarkedCell(_ address: GridAddress? = nil) {
        guard let address = address ?? markedAddress,
              let localColumn = tableColumns.enumerated().first(where: { dataColumn($0.offset) == address.column })?.offset,
              address.row >= rowOffset,
              address.row - rowOffset < numberOfRows else { return }
        reloadData(forRowIndexes: IndexSet(integer: address.row - rowOffset),
                   columnIndexes: IndexSet(integer: localColumn))
    }

    private func clearMarkedInput() {
        let hadMarkedText = markedInput.length > 0 || markedAddress != nil
        let address = markedAddress
        markedInput = NSMutableAttributedString()
        markedSelection = NSRange(location: 0, length: 0)
        markedAddress = nil
        markedBase = ""
        if hadMarkedText { refreshMarkedCell(address) }
    }

    func markedDisplayText(for address: GridAddress) -> String? {
        guard markedAddress == address, markedInput.length > 0 else { return nil }
        return markedBase + markedInput.string
    }

    // NSTextInputClient keeps macOS input methods in charge of composition.
    // Direct typing still commits to the selected cell, but pinyin is held as
    // marked text until the IME commits the chosen candidate.
    func insertText(_ string: Any, replacementRange: NSRange) {
        handledTextInputEvent = true
        let typed = inputString(string)
        guard let editor, !typed.isEmpty else { return }
        clearMarkedInput()
        enterDirectText(typed, editor: editor)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        handledTextInputEvent = true
        guard let editor else { return }
        let marked = inputString(string)
        // A few input sources send an ordinary number through
        // setMarkedText before committing it. Treat that as direct numeric
        // entry when no composition is already visible; otherwise a second
        // number replaces the first marked digit. If pinyin or another real
        // composition is active, hasMarkedText() stays true and candidate
        // selection continues through the normal IME path.
        if !hasMarkedText() && isASCIIInteger(marked) {
            clearMarkedInput()
            enterDirectText(marked, editor: editor)
            return
        }
        let address = markedAddress ?? GridAddress(row: editor.anchor.row, column: editor.anchor.column)
        if markedAddress == nil {
            markedAddress = address
            markedBase = directTypingAddress == address ? editor.inputText(address) : ""
        }
        markedInput = NSMutableAttributedString(attributedString: string as? NSAttributedString
            ?? NSAttributedString(string: marked))
        markedSelection = selectedRange
        refreshMarkedCell()
    }

    func unmarkText() {
        handledTextInputEvent = true
        clearMarkedInput()
    }

    func hasMarkedText() -> Bool { markedInput.length > 0 }
    func markedRange() -> NSRange {
        hasMarkedText() ? NSRange(location: 0, length: markedInput.length) : NSRange(location: NSNotFound, length: 0)
    }
    func selectedRange() -> NSRange { markedSelection }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func attributedSubstring(forProposedRange range: NSRange,
                             actualRange: UnsafeMutablePointer<NSRange>?) -> NSAttributedString? {
        let value: NSAttributedString
        if hasMarkedText() {
            value = markedInput
        } else if let editor {
            value = NSAttributedString(string: editor.inputText(GridAddress(row: editor.anchor.row, column: editor.anchor.column)))
        } else {
            value = NSAttributedString(string: "")
        }
        let fullRange = NSRange(location: 0, length: value.length)
        let intersection = NSIntersectionRange(range, fullRange)
        actualRange?.pointee = intersection
        return intersection.length > 0 ? value.attributedSubstring(from: intersection) : NSAttributedString(string: "")
    }

    func firstRect(forCharacterRange range: NSRange,
                   actualRange: UnsafeMutablePointer<NSRange>?) -> NSRect {
        actualRange?.pointee = range
        guard let address = markedCellAddress(),
              let localColumn = tableColumns.enumerated().first(where: { dataColumn($0.offset) == address.column })?.offset,
              address.row >= rowOffset,
              address.row - rowOffset < numberOfRows else {
            let fallback = convert(bounds, to: nil)
            return window?.convertToScreen(fallback) ?? fallback
        }
        let cell = frameOfCell(atColumn: localColumn, row: address.row - rowOffset)
        let windowRect = convert(cell, to: nil)
        return window?.convertToScreen(windowRect) ?? windowRect
    }

    func characterIndex(for point: NSPoint) -> Int { 0 }

    func dataColumn(_ local: Int) -> Int {
        guard tableColumns.indices.contains(local) else { return -2 }
        return Int(tableColumns[local].identifier.rawValue) ?? -2
    }
    func fillHandleRect() -> NSRect? {
        guard let editor, !editor.isBusy else { return nil }
        let globalRow = editor.rows.upperBound - rowOffset
        guard globalRow >= 0, globalRow < numberOfRows else { return nil }
        guard let localColumn = tableColumns.firstIndex(where: { $0.identifier.rawValue == String(editor.columns.upperBound) }) else { return nil }
        let cell = frameOfCell(atColumn: localColumn, row: globalRow)
        guard !cell.isNull, !cell.isEmpty else { return nil }
        let side = min(CGFloat(8), max(CGFloat(6), min(cell.width, cell.height) - 4))
        return NSRect(x: cell.maxX - side / 2, y: cell.maxY - side / 2, width: side, height: side)
    }
    private func invalidateFillPreview() {
        var view: NSView? = self
        while let current = view {
            if let grid = current as? FrozenGridView {
                grid.regions.forEach { $0.table.needsDisplay = true }
                return
            }
            view = current.superview
        }
        needsDisplay = true
    }
    private func fillPreviewRects() -> [NSRect] {
        guard let editor, let target = editor.fillPreviewTarget else { return [] }
        let sourceRows = editor.rows, sourceColumns = editor.columns
        let endRow = max(sourceRows.upperBound, target.row)
        let endColumn = max(sourceColumns.upperBound, target.column)
        func rect(for rows: ClosedRange<Int>, columns: ClosedRange<Int>) -> NSRect? {
            let lowRow = max(rows.lowerBound, rowOffset)
            let highRow = min(rows.upperBound, rowOffset + numberOfRows - 1)
            guard lowRow <= highRow else { return nil }
            let localColumns = tableColumns.indices.filter { local in
                let column = dataColumn(local)
                return column >= columns.lowerBound && column <= columns.upperBound
            }
            guard let firstColumn = localColumns.first, let lastColumn = localColumns.last else { return nil }
            let firstRow = lowRow - rowOffset, lastRow = highRow - rowOffset
            return frameOfCell(atColumn: firstColumn, row: firstRow)
                .union(frameOfCell(atColumn: lastColumn, row: lastRow))
        }
        var result: [NSRect] = []
        if endColumn > sourceColumns.upperBound,
           let right = rect(for: sourceRows.lowerBound...endRow,
                            columns: sourceColumns.upperBound + 1...endColumn) { result.append(right) }
        if endRow > sourceRows.upperBound,
           let bottom = rect(for: sourceRows.upperBound + 1...endRow,
                             columns: sourceColumns.lowerBound...endColumn) { result.append(bottom) }
        return result
    }
    private func updateFillTarget(with event: NSEvent) {
        guard filling, let editor else { return }
        let point = convert(event.locationInWindow, from: nil)
        var localRow = row(at: point)
        if localRow < 0 { localRow = point.y < 0 ? 0 : numberOfRows - 1 }
        var localColumn = column(at: point)
        if localColumn < 0 {
            localColumn = point.x < 0 ? 0 : max(0, numberOfColumns - 1)
        }
        let column = dataColumn(localColumn)
        guard localRow >= 0, column >= 0 else { return }
        let address = GridAddress(row: localRow + rowOffset, column: column)
        guard address.row >= editor.rows.upperBound || address.column >= editor.columns.upperBound else {
            editor.fillPreviewTarget = nil; invalidateFillPreview(); return
        }
        editor.fillPreviewTarget = address; invalidateFillPreview()
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        for rect in fillPreviewRects() {
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            rect.insetBy(dx: 1, dy: 1).fill()
            NSColor.controlAccentColor.withAlphaComponent(0.8).setStroke()
            let outline = NSBezierPath(rect: rect.insetBy(dx: 1, dy: 1))
            outline.lineWidth = 1.5
            outline.setLineDash([4, 3], count: 2, phase: 0)
            outline.stroke()
        }
        guard let handle = fillHandleRect() else { return }
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: handle.insetBy(dx: 1, dy: 1), xRadius: 1.5, yRadius: 1.5).fill()
    }
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard let editor, !editor.isBusy else { return }
        endDirectTyping()
        let p = convert(event.locationInWindow, from: nil), localRow = row(at: p), localColumn = column(at: p)
        if let handle = fillHandleRect(), handle.insetBy(dx: -5, dy: -5).contains(p) {
            editor.onActivate?()
            if event.clickCount >= 2 {
                filling = false
                fillDragStarted = false
                editor.fillPreviewTarget = nil
                _ = editor.autoFillDownFromHandle()
                invalidateFillPreview()
                window?.makeFirstResponder(self)
                return
            }
            filling = true
            fillDragStarted = false
            fillDragStart = event.locationInWindow
            editor.fillPreviewTarget = nil
            invalidateFillPreview()
            window?.makeFirstResponder(self)
            return
        }
        let r = localRow + rowOffset, c = dataColumn(localColumn)
        guard localRow >= 0, c >= -1 else { return }
        editor.onActivate?()
        window?.makeFirstResponder(self)
        draggingRows = c == -1
        if draggingRows { editor.selectRows(r, extending: event.modifierFlags.contains(.shift)); return }
        editor.select(row: r, column: c, extending: event.modifierFlags.contains(.shift))
        if event.clickCount == 2 {
            editColumn(localColumn, row: localRow, with: nil, select: true)
        }
    }
    override func rightMouseDown(with event: NSEvent) {
        guard let editor, !editor.isBusy else { return }
        let point = convert(event.locationInWindow, from: nil)
        let localRow = row(at: point)
        let localColumn = column(at: point)
        let c = dataColumn(localColumn)
        guard localRow >= 0, c == -1 else {
            super.rightMouseDown(with: event)
            return
        }
        let row = localRow + rowOffset
        guard row >= 0, row < editor.rowCount else { return }
        editor.onActivate?()
        endDirectTyping()
        window?.makeFirstResponder(self)
        let selectedRows = editor.selectRowsForContextMenu(row)
        let deleteStart = selectedRows.lowerBound
        let deleteCount = selectedRows.count
        popUpGridInsertMenu(at: point, in: self, items: [
            GridInsertMenuItem(title: "在上方插入行", systemImage: "rectangle.insert.row.above",
                               maximumCount: max(1, 1_048_576 - row),
                               action: { [weak editor] count in
                                   editor?.insert(axis: .rows, at: row, count: count)
                               }),
            GridInsertMenuItem(title: "在下方插入行", systemImage: "rectangle.insert.row.below",
                               maximumCount: max(1, 1_048_576 - (row + 1)),
                               action: { [weak editor] count in
                                   editor?.insert(axis: .rows, at: row + 1, count: count)
                               }),
            GridInsertMenuItem(title: "删除行", systemImage: "trash",
                               maximumCount: deleteCount, fixedCount: deleteCount,
                               actionVerb: "删除", iconColor: .systemRed,
                               action: { [weak editor] count in
                                   editor?.remove(axis: .rows, at: deleteStart, count: count)
                               })
        ])
    }
    override func mouseDragged(with event: NSEvent) {
        if filling {
            let dx = event.locationInWindow.x - fillDragStart.x
            let dy = event.locationInWindow.y - fillDragStart.y
            guard dx * dx + dy * dy >= 16 else { return }
            fillDragStarted = true
            autoscroll(with: event)
            updateFillTarget(with: event)
            return
        }
        let p = convert(event.locationInWindow, from: nil), localRow = row(at: p), r = localRow + rowOffset, c = dataColumn(column(at: p))
        guard localRow >= 0 else { return }
        if draggingRows { editor?.selectRows(r, extending: true); autoscroll(with: event); return }
        guard c >= 0 else { return }
        editor?.select(row: r, column: c, extending: true); autoscroll(with: event)
    }
    override func mouseUp(with event: NSEvent) {
        if filling {
            if fillDragStarted { updateFillTarget(with: event) }
            let target = fillDragStarted ? editor?.fillPreviewTarget : nil
            filling = false
            fillDragStarted = false
            if let target {
                editor?.fillFromHandle(to: target.row, targetColumn: target.column)
                window?.makeFirstResponder(self)
            }
            else { editor?.fillPreviewTarget = nil; invalidateFillPreview() }
            invalidateFillPreview()
            return
        }
        super.mouseUp(with: event)
    }
    @objc func copy(_ sender: Any?) { endDirectTyping(); editor?.copy() }
    @objc func paste(_ sender: Any?) { endDirectTyping(); editor?.paste() }
    override func keyDown(with event: NSEvent) {
        guard let editor, !editor.isBusy else { return }
        // Once an IME has started composing, navigation, backspace, and
        // return belong to the input method first (for candidate selection or
        // cancellation), not to the grid's cell-selection shortcuts.
        if hasMarkedText() {
            handledTextInputEvent = false
            interpretKeyEvents([event])
            if handledTextInputEvent || hasMarkedText() { return }
        }
        if event.modifierFlags.contains(.command) {
            endDirectTyping()
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c": editor.copy()
            case "v": editor.paste()
            case "s": editor.save()
            case "z":
                event.modifierFlags.contains(.shift) ? editor.redo() : editor.undo()
                // reloadData can make AppKit move focus to the window content;
                // keep the grid as the responder so repeated ⌘Z works.
                window?.makeFirstResponder(self)
            default: super.keyDown(with: event)
            }
            return
        }
        let extending = event.modifierFlags.contains(.shift)
        var row = editor.extent.row, column = editor.extent.column
        switch event.keyCode {
        case 123: column -= 1
        case 124, 48: column += 1
        case 125: row += 1
        case 126: row -= 1
        case 51, 117: endDirectTyping(); editor.clearSelection(); return
        case 36, 76:
            if event.modifierFlags.contains(.shift) {
                beginLineBreakEditing(editor: editor)
                return
            }
            endDirectTyping()
            let local = tableColumns.firstIndex { $0.identifier.rawValue == String(column) }
            if let local, row >= rowOffset, row - rowOffset < numberOfRows { editColumn(local, row: row - rowOffset, with: event, select: true) }
            return
        default:
            let blockedModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
            if event.modifierFlags.intersection(blockedModifiers).isEmpty,
               let typed = event.characters,
               !typed.isEmpty,
               typed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7f }) {
                // Excel-style direct entry: a normal single click followed by
                // typing replaces the selected cell immediately. Further
                // characters in the same typing session append to that first
                // character, without opening a field editor or showing a caret.
                // ASCII digits are committed directly when there is no visible
                // IME composition. Some Chinese input methods temporarily keep
                // a first digit as marked text; sending the next digit through
                // interpretKeyEvents then replaces it, so direct numeric entry
                // must bypass that path. Once marked text exists, digits still
                // go to the IME so candidate selection keeps working.
                if isASCIIInteger(typed) && !hasMarkedText() {
                    enterDirectText(typed, editor: editor)
                    return
                }
                handledTextInputEvent = false
                interpretKeyEvents([event])
                if !handledTextInputEvent && !hasMarkedText() {
                    enterDirectText(typed, editor: editor)
                }
                return
            }
            endDirectTyping()
            super.keyDown(with: event); return
        }
        endDirectTyping()
        editor.select(row: row, column: column, extending: extending)
        if editor.extent.row >= rowOffset { scrollRowToVisible(editor.extent.row - rowOffset) }
        if let c = tableColumns.firstIndex(where: { $0.identifier.rawValue == String(editor.extent.column) }) { scrollColumnToVisible(c) }
    }
}

final class GridColumnHeader: NSTableHeaderView {
    private var resizingColumn: NSTableColumn?
    private var resizeStartX: CGFloat = 0
    private var resizeStartWidth: CGFloat = 0
    private(set) var appliedZoom: CGFloat = 1

    func applyZoom(_ value: CGFloat) {
        let zoom = min(2.5, max(0.5, value))
        appliedZoom = zoom
        var headerFrame = frame
        headerFrame.size.height = 23 * zoom
        if abs(headerFrame.height - frame.height) > 0.1 { frame = headerFrame }
        for column in tableView?.tableColumns ?? [] {
            column.headerCell.font = NSFont.systemFont(ofSize: 12 * zoom, weight: .medium)
        }
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) {
        guard let table = tableView as? CellGridTable, let editor = table.editor,
              !editor.isBusy else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let column = resizableColumn(near: point, in: table) {
            resizingColumn = column
            resizeStartX = point.x
            resizeStartWidth = column.width
            table.window?.makeFirstResponder(table)
            return
        }
        let local = column(at: point)
        let c = table.dataColumn(local)
        table.window?.makeFirstResponder(table)
        table.endDirectTyping()
        table.editor?.onActivate?()
        if c >= 0 { editor.selectColumns(c, extending: event.modifierFlags.contains(.shift)) }
    }
    override func rightMouseDown(with event: NSEvent) {
        guard let table = tableView as? CellGridTable, let editor = table.editor,
              !editor.isBusy else { return }
        let point = convert(event.locationInWindow, from: nil)
        let c = table.dataColumn(column(at: point))
        guard c >= 0, c < editor.columnCount else {
            super.rightMouseDown(with: event)
            return
        }
        table.endDirectTyping()
        table.window?.makeFirstResponder(table)
        table.editor?.onActivate?()
        let selectedColumns = editor.selectColumnsForContextMenu(c)
        let deleteStart = selectedColumns.lowerBound
        let deleteCount = selectedColumns.count
        popUpGridInsertMenu(at: point, in: self, items: [
            GridInsertMenuItem(title: "在左侧插入列", systemImage: "rectangle.insert.column.left",
                               maximumCount: max(1, 256 - c),
                               action: { [weak editor] count in
                                   editor?.insert(axis: .columns, at: c, count: count)
                               }),
            GridInsertMenuItem(title: "在右侧插入列", systemImage: "rectangle.insert.column.right",
                               maximumCount: max(1, 256 - (c + 1)),
                               action: { [weak editor] count in
                                   editor?.insert(axis: .columns, at: c + 1, count: count)
                               }),
            GridInsertMenuItem(title: "删除列", systemImage: "trash",
                               maximumCount: deleteCount, fixedCount: deleteCount,
                               actionVerb: "删除", iconColor: .systemRed,
                               action: { [weak editor] count in
                                   editor?.remove(axis: .columns, at: deleteStart, count: count)
                               })
        ])
    }
    override func mouseDragged(with event: NSEvent) {
        if let column = resizingColumn {
            let point = convert(event.locationInWindow, from: nil)
            column.width = min(column.maxWidth, max(column.minWidth, resizeStartWidth + point.x - resizeStartX))
            tableView?.needsDisplay = true
            return
        }
        guard let table = tableView as? CellGridTable else { return }
        let c = table.dataColumn(column(at: convert(event.locationInWindow, from: nil)))
        if c >= 0 { table.editor?.selectColumns(c, extending: true) }
    }
    override func mouseUp(with event: NSEvent) {
        resizingColumn = nil
        super.mouseUp(with: event)
    }

    private func resizableColumn(near point: NSPoint, in table: NSTableView) -> NSTableColumn? {
        let radius = max(10, 12 * appliedZoom)
        var result: (column: NSTableColumn, distance: CGFloat)?
        for index in table.tableColumns.indices {
            let candidate = table.tableColumns[index]
            guard Int(candidate.identifier.rawValue) ?? -1 >= 0 else { continue }
            let boundary = headerRect(ofColumn: index).maxX
            let distance = abs(boundary - point.x)
            guard distance <= radius else { continue }
            if result == nil || distance < result!.distance { result = (candidate, distance) }
        }
        return result?.column
    }
}

@MainActor
final class FillOptionsViewController: NSViewController {
    static let contentSize = NSSize(width: 150, height: 50)
    private let model: GridEditorModel
    private let onFinish: () -> Void
    private let copyButton: NSButton
    private let sequenceButton: NSButton

    init(model: GridEditorModel, onFinish: @escaping () -> Void) {
        self.model = model
        self.onFinish = onFinish
        copyButton = NSButton(title: "复制单元格", target: nil, action: nil)
        sequenceButton = NSButton(title: "以序列方式填充", target: nil, action: nil)
        super.init(nibName: nil, bundle: nil)
        copyButton.setButtonType(.radio)
        sequenceButton.setButtonType(.radio)
        copyButton.target = self; copyButton.action = #selector(selectCopy)
        sequenceButton.target = self; sequenceButton.action = #selector(selectSequence)
        copyButton.controlSize = NSControl.ControlSize.regular
        sequenceButton.controlSize = NSControl.ControlSize.regular
        copyButton.font = NSFont.systemFont(ofSize: 13)
        sequenceButton.font = NSFont.systemFont(ofSize: 13)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = NSView(frame: NSRect(origin: .zero, size: Self.contentSize))
        root.addSubview(copyButton)
        root.addSubview(sequenceButton)
        view = root
        preferredContentSize = Self.contentSize
        viewDidLayout()
        switch model.lastFill?.mode {
        case .copy: copyButton.state = .on; sequenceButton.state = .off
        case .sequence: copyButton.state = .off; sequenceButton.state = .on
        case nil: copyButton.state = .off; sequenceButton.state = .off
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let horizontalInset: CGFloat = 10
        let verticalInset: CGFloat = 4
        let rowHeight: CGFloat = 21
        let width = max(0, view.bounds.width - horizontalInset * 2)
        sequenceButton.frame = NSRect(x: horizontalInset, y: verticalInset, width: width, height: rowHeight)
        copyButton.frame = NSRect(x: horizontalInset, y: view.bounds.height - verticalInset - rowHeight,
                                  width: width, height: rowHeight)
    }

    @objc private func selectCopy() {
        model.reapplyLastFill(.copy)
        onFinish()
    }

    @objc private func selectSequence() {
        model.reapplyLastFill(.sequence)
        onFinish()
    }
}

struct CellGrid: NSViewRepresentable {
    @ObservedObject var model: GridEditorModel
    func makeNSView(context: Context) -> FrozenGridView { FrozenGridView(model) }
    func updateNSView(_ view: FrozenGridView, context: Context) { view.update() }
}

// Four regions share one editor. Only the body scrolls on both axes; the top
// follows its horizontal offset and the left follows its vertical offset.
final class FrozenGridView: NSView {
    let model: GridEditorModel
    var regions: [GridRegion] = []
    var observations: [NSObjectProtocol] = []
    var signature = ""
    var syncing = false
    var lastRevision = -1
    var lastSelectionRevision = -1
    private var lastSelectedRows: ClosedRange<Int>?
    private var lastSearchRequest = -1
    private var scrollRestoreGeneration = 0
    var fillOptionsButton: NSButton?
    var fillOptionsPopover: NSPopover?
    private var fillOptionsObservation: AnyCancellable?
    override var isFlipped: Bool { true }
    init(_ model: GridEditorModel) {
        self.model = model
        super.init(frame: .zero)
        let image = NSImage(systemSymbolName: "arrow.down.right.square",
                            accessibilityDescription: "填充选项") ?? NSImage(size: NSSize(width: 16, height: 16))
        let button = NSButton(title: "⌄", target: nil, action: nil)
        button.image = image
        button.setButtonType(.momentaryPushIn)
        button.bezelStyle = NSButton.BezelStyle.roundRect
        button.controlSize = NSControl.ControlSize.small
        button.imagePosition = NSControl.ImagePosition.imageLeading
        button.imageHugsTitle = true
        button.imageScaling = NSImageScaling.scaleProportionallyDown
        button.font = NSFont.systemFont(ofSize: 10, weight: .medium)
        button.alignment = .center
        button.contentTintColor = NSColor.secondaryLabelColor
        button.toolTip = "填充选项"
        button.setAccessibilityLabel("填充选项")
        button.target = self
        button.action = #selector(toggleFillOptions)
        button.frame = NSRect(x: 0, y: 0, width: 34, height: 22)
        button.isHidden = true
        fillOptionsButton = button
        addSubview(button)
        fillOptionsObservation = model.$lastFill.sink { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.needsLayout = true
                self.updateFillOptionsButton()
            }
        }
        update()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit {
        observations.forEach { NotificationCenter.default.removeObserver($0) }
        fillOptionsObservation?.cancel()
    }

    private func selectedFillTable() -> CellGridTable? {
        guard model.lastFill != nil else { return nil }
        return regions.first(where: {
            $0.range.contains(model.rows.upperBound) &&
            $0.table.tableColumns.contains { $0.identifier.rawValue == String(model.columns.upperBound) }
        })?.table
    }

    func updateFillOptionsButton() {
        guard let button = fillOptionsButton,
              model.lastFill != nil,
              let table = selectedFillTable(),
              let handle = table.fillHandleRect(),
              bounds.width > 0, bounds.height > 0 else {
            fillOptionsPopover?.performClose(nil)
            fillOptionsPopover = nil
            fillOptionsButton?.isHidden = true
            return
        }
        let handleRect = table.convert(handle, to: self)
        let size = NSSize(width: 34, height: 22)
        var x = handleRect.maxX + 4
        var y = handleRect.minY - 4
        if x + size.width > bounds.width { x = handleRect.minX - size.width - 4 }
        if x < 0 { x = max(0, min(bounds.width - size.width, handleRect.midX - size.width / 2)) }
        if y + size.height > bounds.height { y = handleRect.maxY - size.height + 4 }
        y = max(0, min(bounds.height - size.height, y))
        button.frame = NSRect(origin: NSPoint(x: x, y: y), size: size)
        button.isHidden = false
        addSubview(button, positioned: .above, relativeTo: nil)
    }

    @objc private func toggleFillOptions() {
        guard let button = fillOptionsButton, model.lastFill != nil else { return }
        if let popover = fillOptionsPopover, popover.isShown {
            popover.performClose(nil)
            fillOptionsPopover = nil
            return
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = FillOptionsViewController(model: model) { [weak self, weak popover] in
            popover?.performClose(nil)
            self?.fillOptionsPopover = nil
            self?.needsLayout = true
        }
        fillOptionsPopover = popover
        popover.contentSize = FillOptionsViewController.contentSize
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
    }

    private func revealActiveSearchMatchNow() {
        guard let address = model.pendingRevealAddress ?? model.activeSearchAddress else { return }
        guard let region = regions.first(where: {
            $0.range.contains(address.row) &&
            $0.table.tableColumns.contains { $0.identifier.rawValue == String(address.column) }
        }) else { return }
        layoutSubtreeIfNeeded()
        let localRow = address.row - region.table.rowOffset
        guard localRow >= 0, localRow < region.table.numberOfRows,
              let localColumn = region.table.tableColumns.firstIndex(where: {
                  $0.identifier.rawValue == String(address.column)
              }) else { return }
        region.table.scrollRowToVisible(localRow)
        region.table.scrollColumnToVisible(localColumn)
    }

    private func revealActiveSearchMatchIfNeeded() {
        guard model.searchRequest != lastSearchRequest else { return }
        lastSearchRequest = model.searchRequest
        guard model.pendingRevealAddress != nil || model.activeSearchAddress != nil else { return }
        revealActiveSearchMatchNow()
        // Scroll restoration runs on the next main-loop turn when a search
        // result updates the grid. Reveal once more after that restoration so
        // a match far below the current viewport remains visible.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lastSearchRequest == self.model.searchRequest else { return }
            self.revealActiveSearchMatchNow()
            _ = self.model.consumePendingRevealAddress()
        }
    }

    func update() {
        // Selection publishes a SwiftUI update immediately after double-click.
        // Reloading here would destroy AppKit's newly created field editor.
        guard !regions.contains(where: { $0.table.editedRow >= 0 }) else { return }
        let previousOrigins = regions.map { $0.scroll.contentView.bounds.origin }
        let previousRegionCount = regions.count
        let previousSignature = signature
        let revisionToRestore = model.revision
        let focusedTable = window?.firstResponder as? CellGridTable
        let shouldRestoreFocus = focusedTable?.isDescendant(of: self) == true
        let r = min(model.frozenRows, model.rowCount - 1), c = min(model.frozenColumns, model.columnCount - 1)
        let key = "\(r)/\(c)/\(model.columnCount)/\(model.rowCount)"
        if signature != key {
            signature = key
            observations.forEach { NotificationCenter.default.removeObserver($0) }; observations = []
            regions.forEach { $0.scroll.removeFromSuperview() }
            if r == 0 && c == 0 {
                // The ordinary view must be one NSTableView. Splitting the row
                // numbers and data into two scrolling tables causes subtle
                // one-row drift from independent header/clip-view geometry.
                regions = [GridRegion(model, rows: 0..<model.rowCount,
                                      columns: -1..<model.columnCount, header: true)]
            } else {
                regions = [
                    GridRegion(model, rows: 0..<r, columns: -1..<c, header: true),
                    GridRegion(model, rows: 0..<r, columns: c..<model.columnCount, header: true),
                    GridRegion(model, rows: r..<model.rowCount, columns: -1..<c, header: r == 0),
                    GridRegion(model, rows: r..<model.rowCount, columns: c..<model.columnCount, header: r == 0)
                ]
            }
            for (index, region) in regions.enumerated() {
                addSubview(region.scroll)
                region.scroll.contentView.postsBoundsChangedNotifications = true
                observations.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                    object: region.scroll.contentView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.updateFillOptionsButton()
                        if self.regions.count == 4 {
                            self.sync(from: index)
                        } else if self.regions.indices.contains(index) {
                            self.regions[index].synchronizeHeaderHorizontalOffset()
                        }
                    }
                })
            }
            if regions.count == 1 {
                regions[0].scroll.hasHorizontalScroller = true
                regions[0].scroll.hasVerticalScroller = true
                regions[0].scroll.scrollerStyle = .overlay
            } else {
                regions[3].scroll.hasHorizontalScroller = true
                regions[3].scroll.hasVerticalScroller = true
                regions[3].scroll.scrollerStyle = .overlay
            }
            lastRevision = -1
            needsLayout = true
        }
        let fullReloadNeeded = lastRevision != model.revision
        if fullReloadNeeded {
            lastRevision = model.revision
            lastSelectionRevision = model.selectionRevision
            lastSelectedRows = model.rows
            regions.forEach {
                // Scale the table's actual geometry instead of magnifying the
                // scroll document. Header and body then share one coordinate
                // system in both normal and frozen layouts.
                if abs($0.scroll.magnification - 1) > 0.001 {
                    $0.scroll.setMagnification(1, centeredAt: $0.scroll.contentView.bounds.origin)
                }
                $0.table.intercellSpacing = NSSize(width: model.zoom, height: model.zoom)
                $0.table.rowHeight = 29 * model.zoom
                for column in $0.table.tableColumns {
                    if let id = Int(column.identifier.rawValue) {
                        let width = (id >= 0 ? (model.columnWidths[id] ?? 140) : 48) * model.zoom
                        if abs(column.width - width) > 0.1 { column.width = width }
                        column.minWidth = (id >= 0 ? 65 : 48) * model.zoom
                        column.maxWidth = (id >= 0 ? 1000 : 48) * model.zoom
                    }
                }
                ($0.table.headerView as? GridColumnHeader)?.applyZoom(model.zoom)
                $0.table.reloadData()
                $0.alignDocumentToHeader()
                $0.table.headerView?.needsDisplay = true
            }
            if shouldRestoreFocus {
                let target = regions.first(where: {
                    $0.range.contains(model.anchor.row) &&
                    $0.table.tableColumns.contains { $0.identifier.rawValue == String(model.anchor.column) }
                })?.table ?? regions.last?.table
                if let target { window?.makeFirstResponder(target) }
            }
            needsLayout = true
            updateFillOptionsButton()
            restoreScrollPositions(
                previousOrigins,
                previousRegionCount: previousRegionCount,
                previousSignature: previousSignature,
                revision: revisionToRestore)
        } else if lastSelectionRevision != model.selectionRevision {
            let oldRows = lastSelectedRows
            let newRows = model.rows
            lastSelectionRevision = model.selectionRevision
            lastSelectedRows = newRows
            for region in regions {
                let visible = region.table.rows(in: region.table.visibleRect)
                if visible.length > 0 {
                    let visibleGlobalStart = region.table.rowOffset + visible.location
                    let visibleGlobalEnd = visibleGlobalStart + visible.length - 1
                    var dirtyLocalRows = IndexSet()
                    func collect(_ range: ClosedRange<Int>?) {
                        guard let range else { return }
                        let lo = max(range.lowerBound, visibleGlobalStart)
                        let hi = min(range.upperBound, visibleGlobalEnd)
                        if lo <= hi {
                            dirtyLocalRows.insert(integersIn: (lo - region.table.rowOffset)...(hi - region.table.rowOffset))
                        }
                    }
                    collect(oldRows)
                    collect(newRows)
                    if !dirtyLocalRows.isEmpty {
                        let cols = IndexSet(integersIn: 0..<region.table.numberOfColumns)
                        region.table.reloadData(forRowIndexes: dirtyLocalRows, columnIndexes: cols)
                    }
                }
                region.table.headerView?.needsDisplay = true
            }
            updateFillOptionsButton()
        }
        revealActiveSearchMatchIfNeeded()
    }

    private func restoreScrollPositions(_ origins: [NSPoint], previousRegionCount: Int,
                                        previousSignature: String, revision: Int) {
        guard !origins.isEmpty, previousRegionCount == regions.count,
              viewportLayout(previousSignature) == viewportLayout(signature) else { return }
        scrollRestoreGeneration += 1
        let generation = scrollRestoreGeneration
        layoutSubtreeIfNeeded()
        guard let expectedOrigins = restoreScrollPositionsImmediately(origins) else { return }
        // NSTableView can finish measuring rows one or two layout passes after
        // reloadData(). Retry after those passes; otherwise a bottom edit in a
        // split view is briefly clamped to y=0 and stays there. The expected
        // origin guard makes these retries harmless if the user starts a new
        // scroll before the deferred layout has completed.
        for delay in [0.016, 0.05, 0.15] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.scrollRestoreGeneration == generation,
                      self.model.revision == revision,
                      self.viewportLayout(previousSignature) == self.viewportLayout(self.signature) else { return }
                self.layoutSubtreeIfNeeded()
                _ = self.restoreScrollPositionsImmediately(origins, onlyIfCurrentOrigins: expectedOrigins)
            }
        }
    }

    private func viewportLayout(_ value: String) -> String {
        value.split(separator: "/").prefix(2).joined(separator: "/")
    }

    private func restoreScrollPositionsImmediately(_ origins: [NSPoint],
                                                   onlyIfCurrentOrigins expected: [NSPoint]? = nil) -> [NSPoint]? {
        guard origins.count == regions.count else { return nil }
        if let expected {
            let current = regions.map { $0.scroll.contentView.bounds.origin }
            guard current.count == expected.count,
                  !zip(current, expected).contains(where: { abs($0.0.x - $0.1.x) > 1 || abs($0.0.y - $0.1.y) > 1 }) else {
                return nil
            }
        }
        for (index, origin) in origins.enumerated() {
            let scroll = regions[index].scroll
            let clip = scroll.contentView
            let visibleSize = clip.bounds.size
            let documentFrame = scroll.documentView?.frame ?? .zero
            let maximum = NSPoint(
                x: max(0, documentFrame.maxX - visibleSize.width),
                y: max(0, documentFrame.maxY - visibleSize.height))
            let target = NSPoint(
                x: min(max(0, origin.x), maximum.x),
                y: min(max(0, origin.y), maximum.y))
            clip.scroll(to: target)
            scroll.reflectScrolledClipView(clip)
        }
        if regions.count == 4 { sync(from: 3) }
        return regions.map { $0.scroll.contentView.bounds.origin }
    }
    override func layout() {
        super.layout()
        defer { regions.forEach { $0.table.resizeCellEditor() } }
        if regions.count == 1 {
            regions[0].alignDocumentToHeader()
            regions[0].scroll.frame = bounds
            regions[0].scroll.hasHorizontalScroller = true
            regions[0].scroll.hasVerticalScroller = true
            updateFillOptionsButton()
            return
        }
        guard regions.count == 4 else { return }
        regions.forEach { $0.alignDocumentToHeader() }
        let frozenWidth = (0..<min(model.frozenColumns, model.columnCount - 1)).reduce(CGFloat(49)) { $0 + (model.columnWidths[$1] ?? 140) + 1 } * model.zoom
        let frozenHeight = model.frozenRows == 0 ? 0 : ((0..<min(model.frozenRows, model.rowCount - 1)).reduce(CGFloat(23)) { $0 + model.displayRowHeight($1) + 1 }) * model.zoom
        // Keep part of the live body visible even when many rows or columns
        // are frozen. If the frozen area is larger than its viewport, its own
        // scroll view exposes the remaining frozen content instead of cutting
        // it off at an arbitrary percentage of the window.
        let bodyMinimumWidth: CGFloat = 180
        let bodyMinimumHeight: CGFloat = 140
        let w = min(frozenWidth, max(49, bounds.width - bodyMinimumWidth))
        let h = min(frozenHeight, max(23, bounds.height - bodyMinimumHeight))
        let frozenWidthOverflows = frozenWidth > w + 0.5
        let frozenHeightOverflows = frozenHeight > h + 0.5
        regions[0].scroll.frame = NSRect(x: 0, y: 0, width: w, height: h)
        regions[1].scroll.frame = NSRect(x: w, y: 0, width: max(0, bounds.width-w), height: h)
        regions[2].scroll.frame = NSRect(x: 0, y: h, width: w, height: max(0, bounds.height-h))
        regions[3].scroll.frame = NSRect(x: w, y: h, width: max(0, bounds.width-w), height: max(0, bounds.height-h))
        regions[0].scroll.isHidden = h == 0; regions[1].scroll.isHidden = h == 0
        for (index, region) in regions.enumerated() {
            let isBody = index == 3
            let needsFrozenHorizontalScroll = frozenWidthOverflows && (index == 0 || index == 2)
            let needsFrozenVerticalScroll = frozenHeightOverflows && (index == 0 || index == 1)
            region.scroll.scrollerStyle = .overlay
            region.scroll.hasHorizontalScroller = isBody || needsFrozenHorizontalScroll
            region.scroll.hasVerticalScroller = isBody || needsFrozenVerticalScroll
        }
        regions.forEach { $0.synchronizeHeaderHorizontalOffset() }
        updateFillOptionsButton()
    }
    func sync(from index: Int) {
        guard !syncing, regions.count == 4 else { return }
        syncing = true
        let source = regions[index].scroll.contentView.bounds.origin
        for other in 0..<4 where other != index {
            var point = regions[other].scroll.contentView.bounds.origin
            if index % 2 == other % 2 { point.x = source.x }
            if index / 2 == other / 2 { point.y = source.y }
            regions[other].scroll.contentView.scroll(to: point)
            regions[other].scroll.reflectScrolledClipView(regions[other].scroll.contentView)
        }
        syncing = false
        regions.forEach { $0.synchronizeHeaderHorizontalOffset() }
    }
}

final class WorksheetScrollView: NSScrollView {
    weak var editor: GridEditorModel?
    override func magnify(with event: NSEvent) {
        window?.makeFirstResponder(nil)
        if let editor { editor.setZoom(editor.zoom * (1 + event.magnification)) }
    }
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) {
            window?.makeFirstResponder(nil)
            // NSEvent's positive vertical delta represents an upward wheel
            // movement. Keep that direction intuitive for spreadsheet zoom:
            // up enlarges, down reduces.
            if let editor { editor.setZoom(editor.zoom * exp(event.scrollingDeltaY * 0.01)) }
            return
        }

        // Consume wheel/trackpad events locally. When this AppKit view is
        // embedded in the SwiftUI horizontal scroll view used for multi-table
        // mode, forwarding the event to the responder chain lets the outer
        // pane switcher move together with the table contents. Clamp the
        // document origin here so only this table (and its synchronized frozen
        // regions) responds.
        let clip = contentView
        let documentFrame = documentView?.frame ?? .zero
        let visibleSize = clip.bounds.size
        // The table document is offset below its pinned column header, so use
        // its far edge instead of its size alone when clamping the final scroll.
        let maximum = NSPoint(x: max(0, documentFrame.maxX - visibleSize.width),
                              y: max(0, documentFrame.maxY - visibleSize.height))
        let origin = clip.bounds.origin
        // Trackpad deltas are already pixel-precise; preserve their native
        // feel. Mouse-wheel ticks need a stronger multiplier so a long table
        // does not require many repeated notches to move between sections.
        let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 4.0
        let target = NSPoint(
            x: min(max(0, origin.x - event.scrollingDeltaX * multiplier), maximum.x),
            y: min(max(0, origin.y - event.scrollingDeltaY * multiplier), maximum.y))
        if target != origin {
            clip.scroll(to: target)
            reflectScrolledClipView(clip)
        }
    }
}

@MainActor
final class GridRegion: NSObject, NSTableViewDelegate, NSTableViewDataSource {
    let model: GridEditorModel
    let range: Range<Int>
    let scroll = WorksheetScrollView()
    let table = CellGridTable()
    init(_ model: GridEditorModel, rows: Range<Int>, columns: Range<Int>, header: Bool) {
        self.model = model; range = rows
        super.init()
        scroll.editor = model
        scroll.minMagnification = 0.5; scroll.maxMagnification = 2.5
        table.editor = model; table.rowOffset = rows.lowerBound
        table.delegate = self; table.dataSource = self
        // macOS's automatic/inset NSTableView style adds a small top inset
        // while the custom column header remains pinned at y=0. That makes
        // the first row start underneath the header (only its lower strip is
        // visible). A worksheet is a continuous grid, so use the edge-to-edge
        // style and keep the header/body coordinates in the same origin.
        table.style = .fullWidth
        table.rowHeight = 29 * model.zoom; table.intercellSpacing = NSSize(width: model.zoom, height: model.zoom)
        table.gridStyleMask = [.solidHorizontalGridLineMask, .solidVerticalGridLineMask]
        table.gridColor = .separatorColor; table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .noColumnAutoresizing; table.allowsColumnReordering = false
        table.selectionHighlightStyle = .none
        table.focusRingType = .none
        table.headerView = header ? GridColumnHeader(frame: NSRect(x: 0, y: 0, width: 100, height: 23)) : nil
        for column in columns {
            let definition = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(column)))
            definition.title = column < 0 ? "行" : GridAddress.columnName(column)
            definition.width = (column < 0 ? 48 : model.columnWidths[column] ?? 140) * model.zoom
            definition.minWidth = (column < 0 ? 48 : 65) * model.zoom
            definition.maxWidth = (column < 0 ? 48 : 1000) * model.zoom
            definition.resizingMask = column < 0 ? [] : .userResizingMask
            definition.isEditable = column >= 0
            let cell = NSTextFieldCell(textCell: "")
            cell.font = .systemFont(ofSize: 12 * model.zoom); cell.lineBreakMode = .byTruncatingTail
            cell.isScrollable = true; cell.isEditable = column >= 0
            definition.dataCell = cell; table.addTableColumn(definition)
        }
        scroll.documentView = table
        scroll.drawsBackground = true; scroll.backgroundColor = .textBackgroundColor
        scroll.horizontalScrollElasticity = .none; scroll.verticalScrollElasticity = .none
        table.reloadData()
        alignDocumentToHeader()
    }

    func alignDocumentToHeader() {
        let topInset = table.headerView?.frame.height ?? 0
        guard topInset > 0 else {
            if table.frame.origin.y != 0 { table.setFrameOrigin(NSPoint(x: table.frame.origin.x, y: 0)) }
            return
        }
        guard abs(table.frame.origin.y - topInset) > 0.5 else { return }
        table.setFrameOrigin(NSPoint(x: table.frame.origin.x, y: topInset))
    }

    func synchronizeHeaderHorizontalOffset() {
        guard let header = table.headerView,
              let headerClip = header.superview as? NSClipView else { return }
        let contentOffset = scroll.contentView.bounds.origin.x
        let maximumOffset = max(0, header.frame.width - headerClip.bounds.width)
        let targetX = min(max(0, contentOffset), maximumOffset)
        guard abs(headerClip.bounds.origin.x - targetX) > 0.5 else { return }
        var target = headerClip.bounds.origin
        target.x = targetX
        headerClip.scroll(to: target)
        header.needsDisplay = true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { range.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        model.displayRowHeight(row + range.lowerBound) * model.zoom
    }
    func tableViewColumnDidResize(_ notification: Notification) {
        guard let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn,
              let id = Int(column.identifier.rawValue), id >= 0 else { return }
        let baseWidth = column.width / max(0.5, model.zoom)
        guard abs((model.columnWidths[id] ?? 140) - baseWidth) > 0.1 else { return }
        model.columnWidths[id] = baseWidth; model.revision += 1
    }
    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        let r = row + range.lowerBound
        guard let c = Int(tableColumn?.identifier.rawValue ?? "-1"), c >= 0 else { return String(r + 1) }
        let address = GridAddress(row: r, column: c)
        if let table = tableView as? CellGridTable,
           let marked = table.markedDisplayText(for: address) { return marked }
        return address == model.anchor ? model.inputText(address) : model.text(address)
    }
    func tableView(_ tableView: NSTableView, setObjectValue object: Any?, for tableColumn: NSTableColumn?, row: Int) {
        guard let c = Int(tableColumn?.identifier.rawValue ?? "-1"), c >= 0 else { return }
        model.edit([GridAddress(row: row + range.lowerBound, column: c): object as? String ?? ""])
    }
    func tableView(_ tableView: NSTableView, shouldEdit tableColumn: NSTableColumn?, row: Int) -> Bool {
        guard let c = Int(tableColumn?.identifier.rawValue ?? "-1"), c >= 0 else { return false }
        return !model.isBusy
    }
    func tableView(_ tableView: NSTableView, willDisplayCell cell: Any, for tableColumn: NSTableColumn?, row: Int) {
        guard let field = cell as? NSTextFieldCell, let c = Int(tableColumn?.identifier.rawValue ?? "-1") else { return }
        let r = row + range.lowerBound
        field.font = .systemFont(ofSize: 12 * model.zoom)
        let selected = model.rows.contains(r) && (c < 0 || model.columns.contains(c))
        let edited = model.changes[GridAddress(row: r, column: c)] != nil
        let address = GridAddress(row: r, column: c)
        let searchMatch = model.searchMatchSet.contains(address)
        let activeSearchMatch = model.activeSearchAddress == address
        field.drawsBackground = selected || edited || searchMatch || c < 0
        field.backgroundColor = activeSearchMatch ? NSColor.systemYellow.withAlphaComponent(0.62)
            : selected ? NSColor.controlAccentColor.withAlphaComponent(0.22)
            : searchMatch ? NSColor.systemYellow.withAlphaComponent(0.22)
            : edited ? NSColor.systemOrange.withAlphaComponent(0.12) : .controlBackgroundColor
        field.textColor = c < 0 ? .secondaryLabelColor : .labelColor
        // Single-line mode also converts inserted/pasted newlines to spaces.
        // Keep data cells multiline-capable; scrollability and truncation below
        // still control the compact, non-editing presentation.
        field.usesSingleLineMode = c < 0
        field.isScrollable = !model.adaptiveRows || c < 0
        field.wraps = model.adaptiveRows && c >= 0
        field.lineBreakMode = model.adaptiveRows && c >= 0 ? .byWordWrapping : .byTruncatingTail
    }
}

struct GridEditorPane: View {
    @ObservedObject var model: GridEditorModel
    let title: String
    let exportAction: (() -> Void)?
    let showsSelectionBorder: Bool
    @State private var formulaBarDraft = ""
    @State private var formulaBarAnchor = GridAddress(row: 0, column: 0)
    @FocusState private var formulaBarFocused: Bool
    @State private var showsColumnFilterPopover = false
    var body: some View {
        VStack(spacing: 0) {
            // Native macOS Document Header Bar
            HStack(spacing: 10) {
                HStack(spacing: 9) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.accentColor.opacity(0.14))
                        Image(systemName: "tablecells.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(.tint)
                    }
                    .frame(width: 28, height: 28)
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(title)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(model.snapshot?.fileURL.lastPathComponent ?? "选择一张表")
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    TextField("搜索当前表格", text: $model.searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .onSubmit { model.nextSearchMatch() }
                        .help("搜索当前工作表中的单元格内容、公式或计算结果")
                    if !model.searchText.isEmpty {
                        Button { model.searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                        }.buttonStyle(.plain).foregroundStyle(.secondary).help("清除搜索")
                    }
                    if !model.searchSummary.isEmpty {
                        Text(model.searchSummary)
                            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    Divider().frame(height: 12).opacity(0.45)
                    Button { model.previousSearchMatch() } label: {
                        Image(systemName: "chevron.up").font(.system(size: 10.5, weight: .semibold))
                    }.buttonStyle(.plain)
                        .disabled(model.searchMatches.isEmpty || model.isSearching)
                        .help("上一个匹配")
                    Button { model.nextSearchMatch() } label: {
                        Image(systemName: "chevron.down").font(.system(size: 10.5, weight: .semibold))
                    }.buttonStyle(.plain)
                        .disabled(model.searchMatches.isEmpty || model.isSearching)
                        .help("下一个匹配")
                    Button { model.showsReplaceBar.toggle() } label: {
                        Image(systemName: "arrow.2.squarepath")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(model.showsReplaceBar ? Color.accentColor : Color.secondary)
                    }.buttonStyle(.plain)
                        .keyboardShortcut("h", modifiers: .command)
                        .help("查找与替换 (⌘H)")
                }
                .padding(.horizontal, 10).frame(width: 318, height: 28)
                .background(.quaternary.opacity(0.65), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))

                DECTGlassContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                            .dectGlassButton(prominent: false)
                            .controlSize(.small)
                            .disabled(!model.canUndo || model.isBusy)
                            .help("撤销 ⌘Z")
                        Button("保存\(model.hasPendingChanges ? (model.dirtySheetCount > 1 ? "（\(model.dirtySheetCount)表）" : "（待存）") : "")") {
                            commit(); model.save()
                        }
                        .dectGlassButton(prominent: true, tint: model.hasPendingChanges ? .orange : .accentColor)
                        .controlSize(.small)
                        .disabled(!model.hasPendingChanges || model.isBusy)
                        Menu {
                            Button("保存并导表") { commit(); model.save(afterSave: exportAction) }.disabled(exportAction == nil)
                            Button("重新读取") { if let s = model.snapshot { model.load(s.fileURL, sheetPath: s.sheet.archivePath) } }.disabled(model.hasPendingChanges)
                            Divider()
                            Button("外部打开") { if let s = model.snapshot { NSWorkspace.shared.open(s.fileURL) } }
                            Button("在 Finder 中显示") { if let s = model.snapshot { NSWorkspace.shared.activateFileViewerSelecting([s.fileURL]) } }
                        } label: { Image(systemName: "ellipsis.circle") }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .frame(width: 24, height: 24)
                            .disabled(model.isBusy || model.snapshot == nil)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.bar)

            if model.showsReplaceBar, model.snapshot != nil {
                Divider().opacity(0.45)
                HStack(spacing: 8) {
                    Image(systemName: "arrow.2.squarepath")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.tint)
                    TextField("替换为…", text: $model.replaceText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .padding(.horizontal, 10).frame(height: 25)
                        .background(.quaternary.opacity(0.55), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6))
                        .onSubmit { model.replaceCurrentMatch() }
                    Button("替换当前") { commit(); model.replaceCurrentMatch() }
                        .dectGlassButton(prominent: false)
                        .disabled(model.searchMatches.isEmpty || model.isBusy || model.isSearching)
                    Button("全部替换") { commit(); model.replaceAllMatches() }
                        .dectGlassButton(prominent: true)
                        .disabled(model.searchMatches.isEmpty || model.isBusy || model.isSearching)
                    Button { model.showsReplaceBar = false } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 13))
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                }
                .controlSize(.small)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .background(Color.accentColor.opacity(0.05))
            }

            if let snapshot = model.snapshot {
                Divider().opacity(0.45)
                // Apple Numbers-style Sheet Tab Pills
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(snapshot.sheets) { sheet in
                            let selected = sheet == snapshot.sheet
                            let dirty = model.hasDraft(forSheet: sheet.archivePath)
                            Button {
                                commitFormulaBar()
                                model.load(snapshot.fileURL, sheetPath: sheet.archivePath)
                            } label: {
                                HStack(spacing: 5) {
                                    Text(sheet.name)
                                        .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                                        .lineLimit(1)
                                    if dirty {
                                        Circle().fill(Color.orange).frame(width: 6, height: 6)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .frame(height: 24)
                                .foregroundStyle(selected ? Color.accentColor : Color.primary.opacity(0.78))
                                .background {
                                    if selected {
                                        Capsule()
                                            .fill(Color.accentColor.opacity(0.14))
                                            .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.30), lineWidth: 0.75))
                                    } else {
                                        Capsule().fill(Color.primary.opacity(0.045))
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(model.isBusy)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                }
                .dectSoftScrollEdges(.horizontal)
                .background(.bar.opacity(0.65))

                // Formula & Cell Content Bar
                HStack(spacing: 8) {
                    Text(model.selectionLabel)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.tint)
                        .padding(.horizontal, 9)
                        .frame(minWidth: 68, minHeight: 25)
                        .background(Color.accentColor.opacity(0.10), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 0.6))
                    TextField("单元格内容或公式", text: $formulaBarDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12.5))
                        .padding(.horizontal, 9).frame(height: 26)
                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(formulaBarFocused ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.12), lineWidth: formulaBarFocused ? 1.2 : 0.75)
                        )
                        .focused($formulaBarFocused)
                        .onSubmit { commitFormulaBar(); commit() }
                        .onChange(of: formulaBarFocused) { _, focused in
                            if !focused { commitFormulaBar() }
                        }
                        .help("选中公式单元格时显示完整公式；回车或失焦后提交（支持整句单次撤销）")
                        .disabled(model.isBusy)
                    Button { commitFormulaBar(); commit() } label: { Image(systemName: "checkmark") }
                        .dectGlassButton(prominent: false)
                        .controlSize(.small)
                        .help("应用到选中的起始单元格")
                    Button { commitFormulaBar(); commit(); model.showingFullContent = true } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .dectGlassButton(prominent: false)
                    .controlSize(.small)
                    .help("展开查看当前单元格的完整内容")
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
                .background(.bar.opacity(0.65))

                Divider().opacity(0.5)

                // Micro Utility & Zoom Bar
                HStack(spacing: 8) {
                    Menu {
                        Button("一键冻结 Luban 表头（##）") { commit(); model.freezeLubanHeaders() }
                        Divider()
                        Button("指定冻结行、列…") { commit(); model.configureFreeze() }
                        Button("冻结到当前单元格（含当前行列）") {
                            commit()
                            model.frozenRows = min(model.anchor.row + 1, model.rowCount - 1)
                            model.frozenColumns = min(model.anchor.column + 1, model.columnCount - 1)
                            model.revision += 1
                        }
                        Button("取消冻结") { model.frozenRows = 0; model.frozenColumns = 0; model.revision += 1 }
                    } label: {
                        Label(model.frozenRows + model.frozenColumns == 0 ? "冻结" : "冻结 \(model.frozenRows) 行 · \(model.frozenColumns) 列", systemImage: "pin")
                    }
                    Menu("选择") {
                        Button("选中当前整行") { model.selectRows(model.anchor.row, extending: false) }
                        Button("选中当前整列") { model.selectColumns(model.anchor.column, extending: false) }
                        Button("复制当前整行") { model.selectRows(model.anchor.row, extending: false); model.copy() }
                        Button("复制当前整列") { model.selectColumns(model.anchor.column, extending: false); model.copy() }
                    }
                    Menu("排序与筛选") {
                        Button("按 \(GridAddress.columnName(model.anchor.column)) 列升序排序（跳过表头）") {
                            commit(); model.sortColumn(model.anchor.column, ascending: true)
                        }
                        Button("按 \(GridAddress.columnName(model.anchor.column)) 列降序排序（跳过表头）") {
                            commit(); model.sortColumn(model.anchor.column, ascending: false)
                        }
                        Divider()
                        Button("查看 \(GridAddress.columnName(model.anchor.column)) 列高频值筛选…") {
                            commit(); showsColumnFilterPopover = true
                        }
                    }
                    .popover(isPresented: $showsColumnFilterPopover) {
                        let col = model.anchor.column
                        let values = model.columnQuickValues(for: col)
                        VStack(alignment: .leading, spacing: 10) {
                            GlassSheetHeader(
                                title: "\(GridAddress.columnName(col)) 列值分布",
                                subtitle: "点击任意值即可快速筛选定位",
                                symbol: "line.3.horizontal.decrease.circle"
                            )
                            if values.isEmpty {
                                Text("当前列暂无有效数据。").foregroundStyle(.secondary).font(.caption).padding(.vertical, 8)
                            } else {
                                List(values, id: \.value) { item in
                                    Button {
                                        model.searchText = item.value
                                        showsColumnFilterPopover = false
                                    } label: {
                                        HStack {
                                            Text(item.value).lineLimit(1)
                                            Spacer()
                                            GlassStatusPill(text: "\(item.count) 行")
                                        }
                                    }.buttonStyle(.plain)
                                }
                                .listStyle(.inset)
                                .dectSoftScrollEdges(.vertical)
                                .frame(width: 290, height: 260)
                            }
                        }.padding(16)
                    }
                    Button {
                        commit(); model.runHealthCheck()
                    } label: {
                        Label("表格体检", systemImage: "checkmark.shield")
                    }
                    .help("检查重复主键 ID、Luban ##type 类型不匹配和公式错误")
                    .popover(isPresented: $model.showsHealthCheck) {
                        VStack(alignment: .leading, spacing: 12) {
                            GlassSheetHeader(
                                title: "表格体检（\(model.healthIssues.count)）",
                                subtitle: "检查重复主键、Luban 类型与公式异常",
                                symbol: model.healthIssues.isEmpty ? "checkmark.shield.fill" : "exclamationmark.shield.fill",
                                tint: model.healthIssues.isEmpty ? .green : .orange,
                                trailing: AnyView(
                                    Button("重新检查") { model.runHealthCheck() }
                                        .dectGlassButton(prominent: false)
                                        .controlSize(.small)
                                )
                            )
                            if model.healthIssues.isEmpty {
                                Label("未发现重复主键、类型冲突或公式错误", systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .dectGroupedCard(cornerRadius: 10, padding: 12)
                            } else {
                                List(model.healthIssues) { issue in
                                    Button {
                                        model.jumpTo(issue.address)
                                        model.showsHealthCheck = false
                                    } label: {
                                        VStack(alignment: .leading, spacing: 3) {
                                            HStack {
                                                GlassStatusPill(text: issue.kind, color: issue.kind == "重复主键" ? .red : .orange)
                                                Spacer()
                                                Text(issue.address.reference).font(.caption.monospaced()).foregroundStyle(.secondary)
                                            }
                                            Text(issue.detail).font(.caption).lineLimit(2)
                                        }
                                        .padding(.vertical, 2)
                                    }.buttonStyle(.plain)
                                }
                                .listStyle(.inset)
                                .dectSoftScrollEdges(.vertical)
                                .frame(width: 380, height: 280)
                            }
                        }.padding(16)
                    }
                    Menu("自适应") {
                        Button("智能适配行高与列宽") { commit(); model.fitColumns(); model.adaptiveRows = true }
                        Button("仅适配列宽") { commit(); model.fitColumns() }
                        Button(model.adaptiveRows ? "关闭自动换行与行高" : "自动换行与行高") { commit(); model.adaptiveRows.toggle() }
                        Divider()
                        Button("恢复默认行高、列宽") { commit(); model.resetCellLayout() }
                    }.help("列宽 120～360，行高最多 96；超长内容可在内容栏右侧展开查看")
                    Spacer()
                    HStack(spacing: 4) {
                        Button { commit(); model.setZoom(model.zoom - 0.1) } label: {
                            Image(systemName: "minus").font(.system(size: 10, weight: .bold))
                                .frame(width: 20, height: 20)
                        }.buttonStyle(.plain)
                        Button { commit(); model.setZoom(1) } label: {
                            Text("\(Int((model.zoom * 100).rounded()))%")
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .frame(width: 38, height: 20)
                        }
                        .buttonStyle(.plain)
                        .help("点击恢复 100% 缩放")
                        Button { commit(); model.setZoom(model.zoom + 0.1) } label: {
                            Image(systemName: "plus").font(.system(size: 10, weight: .bold))
                                .frame(width: 20, height: 20)
                        }.buttonStyle(.plain)
                    }
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.quaternary.opacity(0.55), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.6))
                }
                .controlSize(.small)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(.bar.opacity(0.35))

                Divider().opacity(0.45)
                CellGrid(model: model)
                Divider().opacity(0.45)

                // Compact Status & Clipboard Strip
                HStack(spacing: 10) {
                    GlassStatusPill(text: "\(snapshot.rowCount) 行 · \(snapshot.columnCount) 列", symbol: "grid")
                    Text("拖动选区右下角小方块可填充")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("复制选区") { model.copy() }
                        .dectGlassButton(prominent: false)
                        .help("拖选或 Shift 点击选择范围 · ⌘C")
                    Button("粘贴") { model.paste() }
                        .dectGlassButton(prominent: false)
                        .disabled(model.isBusy)
                        .help("从选区左上角粘贴 · ⌘V")
                }
                .controlSize(.small)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.bar)
            } else if model.isBusy {
                Spacer(); ProgressView("正在读取表格…"); Spacer()
            } else {
                ContentUnavailableView("选择一张表", systemImage: "tablecells", description: Text("从左侧选择表格，或打开另一项目的同名表并排编辑。"))
            }
            if let message = model.message {
                Divider().opacity(0.4)
                HStack(spacing: 6) {
                    Image(systemName: model.isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(model.isError ? Color.red : Color.secondary)
                    Text(message)
                        .font(.system(size: 11.5))
                        .foregroundStyle(model.isError ? Color.red : Color.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(model.isError ? Color.red.opacity(0.08) : Color.clear)
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .sheet(isPresented: $model.showingFullContent) {
            VStack(alignment: .leading, spacing: 14) {
                GlassSheetHeader(
                    title: "完整内容 · \(model.anchor.reference)",
                    subtitle: "只读视图 · 公式单元格展示原始公式",
                    symbol: "doc.text.magnifyingglass",
                    trailing: AnyView(
                        HStack(spacing: 8) {
                            Button("复制内容") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(model.inputText(model.anchor), forType: .string)
                            }
                            .dectGlassButton(prominent: false)
                            Button("关闭") { model.showingFullContent = false }
                                .dectGlassButton(prominent: true)
                                .keyboardShortcut(.cancelAction)
                        }
                    )
                )
                ScrollView {
                    Text(model.inputText(model.anchor).isEmpty ? "（空单元格）" : model.inputText(model.anchor))
                        .font(.system(size: 13, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .dectSoftScrollEdges(.vertical)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .dectGroupedCard(cornerRadius: 10, padding: 14)
                Text("修改内容请使用单元格编辑或上方内容栏。")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(22).frame(minWidth: 520, idealWidth: 680, minHeight: 360, idealHeight: 480)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .overlay {
            if showsSelectionBorder {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .onAppear { syncFormulaBar() }
        .onChange(of: model.anchor) { _, _ in
            if formulaBarFocused { commitFormulaBar() }
            syncFormulaBar()
        }
        .onChange(of: model.revision) { _, _ in
            if !formulaBarFocused { syncFormulaBar() }
        }
        .onChange(of: model.selectionRevision) { _, _ in
            if !formulaBarFocused { syncFormulaBar() }
        }
        .onChange(of: model.searchText) { _, _ in model.refreshSearch() }
    }
    private func syncFormulaBar() {
        formulaBarAnchor = model.anchor
        formulaBarDraft = model.inputText(model.anchor)
    }
    private func commitFormulaBar() {
        if model.inputText(formulaBarAnchor) != formulaBarDraft {
            model.edit([formulaBarAnchor: formulaBarDraft])
        }
    }
    private func commit() {
        commitFormulaBar()
        NSApp.keyWindow?.makeFirstResponder(nil)
    }
}
