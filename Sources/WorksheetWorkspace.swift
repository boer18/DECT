import AppKit
import Combine
import CoreText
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
    var formatting: GridSheetFormatting = .empty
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
        let formatting: GridSheetFormatting
    }

    private let sharedStrings: [String]
    private let includeFormulaXML: Bool
    private var cells: [GridAddress: GridCell] = [:]
    private var maxRow = 0
    private var maxColumn = 0
    private var cachedTextBytes = 0
    private var formatting = GridSheetFormatting()

    private var inSheetData = false
    private var currentAddress: GridAddress?
    private var currentType = "n"
    private var currentStyleIndex: Int?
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
            cachedTextBytes: delegate.cachedTextBytes,
            formatting: delegate.formatting
        )
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        switch localXMLName(name) {
        case "pane":
            let state = attributeDict["state"] ?? ""
            if state == "frozen" || state == "frozenSplit" {
                if let x = attributeDict["xSplit"].flatMap(Double.init) {
                    formatting.frozenColumns = max(0, Int(x.rounded()))
                }
                if let y = attributeDict["ySplit"].flatMap(Double.init) {
                    formatting.frozenRows = max(0, Int(y.rounded()))
                }
            }
        case "col":
            if let lo = attributeDict["min"].flatMap(Int.init),
               let hi = attributeDict["max"].flatMap(Int.init),
               lo >= 1, hi >= lo {
                let cappedHi = min(hi, 512)
                if lo <= cappedHi {
                    let styleIdx = attributeDict["style"].flatMap(Int.init)
                    let widthVal: CGFloat? = {
                        guard attributeDict["hidden"] != "1" else { return 65 }
                        guard let raw = attributeDict["width"].flatMap(Double.init), raw > 0 else { return nil }
                        return CGFloat(min(360, max(72, (raw * 8.0 + 16).rounded())))
                    }()
                    for col1 in lo...cappedHi {
                        let c0 = col1 - 1
                        if let w = widthVal { formatting.columnWidthsPt[c0] = w }
                        if let s = styleIdx, s > 0 { formatting.columnStyleIndices[c0] = s }
                    }
                }
            }
        case "sheetData":
            inSheetData = true
        case "row" where inSheetData:
            if let r1 = attributeDict["r"].flatMap(Int.init), r1 >= 1 {
                let r0 = r1 - 1
                if let s = attributeDict["s"].flatMap(Int.init), s > 0 {
                    formatting.rowStyleIndices[r0] = s
                }
                if attributeDict["customHeight"] == "1", let ht = attributeDict["ht"].flatMap(Double.init), ht > 10 {
                    formatting.rowHeightsPt[r0] = CGFloat(min(96, max(24, (ht * 1.28).rounded())))
                }
            }
        case "c" where inSheetData:
            if let reference = attributeDict["r"], let address = GridAddress(reference) {
                currentAddress = address
                currentType = attributeDict["t"] ?? "n"
                currentStyleIndex = attributeDict["s"].flatMap(Int.init)
                if let s = currentStyleIndex, s > 0 {
                    formatting.cellStyleIndices[address] = s
                }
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
                currentStyleIndex = nil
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
        case "mergeCell":
            if let ref = attributeDict["ref"] {
                let parts = ref.split(separator: ":")
                if parts.count == 2, let a = GridAddress(String(parts[0])), let b = GridAddress(String(parts[1])) {
                    let region = GridMergeRegion(
                        startRow: min(a.row, b.row),
                        endRow: max(a.row, b.row),
                        startColumn: min(a.column, b.column),
                        endColumn: max(a.column, b.column)
                    )
                    if region.endRow > region.startRow || region.endColumn > region.startColumn {
                        let idx = formatting.merges.count
                        formatting.merges.append(region)
                        if (region.endRow - region.startRow + 1) * (region.endColumn - region.startColumn + 1) <= 256 {
                            for r in region.startRow...region.endRow {
                                for c in region.startColumn...region.endColumn {
                                    formatting.mergeByCell[GridAddress(row: r, column: c)] = idx
                                }
                            }
                        }
                    }
                }
            }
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
        let themeColors = XLSXStyleParser.parseThemeColors(try? entry("xl/theme/theme1.xml", in: file))
        let resolvedStyles = XLSXStyleParser.parseStyles(try? entry("xl/styles.xml", in: file), themeRGB: themeColors)
        let sheetData = try entry(sheet.archivePath, in: file)
        let parsed = try SheetCellsParser.parse(sheetData, sharedStrings: shared)
        guard try fingerprint(file) == before else { throw WorkspaceError(message: "读取期间文件发生变化，请重新读取。") }
        var sheetFormatting = parsed.formatting
        sheetFormatting.styles = resolvedStyles
        let rowCount = parsed.maxRow + 1, columnCount = parsed.maxColumn + 1
        let estimatedCacheBytes = 1_048_576 + parsed.cells.count * 128 + parsed.cachedTextBytes
            + columnCount * 2_048 + min(rowCount, 1_048_576) * 16
        return GridSnapshot(fileURL: file, fingerprint: before, sheets: sheets, sheet: sheet, cells: parsed.cells,
                            rowCount: rowCount, columnCount: columnCount,
                            estimatedCacheBytes: estimatedCacheBytes,
                            formatting: sheetFormatting)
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
                estimatedCacheBytes: validated.estimatedCacheBytes,
                formatting: validated.formatting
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

enum LubanRowRole: UInt8, Equatable {
    case normal = 0
    case varHeader = 1
    case typeHeader = 2
    case commentRow = 3
}

struct GridSelectionStats: Equatable {
    let cellCount: Int
    let nonEmptyCount: Int
    let numericCount: Int
    let sum: Double
    let minVal: Double
    let maxVal: Double

    var average: Double { numericCount > 0 ? sum / Double(numericCount) : 0 }

    static func fmt(_ v: Double) -> String {
        if abs(v.rounded() - v) < 0.000_001 && abs(v) < 1e14 {
            let f = NumberFormatter()
            f.numberStyle = .decimal
            f.maximumFractionDigits = 0
            return f.string(from: NSNumber(value: v)) ?? String(format: "%.0f", v)
        }
        return String(format: "%.2f", v)
    }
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
    @Published var snapshot: GridSnapshot? { didSet { rowHeights.removeAll(); invalidateLubanSemanticCache() } }
    @Published var changes: [GridAddress: String] = [:] { didSet { rowHeights.removeAll(); invalidateLubanSemanticCache() } }
    @Published var insertions: [GridInsertOperation] = [] { didSet { rowHeights.removeAll(); invalidateLubanSemanticCache() } }
    @Published private(set) var sheetDrafts: [String: SheetPendingDraft] = [:]

    // Selection coordinates avoid firing @Published on every 120Hz drag pixel!
    // AppKit repaints synchronously via onFastSelectionChange; SwiftUI formula/stats bar updates via throttled uiSelectionTick.
    var anchor = GridAddress(row: 0, column: 0)
    var extent = GridAddress(row: 0, column: 0)
    var isDraggingSelection = false
    @Published private(set) var uiSelectionTick = 0
    private var lastUITickTime: CFAbsoluteTime = 0
    private var pendingUITickWork: DispatchWorkItem?
    var onFastSelectionChange: ((ClosedRange<Int>, ClosedRange<Int>, GridAddress) -> Void)?
    var onFastCellReload: ((Set<GridAddress>) -> Void)?

    @Published var isBusy = false
    @Published var message: String?
    @Published var isError = false
    static let maxColumns = 2_048
    @Published var revision = 0
    var selectionRevision = 0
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
    @Published var showsFormatting: Bool = true { didSet { revision += 1 } }
    @Published var highlightActiveRow: Bool = true { didSet { onFastSelectionChange?(rows, columns, anchor) } }
    @Published var focusSearchTrigger: Int = 0
    var copiedRange: (rows: ClosedRange<Int>, columns: ClosedRange<Int>)?
    var fillPreviewTarget: GridAddress?
    private var searchGeneration = 0
    private var searchDebounce: DispatchWorkItem?
    private(set) var searchMatchSet = Set<GridAddress>()
    private(set) var searchRequest = 0
    private var pendingExternalTarget: ExternalTableTarget?
    private var suppressNextSearchTextRefresh = false

    // O(1) Cached Luban Semantic Map (rebuilt lazily once per revision)
    private var cachedLubanRoles: [Int: LubanRowRole]?
    private var cachedLubanCommentCols: Set<Int>?
    private func invalidateLubanSemanticCache() {
        cachedLubanRoles = nil
        cachedLubanCommentCols = nil
    }
    private func ensureLubanCache() {
        guard cachedLubanRoles == nil else { return }
        var roles: [Int: LubanRowRole] = [:]
        var commentCols = Set<Int>()
        guard snapshot != nil else {
            cachedLubanRoles = roles
            cachedLubanCommentCols = commentCols
            return
        }
        let headerLimit = min(12, usedRowCount)
        var varRow: Int?
        for r in 0..<headerLimit {
            let tag = text(GridAddress(row: r, column: 0)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if tag == "##var" {
                roles[r] = .varHeader
                varRow = r
            } else if tag == "##type" {
                roles[r] = .typeHeader
            } else if tag.hasPrefix("#") {
                roles[r] = .commentRow
            }
        }
        if let vr = varRow {
            for c in 1..<min(usedColumnCount, 256) {
                let colName = text(GridAddress(row: vr, column: c)).trimmingCharacters(in: .whitespacesAndNewlines)
                if colName.isEmpty || colName.hasPrefix("#") {
                    commentCols.insert(c)
                }
            }
        }
        // Check data rows starting with # comment marker in column A
        let scanLimit = min(usedRowCount, 5_000)
        for r in headerLimit..<scanLimit {
            if let ch = text(GridAddress(row: r, column: 0)).first, ch == "#" {
                roles[r] = .commentRow
            }
        }
        cachedLubanRoles = roles
        cachedLubanCommentCols = commentCols
    }
    func lubanRowRole(_ row: Int) -> LubanRowRole {
        ensureLubanCache()
        return cachedLubanRoles?[row] ?? .normal
    }
    func isLubanCommentColumn(_ column: Int) -> Bool {
        ensureLubanCache()
        return cachedLubanCommentCols?.contains(column) == true
    }

    func resolvedCellStyleIndex(_ address: GridAddress) -> Int {
        guard showsFormatting, let snapshot else { return -1 }
        guard let src = sourceAddress(address) else { return -1 }
        return snapshot.formatting.resolvedStyleIndex(for: src)
    }

    func resolvedCellStyle(_ address: GridAddress) -> GridCellStyle? {
        guard showsFormatting, let snapshot else { return nil }
        guard let src = sourceAddress(address) else { return nil }
        return snapshot.formatting.resolvedStyle(for: src)
    }

    func formattedDisplayText(_ address: GridAddress) -> String {
        let raw = text(address)
        guard showsFormatting, !raw.isEmpty, changes[address] == nil,
              let style = resolvedCellStyle(address),
              (style.numFmtId != 0 || style.numFmtCode != nil) else {
            return raw
        }
        return XLSXStyleParser.formatNumericDisplay(raw, numFmtId: style.numFmtId, formatCode: style.numFmtCode)
    }

    func notifySelectionUpdated(oldRows: ClosedRange<Int>, oldCols: ClosedRange<Int>, oldAnchor: GridAddress) {
        selectionRevision += 1
        onFastSelectionChange?(oldRows, oldCols, oldAnchor)
        if isDraggingSelection {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastUITickTime >= 0.045 {
                lastUITickTime = now
                uiSelectionTick &+= 1
            } else if pendingUITickWork == nil {
                let work = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.pendingUITickWork = nil
                    self.lastUITickTime = CFAbsoluteTimeGetCurrent()
                    self.uiSelectionTick &+= 1
                }
                pendingUITickWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.045, execute: work)
            }
        } else {
            pendingUITickWork?.cancel()
            pendingUITickWork = nil
            lastUITickTime = CFAbsoluteTimeGetCurrent()
            uiSelectionTick &+= 1
        }
    }

    var selectionStats: GridSelectionStats? {
        let rRange = rows
        let cRange = columns
        let total = rRange.count * cRange.count
        guard total > 1, snapshot != nil else { return nil }
        // Cap live scan to 6,000 cells so even selecting 50,000 cells stays 0ms!
        let maxScan = 6_000
        var scanned = 0
        var nonEmpty = 0
        var numCount = 0
        var sum = 0.0
        var minV = Double.greatestFiniteMagnitude
        var maxV = -Double.greatestFiniteMagnitude
        outer: for r in rRange {
            for c in cRange {
                scanned += 1
                if scanned > maxScan { break outer }
                let s = text(GridAddress(row: r, column: c)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !s.isEmpty else { continue }
                nonEmpty += 1
                let cleaned = s.hasSuffix("%") ? String(s.dropLast()) : s.replacingOccurrences(of: ",", with: "")
                if let val = Double(cleaned), val.isFinite {
                    let actual = s.hasSuffix("%") ? val / 100.0 : val
                    numCount += 1
                    sum += actual
                    if actual < minV { minV = actual }
                    if actual > maxV { maxV = actual }
                }
            }
        }
        guard nonEmpty > 0 else { return nil }
        return GridSelectionStats(
            cellCount: min(total, maxScan),
            nonEmptyCount: nonEmpty,
            numericCount: numCount,
            sum: sum,
            minVal: numCount > 0 ? minV : 0,
            maxVal: numCount > 0 ? maxV : 0
        )
    }

    func setZoom(_ value: CGFloat) {
        let clamped = min(2.5, max(0.5, value))
        guard abs(clamped - zoom) > 0.002 else { return }
        zoom = clamped
        revision += 1
    }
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
                attributes: [.font: NSFont.systemFont(ofSize: 13.5)])
            height = min(96, max(height, ceil(size.height) + 8))
            if height == 96 { break }
        }
        rowHeights[row] = height
        return height
    }
    func autoFitColumn(_ column: Int) {
        guard column >= 0, column < columnCount else { return }
        let count = usedRowCount
        let sample = Set(Array(0..<min(20, count)) + (0..<min(300, count)).map { $0 * max(1, count - 1) / max(1, min(300, count) - 1) }).sorted()
        var maxW: CGFloat = 72
        for row in sample {
            let addr = GridAddress(row: row, column: column)
            let value = String(formattedDisplayText(addr).prefix(256))
            guard !value.isEmpty else { continue }
            let style = resolvedCellStyle(addr)
            let font = ProSpreadsheetTextFieldCell.resolveCachedFont(
                name: style?.fontName,
                size: style?.fontSize ?? 13.5,
                bold: (style?.bold ?? false) || row < 4,
                italic: style?.italic ?? false,
                monospaced: lubanRowRole(row) == .typeHeader
            ).font
            let w = value.components(separatedBy: .newlines).map {
                ($0 as NSString).size(withAttributes: [.font: font]).width
            }.max() ?? 0
            maxW = max(maxW, ceil(w) + 22)
        }
        columnWidths[column] = min(440, max(72, maxW))
        revision += 1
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
                    ($0 as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13.5)]).width
                }.max() ?? 0
                measured.append(width + 18)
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
        let oldR = rows, oldC = columns, oldA = anchor
        let start = extending && axisSelection == "row" ? anchor.row : row
        anchor = GridAddress(row: start, column: 0)
        extent = GridAddress(row: max(0, min(rowCount - 1, row)), column: usedColumnCount - 1)
        axisSelection = "row"
        notifySelectionUpdated(oldRows: oldR, oldCols: oldC, oldAnchor: oldA)
    }
    func selectColumns(_ column: Int, extending: Bool) {
        let oldR = rows, oldC = columns, oldA = anchor
        let start = extending && axisSelection == "column" ? anchor.column : column
        anchor = GridAddress(row: 0, column: start)
        extent = GridAddress(row: usedRowCount - 1, column: max(0, min(columnCount - 1, column)))
        axisSelection = "column"
        notifySelectionUpdated(oldRows: oldR, oldCols: oldC, oldAnchor: oldA)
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
        if suppressNextSearchTextRefresh {
            suppressNextSearchTextRefresh = false
            return
        }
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
        let oldR = rows, oldC = columns, oldA = anchor
        let clamped = GridAddress(
            row: max(0, min(rowCount - 1, address.row)),
            column: max(0, min(columnCount - 1, address.column))
        )
        anchor = clamped
        extent = clamped
        axisSelection = nil
        pendingRevealAddress = clamped
        searchRequest += 1
        notifySelectionUpdated(oldRows: oldR, oldCols: oldC, oldAnchor: oldA)
    }

    /// Applies an external `dect://open` locate request (`sheet`, `row`/`col`, and/or `key`).
    /// Defers cleanly while the workbook is still loading and supports cross-sheet fallback.
    func applyExternalTarget(_ target: ExternalTableTarget) {
        guard target.hasNavigationIntent else { return }
        if isBusy || snapshot == nil {
            pendingExternalTarget = target
            return
        }
        guard let snapshot else { return }

        // 1. Switch to explicitly requested sheet first (case-insensitive)
        if !target.sheetResolved, let requestedSheet = target.sheetName, !requestedSheet.isEmpty {
            if snapshot.sheet.name.caseInsensitiveCompare(requestedSheet) != .orderedSame {
                if let matchedSheet = snapshot.sheets.first(where: { $0.name.caseInsensitiveCompare(requestedSheet) == .orderedSame }) {
                    var next = target
                    next.sheetResolved = true
                    pendingExternalTarget = next
                    load(snapshot.fileURL, sheetPath: matchedSheet.archivePath)
                    return
                } else {
                    message = "未找到名为「\(requestedSheet)」的工作表，已在当前工作表「\(snapshot.sheet.name)」中定位。"
                    isError = false
                }
            }
        }

        // 2. Locate by keyword (`key`), prioritizing exact match in key columns (A/B) -> exact anywhere -> contains
        if let rawKey = target.key?.trimmingCharacters(in: .whitespacesAndNewlines), !rawKey.isEmpty {
            let matches = prioritizedKeyMatches(for: rawKey)
            if !matches.isEmpty {
                searchGeneration += 1
                searchDebounce?.cancel()
                if searchText != rawKey {
                    suppressNextSearchTextRefresh = true
                    searchText = rawKey
                }
                searchMatches = matches
                searchMatchSet = Set(matches)
                activeSearchIndex = 0
                isSearching = false
                let targetAddr: GridAddress
                if let r = target.row {
                    let rr = max(0, min(rowCount - 1, r - 1))
                    let cc = max(0, min(columnCount - 1, (target.col ?? 1) - 1))
                    targetAddr = GridAddress(row: rr, column: cc)
                } else {
                    targetAddr = matches[0]
                }
                anchor = targetAddr
                extent = targetAddr
                axisSelection = nil
                pendingRevealAddress = targetAddr
                searchRequest += 1
                revision += 1
                message = "已定位「\(rawKey)」(\(snapshot.sheet.name)!\(targetAddr.reference)，共 \(matches.count) 处匹配)"
                isError = false
                return
            }

            // Cross-sheet automatic fallback when no explicit sheet was pinned
            let otherSheets = snapshot.sheets.filter { $0.archivePath != snapshot.sheet.archivePath }
            if target.sheetName == nil && !target.searchedAllSheets && !otherSheets.isEmpty {
                let fileURL = snapshot.fileURL
                let currentGen = searchGeneration + 1
                searchGeneration = currentGen
                isSearching = true
                if searchText != rawKey {
                    suppressNextSearchTextRefresh = true
                    searchText = rawKey
                }
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    var bestSheet: GridSheet?
                    var bestRank = Int.max
                    for sheet in otherSheets {
                        guard let snap = try? GridWorkbookIO.read(fileURL, sheetPath: sheet.archivePath) else { continue }
                        let rank = Self.bestMatchRank(for: rawKey, in: snap.cells)
                        if rank < bestRank {
                            bestRank = rank
                            bestSheet = sheet
                            if rank == 0 { break }
                        }
                    }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.searchGeneration == currentGen else { return }
                        self.isSearching = false
                        if let hitSheet = bestSheet {
                            var next = target
                            next.sheetResolved = true
                            next.searchedAllSheets = true
                            self.pendingExternalTarget = next
                            self.load(fileURL, sheetPath: hitSheet.archivePath)
                        } else {
                            self.searchMatches = []
                            self.searchMatchSet = []
                            self.activeSearchIndex = -1
                            self.revision += 1
                            self.message = "未在工作簿中找到「\(rawKey)」"
                            self.isError = true
                            if let r = target.row {
                                let rr = max(0, min(self.rowCount - 1, r - 1))
                                let cc = max(0, min(self.columnCount - 1, (target.col ?? 1) - 1))
                                self.jumpTo(GridAddress(row: rr, column: cc))
                            }
                        }
                    }
                }
                return
            }

            // No match anywhere on this sheet
            searchGeneration += 1
            searchDebounce?.cancel()
            if searchText != rawKey {
                suppressNextSearchTextRefresh = true
                searchText = rawKey
            }
            searchMatches = []
            searchMatchSet = []
            activeSearchIndex = -1
            isSearching = false
            revision += 1
            message = "未在工作表「\(snapshot.sheet.name)」中找到「\(rawKey)」"
            isError = true
        }

        // 3. Explicit row/col positioning
        if let r = target.row {
            let rr = max(0, min(rowCount - 1, r - 1))
            let cc = max(0, min(columnCount - 1, (target.col ?? 1) - 1))
            jumpTo(GridAddress(row: rr, column: cc))
            if target.key == nil {
                message = "已定位到 \(snapshot.sheet.name)!\(GridAddress(row: rr, column: cc).reference)"
                isError = false
            }
        }
    }

    private func prioritizedKeyMatches(for query: String) -> [GridAddress] {
        guard let snapshot else { return [] }
        let entries = Self.buildSearchEntries(cells: snapshot.cells, changes: changes, insertions: insertions)
        var exactKeyCol: [GridAddress] = []
        var exactAny: [GridAddress] = []
        var containsKeyCol: [GridAddress] = []
        var containsAny: [GridAddress] = []

        for entry in entries {
            let trimmed = entry.searchableText.trimmingCharacters(in: .whitespacesAndNewlines)
            let isExact = trimmed.caseInsensitiveCompare(query) == .orderedSame
                || trimmed.split(separator: "\n").contains(where: { String($0).trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(query) == .orderedSame })
            if isExact {
                if entry.address.column <= 1 { exactKeyCol.append(entry.address) }
                else { exactAny.append(entry.address) }
            } else if entry.searchableText.localizedCaseInsensitiveContains(query) {
                if entry.address.column <= 1 { containsKeyCol.append(entry.address) }
                else { containsAny.append(entry.address) }
            }
        }
        let sortOrder: (GridAddress, GridAddress) -> Bool = { ($0.row, $0.column) < ($1.row, $1.column) }
        exactKeyCol.sort(by: sortOrder)
        exactAny.sort(by: sortOrder)
        containsKeyCol.sort(by: sortOrder)
        containsAny.sort(by: sortOrder)
        return exactKeyCol + exactAny + containsKeyCol + containsAny
    }

    nonisolated private static func bestMatchRank(for query: String, in cells: [GridAddress: GridCell]) -> Int {
        var best = Int.max
        for (addr, cell) in cells {
            let trimmed = cell.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.caseInsensitiveCompare(query) == .orderedSame {
                let rank = addr.column <= 1 ? 0 : 1
                if rank < best { best = rank }
                if best == 0 { return 0 }
            } else if cell.text.localizedCaseInsensitiveContains(query) || (cell.formulaText?.localizedCaseInsensitiveContains(query) == true) {
                let rank = addr.column <= 1 ? 2 : 3
                if rank < best { best = rank }
            }
        }
        return best
    }

    @discardableResult
    func parseAndJump(to query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return false }
        if let addr = GridAddress(trimmed) {
            jumpTo(addr)
            return true
        }
        if let rowNum = Int(trimmed), rowNum >= 1 {
            jumpTo(GridAddress(row: rowNum - 1, column: anchor.column))
            return true
        }
        return false
    }

    func selectAllDataOrSheet() {
        let oldR = rows, oldC = columns, oldA = anchor
        let dataMaxR = max(0, usedRowCount - 1)
        let dataMaxC = max(0, usedColumnCount - 1)
        if anchor == GridAddress(row: 0, column: 0) && extent == GridAddress(row: dataMaxR, column: dataMaxC) {
            extent = GridAddress(row: max(0, rowCount - 1), column: max(0, columnCount - 1))
        } else {
            anchor = GridAddress(row: 0, column: 0)
            extent = GridAddress(row: dataMaxR, column: dataMaxC)
        }
        axisSelection = nil
        notifySelectionUpdated(oldRows: oldR, oldCols: oldC, oldAnchor: oldA)
    }

    func jumpToEdge(dRow: Int, dCol: Int, extending: Bool) {
        let maxR = max(0, usedRowCount - 1)
        let maxC = max(0, usedColumnCount - 1)
        var curR = extent.row
        var curC = extent.column
        func hasVal(_ r: Int, _ c: Int) -> Bool {
            !text(GridAddress(row: r, column: c)).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let nextR = curR + dRow
        let nextC = curC + dCol
        if nextR >= 0, nextR <= maxR, nextC >= 0, nextC <= maxC {
            if hasVal(curR, curC) && hasVal(nextR, nextC) {
                while curR + dRow >= 0 && curR + dRow <= maxR && curC + dCol >= 0 && curC + dCol <= maxC && hasVal(curR + dRow, curC + dCol) {
                    curR += dRow; curC += dCol
                }
            } else {
                curR += dRow; curC += dCol
                while curR + dRow >= 0 && curR + dRow <= maxR && curC + dCol >= 0 && curC + dCol <= maxC && !hasVal(curR, curC) {
                    curR += dRow; curC += dCol
                }
            }
        } else if dRow < 0 { curR = 0 }
        else if dRow > 0 { curR = maxR }
        else if dCol < 0 { curC = 0 }
        else if dCol > 0 { curC = maxC }

        select(row: curR, column: curC, extending: extending)
        pendingRevealAddress = extent
        searchRequest += 1
    }

    func fillDownSelection() {
        guard !isBusy, snapshot != nil else { return }
        let rRange = rows, cRange = columns
        if rRange.count >= 2 {
            var updates: [GridAddress: String] = [:], formulas: Set<GridAddress> = []
            for c in cRange {
                let src = GridAddress(row: rRange.lowerBound, column: c)
                let srcText = inputText(src)
                let srcFormula = isFormula(src)
                for r in (rRange.lowerBound + 1)...rRange.upperBound {
                    let dst = GridAddress(row: r, column: c)
                    if srcFormula, let body = GridWorkbookIO.formulaBody(srcText) {
                        updates[dst] = Self.shiftedFormula("=\(body)", rowDelta: r - src.row, columnDelta: 0)
                        formulas.insert(dst)
                    } else {
                        updates[dst] = srcText
                    }
                }
            }
            edit(updates, formulaAddresses: formulas)
            message = "已向下填充 \(rRange.count - 1) 行 × \(cRange.count) 列"; isError = false
        } else if rRange.lowerBound > 0 {
            var updates: [GridAddress: String] = [:], formulas: Set<GridAddress> = []
            for c in cRange {
                let above = GridAddress(row: rRange.lowerBound - 1, column: c)
                let dst = GridAddress(row: rRange.lowerBound, column: c)
                let srcText = inputText(above)
                if isFormula(above), let body = GridWorkbookIO.formulaBody(srcText) {
                    updates[dst] = Self.shiftedFormula("=\(body)", rowDelta: 1, columnDelta: 0)
                    formulas.insert(dst)
                } else {
                    updates[dst] = srcText
                }
            }
            edit(updates, formulaAddresses: formulas)
            message = "已复制上一行内容 (⌘D)"; isError = false
        }
    }

    func fillRightSelection() {
        guard !isBusy, snapshot != nil else { return }
        let rRange = rows, cRange = columns
        if cRange.count >= 2 {
            var updates: [GridAddress: String] = [:], formulas: Set<GridAddress> = []
            for r in rRange {
                let src = GridAddress(row: r, column: cRange.lowerBound)
                let srcText = inputText(src)
                let srcFormula = isFormula(src)
                for c in (cRange.lowerBound + 1)...cRange.upperBound {
                    let dst = GridAddress(row: r, column: c)
                    if srcFormula, let body = GridWorkbookIO.formulaBody(srcText) {
                        updates[dst] = Self.shiftedFormula("=\(body)", rowDelta: 0, columnDelta: c - src.column)
                        formulas.insert(dst)
                    } else {
                        updates[dst] = srcText
                    }
                }
            }
            edit(updates, formulaAddresses: formulas)
            message = "已向右填充 \(rRange.count) 行 × \(cRange.count - 1) 列"; isError = false
        } else if cRange.lowerBound > 0 {
            var updates: [GridAddress: String] = [:], formulas: Set<GridAddress> = []
            for r in rRange {
                let left = GridAddress(row: r, column: cRange.lowerBound - 1)
                let dst = GridAddress(row: r, column: cRange.lowerBound)
                let srcText = inputText(left)
                if isFormula(left), let body = GridWorkbookIO.formulaBody(srcText) {
                    updates[dst] = Self.shiftedFormula("=\(body)", rowDelta: 0, columnDelta: 1)
                    formulas.insert(dst)
                } else {
                    updates[dst] = srcText
                }
            }
            edit(updates, formulaAddresses: formulas)
            message = "已复制左侧列内容 (⌘R)"; isError = false
        }
    }

    func duplicateRowBelow(_ row: Int) {
        guard !isBusy, snapshot != nil, row >= 0, row < rowCount - 1 else { return }
        let cols = usedColumnCount
        var copiedValues: [(Int, String, Bool)] = []
        for c in 0..<cols {
            let addr = GridAddress(row: row, column: c)
            copiedValues.append((c, inputText(addr), isFormula(addr)))
        }
        insert(axis: .rows, at: row + 1, count: 1)
        var updates: [GridAddress: String] = [:], formulas: Set<GridAddress> = []
        for (c, val, wasFormula) in copiedValues where !val.isEmpty {
            let dst = GridAddress(row: row + 1, column: c)
            if wasFormula, let body = GridWorkbookIO.formulaBody(val) {
                updates[dst] = Self.shiftedFormula("=\(body)", rowDelta: 1, columnDelta: 0)
                formulas.insert(dst)
            } else {
                updates[dst] = val
            }
        }
        if !updates.isEmpty {
            // Merge into the same undo step as the row insertion so a single ⌘Z undoes the whole clone!
            for (address, value) in updates {
                changes[address] = value
                if formulas.contains(address) { formulaAddresses.insert(address) }
            }
            revision += 1
        }
        selectRows(row + 1, extending: false)
        message = "已克隆第 \(row + 1) 行到第 \(row + 2) 行（单次 ⌘Z 可完整撤销）"; isError = false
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
        if insertions.isEmpty { return address }
        return GridWorkbookIO.addressBeforeOperations(address, operations: insertions)
    }
    private func displayAddress(_ address: GridAddress) -> GridAddress? {
        if insertions.isEmpty { return address }
        return GridWorkbookIO.addressAfterOperations(address, operations: insertions)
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
                    // Apply Excel worksheet's saved column widths & frozen panes automatically!
                    self.columnWidths = value.formatting.columnWidthsPt
                    self.frozenRows = min(value.formatting.frozenRows, max(0, self.rowCount - 1))
                    self.frozenColumns = min(value.formatting.frozenColumns, max(0, self.columnCount - 1))
                    self.copiedRange = nil
                    self.lastFill = nil; self.fillPreviewTarget = nil
                    self.observedStamp = Self.stamp(value.fileURL)
                    self.anchor = GridAddress(row: 0, column: 0); self.extent = self.anchor
                    self.selectionRevision += 1; self.uiSelectionTick &+= 1; self.revision += 1
                    if let pending = self.pendingExternalTarget {
                        self.pendingExternalTarget = nil
                        self.applyExternalTarget(pending)
                    } else {
                        self.refreshSearch()
                    }
                case .failure(let error): self.message = error.localizedDescription; self.isError = true
                }
            }
        }
    }
    func select(row: Int, column: Int, extending: Bool) {
        let oldR = rows, oldC = columns, oldA = anchor
        axisSelection = nil
        lastFill = nil; fillPreviewTarget = nil
        let address = GridAddress(row: max(0, min(rowCount - 1, row)), column: max(0, min(columnCount - 1, column)))
        if !extending { anchor = address }
        extent = address
        guard anchor != oldA || extent != GridAddress(row: oldR.upperBound == anchor.row ? oldR.lowerBound : oldR.upperBound, column: oldC.upperBound) || rows != oldR || columns != oldC else {
            return
        }
        notifySelectionUpdated(oldRows: oldR, oldCols: oldC, oldAnchor: oldA)
    }
    func edit(_ updates: [GridAddress: String], formulaAddresses newFormulaAddresses: Set<GridAddress> = []) {
        guard !isBusy, snapshot != nil else { return }
        let hasChange = updates.contains { address, value in
            let clean = GridWorkbookIO.cleanText(value)
            return inputText(address) != clean ||
                (newFormulaAddresses.contains(address) && !formulaAddresses.contains(address) && !isFormula(address))
        }
        guard hasChange else { return }
        let oldRowCount = rowCount
        let oldColumnCount = columnCount
        copiedRange = nil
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
        message = nil; isError = false
        // 120fps Fast-Path: if small edit didn't expand virtual buffer or adaptive heights, reload ONLY touched cells!
        if !adaptiveRows && updates.count <= 64 && rowCount == oldRowCount && columnCount == oldColumnCount, let fastReload = onFastCellReload {
            fastReload(Set(updates.keys))
            uiSelectionTick &+= 1
        } else {
            revision += 1
        }
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            refreshSearch()
        }
    }
    func hasFormula(_ address: GridAddress) -> Bool {
        isFormula(address)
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
        copiedRange = (rows: rows, columns: columns)
        onFastSelectionChange?(rows, columns, anchor)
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
    private let imageView = NSImageView()
    private let titleLabel: NSTextField
    private let countField: NSTextField
    private let stepper: NSStepper
    private let maximumCount: Int
    private let actionVerb: String
    private let action: (Int) -> Void
    private let fixedCount: Int?
    private let baseIconColor: NSColor
    private var isHovered = false {
        didSet {
            guard isHovered != oldValue else { return }
            updateHighlightAppearance()
            needsDisplay = true
        }
    }
    private var hoverTrackingArea: NSTrackingArea?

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
        self.baseIconColor = iconColor
        titleLabel = NSTextField(labelWithString: title)
        countField = NSTextField(string: String(min(max(1, clampedFixedCount ?? defaultCount), clampedMaximum)))
        stepper = NSStepper()
        super.init(frame: NSRect(x: 0, y: 0, width: 254, height: 30))

        imageView.image = Self.symbolImage(named: systemImage)
        imageView.imageScaling = .scaleProportionallyDown
        imageView.contentTintColor = iconColor
        imageView.setAccessibilityLabel(title)
        addSubview(imageView)

        titleLabel.font = .systemFont(ofSize: 13)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setAccessibilityLabel(title)
        addSubview(titleLabel)

        countField.alignment = .right
        countField.controlSize = .small
        countField.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        countField.bezelStyle = .roundedBezel
        countField.focusRingType = .none
        countField.delegate = self
        countField.target = self
        countField.action = #selector(submitCountField(_:))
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
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        var constraints = [
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            imageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            imageView.widthAnchor.constraint(equalToConstant: 16),
            imageView.heightAnchor.constraint(equalToConstant: 16),
            titleLabel.leadingAnchor.constraint(equalTo: imageView.trailingAnchor, constant: 8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ]
        if fixedCount == nil {
            addSubview(countField)
            addSubview(stepper)
            countField.translatesAutoresizingMaskIntoConstraints = false
            stepper.translatesAutoresizingMaskIntoConstraints = false
            constraints += [
                stepper.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                stepper.centerYAnchor.constraint(equalTo: centerYAnchor),
                stepper.widthAnchor.constraint(equalToConstant: 18),
                stepper.heightAnchor.constraint(equalToConstant: 20),
                countField.trailingAnchor.constraint(equalTo: stepper.leadingAnchor, constant: -3),
                countField.centerYAnchor.constraint(equalTo: centerYAnchor),
                countField.widthAnchor.constraint(equalToConstant: 46),
                countField.heightAnchor.constraint(equalToConstant: 21),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: countField.leadingAnchor, constant: -8)
            ]
        } else {
            constraints.append(titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14))
        }
        NSLayoutConstraint.activate(constraints)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize { NSSize(width: 254, height: 30) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard bounds.contains(p) else { return }
        if fixedCount == nil {
            if countField.frame.insetBy(dx: -2, dy: -2).contains(p) || stepper.frame.insetBy(dx: -2, dy: -2).contains(p) {
                return
            }
        }
        insertFromMenu(self)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard isHovered else { return }
        let pillRect = bounds.insetBy(dx: 5, dy: 1.5)
        let path = NSBezierPath(roundedRect: pillRect, xRadius: 6, yRadius: 6)
        NSColor.selectedContentBackgroundColor.setFill()
        path.fill()
    }

    private func updateHighlightAppearance() {
        titleLabel.textColor = isHovered ? .selectedMenuItemTextColor : .labelColor
        imageView.contentTintColor = isHovered ? .selectedMenuItemTextColor : baseIconColor
    }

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

    @objc private func submitCountField(_ sender: Any?) {
        insertFromMenu(sender)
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

private func makeGridInsertMenuItem(_ item: GridInsertMenuItem, in menu: NSMenu) -> NSMenuItem {
    let menuItem = NSMenuItem()
    let row = GridInsertMenuRowView(title: item.title,
                                    systemImage: item.systemImage,
                                    maximumCount: item.maximumCount,
                                    fixedCount: item.fixedCount,
                                    actionVerb: item.actionVerb,
                                    iconColor: item.iconColor,
                                    action: item.action)
    menuItem.view = row
    row.presentingMenu = menu
    return menuItem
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

private final class GridActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, symbol: String? = nil, keyEquivalent: String = "", modifiers: NSEvent.ModifierFlags = [.command], enabled: Bool = true, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: enabled ? #selector(invoke(_:)) : nil, keyEquivalent: keyEquivalent)
        self.keyEquivalentModifierMask = modifiers
        self.target = self
        self.isEnabled = enabled
        if let symbol, let img = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
            img.isTemplate = true
            self.image = img
        }
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func invoke(_ sender: Any?) {
        handler()
    }
}

final class ProSpreadsheetTextFieldCell: NSTextFieldCell {
    struct ResolvedCellFont {
        let font: NSFont
        let syntheticOblique: Bool
        let cacheTag: UInt64
    }
    private struct FontKey: Hashable {
        let familyKey: String
        let tenthsPt: Int
        let bold: Bool
        let italic: Bool
        let monospaced: Bool
    }
    private struct CTLineCacheKey: Hashable {
        let text: String
        let fontTag: UInt64
        let colorTag: UInt64
    }
    private struct CachedCTLine {
        let line: CTLine
        let width: CGFloat
    }
    private struct TruncatedCTLineKey: Hashable {
        let base: CTLineCacheKey
        let maxWidthPx: Int
    }
    private struct TruncTokenKey: Hashable {
        let fontTag: UInt64
        let colorTag: UInt64
    }

    private static var fontCache: [FontKey: ResolvedCellFont] = [:]
    private static var nextFontTag: UInt64 = 1
    private static var rgbaColorCache: [UInt32: NSColor] = [:]
    private static var ctLineCache: [CTLineCacheKey: CachedCTLine] = [:]
    private static var truncatedLineCache: [TruncatedCTLineKey: CachedCTLine] = [:]
    private static var truncTokenCache: [TruncTokenKey: CTLine] = [:]
    private static var cachedAppearanceName: NSAppearance.Name?
    private static var cachedRowHeaderBg: NSColor = .controlBackgroundColor
    private static var cachedGutterBg: NSColor = .textBackgroundColor
    private static var cachedHeaderBaseBg: NSColor = .controlBackgroundColor
    private static var cachedHeaderGutterBg: NSColor = .windowBackgroundColor

    static func ensureAppearanceColors(_ appearanceName: NSAppearance.Name?) {
        guard cachedAppearanceName != appearanceName else { return }
        cachedAppearanceName = appearanceName
        ctLineCache.removeAll(keepingCapacity: true)
        truncatedLineCache.removeAll(keepingCapacity: true)
        truncTokenCache.removeAll(keepingCapacity: true)
        cachedRowHeaderBg = NSColor.windowBackgroundColor.blended(withFraction: 0.4, of: .controlBackgroundColor) ?? .controlBackgroundColor
        cachedGutterBg = NSColor.windowBackgroundColor.blended(withFraction: 0.45, of: .textBackgroundColor) ?? .textBackgroundColor
        cachedHeaderBaseBg = NSColor.windowBackgroundColor.blended(withFraction: 0.45, of: .controlBackgroundColor) ?? .controlBackgroundColor
        cachedHeaderGutterBg = NSColor.windowBackgroundColor.blended(withFraction: 0.65, of: .textBackgroundColor) ?? .windowBackgroundColor
    }
    static func rowHeaderBackground(_ appearanceName: NSAppearance.Name?) -> NSColor {
        ensureAppearanceColors(appearanceName); return cachedRowHeaderBg
    }
    static func gutterBackground(_ appearanceName: NSAppearance.Name?) -> NSColor {
        ensureAppearanceColors(appearanceName); return cachedGutterBg
    }
    static func headerBaseBackground(_ appearanceName: NSAppearance.Name?) -> NSColor {
        ensureAppearanceColors(appearanceName); return cachedHeaderBaseBg
    }
    static func headerGutterBackground(_ appearanceName: NSAppearance.Name?) -> NSColor {
        ensureAppearanceColors(appearanceName); return cachedHeaderGutterBg
    }

    private static let leftTruncPara: NSParagraphStyle = {
        let p = NSMutableParagraphStyle(); p.alignment = .left; p.lineBreakMode = .byTruncatingTail; return p
    }()
    private static let centerTruncPara: NSParagraphStyle = {
        let p = NSMutableParagraphStyle(); p.alignment = .center; p.lineBreakMode = .byTruncatingTail; return p
    }()
    private static let rightTruncPara: NSParagraphStyle = {
        let p = NSMutableParagraphStyle(); p.alignment = .right; p.lineBreakMode = .byTruncatingTail; return p
    }()
    private static let leftWrapPara: NSParagraphStyle = {
        let p = NSMutableParagraphStyle(); p.alignment = .left; p.lineBreakMode = .byWordWrapping; return p
    }()
    private static let centerWrapPara: NSParagraphStyle = {
        let p = NSMutableParagraphStyle(); p.alignment = .center; p.lineBreakMode = .byWordWrapping; return p
    }()
    private static let rightWrapPara: NSParagraphStyle = {
        let p = NSMutableParagraphStyle(); p.alignment = .right; p.lineBreakMode = .byWordWrapping; return p
    }()

    private static func cachedColor(forRGBA rgba: UInt32) -> NSColor {
        if let hit = rgbaColorCache[rgba] { return hit }
        if rgbaColorCache.count > 1_024 { rgbaColorCache.removeAll(keepingCapacity: true) }
        let color = GridCellStyle.nsColor(rgba)
        rgbaColorCache[rgba] = color
        return color
    }

    private static func paragraphStyle(for align: NSTextAlignment, wraps: Bool) -> NSParagraphStyle {
        if wraps {
            switch align {
            case .center: return centerWrapPara
            case .right: return rightWrapPara
            default: return leftWrapPara
            }
        }
        switch align {
        case .center: return centerTruncPara
        case .right: return rightTruncPara
        default: return leftTruncPara
        }
    }

    private static func drawFastSingleLine(
        _ text: String,
        font: NSFont,
        fontTag: UInt64,
        color: NSColor,
        colorTag: UInt64,
        alignment: NSTextAlignment,
        in rect: NSRect,
        padX: CGFloat,
        syntheticOblique: Bool = false,
        appearanceName: NSAppearance.Name?
    ) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ensureAppearanceColors(appearanceName)
        let innerW = max(0, rect.width - padX * 2)
        guard innerW > 2 else { return }

        let key = CTLineCacheKey(text: text, fontTag: fontTag, colorTag: colorTag)
        let entry: CachedCTLine
        if let hit = ctLineCache[key] {
            entry = hit
        } else {
            if ctLineCache.count >= 12_000 {
                ctLineCache.removeAll(keepingCapacity: true)
            }
            let attr = NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: color
            ])
            let line = CTLineCreateWithAttributedString(attr)
            let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let created = CachedCTLine(line: line, width: w)
            ctLineCache[key] = created
            entry = created
        }

        let drawLine: CTLine
        let drawWidth: CGFloat
        if entry.width <= innerW + 0.5 {
            drawLine = entry.line
            drawWidth = entry.width
        } else {
            let maxWidthPx = Int(innerW.rounded(.down))
            let tKey = TruncatedCTLineKey(base: key, maxWidthPx: maxWidthPx)
            if let hitTrunc = truncatedLineCache[tKey] {
                drawLine = hitTrunc.line
                drawWidth = hitTrunc.width
            } else {
                if truncatedLineCache.count >= 6_000 {
                    truncatedLineCache.removeAll(keepingCapacity: true)
                }
                let tokKey = TruncTokenKey(fontTag: fontTag, colorTag: colorTag)
                let token: CTLine
                if let hitTok = truncTokenCache[tokKey] {
                    token = hitTok
                } else {
                    if truncTokenCache.count >= 256 { truncTokenCache.removeAll(keepingCapacity: true) }
                    token = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [
                        .font: font,
                        .foregroundColor: color
                    ]))
                    truncTokenCache[tokKey] = token
                }
                if let truncated = CTLineCreateTruncatedLine(entry.line, Double(innerW), .end, token) {
                    let tw = CGFloat(CTLineGetTypographicBounds(truncated, nil, nil, nil))
                    truncatedLineCache[tKey] = CachedCTLine(line: truncated, width: tw)
                    drawLine = truncated
                    drawWidth = tw
                } else {
                    drawLine = entry.line
                    drawWidth = entry.width
                }
            }
        }

        let x: CGFloat
        switch alignment {
        case .right:
            x = rect.minX + padX + max(0, innerW - drawWidth)
        case .center:
            x = rect.minX + padX + max(0, floor((innerW - drawWidth) * 0.5))
        default:
            x = rect.minX + padX
        }
        let asc = font.ascender
        let lineH = ceil(asc - font.descender + font.leading)
        let baselineY = rect.minY + floor((rect.height - lineH) * 0.5) + asc

        ctx.saveGState()
        ctx.clip(to: CGRect(x: rect.minX + padX, y: rect.minY, width: innerW, height: rect.height))
        ctx.textMatrix = syntheticOblique
            ? CGAffineTransform(a: 1, b: 0, c: 0.16, d: -1, tx: 0, ty: 0)
            : CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: x, y: baselineY)
        CTLineDraw(drawLine, ctx)
        ctx.restoreGState()
    }

    var isRowHeader = false
    var isRowSelected = false
    var isActiveRow = false
    var isEdited = false
    var isFormulaCell = false
    var isSearchMatch = false
    var isActiveSearchMatch = false
    var isCoveredMergedCell = false
    var lubanRole: LubanRowRole = .normal
    var isLubanCommentCol = false
    // IMPORTANT: Keep ONLY trivial POD properties on NSCell subclasses!
    // AppKit's NSCell.copy(with:) still uses NSCopyObject (raw memcpy without ARC retain),
    // so storing reference/bridged Swift types (like GridCellStyle with String?) causes over-release SIGSEGV on tooltip hover.
    var xlsxStyleIndex: Int = -1
    var zoomScale: CGFloat = 1.0
    var wrapsLines = false

    static func resolveCachedFont(name: String?, size: CGFloat, bold: Bool, italic: Bool, monospaced: Bool) -> ResolvedCellFont {
        let fam = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let key = FontKey(
            familyKey: fam,
            tenthsPt: max(80, min(600, Int((size * 10).rounded()))),
            bold: bold,
            italic: italic,
            monospaced: monospaced
        )
        if let hit = fontCache[key] { return hit }
        let pt = CGFloat(key.tenthsPt) / 10.0
        let resolved = XLSXStyleParser.resolveFont(
            name: fam.isEmpty ? nil : name,
            size: pt,
            bold: bold,
            italic: italic,
            monospaced: monospaced
        )
        let tag = nextFontTag
        nextFontTag &+= 1
        let entry = ResolvedCellFont(font: resolved.font, syntheticOblique: resolved.needsSyntheticOblique, cacheTag: tag)
        fontCache[key] = entry
        return entry
    }

    static func looksNumeric(_ text: String) -> Bool {
        let utf8 = text.utf8
        guard !utf8.isEmpty, utf8.count <= 28 else { return false }
        var idx = utf8.startIndex
        let end = utf8.endIndex
        while idx < end && (utf8[idx] == 0x20 || utf8[idx] == 0x09) { idx = utf8.index(after: idx) }
        guard idx < end else { return false }
        if utf8[idx] == 0x2D || utf8[idx] == 0x2B { idx = utf8.index(after: idx) }
        guard idx < end else { return false }
        let firstDigitIdx = idx
        var digits = 0
        var dots = 0
        var sawPercent = false
        while idx < end {
            let b = utf8[idx]
            if b >= 0x30 && b <= 0x39 {
                if sawPercent { return false }
                digits += 1
            } else if b == 0x2E {
                if sawPercent || dots > 0 { return false }
                dots += 1
            } else if b == 0x2C {
                if sawPercent || digits == 0 { return false }
            } else if b == 0x25 {
                if sawPercent || digits == 0 { return false }
                sawPercent = true
            } else if b == 0x20 {
                while idx < end && utf8[idx] == 0x20 { idx = utf8.index(after: idx) }
                break
            } else {
                return false
            }
            idx = utf8.index(after: idx)
        }
        guard idx == end, digits > 0 else { return false }
        // Keep zero-padded ID codes (e.g. "0012") left-aligned as strings
        if utf8[firstDigitIdx] == 0x30 && digits > 1 && dots == 0 { return false }
        return true
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        let z = max(0.5, zoomScale)
        let fullRect = cellFrame.insetBy(dx: -0.5 * z, dy: -0.5 * z)

        if isRowHeader {
            if isRowSelected {
                NSColor.controlAccentColor.withAlphaComponent(0.16).setFill()
                fullRect.fill()
                NSColor.controlAccentColor.setFill()
                NSRect(x: fullRect.maxX - max(2, 2.2 * z), y: fullRect.minY, width: max(2, 2.2 * z), height: fullRect.height).fill()
            } else {
                Self.rowHeaderBackground(controlView.effectiveAppearance.name).setFill()
                fullRect.fill()
            }
            NSColor.separatorColor.withAlphaComponent(0.6).setFill()
            NSRect(x: fullRect.maxX - 0.8, y: fullRect.minY, width: 0.8, height: fullRect.height).fill()

            let label = stringValue
            guard !label.isEmpty else { return }
            let hdrResolved = Self.resolveCachedFont(name: nil, size: 12.0 * z, bold: isRowSelected, italic: false, monospaced: true)
            Self.drawFastSingleLine(
                label,
                font: hdrResolved.font,
                fontTag: hdrResolved.cacheTag,
                color: isRowSelected ? NSColor.controlAccentColor : NSColor.secondaryLabelColor,
                colorTag: isRowSelected ? 0x0100_0000_0001 : 0x0100_0000_0002,
                alignment: .center,
                in: cellFrame,
                padX: 2,
                appearanceName: controlView.effectiveAppearance.name
            )
            return
        }

        // Data Cell Background Layering (resolve style on demand from POD index to remain 100% NSCopyObject-safe)
        let xlsxStyle: GridCellStyle? = xlsxStyleIndex >= 0
            ? (controlView as? CellGridTable)?.editor?.snapshot?.formatting.style(at: xlsxStyleIndex)
            : nil
        if let fillRGBA = xlsxStyle?.fillRGBA {
            Self.cachedColor(forRGBA: fillRGBA).setFill()
            fullRect.fill()
        } else {
            switch lubanRole {
            case .varHeader:
                NSColor.controlAccentColor.withAlphaComponent(0.085).setFill()
                fullRect.fill()
            case .typeHeader:
                NSColor.systemIndigo.withAlphaComponent(0.065).setFill()
                fullRect.fill()
            case .commentRow:
                NSColor.secondaryLabelColor.withAlphaComponent(0.05).setFill()
                fullRect.fill()
            case .normal:
                if isLubanCommentCol {
                    NSColor.secondaryLabelColor.withAlphaComponent(0.038).setFill()
                    fullRect.fill()
                }
            }
        }

        if isActiveRow {
            NSColor.controlAccentColor.withAlphaComponent(0.04).setFill()
            fullRect.fill()
        }

        if isEdited {
            NSColor.systemOrange.withAlphaComponent(0.11).setFill()
            fullRect.fill()
        }

        if isActiveSearchMatch {
            NSColor.systemYellow.withAlphaComponent(0.55).setFill()
            fullRect.fill()
        } else if isSearchMatch {
            NSColor.systemYellow.withAlphaComponent(0.24).setFill()
            fullRect.fill()
        }

        if !isCoveredMergedCell, let borders = xlsxStyle?.borders, borders.hasAny {
            Self.drawBorders(borders, in: fullRect, zoom: z)
        }

        // Corner Badges (Formula = Emerald Top-Left, Unsaved Edit = Orange Top-Right)
        if !isCoveredMergedCell {
            if isFormulaCell {
                let s = max(4.5, 5.5 * z)
                let tri = NSBezierPath()
                tri.move(to: NSPoint(x: fullRect.minX, y: fullRect.minY))
                tri.line(to: NSPoint(x: fullRect.minX + s, y: fullRect.minY))
                tri.line(to: NSPoint(x: fullRect.minX, y: fullRect.minY + s))
                tri.close()
                NSColor.systemGreen.withAlphaComponent(0.85).setFill()
                tri.fill()
            }
            if isEdited {
                let s = max(5.0, 6.0 * z)
                let tri = NSBezierPath()
                tri.move(to: NSPoint(x: fullRect.maxX, y: fullRect.minY))
                tri.line(to: NSPoint(x: fullRect.maxX - s, y: fullRect.minY))
                tri.line(to: NSPoint(x: fullRect.maxX, y: fullRect.minY + s))
                tri.close()
                NSColor.systemOrange.setFill()
                tri.fill()
            }
        }

        guard !isCoveredMergedCell else { return }
        if let tv = controlView as? NSTableView,
           tv.editedRow >= 0,
           tv.frameOfCell(atColumn: tv.editedColumn, row: tv.editedRow).intersects(cellFrame) {
            return
        }

        let str = stringValue
        guard !str.isEmpty else { return }

        let basePt: CGFloat = {
            if let s = xlsxStyle { return s.fontSize }
            if lubanRole == .typeHeader { return 12.5 }
            return 13.5
        }()
        let isBold = (xlsxStyle?.bold ?? false) || lubanRole == .varHeader
        let isItalic = (xlsxStyle?.italic ?? false) || lubanRole == .commentRow || isLubanCommentCol
        let isMono = lubanRole == .typeHeader
        let resolvedFont = Self.resolveCachedFont(
            name: isMono ? nil : xlsxStyle?.fontName,
            size: basePt * z,
            bold: isBold,
            italic: isItalic,
            monospaced: isMono
        )
        let cellFont = resolvedFont.font

        let fgColor: NSColor
        let fgColorTag: UInt64
        if let rgba = xlsxStyle?.textRGBA {
            fgColor = Self.cachedColor(forRGBA: rgba)
            fgColorTag = UInt64(rgba)
        } else {
            switch lubanRole {
            case .varHeader:
                fgColor = .labelColor; fgColorTag = 0x0200_0000_0001
            case .typeHeader:
                fgColor = .systemIndigo; fgColorTag = 0x0200_0000_0002
            case .commentRow:
                fgColor = .secondaryLabelColor; fgColorTag = 0x0200_0000_0003
            case .normal:
                if isLubanCommentCol {
                    fgColor = .secondaryLabelColor; fgColorTag = 0x0200_0000_0003
                } else {
                    fgColor = .labelColor; fgColorTag = 0x0200_0000_0001
                }
            }
        }

        let align: NSTextAlignment = {
            switch xlsxStyle?.alignment ?? .general {
            case .left: return .left
            case .center: return .center
            case .right: return .right
            case .general:
                if lubanRole == .normal && !isLubanCommentCol && !wrapsLines && Self.looksNumeric(str) {
                    return .right
                }
                return .left
            }
        }()

        let padX = max(4, 6 * z)
        let hasSpecialAttrs = (xlsxStyle?.underline == true) || (xlsxStyle?.strikethrough == true)
        if !wrapsLines && !hasSpecialAttrs {
            let singleStr = str.contains("\n") ? str.replacingOccurrences(of: "\n", with: " ↵ ") : str
            Self.drawFastSingleLine(
                singleStr,
                font: cellFont,
                fontTag: resolvedFont.cacheTag,
                color: fgColor,
                colorTag: fgColorTag,
                alignment: align,
                in: cellFrame,
                padX: padX,
                syntheticOblique: resolvedFont.syntheticOblique,
                appearanceName: controlView.effectiveAppearance.name
            )
            return
        }

        let pStyle = Self.paragraphStyle(for: align, wraps: wrapsLines)
        var attrs: [NSAttributedString.Key: Any] = [
            .font: cellFont,
            .foregroundColor: fgColor,
            .paragraphStyle: pStyle
        ]
        if resolvedFont.syntheticOblique {
            attrs[.obliqueness] = 0.16
        }
        if xlsxStyle?.underline == true {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }
        if xlsxStyle?.strikethrough == true {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }

        let innerW = max(0, cellFrame.width - padX * 2)
        let lineH = ceil(cellFont.ascender - cellFont.descender + cellFont.leading)
        if wrapsLines {
            let padY = max(2, 3 * z)
            let drawRect = NSRect(x: cellFrame.minX + padX, y: cellFrame.minY + padY, width: innerW, height: max(0, cellFrame.height - padY * 2))
            (str as NSString).draw(with: drawRect, options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine], attributes: attrs)
        } else {
            let display = str.contains("\n") ? str.replacingOccurrences(of: "\n", with: " ↵ ") : str
            let y = cellFrame.minY + max(0, floor((cellFrame.height - lineH) * 0.5))
            (display as NSString).draw(in: NSRect(x: cellFrame.minX + padX, y: y, width: innerW, height: lineH + 2), withAttributes: attrs)
        }
    }

    static func drawBorders(_ borders: GridCellBorders, in rect: NSRect, zoom: CGFloat) {
        if let top = borders.top {
            cachedColor(forRGBA: top.rgba).setFill()
            let h = max(0.75, top.width * zoom)
            NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: h).fill()
        }
        if let bottom = borders.bottom {
            cachedColor(forRGBA: bottom.rgba).setFill()
            let h = max(0.75, bottom.width * zoom)
            NSRect(x: rect.minX, y: rect.maxY - h, width: rect.width, height: h).fill()
        }
        if let left = borders.left {
            cachedColor(forRGBA: left.rgba).setFill()
            let w = max(0.75, left.width * zoom)
            NSRect(x: rect.minX, y: rect.minY, width: w, height: rect.height).fill()
        }
        if let right = borders.right {
            cachedColor(forRGBA: right.rgba).setFill()
            let w = max(0.75, right.width * zoom)
            NSRect(x: rect.maxX - w, y: rect.minY, width: w, height: rect.height).fill()
        }
    }
}
class CellGridTable: NSTableView, NSTextInputClient {
    override class var isCompatibleWithResponsiveScrolling: Bool { true }
    weak var editor: GridEditorModel?

    private var gridContentRightEdge: CGFloat {
        guard numberOfColumns > 0 else { return 0 }
        return rect(ofColumn: numberOfColumns - 1).maxX
    }

    override func drawBackground(inClipRect clipRect: NSRect) {
        let rightEdge = gridContentRightEdge
        if rightEdge > 0 && clipRect.minX < rightEdge {
            var activeRect = clipRect
            activeRect.size.width = min(clipRect.maxX, rightEdge) - clipRect.minX
            super.drawBackground(inClipRect: activeRect)
        }
        if clipRect.maxX > rightEdge {
            let gutterX = max(clipRect.minX, rightEdge)
            let gutterRect = NSRect(x: gutterX, y: clipRect.minY, width: clipRect.maxX - gutterX, height: clipRect.height)
            ProSpreadsheetTextFieldCell.gutterBackground(effectiveAppearance.name).setFill()
            gutterRect.fill()
        }
    }

    override func drawGrid(inClipRect clipRect: NSRect) {
        let rightEdge = gridContentRightEdge
        guard rightEdge > 0 else { return }
        if clipRect.minX < rightEdge {
            var activeRect = clipRect
            activeRect.size.width = min(clipRect.maxX, rightEdge) - clipRect.minX
            super.drawGrid(inClipRect: activeRect)
        }
        // Crisp right closing line on the rightmost column so its right edge matches the column header cleanly
        if clipRect.maxX >= rightEdge - 1.5 && clipRect.minX <= rightEdge + 1.5 {
            NSColor.separatorColor.withAlphaComponent(0.6).setFill()
            NSRect(x: rightEdge - 0.8, y: clipRect.minY, width: 0.8, height: clipRect.height).fill()
        }
    }
    var rowOffset = 0
    var columnOffset = -1
    var draggingRows = false
    private var cursorTrackingArea: NSTrackingArea?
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
        clipsToBounds = true
        installLineBreakMonitor()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        clipsToBounds = true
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
        guard local >= 0, local < numberOfColumns else { return -2 }
        return columnOffset + local
    }
    func localColumn(forDataColumn dc: Int) -> Int? {
        guard dc >= 0 else { return nil }
        let local = dc - columnOffset
        return (local >= 0 && local < numberOfColumns) ? local : nil
    }
    func fillHandleRect() -> NSRect? {
        guard let editor, !editor.isBusy else { return nil }
        let globalRow = editor.rows.upperBound - rowOffset
        guard globalRow >= 0, globalRow < numberOfRows else { return nil }
        guard let localCol = localColumn(forDataColumn: editor.columns.upperBound) else { return nil }
        let cell = frameOfCell(atColumn: localCol, row: globalRow)
        guard !cell.isNull, !cell.isEmpty else { return nil }
        let side = min(CGFloat(8.5), max(CGFloat(6.5), min(cell.width, cell.height) - 4))
        let maxEdgeX = gridContentRightEdge > 0 ? gridContentRightEdge - side - 1 : cell.maxX
        let hx = min(cell.maxX - side / 2, maxEdgeX)
        return NSRect(x: hx, y: cell.maxY - side / 2, width: side, height: side)
    }
    func gridRangeRect(rows: ClosedRange<Int>, columns: ClosedRange<Int>) -> NSRect? {
        guard numberOfRows > 0, numberOfColumns > 0 else { return nil }
        let lowRow = max(rows.lowerBound, rowOffset)
        let highRow = min(rows.upperBound, rowOffset + numberOfRows - 1)
        guard lowRow <= highRow else { return nil }
        let minDC = max(0, columnOffset)
        let maxDC = columnOffset + numberOfColumns - 1
        let lowDC = max(columns.lowerBound, minDC)
        let highDC = min(columns.upperBound, maxDC)
        guard lowDC <= highDC,
              let fc = localColumn(forDataColumn: lowDC),
              let lc = localColumn(forDataColumn: highDC) else { return nil }
        let z = editor?.zoom ?? 1
        return frameOfCell(atColumn: fc, row: lowRow - rowOffset)
            .union(frameOfCell(atColumn: lc, row: highRow - rowOffset))
            .insetBy(dx: -0.5 * z, dy: -0.5 * z)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let cursorTrackingArea { removeTrackingArea(cursorTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        cursorTrackingArea = area
    }
    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if editedRow < 0, let handle = fillHandleRect(), handle.insetBy(dx: -5, dy: -5).contains(p) {
            NSCursor.crosshair.set()
        } else {
            NSCursor.arrow.set()
        }
    }
    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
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
        guard let editor else { return }
        let z = max(0.5, editor.zoom)

        // 1. Merged Cell Spans (when formatting enabled and no structural insertions)
        if editor.showsFormatting, editor.insertions.isEmpty,
           let merges = editor.snapshot?.formatting.merges, !merges.isEmpty {
            for merge in merges where merge.startRow != merge.endRow || merge.startColumn != merge.endColumn {
                guard merge.endRow >= rowOffset, merge.startRow < rowOffset + numberOfRows else { continue }
                guard let mRect = gridRangeRect(rows: merge.startRow...merge.endRow, columns: merge.startColumn...merge.endColumn),
                      mRect.intersects(dirtyRect) else { continue }
                if editedRow >= 0 {
                    let edGlobalR = editedRow + rowOffset
                    let edGlobalC = dataColumn(editedColumn)
                    if merge.contains(row: edGlobalR, column: edGlobalC) { continue }
                }
                let originStyle = editor.resolvedCellStyle(merge.origin)
                (originStyle?.nsFillColor ?? NSColor.textBackgroundColor).setFill()
                mRect.fill()
                NSColor.separatorColor.withAlphaComponent(0.5).setStroke()
                let gridBox = NSBezierPath(rect: mRect.insetBy(dx: 0.25, dy: 0.25))
                gridBox.lineWidth = 0.5
                gridBox.stroke()
                if let borders = originStyle?.borders, borders.hasAny {
                    ProSpreadsheetTextFieldCell.drawBorders(borders, in: mRect, zoom: z)
                }
                let text = editor.formattedDisplayText(merge.origin)
                if !text.isEmpty {
                    let pt = (originStyle?.fontSize ?? 13.5) * z
                    let resolved = ProSpreadsheetTextFieldCell.resolveCachedFont(
                        name: originStyle?.fontName,
                        size: pt,
                        bold: originStyle?.bold ?? false,
                        italic: originStyle?.italic ?? false,
                        monospaced: false
                    )
                    let font = resolved.font
                    let pStyle = NSMutableParagraphStyle()
                    switch originStyle?.alignment ?? .center {
                    case .left: pStyle.alignment = .left
                    case .right: pStyle.alignment = .right
                    case .center, .general: pStyle.alignment = .center
                    }
                    pStyle.lineBreakMode = .byTruncatingTail
                    var attrs: [NSAttributedString.Key: Any] = [
                        .font: font,
                        .foregroundColor: originStyle?.nsTextColor ?? NSColor.labelColor,
                        .paragraphStyle: pStyle
                    ]
                    if resolved.syntheticOblique {
                        attrs[.obliqueness] = 0.16
                    }
                    if originStyle?.underline == true {
                        attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
                    }
                    if originStyle?.strikethrough == true {
                        attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
                    }
                    let lineH = ceil(font.ascender - font.descender + font.leading)
                    let y = mRect.minY + max(2, floor((mRect.height - lineH) * 0.5))
                    let padX = max(4, 6 * z)
                    (text as NSString).draw(in: NSRect(x: mRect.minX + padX, y: y, width: max(0, mRect.width - padX * 2), height: lineH + 2), withAttributes: attrs)
                }
            }
        }

        // 2. Copied Range Dashed Border
        if let copied = editor.copiedRange,
           let cRect = gridRangeRect(rows: copied.rows, columns: copied.columns),
           cRect.intersects(dirtyRect) {
            NSColor.controlAccentColor.withAlphaComponent(0.85).setStroke()
            let dash = NSBezierPath(rect: cRect.insetBy(dx: 1, dy: 1))
            dash.lineWidth = 1.5
            dash.setLineDash([5, 3], count: 2, phase: 0)
            dash.stroke()
        }

        // 3. Active Selection Tint + Crisp 2pt Apple Numbers Frame
        let selRows = editor.rows, selCols = editor.columns
        if let selRect = gridRangeRect(rows: selRows, columns: selCols),
           selRect.insetBy(dx: -4, dy: -4).intersects(dirtyRect) {
            let isMulti = selRows.count > 1 || selCols.count > 1
            if isMulti {
                let fillPath = NSBezierPath(rect: selRect)
                if let anchorRect = gridRangeRect(rows: editor.anchor.row...editor.anchor.row,
                                                  columns: editor.anchor.column...editor.anchor.column) {
                    fillPath.appendRect(anchorRect.insetBy(dx: 1, dy: 1))
                    fillPath.windingRule = .evenOdd
                }
                NSColor.controlAccentColor.withAlphaComponent(0.11).setFill()
                fillPath.fill()
            } else if editedRow < 0 {
                NSColor.controlAccentColor.withAlphaComponent(0.035).setFill()
                selRect.fill()
            }

            if editedRow < 0 {
                let minDC = max(0, columnOffset)
                let maxDC = columnOffset + numberOfColumns - 1
                let drawsTop = selRows.lowerBound >= rowOffset
                let drawsBottom = selRows.upperBound < rowOffset + numberOfRows
                let drawsLeft = selCols.lowerBound >= minDC
                let drawsRight = selCols.upperBound <= maxDC
                let lw: CGFloat = 2.0
                let insetRect = selRect.insetBy(dx: lw * 0.5, dy: lw * 0.5)
                NSColor.controlAccentColor.setStroke()
                let border = NSBezierPath()
                border.lineWidth = lw
                border.lineCapStyle = .square
                if drawsTop {
                    border.move(to: NSPoint(x: insetRect.minX, y: insetRect.minY))
                    border.line(to: NSPoint(x: insetRect.maxX, y: insetRect.minY))
                }
                if drawsBottom {
                    border.move(to: NSPoint(x: insetRect.minX, y: insetRect.maxY))
                    border.line(to: NSPoint(x: insetRect.maxX, y: insetRect.maxY))
                }
                if drawsLeft {
                    border.move(to: NSPoint(x: insetRect.minX, y: insetRect.minY))
                    border.line(to: NSPoint(x: insetRect.minX, y: insetRect.maxY))
                }
                if drawsRight {
                    border.move(to: NSPoint(x: insetRect.maxX, y: insetRect.minY))
                    border.line(to: NSPoint(x: insetRect.maxX, y: insetRect.maxY))
                }
                border.stroke()
            }
        }

        // 4. Fill Handle Drag Preview
        for rect in fillPreviewRects() {
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            rect.insetBy(dx: 1, dy: 1).fill()
            NSColor.controlAccentColor.withAlphaComponent(0.85).setStroke()
            let outline = NSBezierPath(rect: rect.insetBy(dx: 1, dy: 1))
            outline.lineWidth = 1.5
            outline.setLineDash([4, 3], count: 2, phase: 0)
            outline.stroke()
        }

        // 5. Crisp White-Haloed Fill Handle
        guard editedRow < 0, let handle = fillHandleRect() else { return }
        NSColor.textBackgroundColor.setFill()
        NSBezierPath(roundedRect: handle.insetBy(dx: -0.8, dy: -0.8), xRadius: 2.2, yRadius: 2.2).fill()
        NSColor.controlAccentColor.setFill()
        NSBezierPath(roundedRect: handle.insetBy(dx: 0.8, dy: 0.8), xRadius: 1.6, yRadius: 1.6).fill()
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
        guard localRow >= 0 else {
            super.rightMouseDown(with: event)
            return
        }
        let row = localRow + rowOffset
        guard row >= 0, row < editor.rowCount else { return }

        if c == -1 {
            editor.onActivate?()
            endDirectTyping()
            window?.makeFirstResponder(self)
            let selectedRows = editor.selectRowsForContextMenu(row)
            let deleteStart = selectedRows.lowerBound
            let deleteCount = selectedRows.count
            let canDeleteRows = selectedRows.upperBound < editor.usedRowCount
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.addItem(makeGridInsertMenuItem(
                GridInsertMenuItem(title: "在上方插入行", systemImage: "rectangle.insert.row.above",
                                   maximumCount: max(1, 1_048_576 - row),
                                   action: { [weak editor] count in
                                       editor?.insert(axis: .rows, at: row, count: count)
                                   }),
                in: menu
            ))
            menu.addItem(makeGridInsertMenuItem(
                GridInsertMenuItem(title: "在下方插入行", systemImage: "rectangle.insert.row.below",
                                   maximumCount: max(1, 1_048_576 - (row + 1)),
                                   action: { [weak editor] count in
                                       editor?.insert(axis: .rows, at: row + 1, count: count)
                                   }),
                in: menu
            ))
            menu.addItem(GridActionMenuItem(title: "克隆第 \(row + 1) 行到下方", symbol: "doc.on.doc") { [weak editor] in
                editor?.duplicateRowBelow(row)
            })
            menu.addItem(.separator())
            menu.addItem(GridActionMenuItem(title: deleteCount > 1 ? "复制所选 \(deleteCount) 行" : "复制第 \(row + 1) 行", symbol: "doc.on.clipboard", keyEquivalent: "c") { [weak editor] in
                editor?.copy()
            })
            menu.addItem(GridActionMenuItem(title: "粘贴到当前行", symbol: "clipboard", keyEquivalent: "v") { [weak editor] in
                editor?.paste()
            })
            menu.addItem(GridActionMenuItem(title: deleteCount > 1 ? "清空所选 \(deleteCount) 行内容" : "清空第 \(row + 1) 行内容", symbol: "eraser") { [weak editor] in
                editor?.clearSelection()
            })
            menu.addItem(.separator())
            menu.addItem(GridActionMenuItem(title: "冻结到第 \(row + 1) 行", symbol: "pin") { [weak editor] in
                guard let editor else { return }
                editor.frozenRows = min(row + 1, max(0, editor.rowCount - 1))
                editor.revision += 1
            })
            if editor.frozenRows > 0 {
                menu.addItem(GridActionMenuItem(title: "取消行冻结", symbol: "pin.slash") { [weak editor] in
                    guard let editor else { return }
                    editor.frozenRows = 0
                    editor.revision += 1
                })
            }
            menu.addItem(.separator())
            let delTitle = deleteCount > 1 ? "删除所选 \(deleteCount) 行" : "删除第 \(row + 1) 行"
            menu.addItem(GridActionMenuItem(title: delTitle, symbol: "trash", enabled: canDeleteRows) { [weak editor] in
                editor?.remove(axis: .rows, at: deleteStart, count: deleteCount)
            })
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }

        guard c >= 0, c < editor.columnCount else {
            super.rightMouseDown(with: event)
            return
        }
        editor.onActivate?()
        endDirectTyping()
        window?.makeFirstResponder(self)
        if !(editor.rows.contains(row) && editor.columns.contains(c)) {
            editor.select(row: row, column: c, extending: false)
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(GridActionMenuItem(title: "复制", keyEquivalent: "c") { [weak editor] in editor?.copy() })
        menu.addItem(GridActionMenuItem(title: "粘贴", keyEquivalent: "v") { [weak editor] in editor?.paste() })
        menu.addItem(GridActionMenuItem(title: "清空选区内容") { [weak editor] in editor?.clearSelection() })
        menu.addItem(.separator())
        menu.addItem(GridActionMenuItem(title: "向下填充", keyEquivalent: "d") { [weak editor] in editor?.fillDownSelection() })
        menu.addItem(GridActionMenuItem(title: "向右填充", keyEquivalent: "r") { [weak editor] in editor?.fillRightSelection() })
        menu.addItem(GridActionMenuItem(title: "克隆第 \(row + 1) 行到下方") { [weak editor] in editor?.duplicateRowBelow(row) })
        menu.addItem(.separator())
        menu.addItem(GridActionMenuItem(title: "在上方插入 1 行") { [weak editor] in editor?.insert(axis: .rows, at: row, count: 1) })
        menu.addItem(GridActionMenuItem(title: "在下方插入 1 行") { [weak editor] in editor?.insert(axis: .rows, at: row + 1, count: 1) })
        let delRows = editor.rows
        let canDeleteRow = delRows.upperBound < editor.usedRowCount
        menu.addItem(GridActionMenuItem(title: "删除所选 \(delRows.count) 行", enabled: canDeleteRow) { [weak editor] in
            editor?.remove(axis: .rows, at: delRows.lowerBound, count: delRows.count)
        })
        menu.addItem(.separator())
        let colLabel = GridAddress.columnName(c)
        menu.addItem(GridActionMenuItem(title: "按 \(colLabel) 列升序排序（跳过表头）") { [weak editor] in editor?.sortColumn(c, ascending: true) })
        menu.addItem(GridActionMenuItem(title: "按 \(colLabel) 列降序排序（跳过表头）") { [weak editor] in editor?.sortColumn(c, ascending: false) })
        let cellVal = editor.text(GridAddress(row: row, column: c)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !cellVal.isEmpty {
            let short = cellVal.count > 18 ? String(cellVal.prefix(18)) + "…" : cellVal
            menu.addItem(.separator())
            menu.addItem(GridActionMenuItem(title: "搜索「\(short)」") { [weak editor] in
                editor?.searchText = cellVal
            })
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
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
        editor?.isDraggingSelection = true
        let p = convert(event.locationInWindow, from: nil), localRow = row(at: p), r = localRow + rowOffset, c = dataColumn(column(at: p))
        guard localRow >= 0 else { autoscroll(with: event); return }
        if draggingRows { editor?.selectRows(r, extending: true); autoscroll(with: event); return }
        guard c >= 0 else { autoscroll(with: event); return }
        editor?.select(row: r, column: c, extending: true); autoscroll(with: event)
    }
    override func mouseUp(with event: NSEvent) {
        if let editor, editor.isDraggingSelection {
            editor.isDraggingSelection = false
            editor.notifySelectionUpdated(oldRows: editor.rows, oldCols: editor.columns, oldAnchor: editor.anchor)
        }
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
        if hasMarkedText() {
            handledTextInputEvent = false
            interpretKeyEvents([event])
            if handledTextInputEvent || hasMarkedText() { return }
        }
        let extending = event.modifierFlags.contains(.shift)
        if event.modifierFlags.contains(.command) {
            endDirectTyping()
            switch event.keyCode {
            case 123: editor.jumpToEdge(dRow: 0, dCol: -1, extending: extending); return
            case 124: editor.jumpToEdge(dRow: 0, dCol: 1, extending: extending); return
            case 125: editor.jumpToEdge(dRow: 1, dCol: 0, extending: extending); return
            case 126: editor.jumpToEdge(dRow: -1, dCol: 0, extending: extending); return
            default: break
            }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c": editor.copy()
            case "x": editor.copy(); editor.clearSelection()
            case "v": editor.paste()
            case "a": editor.selectAllDataOrSheet()
            case "d": editor.fillDownSelection()
            case "r": editor.fillRightSelection()
            case "f": editor.focusSearchTrigger &+= 1
            case "s": editor.save()
            case "z":
                event.modifierFlags.contains(.shift) ? editor.redo() : editor.undo()
                window?.makeFirstResponder(self)
            default: super.keyDown(with: event)
            }
            return
        }
        var row = editor.extent.row, column = editor.extent.column
        switch event.keyCode {
        case 53: // Esc clears copied range dashed outline
            if editor.copiedRange != nil {
                editor.copiedRange = nil
                editor.onFastSelectionChange?(editor.rows, editor.columns, editor.anchor)
                return
            }
            super.keyDown(with: event); return
        case 123: column -= 1
        case 124: column += 1
        case 48: // Tab / Shift+Tab moves without extending selection
            endDirectTyping()
            editor.select(row: row, column: column + (extending ? -1 : 1), extending: false)
            if editor.extent.row >= rowOffset { scrollRowToVisible(editor.extent.row - rowOffset) }
            if let c = localColumn(forDataColumn: editor.extent.column) { scrollColumnToVisible(c) }
            return
        case 125: row += 1
        case 126: row -= 1
        case 51, 117: endDirectTyping(); editor.clearSelection(); return
        case 36, 76:
            if event.modifierFlags.contains(.shift) {
                beginLineBreakEditing(editor: editor)
                return
            }
            endDirectTyping()
            if let local = localColumn(forDataColumn: column), row >= rowOffset, row - rowOffset < numberOfRows {
                editColumn(local, row: row - rowOffset, with: event, select: true)
            }
            return
        default:
            let blockedModifiers: NSEvent.ModifierFlags = [.command, .control, .option]
            if event.modifierFlags.intersection(blockedModifiers).isEmpty,
               let typed = event.characters,
               !typed.isEmpty,
               typed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7f }) {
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
        if let c = localColumn(forDataColumn: editor.extent.column) { scrollColumnToVisible(c) }
    }
}

final class GridColumnHeader: NSTableHeaderView {
    private var resizingColumn: NSTableColumn?
    private var resizeStartX: CGFloat = 0
    private var resizeStartWidth: CGFloat = 0
    private var headerTrackingArea: NSTrackingArea?
    private(set) var appliedZoom: CGFloat = 1

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        clipsToBounds = true
    }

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

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let headerTrackingArea { removeTrackingArea(headerTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        headerTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard let table = tableView else { return }
        let point = convert(event.locationInWindow, from: nil)
        if resizableColumn(near: point, in: table) != nil {
            NSCursor.resizeLeftRight.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    override func mouseExited(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override func draw(_ dirtyRect: NSRect) {
        let clampedDirty = bounds.intersection(dirtyRect)
        guard !clampedDirty.isNull, !clampedDirty.isEmpty else { return }
        let baseBg = ProSpreadsheetTextFieldCell.headerBaseBackground(effectiveAppearance.name)
        baseBg.setFill()
        clampedDirty.fill()

        guard let table = tableView as? CellGridTable else {
            super.draw(dirtyRect)
            return
        }
        let editor = table.editor
        let colCount = table.numberOfColumns
        let fontNormal = NSFont.systemFont(ofSize: 12.5 * appliedZoom, weight: .semibold)
        let fontActive = NSFont.systemFont(ofSize: 12.5 * appliedZoom, weight: .bold)
        let pStyle = NSMutableParagraphStyle()
        pStyle.alignment = .center
        pStyle.lineBreakMode = .byTruncatingTail

        for index in 0..<colCount {
            let rect = headerRect(ofColumn: index)
            guard rect.intersects(dirtyRect) else { continue }
            let dc = table.dataColumn(index)
            let isSelected = dc >= 0 && (editor?.columns.contains(dc) == true)

            if isSelected {
                NSColor.controlAccentColor.withAlphaComponent(0.15).setFill()
                rect.fill()
                NSColor.controlAccentColor.setFill()
                NSRect(x: rect.minX, y: rect.maxY - max(2, 2 * appliedZoom), width: rect.width, height: max(2, 2 * appliedZoom)).fill()
            }

            NSColor.separatorColor.withAlphaComponent(0.55).setFill()
            NSRect(x: rect.maxX - 0.8, y: rect.minY + 3, width: 0.8, height: max(0, rect.height - 6)).fill()

            let title = table.tableColumns[index].title
            let font = isSelected ? fontActive : fontNormal
            let fg: NSColor = isSelected ? .controlAccentColor : (dc < 0 ? .tertiaryLabelColor : .secondaryLabelColor)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: fg,
                .paragraphStyle: pStyle
            ]
            let lineH = ceil(font.ascender - font.descender + font.leading)
            let y = rect.minY + max(0, floor((rect.height - lineH) * 0.5))
            (title as NSString).draw(in: NSRect(x: rect.minX + 3, y: y, width: max(0, rect.width - 6), height: lineH + 2), withAttributes: attrs)
        }

        let lastColRightEdge: CGFloat = colCount > 0 ? headerRect(ofColumn: colCount - 1).maxX : 0
        if lastColRightEdge > 0 && clampedDirty.maxX > lastColRightEdge {
            let gx = max(clampedDirty.minX, lastColRightEdge)
            ProSpreadsheetTextFieldCell.headerGutterBackground(effectiveAppearance.name).setFill()
            NSRect(x: gx, y: bounds.minY, width: clampedDirty.maxX - gx, height: bounds.height).fill()
        }

        let borderRight = min(clampedDirty.maxX, lastColRightEdge > 0 ? lastColRightEdge : clampedDirty.maxX)
        if borderRight > clampedDirty.minX {
            NSColor.separatorColor.withAlphaComponent(0.75).setFill()
            NSRect(x: clampedDirty.minX, y: bounds.maxY - 0.8, width: borderRight - clampedDirty.minX, height: 0.8).fill()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard let table = tableView as? CellGridTable, let editor = table.editor,
              !editor.isBusy else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let column = resizableColumn(near: point, in: table) {
            if event.clickCount == 2, let colID = Int(column.identifier.rawValue), colID >= 0 {
                table.endDirectTyping()
                editor.autoFitColumn(colID)
                table.window?.makeFirstResponder(table)
                return
            }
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
        if c == -1 {
            table.endDirectTyping()
            table.window?.makeFirstResponder(table)
            table.editor?.onActivate?()
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.addItem(GridActionMenuItem(title: "全选数据区", symbol: "selection.pin.in.out", keyEquivalent: "a") { [weak editor] in
                editor?.selectAllDataOrSheet()
            })
            menu.addItem(GridActionMenuItem(title: "一键冻结 Luban 表头（##）", symbol: "pin") { [weak editor] in
                editor?.freezeLubanHeaders()
            })
            menu.addItem(GridActionMenuItem(title: "适配列宽", symbol: "arrow.left.and.right") { [weak editor] in
                editor?.fitColumns()
            })
            if editor.frozenRows > 0 || editor.frozenColumns > 0 {
                menu.addItem(.separator())
                menu.addItem(GridActionMenuItem(title: "取消全部冻结", symbol: "pin.slash") { [weak editor] in
                    guard let editor else { return }
                    editor.frozenRows = 0
                    editor.frozenColumns = 0
                    editor.revision += 1
                })
            }
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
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
        let canDeleteCols = selectedColumns.upperBound < editor.usedColumnCount
        let colLabel = GridAddress.columnName(c)

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(makeGridInsertMenuItem(
            GridInsertMenuItem(title: "在左侧插入列", systemImage: "rectangle.insert.column.left",
                               maximumCount: max(1, GridEditorModel.maxColumns - c),
                               action: { [weak editor] count in
                                   editor?.insert(axis: .columns, at: c, count: count)
                               }),
            in: menu
        ))
        menu.addItem(makeGridInsertMenuItem(
            GridInsertMenuItem(title: "在右侧插入列", systemImage: "rectangle.insert.column.right",
                               maximumCount: max(1, GridEditorModel.maxColumns - (c + 1)),
                               action: { [weak editor] count in
                                   editor?.insert(axis: .columns, at: c + 1, count: count)
                               }),
            in: menu
        ))
        menu.addItem(.separator())
        menu.addItem(GridActionMenuItem(title: "自动适配 \(colLabel) 列宽度", symbol: "arrow.left.and.right") { [weak editor] in
            editor?.autoFitColumn(c)
        })
        menu.addItem(GridActionMenuItem(title: "按 \(colLabel) 列升序排序（跳过表头）", symbol: "arrow.up") { [weak editor] in
            editor?.sortColumn(c, ascending: true)
        })
        menu.addItem(GridActionMenuItem(title: "按 \(colLabel) 列降序排序（跳过表头）", symbol: "arrow.down") { [weak editor] in
            editor?.sortColumn(c, ascending: false)
        })
        menu.addItem(.separator())
        menu.addItem(GridActionMenuItem(title: deleteCount > 1 ? "复制所选 \(deleteCount) 列" : "复制 \(colLabel) 列", symbol: "doc.on.clipboard", keyEquivalent: "c") { [weak editor] in
            editor?.copy()
        })
        menu.addItem(GridActionMenuItem(title: deleteCount > 1 ? "清空所选 \(deleteCount) 列内容" : "清空 \(colLabel) 列内容", symbol: "eraser") { [weak editor] in
            editor?.clearSelection()
        })
        menu.addItem(GridActionMenuItem(title: "冻结到 \(colLabel) 列", symbol: "pin") { [weak editor] in
            guard let editor else { return }
            editor.frozenColumns = min(c + 1, max(0, editor.columnCount - 1))
            editor.revision += 1
        })
        if editor.frozenColumns > 0 {
            menu.addItem(GridActionMenuItem(title: "取消列冻结", symbol: "pin.slash") { [weak editor] in
                guard let editor else { return }
                editor.frozenColumns = 0
                editor.revision += 1
            })
        }
        menu.addItem(.separator())
        let delTitle = deleteCount > 1 ? "删除所选 \(deleteCount) 列" : "删除 \(colLabel) 列"
        menu.addItem(GridActionMenuItem(title: delTitle, symbol: "trash", enabled: canDeleteCols) { [weak editor] in
            editor?.remove(axis: .columns, at: deleteStart, count: deleteCount)
        })
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
    override func mouseDragged(with event: NSEvent) {
        if let column = resizingColumn {
            let point = convert(event.locationInWindow, from: nil)
            column.width = min(column.maxWidth, max(column.minWidth, resizeStartWidth + point.x - resizeStartX))
            tableView?.tile()
            tableView?.needsDisplay = true
            needsDisplay = true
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

private final class NonInteractiveFreezeLine: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        clipsToBounds = true
    }
    required init?(coder: NSCoder) {
        super.init(coder: coder)
        clipsToBounds = true
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.intersection(dirtyRect)
        guard !r.isNull, !r.isEmpty else { return }
        NSColor.separatorColor.withAlphaComponent(0.9).setFill()
        r.fill()
    }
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
    private var lastAdaptiveRows = false
    private var lastSelectedRows: ClosedRange<Int>?
    private var lastSelectedCols: ClosedRange<Int>?
    private var lastAnchor = GridAddress(row: 0, column: 0)
    private var lastSearchRequest = -1
    private var scrollRestoreGeneration = 0
    private let freezeVerticalLine = NonInteractiveFreezeLine()
    private let freezeHorizontalLine = NonInteractiveFreezeLine()
    var fillOptionsButton: NSButton?
    var fillOptionsPopover: NSPopover?
    private var fillOptionsObservation: AnyCancellable?
    override var isFlipped: Bool { true }
    init(_ model: GridEditorModel) {
        self.model = model
        super.init(frame: .zero)
        freezeVerticalLine.isHidden = true
        freezeHorizontalLine.isHidden = true
        addSubview(freezeVerticalLine)
        addSubview(freezeHorizontalLine)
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
        bindFastModelCallbacks()
        update()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit {
        observations.forEach { NotificationCenter.default.removeObserver($0) }
        fillOptionsObservation?.cancel()
        MainActor.assumeIsolated {
            regions.forEach { $0.teardown() }
        }
    }

    private func bindFastModelCallbacks() {
        model.onFastSelectionChange = { [weak self] oldRows, oldCols, oldAnchor in
            guard let self else { return }
            self.applyFastSelectionUpdate(oldRows: oldRows, oldCols: oldCols, oldAnchor: oldAnchor)
        }
        model.onFastCellReload = { [weak self] addresses in
            guard let self else { return }
            self.applyFastCellReload(addresses)
        }
    }

    private func applyFastSelectionUpdate(oldRows: ClosedRange<Int>, oldCols: ClosedRange<Int>, oldAnchor: GridAddress) {
        lastSelectionRevision = model.selectionRevision
        lastSelectedRows = model.rows
        lastSelectedCols = model.columns
        lastAnchor = model.anchor
        guard !regions.contains(where: { $0.table.editedRow >= 0 }) else { return }

        let newRows = model.rows
        let newCols = model.columns
        let newAnchor = model.anchor
        let colsChanged = oldCols != newCols

        for region in regions {
            let table = region.table
            let visible = table.rows(in: table.visibleRect)
            if visible.length > 0 {
                let visStart = table.rowOffset + visible.location
                let visEnd = visStart + visible.length - 1

                // 1) Reload ONLY row-header column (col 0 when columnOffset == -1)
                if table.columnOffset == -1, table.numberOfColumns > 0 {
                    var hdrRows = IndexSet()
                    let lo1 = max(oldRows.lowerBound, visStart), hi1 = min(oldRows.upperBound, visEnd)
                    if lo1 <= hi1 { hdrRows.insert(integersIn: (lo1 - table.rowOffset)...(hi1 - table.rowOffset)) }
                    let lo2 = max(newRows.lowerBound, visStart), hi2 = min(newRows.upperBound, visEnd)
                    if lo2 <= hi2 { hdrRows.insert(integersIn: (lo2 - table.rowOffset)...(hi2 - table.rowOffset)) }
                    if !hdrRows.isEmpty {
                        table.reloadData(forRowIndexes: hdrRows, columnIndexes: IndexSet(integer: 0))
                    }
                }

                // 2) Reload ONLY old/new anchor cell if anchor changed (for formula/number display text swap)
                if oldAnchor != newAnchor {
                    for addr in [oldAnchor, newAnchor] {
                        if region.range.contains(addr.row), let lc = table.localColumn(forDataColumn: addr.column) {
                            table.reloadData(forRowIndexes: IndexSet(integer: addr.row - table.rowOffset),
                                             columnIndexes: IndexSet(integer: lc))
                        }
                    }
                }
            }

            // 3) Dirty-rect invalidation for 120Hz selection box + active-row highlight
            var dirty = NSRect.null
            if let r1 = table.gridRangeRect(rows: oldRows, columns: oldCols) {
                dirty = dirty.union(r1.insetBy(dx: -14, dy: -14))
            }
            if let r2 = table.gridRangeRect(rows: newRows, columns: newCols) {
                dirty = dirty.union(r2.insetBy(dx: -14, dy: -14))
            }
            if model.highlightActiveRow && oldAnchor.row != newAnchor.row {
                for r in [oldAnchor.row, newAnchor.row] where region.range.contains(r) {
                    dirty = dirty.union(table.rect(ofRow: r - table.rowOffset))
                }
            }
            if !dirty.isNull {
                table.setNeedsDisplay(dirty)
            } else {
                table.needsDisplay = true
            }

            if colsChanged {
                table.headerView?.needsDisplay = true
            }
        }
        updateFillOptionsButton()
        revealActiveSearchMatchIfNeeded()
    }

    private func applyFastCellReload(_ addresses: Set<GridAddress>) {
        lastRevision = model.revision
        guard !regions.contains(where: { $0.table.editedRow >= 0 }) else { return }
        for region in regions {
            let table = region.table
            var rowSet = IndexSet()
            var colSet = IndexSet()
            for addr in addresses where region.range.contains(addr.row) {
                if let lc = table.localColumn(forDataColumn: addr.column) {
                    rowSet.insert(addr.row - table.rowOffset)
                    colSet.insert(lc)
                }
            }
            if !rowSet.isEmpty && !colSet.isEmpty {
                table.reloadData(forRowIndexes: rowSet, columnIndexes: colSet)
                for lr in rowSet {
                    table.setNeedsDisplay(table.rect(ofRow: lr))
                }
            }
        }
        updateFillOptionsButton()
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

    @discardableResult
    private func revealActiveSearchMatchNow(allowSelfLayout: Bool = true) -> Bool {
        guard let address = model.pendingRevealAddress ?? model.activeSearchAddress else { return false }
        guard bounds.width > 20, bounds.height > 20 else { return false }
        guard let regionIndex = regions.firstIndex(where: {
            $0.range.contains(address.row) &&
            $0.table.tableColumns.contains { $0.identifier.rawValue == String(address.column) }
        }) else { return false }
        let region = regions[regionIndex]
        scrollRestoreGeneration += 1
        if allowSelfLayout {
            layoutSubtreeIfNeeded()
        }
        region.table.tile()
        region.alignDocumentToHeader()
        region.scroll.layoutSubtreeIfNeeded()

        let clip = region.scroll.contentView
        let vis = clip.bounds
        guard vis.width > 20, vis.height > 20 else { return false }

        let localRow = address.row - region.table.rowOffset
        guard localRow >= 0, localRow < region.table.numberOfRows,
              let localColumn = region.table.tableColumns.firstIndex(where: {
                  $0.identifier.rawValue == String(address.column)
              }) else { return false }

        // Ensure the table document frame covers all rows before clamping scroll bounds.
        if region.table.numberOfRows > 0 {
            let lastRowRect = region.table.rect(ofRow: region.table.numberOfRows - 1)
            if region.table.frame.height < lastRowRect.maxY {
                region.table.setFrameSize(NSSize(width: region.table.frame.width, height: lastRowRect.maxY))
            }
        }

        let cellFrame = region.table.frameOfCell(atColumn: localColumn, row: localRow)
        let docOrigin = region.table.frame.origin
        let cellInDoc = cellFrame.offsetBy(dx: docOrigin.x, dy: docOrigin.y)
        let maxPt = maxScrollOrigin(of: region)

        var target = vis.origin
        // Center vertically when cell is outside the comfortable middle band
        if cellInDoc.minY < vis.minY + 36 || cellInDoc.maxY > vis.maxY - 36 {
            let centeredY = cellInDoc.midY - vis.height * 0.5
            target.y = min(max(0, centeredY), maxPt.y)
        }
        // Bring horizontally into view with generous margin
        if cellInDoc.minX < vis.minX + 24 {
            target.x = min(max(0, cellInDoc.minX - 48), maxPt.x)
        } else if cellInDoc.maxX > vis.maxX - 24 {
            target.x = min(max(0, cellInDoc.midX - vis.width * 0.5), maxPt.x)
        }

        clip.setBoundsOrigin(target)
        region.scroll.reflectScrolledClipView(clip)
        if regions.count == 4 {
            sync(from: regionIndex)
        } else {
            region.synchronizeHeaderHorizontalOffset()
        }

        let afterVis = clip.bounds
        return afterVis.height > 20
            && cellInDoc.minY >= afterVis.minY - 1
            && cellInDoc.maxY <= afterVis.maxY + 1
    }

    private func revealActiveSearchMatchIfNeeded() {
        guard model.searchRequest != lastSearchRequest else { return }
        lastSearchRequest = model.searchRequest
        let requestID = model.searchRequest
        guard model.pendingRevealAddress != nil || model.activeSearchAddress != nil else { return }
        _ = revealActiveSearchMatchNow()
        // On cold start or tab switch, SwiftUI may mount FrozenGridView with zero
        // bounds and NSTableView may finish measuring rows on subsequent layout turns.
        // Retry across short layout passes and only clear pendingRevealAddress once
        // the viewport has settled so deep targets (e.g. row 130+) stay centered.
        let delays: [TimeInterval] = [0.02, 0.10, 0.25]
        for (idx, delay) in delays.enumerated() {
            let isFinal = idx == delays.count - 1
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.lastSearchRequest == requestID,
                      self.model.searchRequest == requestID else { return }
                let revealed = self.revealActiveSearchMatchNow()
                if isFinal || (idx >= 1 && revealed) {
                    _ = self.model.consumePendingRevealAddress()
                }
            }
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
            regions.forEach { $0.teardown() }
            regions = []
            if r == 0 && c == 0 {
                // The ordinary view must be one NSTableView. Splitting the row
                // numbers and data into two scrolling tables causes subtle
                // one-row drift from independent header/clip-view geometry.
                regions = [GridRegion(model, rows: 0..<model.rowCount,
                                      columns: -1..<model.columnCount, header: true, isFrozenSplit: false)]
            } else {
                regions = [
                    GridRegion(model, rows: 0..<r, columns: -1..<c, header: true, isFrozenSplit: true),
                    GridRegion(model, rows: 0..<r, columns: c..<model.columnCount, header: true, isFrozenSplit: true),
                    GridRegion(model, rows: r..<model.rowCount, columns: -1..<c, header: r == 0, isFrozenSplit: true),
                    GridRegion(model, rows: r..<model.rowCount, columns: c..<model.columnCount, header: r == 0, isFrozenSplit: true)
                ]
            }
            for (index, region) in regions.enumerated() {
                region.scroll.frozenHost = regions.count == 4 ? self : nil
                region.scroll.regionIndex = index
                addSubview(region.scroll)
                region.scroll.contentView.postsBoundsChangedNotifications = true
                observations.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                    object: region.scroll.contentView, queue: nil) { [weak self] _ in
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
                if regions.count == 4 {
                    observations.append(NotificationCenter.default.addObserver(forName: NSScrollView.didLiveScrollNotification,
                        object: region.scroll, queue: nil) { [weak self] _ in
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            self.updateFillOptionsButton()
                            self.sync(from: index)
                        }
                    })
                }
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
        let adaptiveChanged = lastAdaptiveRows != model.adaptiveRows
        if adaptiveChanged {
            lastAdaptiveRows = model.adaptiveRows
        }
        let fullReloadNeeded = lastRevision != model.revision || adaptiveChanged
        if fullReloadNeeded {
            lastRevision = model.revision
            lastSelectionRevision = model.selectionRevision
            lastSelectedRows = model.rows
            lastSelectedCols = model.columns
            lastAnchor = model.anchor
            regions.forEach {
                if adaptiveChanged {
                    // Rebind delegate so NSTableView re-queries responds(to: tableView(_:heightOfRow:))!
                    $0.table.delegate = nil
                    $0.table.delegate = $0
                }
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
                $0.table.tile()
                $0.alignDocumentToHeader()
                $0.table.headerView?.needsDisplay = true
            }
            if shouldRestoreFocus {
                let target = regions.first(where: {
                    $0.range.contains(model.anchor.row) &&
                    $0.table.localColumn(forDataColumn: model.anchor.column) != nil
                })?.table ?? regions.last?.table
                if let target { window?.makeFirstResponder(target) }
            }
            needsLayout = true
            updateFillOptionsButton()
            if model.pendingRevealAddress == nil && model.searchRequest == lastSearchRequest {
                restoreScrollPositions(
                    previousOrigins,
                    previousRegionCount: previousRegionCount,
                    previousSignature: previousSignature,
                    revision: revisionToRestore)
            }
        } else if lastSelectionRevision != model.selectionRevision {
            let oldRows = lastSelectedRows ?? model.rows
            let oldCols = lastSelectedCols ?? model.columns
            let oldAnchor = lastAnchor
            applyFastSelectionUpdate(oldRows: oldRows, oldCols: oldCols, oldAnchor: oldAnchor)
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
            freezeVerticalLine.isHidden = true
            freezeHorizontalLine.isHidden = true
            regions[0].alignDocumentToHeader()
            regions[0].scroll.frame = bounds
            regions[0].scroll.hasHorizontalScroller = true
            regions[0].scroll.hasVerticalScroller = true
            updateFillOptionsButton()
            if bounds.width > 20, bounds.height > 20, model.pendingRevealAddress != nil {
                _ = revealActiveSearchMatchNow(allowSelfLayout: false)
            }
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
        if model.frozenColumns > 0 && w > 0 {
            freezeVerticalLine.frame = NSRect(x: w - 0.5, y: 0, width: 1.0, height: bounds.height)
            freezeVerticalLine.isHidden = false
            addSubview(freezeVerticalLine, positioned: .above, relativeTo: nil)
        } else {
            freezeVerticalLine.isHidden = true
        }
        if model.frozenRows > 0 && h > 0 {
            freezeHorizontalLine.frame = NSRect(x: 0, y: h - 0.5, width: bounds.width, height: 1.0)
            freezeHorizontalLine.isHidden = false
            addSubview(freezeHorizontalLine, positioned: .above, relativeTo: nil)
        } else {
            freezeHorizontalLine.isHidden = true
        }
        updateFillOptionsButton()
        if bounds.width > 20, bounds.height > 20, model.pendingRevealAddress != nil {
            _ = revealActiveSearchMatchNow(allowSelfLayout: false)
        }
    }
    private func maxScrollOrigin(of region: GridRegion) -> NSPoint {
        let clip = region.scroll.contentView
        let docFrame = region.scroll.documentView?.frame ?? .zero
        return NSPoint(
            x: max(0, docFrame.maxX - clip.bounds.width),
            y: max(0, docFrame.maxY - clip.bounds.height)
        )
    }

    private func applyOrigin(_ target: NSPoint, to region: GridRegion) {
        let clip = region.scroll.contentView
        let maxPt = maxScrollOrigin(of: region)
        let clamped = NSPoint(
            x: min(max(0, target.x), maxPt.x),
            y: min(max(0, target.y), maxPt.y)
        )
        if abs(clip.bounds.origin.x - clamped.x) > 0.05 || abs(clip.bounds.origin.y - clamped.y) > 0.05 {
            clip.setBoundsOrigin(clamped)
            region.scroll.reflectScrolledClipView(clip)
        }
        region.synchronizeHeaderHorizontalOffset()
    }

    /// Synchronously drives all linked frozen & unfrozen panes in a single CATransaction
    /// so trackpad 120Hz gestures, momentum ticks, and mouse wheels NEVER detach frozen columns or rows.
    func handleFrozenScrollWheel(_ event: NSEvent, from index: Int) {
        guard regions.count == 4, regions.indices.contains(index) else { return }
        let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1.0 : 4.0
        let dx = -event.scrollingDeltaX * multiplier
        let dy = -event.scrollingDeltaY * multiplier
        guard abs(dx) > 0.001 || abs(dy) > 0.001 else { return }

        syncing = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer {
            CATransaction.commit()
            syncing = false
            updateFillOptionsButton()
        }

        // 1. Vertical scroll (locked across left/right siblings!)
        if abs(dy) > 0.001 {
            let scrollTopBand = (index == 0 || index == 1) && !regions[0].scroll.isHidden && maxScrollOrigin(of: regions[0]).y > 0.5
            let leftIdx = scrollTopBand ? 0 : 2
            let rightIdx = scrollTopBand ? 1 : 3
            let sharedMaxY = min(maxScrollOrigin(of: regions[leftIdx]).y, maxScrollOrigin(of: regions[rightIdx]).y)
            let baseY = regions[rightIdx].scroll.contentView.bounds.origin.y
            let targetY = min(max(0, baseY + dy), sharedMaxY)
            for idx in [leftIdx, rightIdx] {
                var pt = regions[idx].scroll.contentView.bounds.origin
                pt.y = targetY
                applyOrigin(pt, to: regions[idx])
            }
        }

        // 2. Horizontal scroll (locked across top/bottom siblings!)
        if abs(dx) > 0.001 {
            let scrollLeftBand = (index == 0 || index == 2) && maxScrollOrigin(of: regions[2]).x > 0.5
            let topIdx = scrollLeftBand ? 0 : 1
            let botIdx = scrollLeftBand ? 2 : 3
            let topVisible = !regions[topIdx].scroll.isHidden
            let sharedMaxX = topVisible
                ? min(maxScrollOrigin(of: regions[topIdx]).x, maxScrollOrigin(of: regions[botIdx]).x)
                : maxScrollOrigin(of: regions[botIdx]).x
            let baseX = regions[botIdx].scroll.contentView.bounds.origin.x
            let targetX = min(max(0, baseX + dx), sharedMaxX)
            for idx in (topVisible ? [topIdx, botIdx] : [botIdx]) {
                var pt = regions[idx].scroll.contentView.bounds.origin
                pt.x = targetX
                applyOrigin(pt, to: regions[idx])
            }
        }
    }

    func sync(from index: Int) {
        guard !syncing, regions.count == 4, regions.indices.contains(index) else { return }
        syncing = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer {
            CATransaction.commit()
            syncing = false
        }
        let source = regions[index].scroll.contentView.bounds.origin
        for other in 0..<4 where other != index {
            if regions[other].scroll.isHidden { continue }
            var point = regions[other].scroll.contentView.bounds.origin
            var changed = false
            if index % 2 == other % 2 && abs(point.x - source.x) > 0.05 {
                point.x = source.x
                changed = true
            }
            if index / 2 == other / 2 && abs(point.y - source.y) > 0.05 {
                point.y = source.y
                changed = true
            }
            if changed {
                applyOrigin(point, to: regions[other])
            }
        }
        regions[index].synchronizeHeaderHorizontalOffset()
    }
}

class WorksheetScrollView: NSScrollView {
    override class var isCompatibleWithResponsiveScrolling: Bool { true }
    weak var editor: GridEditorModel?
    weak var frozenHost: FrozenGridView?
    var regionIndex: Int = 0
    override func magnify(with event: NSEvent) {
        if let tv = documentView as? NSTableView, tv.editedRow >= 0 {
            window?.makeFirstResponder(tv)
        }
        if let editor { editor.setZoom(editor.zoom * (1 + event.magnification)) }
    }
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) {
            if let tv = documentView as? NSTableView, tv.editedRow >= 0 {
                window?.makeFirstResponder(tv)
            }
            if let editor { editor.setZoom(editor.zoom * exp(event.scrollingDeltaY * 0.01)) }
            return
        }

        // In frozen 4-pane mode, drive all linked panes synchronously inside one CATransaction
        // so frozen columns & rows never detach from the scrolling body.
        if let frozenHost, frozenHost.regions.count == 4 {
            frozenHost.handleFrozenScrollWheel(event, from: regionIndex)
            return
        }

        // Native 120Hz ProMotion responsive trackpad scrolling for single-pane sheets!
        // Only intercept horizontal edge overscroll when embedded inside an outer multi-table ScrollView
        // so the outer pane switcher doesn't steal horizontal scroll at table edges.
        if event.hasPreciseScrollingDeltas {
            if enclosingScrollView == nil {
                super.scrollWheel(with: event)
                return
            }
            let clip = contentView
            let documentFrame = documentView?.frame ?? .zero
            let maxX = max(0, documentFrame.maxX - clip.bounds.width)
            let originX = clip.bounds.origin.x
            let dx = event.scrollingDeltaX
            let dy = event.scrollingDeltaY
            let pushingPastHorizontalEdge = abs(dx) > abs(dy) && ((dx > 0 && originX <= 0.5) || (dx < 0 && originX >= maxX - 0.5))
            if !pushingPastHorizontalEdge {
                super.scrollWheel(with: event)
            }
            return
        }

        // Mouse-wheel ticks: apply crisp 4x multiplier and clamp locally
        let clip = contentView
        let documentFrame = documentView?.frame ?? .zero
        let visibleSize = clip.bounds.size
        let maximum = NSPoint(x: max(0, documentFrame.maxX - visibleSize.width),
                              y: max(0, documentFrame.maxY - visibleSize.height))
        let origin = clip.bounds.origin
        let multiplier: CGFloat = 4.0
        let target = NSPoint(
            x: min(max(0, origin.x - event.scrollingDeltaX * multiplier), maximum.x),
            y: min(max(0, origin.y - event.scrollingDeltaY * multiplier), maximum.y))
        if target != origin {
            clip.scroll(to: target)
            reflectScrolledClipView(clip)
        }
    }
}

final class FrozenWorksheetScrollView: WorksheetScrollView {
    override class var isCompatibleWithResponsiveScrolling: Bool { false }
}

final class FrozenCellGridTable: CellGridTable {
    override class var isCompatibleWithResponsiveScrolling: Bool { false }
}

@MainActor
final class GridRegion: NSObject, NSTableViewDelegate, NSTableViewDataSource {
    let model: GridEditorModel
    let range: Range<Int>
    let scroll: WorksheetScrollView
    let table: CellGridTable

    override func responds(to aSelector: Selector) -> Bool {
        if aSelector == #selector(NSTableViewDelegate.tableView(_:heightOfRow:)) {
            return model.adaptiveRows
        }
        return super.responds(to: aSelector)
    }

    init(_ model: GridEditorModel, rows: Range<Int>, columns: Range<Int>, header: Bool, isFrozenSplit: Bool = false) {
        self.model = model; range = rows
        self.scroll = isFrozenSplit ? FrozenWorksheetScrollView() : WorksheetScrollView()
        self.table = isFrozenSplit ? FrozenCellGridTable() : CellGridTable()
        super.init()
        scroll.editor = model
        scroll.minMagnification = 0.5; scroll.maxMagnification = 2.5
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero
        scroll.wantsLayer = true
        scroll.contentView.wantsLayer = true
        table.editor = model; table.rowOffset = rows.lowerBound; table.columnOffset = columns.lowerBound
        table.delegate = self; table.dataSource = self
        table.wantsLayer = true
        table.layerContentsRedrawPolicy = .onSetNeedsDisplay
        table.style = .plain
        table.rowHeight = 29 * model.zoom; table.intercellSpacing = NSSize(width: model.zoom, height: model.zoom)
        table.gridStyleMask = [.solidHorizontalGridLineMask, .solidVerticalGridLineMask]
        table.gridColor = NSColor.separatorColor.withAlphaComponent(0.45)
        table.usesAlternatingRowBackgroundColors = true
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
            let cell = ProSpreadsheetTextFieldCell(textCell: "")
            cell.font = .systemFont(ofSize: 13.5 * model.zoom); cell.lineBreakMode = .byTruncatingTail
            cell.isScrollable = true; cell.isEditable = column >= 0
            definition.dataCell = cell; table.addTableColumn(definition)
        }
        scroll.documentView = table
        scroll.drawsBackground = true; scroll.backgroundColor = .textBackgroundColor
        scroll.horizontalScrollElasticity = .none; scroll.verticalScrollElasticity = .none
        table.reloadData()
        alignDocumentToHeader()
    }

    func teardown() {
        table.dataSource = nil
        table.delegate = nil
        table.editor = nil
        scroll.frozenHost = nil
        scroll.editor = nil
        scroll.removeFromSuperview()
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
        return address == model.anchor ? model.inputText(address) : model.formattedDisplayText(address)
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
        guard let field = cell as? ProSpreadsheetTextFieldCell, let c = Int(tableColumn?.identifier.rawValue ?? "-1") else { return }
        let r = row + range.lowerBound
        field.zoomScale = model.zoom
        if c < 0 {
            field.isRowHeader = true
            field.isRowSelected = model.rows.contains(r)
            field.xlsxStyleIndex = -1
            field.drawsBackground = false
            field.usesSingleLineMode = true
            field.isScrollable = true
            field.wraps = false
            return
        }
        let address = GridAddress(row: r, column: c)
        field.isRowHeader = false
        field.isRowSelected = false
        field.isActiveRow = model.highlightActiveRow && r == model.anchor.row
        field.isEdited = !model.changes.isEmpty && model.changes[address] != nil
        field.isFormulaCell = !model.formulaAddresses.isEmpty && model.hasFormula(address)
        field.isSearchMatch = !model.searchMatchSet.isEmpty && model.searchMatchSet.contains(address)
        field.isActiveSearchMatch = !model.searchMatchSet.isEmpty && model.activeSearchAddress == address
        if model.showsFormatting {
            let styleIdx = model.resolvedCellStyleIndex(address)
            let role = model.lubanRowRole(r)
            field.xlsxStyleIndex = styleIdx
            field.lubanRole = role
            field.isLubanCommentCol = model.isLubanCommentColumn(c)
            if tableView.editedRow == row {
                let style = styleIdx >= 0 ? model.snapshot?.formatting.style(at: styleIdx) : nil
                let editorPt = style?.fontSize ?? (role == .typeHeader ? 12.5 : 13.5)
                let targetFont = ProSpreadsheetTextFieldCell.resolveCachedFont(
                    name: role == .typeHeader ? nil : style?.fontName,
                    size: editorPt * model.zoom,
                    bold: (style?.bold ?? false) || role == .varHeader,
                    italic: false,
                    monospaced: role == .typeHeader
                ).font
                if field.font !== targetFont { field.font = targetFont }
            }
            if model.insertions.isEmpty,
               let formatting = model.snapshot?.formatting,
               !formatting.merges.isEmpty,
               let merge = formatting.mergeRegion(at: address) {
                field.isCoveredMergedCell = merge.origin != address
            } else {
                field.isCoveredMergedCell = false
            }
        } else {
            field.xlsxStyleIndex = -1
            field.lubanRole = .normal
            field.isLubanCommentCol = false
            field.isCoveredMergedCell = false
            if tableView.editedRow == row {
                let targetFont = NSFont.systemFont(ofSize: 13.5 * model.zoom)
                if field.font !== targetFont { field.font = targetFont }
            }
        }
        field.wrapsLines = model.adaptiveRows
        field.drawsBackground = false
        field.usesSingleLineMode = false
        field.isScrollable = !model.adaptiveRows
        field.wraps = model.adaptiveRows
        field.lineBreakMode = model.adaptiveRows ? .byWordWrapping : .byTruncatingTail
    }
}

struct GridEditorPane: View {
    @ObservedObject var model: GridEditorModel
    let title: String
    let exportAction: (() -> Void)?
    let showsSelectionBorder: Bool
    var showsDocumentTitle: Bool = true
    @State private var formulaBarDraft = ""
    @State private var formulaBarAnchor = GridAddress(row: 0, column: 0)
    @FocusState private var formulaBarFocused: Bool
    @FocusState private var searchFieldFocused: Bool
    @State private var showsColumnFilterPopover = false
    @State private var showsJumpPopover = false
    @State private var jumpInput = ""
    var body: some View {
        VStack(spacing: 0) {
            if showsDocumentTitle {
                HStack(spacing: 8) {
                    Image(systemName: "tablecells.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.tint)
                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text("·")
                        .foregroundStyle(.tertiary)
                    Text(model.snapshot?.fileURL.lastPathComponent ?? "选择一张表")
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                Divider().opacity(0.38)
            }

            if let snapshot = model.snapshot {
                // Unified Apple Numbers-Style Ribbon: Sheet Tabs + Grid Tools + Search + Zoom + Save
                HStack(spacing: 7) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(snapshot.sheets) { sheet in
                                let selected = sheet == snapshot.sheet
                                let dirty = model.hasDraft(forSheet: sheet.archivePath)
                                Button {
                                    commitFormulaBar()
                                    model.load(snapshot.fileURL, sheetPath: sheet.archivePath)
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(sheet.name)
                                            .font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                                            .lineLimit(1)
                                        if dirty {
                                            Circle().fill(Color.orange).frame(width: 6, height: 6)
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .frame(height: 25)
                                    .foregroundStyle(selected ? Color.accentColor : Color.primary.opacity(0.75))
                                    .background {
                                        if selected {
                                            Capsule()
                                                .fill(Color.accentColor.opacity(0.13))
                                                .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 0.7))
                                        } else {
                                            Capsule().fill(Color.primary.opacity(0.04))
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .disabled(model.isBusy)
                            }
                        }
                    }
                    .frame(maxWidth: 210)
                    .fixedSize(horizontal: snapshot.sheets.count <= 3, vertical: false)

                    Divider().frame(height: 14).opacity(0.35)

                    HStack(spacing: 5) {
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
                            Label(model.frozenRows + model.frozenColumns == 0 ? "冻结" : "冻结 \(model.frozenRows)×\(model.frozenColumns)", systemImage: "pin")
                        }

                        Menu("编辑") {
                            Button("全选数据区 (⌘A)") { model.selectAllDataOrSheet() }
                            Button("跳转到单元格/行号… (⌘G)") {
                                jumpInput = model.anchor.reference
                                showsJumpPopover = true
                            }
                            Divider()
                            Button("向下填充 (⌘D)") { commitFormulaBar(); model.fillDownSelection() }.disabled(model.isBusy)
                            Button("向右填充 (⌘R)") { commitFormulaBar(); model.fillRightSelection() }.disabled(model.isBusy)
                            Button("克隆第 \(model.anchor.row + 1) 行到下方") { commitFormulaBar(); model.duplicateRowBelow(model.anchor.row) }.disabled(model.isBusy)
                            Divider()
                            Button("选中当前整行") { model.selectRows(model.anchor.row, extending: false) }
                            Button("选中当前整列") { model.selectColumns(model.anchor.column, extending: false) }
                            Button("复制选区 (⌘C)") { model.copy() }
                            Button("粘贴 (⌘V)") { model.paste() }.disabled(model.isBusy)
                        }

                        Menu("排序筛选") {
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
                            Label("体检", systemImage: "checkmark.shield")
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
                                                    Text(issue.address.reference).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                                                }
                                                Text(issue.detail).font(.system(size: 12.5)).lineLimit(2)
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

                        Menu("视图") {
                            Toggle("显示 Excel 颜色与表头格式", isOn: $model.showsFormatting)
                            Toggle("高亮当前活动行参考带", isOn: $model.highlightActiveRow)
                            Divider()
                            Button("适配列宽（当前列可双击列头边线）") { commit(); model.fitColumns() }
                            Button("智能适配行高与列宽") { commit(); model.fitColumns(); model.adaptiveRows = true }
                            Button(model.adaptiveRows ? "关闭自动换行与行高" : "自动换行与行高") { commit(); model.adaptiveRows.toggle() }
                            Divider()
                            Button("恢复默认行高、列宽") { commit(); model.resetCellLayout() }
                        }.help("显示 Excel 原生单元格颜色/字体/边框与 Luban 表头着色；双击列标题分隔线可快速适配单列宽度")

                        GlassFilterChip(label: "格式", isOn: $model.showsFormatting)
                            .help("一键开关 Excel 单元格填充/字体/边框及 Luban 语义高亮")
                    }
                    .font(.system(size: 12.5, weight: .medium))

                    Spacer(minLength: 4)

                    // Compact Search Capsule
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                        TextField("搜索 (⌘F)", text: $model.searchText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12.5))
                            .focused($searchFieldFocused)
                            .onSubmit { model.nextSearchMatch() }
                        if !model.searchText.isEmpty {
                            Button { model.searchText = "" } label: {
                                Image(systemName: "xmark.circle.fill").font(.system(size: 12))
                            }.buttonStyle(.plain).foregroundStyle(.secondary)
                        }
                        if !model.searchSummary.isEmpty {
                            Text(model.searchSummary)
                                .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .fixedSize()
                        }
                        if !model.searchMatches.isEmpty {
                            Button { model.previousSearchMatch() } label: {
                                Image(systemName: "chevron.up").font(.system(size: 11, weight: .semibold))
                            }.buttonStyle(.plain)
                            Button { model.nextSearchMatch() } label: {
                                Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                            }.buttonStyle(.plain)
                        }
                        Button { model.showsReplaceBar.toggle() } label: {
                            Image(systemName: "arrow.2.squarepath")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(model.showsReplaceBar ? Color.accentColor : Color.secondary)
                        }
                        .buttonStyle(.plain)
                        .keyboardShortcut("h", modifiers: .command)
                        .help("查找与替换 (⌘H)")
                    }
                    .padding(.horizontal, 10)
                    .frame(minWidth: 145, idealWidth: 205, maxWidth: 225, minHeight: 27, maxHeight: 27)
                    .background(Color.primary.opacity(0.045), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.6))

                    // Zoom Capsule
                    HStack(spacing: 2) {
                        Button { commit(); model.setZoom(model.zoom - 0.1) } label: {
                            Image(systemName: "minus").font(.system(size: 10.5, weight: .bold))
                                .frame(width: 19, height: 22)
                        }.buttonStyle(.plain)
                        Button { commit(); model.setZoom(1) } label: {
                            Text("\(Int((model.zoom * 100).rounded()))%")
                                .font(.system(size: 12, weight: .medium).monospacedDigit())
                                .frame(width: 40, height: 22)
                        }
                        .buttonStyle(.plain)
                        .help("点击恢复 100% 缩放 · 共 \(snapshot.rowCount) 行 × \(snapshot.columnCount) 列")
                        Button { commit(); model.setZoom(model.zoom + 0.1) } label: {
                            Image(systemName: "plus").font(.system(size: 10.5, weight: .bold))
                                .frame(width: 19, height: 22)
                        }.buttonStyle(.plain)
                    }
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Color.primary.opacity(0.045), in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.6))

                    // Undo + Save + More
                    DECTGlassContainer(spacing: 5) {
                        HStack(spacing: 5) {
                            Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                                .dectGlassButton(prominent: false)
                                .controlSize(.small)
                                .disabled(!model.canUndo || model.isBusy)
                                .help("撤销 ⌘Z")
                            if model.hasPendingChanges {
                                Button("保存\(model.dirtySheetCount > 1 ? " (\(model.dirtySheetCount))" : "")") {
                                    commit(); model.save()
                                }
                                .dectGlassButton(prominent: true, tint: .orange)
                                .controlSize(.small)
                                .disabled(model.isBusy)
                            }
                            Menu {
                                Button("保存修改 (⌘S)") { commit(); model.save() }.disabled(!model.hasPendingChanges || model.isBusy)
                                Button("保存并导表") { commit(); model.save(afterSave: exportAction) }.disabled(exportAction == nil)
                                Button("重新读取") { if let s = model.snapshot { model.load(s.fileURL, sheetPath: s.sheet.archivePath) } }.disabled(model.hasPendingChanges)
                                Divider()
                                Button("外部打开") { if let s = model.snapshot { NSWorkspace.shared.open(s.fileURL) } }
                                Button("在 Finder 中显示") { if let s = model.snapshot { NSWorkspace.shared.activateFileViewerSelecting([s.fileURL]) } }
                            } label: { Image(systemName: "ellipsis.circle") }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .frame(width: 22, height: 22)
                                .disabled(model.isBusy)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)

                if model.showsReplaceBar {
                    Divider().opacity(0.35)
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.2.squarepath")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.tint)
                        TextField("替换为…", text: $model.replaceText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .padding(.horizontal, 10).frame(height: 26)
                            .background(Color.primary.opacity(0.045), in: Capsule())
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
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Color.accentColor.opacity(0.04))
                }

                Divider().opacity(0.38)

                // Clean Edge-to-Edge Apple Numbers Formula & Live Selection Stats Bar
                HStack(spacing: 8) {
                    Button {
                        jumpInput = model.anchor.reference
                        showsJumpPopover = true
                    } label: {
                        Text(model.selectionLabel)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.tint)
                            .padding(.horizontal, 9)
                            .frame(minWidth: 68, minHeight: 24)
                            .background(Color.accentColor.opacity(0.10), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut("g", modifiers: .command)
                    .help("点击输入坐标或行号快速跳转 (⌘G)")
                    .popover(isPresented: $showsJumpPopover) {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.up.right.circle.fill")
                                .foregroundStyle(.tint)
                            TextField("如 F120 或行号 200", text: $jumpInput)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 13))
                                .frame(width: 155)
                                .onSubmit {
                                    if model.parseAndJump(to: jumpInput) {
                                        showsJumpPopover = false
                                    }
                                }
                            Button("跳转") {
                                if model.parseAndJump(to: jumpInput) {
                                    showsJumpPopover = false
                                }
                            }
                            .dectGlassButton(prominent: true)
                            .controlSize(.small)
                        }
                        .padding(12)
                    }

                    Text("fx")
                        .font(.system(size: 13, weight: .semibold, design: .serif).italic())
                        .foregroundStyle(model.hasFormula(model.anchor) ? Color.green : Color.secondary.opacity(0.65))
                    TextField("输入单元格内容或公式…", text: $formulaBarDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13.5))
                        .focused($formulaBarFocused)
                        .onSubmit { commitFormulaBar(); commit() }
                        .onChange(of: formulaBarFocused) { _, focused in
                            if !focused { commitFormulaBar() }
                        }
                        .disabled(model.isBusy)

                    if let stats = model.selectionStats {
                        Button {
                            if stats.numericCount > 0 {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(GridSelectionStats.fmt(stats.sum), forType: .string)
                                model.message = "已复制选区求和结果：\(GridSelectionStats.fmt(stats.sum))"
                                model.isError = false
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if stats.numericCount > 0 {
                                    Text("计数 \(stats.nonEmptyCount)")
                                    Text("·").foregroundStyle(.quaternary)
                                    Text("求和 \(GridSelectionStats.fmt(stats.sum))")
                                        .fontWeight(.semibold)
                                        .foregroundStyle(.primary)
                                    Text("·").foregroundStyle(.quaternary)
                                    Text("均值 \(GridSelectionStats.fmt(stats.average))")
                                } else {
                                    Text("非空 \(stats.nonEmptyCount) / \(stats.cellCount) 格")
                                }
                            }
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
                            .background(Color.primary.opacity(0.05), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(stats.numericCount > 0
                              ? "选区 \(stats.cellCount) 格 · 非空 \(stats.nonEmptyCount) · 数值 \(stats.numericCount) · 求和 \(GridSelectionStats.fmt(stats.sum)) · 均值 \(GridSelectionStats.fmt(stats.average)) · 最小 \(GridSelectionStats.fmt(stats.minVal)) · 最大 \(GridSelectionStats.fmt(stats.maxVal))（点击复制求和）"
                              : "选区共 \(stats.cellCount) 个单元格，其中非空 \(stats.nonEmptyCount) 个")
                        .fixedSize()
                    } else {
                        Text("\(snapshot.rowCount)行 × \(snapshot.columnCount)列")
                            .font(.system(size: 12).monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .fixedSize()
                    }

                    if formulaBarDraft != model.inputText(formulaBarAnchor) {
                        Button { commitFormulaBar(); commit() } label: {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 14.5))
                                .foregroundStyle(.green)
                        }
                        .buttonStyle(.plain)
                        .help("提交修改")
                    }
                    Button { commitFormulaBar(); commit(); model.showingFullContent = true } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("展开查看当前单元格完整内容")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)

                Divider().opacity(0.45)
                CellGrid(model: model)
            } else if model.isBusy {
                VStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.regular)
                    Text("正在读取表格…")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                ContentUnavailableView("选择一张表", systemImage: "tablecells", description: Text("从左侧选择表格，或打开另一项目的同名表并排编辑。"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let message = model.message {
                Divider().opacity(0.38)
                HStack(spacing: 6) {
                    Image(systemName: model.isError ? "exclamationmark.triangle.fill" : "info.circle.fill")
                        .font(.system(size: 12.5))
                        .foregroundStyle(model.isError ? Color.red : Color.secondary)
                    Text(message)
                        .font(.system(size: 12.5))
                        .foregroundStyle(model.isError ? Color.red : Color.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(model.isError ? Color.red.opacity(0.07) : Color.clear)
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
        .onChange(of: model.uiSelectionTick) { _, _ in
            if formulaBarFocused { commitFormulaBar() }
            syncFormulaBar()
        }
        .onChange(of: model.revision) { _, _ in
            if !formulaBarFocused { syncFormulaBar() }
        }
        .onChange(of: model.focusSearchTrigger) { _, _ in
            searchFieldFocused = true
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
