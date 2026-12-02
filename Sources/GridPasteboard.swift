import AppKit
import Foundation
import UniformTypeIdentifiers
import libxml2

extension GridClipboard {
    static func values(from pasteboard: NSPasteboard) throws -> [[String]]? {
        let tabularTypeNames = [NSPasteboard.PasteboardType.tabularText.rawValue,
                                UTType.tabSeparatedText.identifier, UTType.utf8TabSeparatedText.identifier,
                                "NSTabularTextPboardType"]
        let tabular = tabularTypeNames.lazy.compactMap {
            pasteboard.string(forType: NSPasteboard.PasteboardType($0))
        }.first.map { decode($0) }
        let plain = pasteboard.string(forType: .string).map { text in
            text.contains(where: { $0 == "\t" || $0.isNewline }) ? decode(text) : [[text]]
        }
        // Some browser spreadsheets publish a flattened text flavor alongside
        // the HTML table. Prefer the representation that actually has columns.
        if let tabular, tabular.contains(where: { $0.count > 1 }) { return tabular }
        if let plain, plain.contains(where: { $0.count > 1 }) { return plain }
        if let html = pasteboard.string(forType: .html), let rows = try htmlTable(html) { return rows }
        let csvType = NSPasteboard.PasteboardType(UTType.commaSeparatedText.identifier)
        if let csv = pasteboard.string(forType: csvType) { return decode(csv, separator: ",") }
        return tabular ?? plain
    }

    private static func htmlTable(_ html: String) throws -> [[String]]? {
        // Windows-style HTML clipboard data may be prefixed with byte offsets.
        guard let start = html.firstIndex(of: "<") else { return nil }
        let content = String(html[start...])
        let limit = WorkspaceError(message: "单次最多粘贴 50,000 个单元格，内置视图支持前 256 列。")
        let length = content.utf8.count
        guard length <= 32 * 1024 * 1024 else { throw limit }
        let options = HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue | HTML_PARSE_NODEFDTD.rawValue
        guard let document = content.withCString({ htmlReadMemory($0, Int32(length), nil, "UTF-8", Int32(options)) }) else {
            return nil
        }
        defer { xmlFreeDoc(document) }
        guard let root = xmlDocGetRootElement(document), let table = firstTable(in: root) else { return nil }
        let sourceRows = children(of: table).flatMap { element -> [HTMLNode] in
            switch elementName(element) {
            case "tr": return [element]
            case "thead", "tbody", "tfoot": return children(of: element).filter { elementName($0) == "tr" }
            default: return []
            }
        }
        var occupied: [Int: Int] = [:]
        var result: [[String]] = []
        var cellCount = 0
        for (index, sourceRow) in sourceRows.enumerated() {
            let cells = children(of: sourceRow).filter {
                elementName($0) == "td" || elementName($0) == "th"
            }
            var row: [String] = []
            for cell in cells {
                while (occupied[row.count] ?? 0) > index { row.append("") }
                let columnSpan = span("colspan", of: cell)
                let rowSpan = min(sourceRows.count - index, span("rowspan", of: cell))
                guard columnSpan <= 256 - row.count else { throw limit }
                if rowSpan > 1 {
                    for column in row.count..<(row.count + columnSpan) { occupied[column] = index + rowSpan }
                }
                row.append(cellText(cell).replacingOccurrences(of: "\u{00a0}", with: " "))
                row.append(contentsOf: repeatElement("", count: columnSpan - 1))
            }
            if let lastColumn = occupied.filter({ $0.value > index }).keys.max(), lastColumn >= row.count {
                row.append(contentsOf: repeatElement("", count: lastColumn - row.count + 1))
            }
            guard !row.isEmpty else { continue }
            cellCount += row.count
            guard cellCount <= 50_000 else { throw limit }
            result.append(row)
        }
        return result.isEmpty ? nil : result
    }

    private typealias HTMLNode = UnsafeMutablePointer<xmlNode>

    private static func elementName(_ node: HTMLNode) -> String? {
        guard node.pointee.type == XML_ELEMENT_NODE, let name = node.pointee.name else { return nil }
        return String(cString: name)
    }

    private static func children(of node: HTMLNode) -> [HTMLNode] {
        var children: [HTMLNode] = []
        var child = node.pointee.children
        while let current = child {
            children.append(current)
            child = current.pointee.next
        }
        return children
    }

    private static func firstTable(in node: HTMLNode) -> HTMLNode? {
        if elementName(node) == "table" { return node }
        for child in children(of: node) {
            if let table = firstTable(in: child) { return table }
        }
        return nil
    }

    private static func span(_ name: String, of node: HTMLNode) -> Int {
        let attribute = (Array(name.utf8) + [0]).withUnsafeBufferPointer { xmlGetProp(node, $0.baseAddress) }
        guard let value = attribute else { return 1 }
        defer { xmlFree(value) }
        return max(1, Int(String(cString: value)) ?? 1)
    }

    private static func cellText(_ node: HTMLNode) -> String {
        if node.pointee.type == XML_TEXT_NODE || node.pointee.type == XML_CDATA_SECTION_NODE {
            return node.pointee.content.map { String(cString: $0) } ?? ""
        }
        switch elementName(node) {
        case "br": return "\n"
        case "script", "style": return ""
        default: return children(of: node).map(cellText).joined()
        }
    }
}
