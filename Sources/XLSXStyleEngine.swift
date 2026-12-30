import AppKit
import Foundation

// MARK: - Resolved XLSX Cell Style & Sheet Layout Metadata

enum GridHorizontalAlignment: UInt8, Equatable, Sendable {
    case general = 0
    case left = 1
    case center = 2
    case right = 3
}

struct GridBorderEdge: Equatable, Sendable {
    let width: CGFloat
    let rgba: UInt32
}

struct GridCellBorders: Equatable, Sendable {
    var top: GridBorderEdge?
    var bottom: GridBorderEdge?
    var left: GridBorderEdge?
    var right: GridBorderEdge?

    var hasAny: Bool { top != nil || bottom != nil || left != nil || right != nil }
}

struct GridCellStyle: Equatable, Sendable {
    var fontName: String? = nil
    var fontSize: CGFloat = 13.0
    var bold: Bool = false
    var italic: Bool = false
    var underline: Bool = false
    var strikethrough: Bool = false
    var textRGBA: UInt32? = nil
    var fillRGBA: UInt32? = nil
    var alignment: GridHorizontalAlignment = .general
    var wrapText: Bool = false
    var numFmtId: Int = 0
    var numFmtCode: String? = nil
    var borders: GridCellBorders = GridCellBorders()

    var nsTextColor: NSColor? { textRGBA.map(Self.nsColor) }
    var nsFillColor: NSColor? { fillRGBA.map(Self.nsColor) }

    static func nsColor(_ rgba: UInt32) -> NSColor {
        let r = CGFloat((rgba >> 24) & 0xFF) / 255.0
        let g = CGFloat((rgba >> 16) & 0xFF) / 255.0
        let b = CGFloat((rgba >> 8) & 0xFF) / 255.0
        let a = CGFloat(rgba & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: a)
    }
}

struct GridMergeRegion: Equatable, Hashable, Sendable {
    let startRow: Int
    let endRow: Int
    let startColumn: Int
    let endColumn: Int

    func contains(row: Int, column: Int) -> Bool {
        row >= startRow && row <= endRow && column >= startColumn && column <= endColumn
    }

    var origin: GridAddress { GridAddress(row: startRow, column: startColumn) }
}

struct GridSheetFormatting: Sendable {
    var styles: [GridCellStyle] = []
    var cellStyleIndices: [GridAddress: Int] = [:]
    var rowStyleIndices: [Int: Int] = [:]
    var columnStyleIndices: [Int: Int] = [:]
    var columnWidthsPt: [Int: CGFloat] = [:]
    var rowHeightsPt: [Int: CGFloat] = [:]
    var merges: [GridMergeRegion] = []
    var mergeByCell: [GridAddress: Int] = [:]
    var frozenRows: Int = 0
    var frozenColumns: Int = 0

    static let empty = GridSheetFormatting()

    func resolvedStyleIndex(for address: GridAddress) -> Int {
        guard !styles.isEmpty else { return -1 }
        if let idx = cellStyleIndices[address], styles.indices.contains(idx) {
            return idx
        }
        if let idx = rowStyleIndices[address.row], styles.indices.contains(idx) {
            return idx
        }
        if let idx = columnStyleIndices[address.column], styles.indices.contains(idx) {
            return idx
        }
        return -1
    }

    func style(at index: Int) -> GridCellStyle? {
        styles.indices.contains(index) ? styles[index] : nil
    }

    func resolvedStyle(for address: GridAddress) -> GridCellStyle? {
        let idx = resolvedStyleIndex(for: address)
        return idx >= 0 ? styles[idx] : nil
    }

    func mergeRegion(at address: GridAddress) -> GridMergeRegion? {
        guard let idx = mergeByCell[address], merges.indices.contains(idx) else { return nil }
        return merges[idx]
    }
}

// MARK: - XLSX Theme & Stylesheet Parser (xl/theme/theme1.xml + xl/styles.xml)

enum XLSXStyleParser {
    // Standard Office 2013+ Default Theme Palette (0:lt1, 1:dk1, 2:lt2, 3:dk2, 4..9:accent1..6, 10:hlink, 11:folHlink)
    static let defaultThemeRGB: [UInt32] = [
        0xFFFFFF, // 0 lt1 (window/light)
        0x000000, // 1 dk1 (text/dark)
        0xE7E6E6, // 2 lt2
        0x44546A, // 3 dk2
        0x4472C4, // 4 accent1
        0xED7D31, // 5 accent2
        0xA5A5A5, // 6 accent3
        0xFFC000, // 7 accent4
        0x5B9BD5, // 8 accent5
        0x70AD47, // 9 accent6
        0x0563C1, // 10 hlink
        0x954F72  // 11 folHlink
    ]

    // Legacy Excel 64-entry Indexed Color Palette
    static let indexedRGB: [Int: UInt32] = [
        0: 0x000000, 1: 0xFFFFFF, 2: 0xFF0000, 3: 0x00FF00, 4: 0x0000FF, 5: 0xFFFF00, 6: 0xFF00FF, 7: 0x00FFFF,
        8: 0x000000, 9: 0xFFFFFF, 10: 0xFF0000, 11: 0x00FF00, 12: 0x0000FF, 13: 0xFFFF00, 14: 0xFF00FF, 15: 0x00FFFF,
        16: 0x800000, 17: 0x008000, 18: 0x000080, 19: 0x808000, 20: 0x800080, 21: 0x008080, 22: 0xC0C0C0, 23: 0x808080,
        24: 0x9999FF, 25: 0x993366, 26: 0xFFFFCC, 27: 0xCCFFFF, 28: 0x660066, 29: 0xFF8080, 30: 0x0066CC, 31: 0xCCCCFF,
        32: 0x000080, 33: 0xFF00FF, 34: 0xFFFF00, 35: 0x00FFFF, 36: 0x800080, 37: 0x800000, 38: 0x008080, 39: 0x0000FF,
        40: 0x00CCFF, 41: 0xCCFFFF, 42: 0xCCFFCC, 43: 0xFFFF99, 44: 0x99CCFF, 45: 0xFF99CC, 46: 0xCC99FF, 47: 0xFFCC99,
        48: 0x3366FF, 49: 0x33CCCC, 50: 0x99CC00, 51: 0xFFCC00, 52: 0xFF9900, 53: 0xFF6600, 54: 0x666699, 55: 0x969696,
        56: 0x003366, 57: 0x339966, 58: 0x003300, 59: 0x333300, 60: 0x993300, 61: 0x993366, 62: 0x333399, 63: 0x333333
    ]

    static func parseThemeColors(_ data: Data?) -> [UInt32] {
        guard let data else { return defaultThemeRGB }
        let delegate = ThemeSAXDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse(), delegate.colors.count >= 10 else { return defaultThemeRGB }
        return delegate.colors
    }

    static func parseStyles(_ data: Data?, themeRGB: [UInt32]) -> [GridCellStyle] {
        guard let data else { return [] }
        let delegate = StylesSAXDelegate(themeRGB: themeRGB)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else { return [] }
        return delegate.buildResolvedStyles()
    }

    // MARK: - Color Resolution (ARGB Hex + Office Theme Index + HLS Tint + Indexed)

    static func resolveColor(attributes: [String: String], themeRGB: [UInt32]) -> UInt32? {
        if let rgbHex = attributes["rgb"], let argb = UInt32(rgbHex, radix: 16) {
            if rgbHex.count == 8 {
                let a = (argb >> 24) & 0xFF
                let rgb = argb & 0xFFFFFF
                return (rgb << 8) | (a == 0 ? 0xFF : a)
            } else if rgbHex.count == 6 {
                return (argb << 8) | 0xFF
            }
        }
        if let themeStr = attributes["theme"], let idx = Int(themeStr) {
            // Note: OOXML swaps theme 0 (lt1) & 1 (dk1), and 2 (lt2) & 3 (dk2) in styles.xml!
            let mapped: Int
            switch idx {
            case 0: mapped = 0 // lt1
            case 1: mapped = 1 // dk1
            case 2: mapped = 2 // lt2
            case 3: mapped = 3 // dk2
            default: mapped = idx
            }
            let baseRGB = themeRGB.indices.contains(mapped) ? themeRGB[mapped] : (defaultThemeRGB.indices.contains(mapped) ? defaultThemeRGB[mapped] : 0x000000)
            let tint = attributes["tint"].flatMap(Double.init) ?? 0
            let tinted = applyTint(rgb: baseRGB, tint: tint)
            return (tinted << 8) | 0xFF
        }
        if let idxStr = attributes["indexed"], let idx = Int(idxStr), let base = indexedRGB[idx] {
            return (base << 8) | 0xFF
        }
        return nil
    }

    static func applyTint(rgb: UInt32, tint: Double) -> UInt32 {
        guard abs(tint) > 0.0001 else { return rgb }
        let r = Double((rgb >> 16) & 0xFF) / 255.0
        let g = Double((rgb >> 8) & 0xFF) / 255.0
        let b = Double(rgb & 0xFF) / 255.0

        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        var l = (maxC + minC) * 0.5
        var h = 0.0
        var s = 0.0

        if maxC != minC {
            let d = maxC - minC
            s = l > 0.5 ? d / (2.0 - maxC - minC) : d / (maxC + minC)
            if maxC == r {
                h = (g - b) / d + (g < b ? 6.0 : 0.0)
            } else if maxC == g {
                h = (b - r) / d + 2.0
            } else {
                h = (r - g) / d + 4.0
            }
            h /= 6.0
        }

        if tint < 0 {
            l = l * (1.0 + tint)
        } else {
            l = l * (1.0 - tint) + tint
        }
        l = min(1.0, max(0.0, l))

        func hue2rgb(_ p: Double, _ q: Double, _ tVal: Double) -> Double {
            var t = tVal
            if t < 0 { t += 1 }
            if t > 1 { t -= 1 }
            if t < 1.0 / 6.0 { return p + (q - p) * 6.0 * t }
            if t < 1.0 / 2.0 { return q }
            if t < 2.0 / 3.0 { return p + (q - p) * (2.0 / 3.0 - t) * 6.0 }
            return p
        }

        let nr: Double, ng: Double, nb: Double
        if s == 0 {
            nr = l; ng = l; nb = l
        } else {
            let q = l < 0.5 ? l * (1.0 + s) : l + s - l * s
            let p = 2.0 * l - q
            nr = hue2rgb(p, q, h + 1.0 / 3.0)
            ng = hue2rgb(p, q, h)
            nb = hue2rgb(p, q, h - 1.0 / 3.0)
        }

        let ri = UInt32(min(255, max(0, Int((nr * 255.0).rounded()))))
        let gi = UInt32(min(255, max(0, Int((ng * 255.0).rounded()))))
        let bi = UInt32(min(255, max(0, Int((nb * 255.0).rounded()))))
        return (ri << 16) | (gi << 8) | bi
    }

    // MARK: - Basic Excel Numeric Value Formatting (Percentages, Decimals, ISO Dates)

    static func formatNumericDisplay(_ raw: String, numFmtId: Int, formatCode: String?) -> String {
        guard let value = Double(raw), value.isFinite else { return raw }
        if let code = formatCode?.lowercased() {
            if code.contains("%") && !code.contains("\"") {
                let decimals = code.split(separator: "%").first?.split(separator: ".").dropFirst().first?.filter({ $0 == "0" }).count ?? 0
                return String(format: "%.\(min(4, decimals))f%%", value * 100.0)
            }
            if (code.contains("yyyy") || code.contains("yy")) && code.contains("m") && code.contains("d") && value > 20_000 && value < 80_000 {
                return excelSerialDateString(value)
            }
        }
        switch numFmtId {
        case 9: return String(format: "%.0f%%", value * 100.0)
        case 10: return String(format: "%.2f%%", value * 100.0)
        case 14...17, 22:
            if value > 20_000 && value < 80_000 { return excelSerialDateString(value) }
            return raw
        default:
            return raw
        }
    }

    private static func excelSerialDateString(_ serial: Double) -> String {
        let days = Int(serial.rounded(.down)) - 25569 // 1970-01-01 in Excel 1900 epoch
        let date = Date(timeIntervalSince1970: TimeInterval(days * 86_400))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = cal.dateComponents([.year, .month, .day], from: date)
        guard let y = c.year, let m = c.month, let d = c.day else { return String(Int(serial)) }
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    // MARK: - Readable Font Size Floor & Excel Font Family Resolution

    /// Converts Excel 96-DPI point sizes to comfortable macOS point sizes with a 13.0pt floor
    /// so 9pt/10pt/11pt Excel cells never look cramped while larger headings scale proportionally.
    static func readablePointSize(fromExcelSize excelSz: Double) -> CGFloat {
        let scaled = (excelSz * 1.24 * 2.0).rounded() * 0.5
        return CGFloat(min(26.0, max(13.0, scaled)))
    }

    private static let fallbackFamilyMap: [String: String] = [
        // Songti / Serif CJK
        "宋体": "Songti SC",
        "simsun": "Songti SC",
        "nsimsun": "Songti SC",
        "新宋体": "Songti SC",
        "宋体-简": "Songti SC",
        "stsong": "Songti SC",
        "华文宋体": "Songti SC",
        "仿宋": "Songti SC",
        "fangsong": "Songti SC",
        "仿宋_gb2312": "Songti SC",
        "华文仿宋": "Songti SC",
        // Kaiti
        "楷体": "Kaiti SC",
        "kaiti": "Kaiti SC",
        "stkaiti": "Kaiti SC",
        "楷体_gb2312": "Kaiti SC",
        "华文楷体": "Kaiti SC",
        "楷体-简": "Kaiti SC",
        // Heiti
        "黑体": "Heiti SC",
        "simhei": "Heiti SC",
        "华文黑体": "Heiti SC",
        "黑体-简": "Heiti SC",
        // DengXian / YaHei / PingFang Modern Sans CJK
        "等线": "PingFang SC",
        "dengxian": "PingFang SC",
        "等线 light": "PingFang SC",
        "dengxian light": "PingFang SC",
        "微软雅黑": "PingFang SC",
        "microsoft yahei": "PingFang SC",
        "microsoft yahei ui": "PingFang SC",
        "微软雅黑 light": "PingFang SC",
        "苹方-简": "PingFang SC",
        "pingfang sc": "PingFang SC",
        // Common Office Western Fonts
        "calibri": "Helvetica Neue",
        "calibri light": "Helvetica Neue",
        "segoe ui": "Helvetica Neue",
        "tahoma": "Helvetica Neue",
        "arial": "Arial",
        "arial unicode ms": "Arial",
        "times new roman": "Times New Roman",
        "cambria": "Times New Roman",
        "georgia": "Georgia",
        "verdana": "Verdana",
        "consolas": "Menlo",
        "lucida console": "Menlo",
        "cascadia code": "Menlo",
        "monaco": "Menlo",
        "courier new": "Courier New"
    ]

    /// Resolves an Excel font family + weight/italic traits to a native macOS `NSFont`.
    /// When a CJK typeface lacks a dedicated italic face, returns `needsSyntheticOblique = true`
    /// so callers can apply `NSAttributedString.Key.obliqueness` while keeping the original font family.
    static func resolveFont(
        name: String?,
        size: CGFloat,
        bold: Bool,
        italic: Bool,
        monospaced: Bool
    ) -> (font: NSFont, needsSyntheticOblique: Bool) {
        let pt = max(8.0, size)
        if monospaced, (name ?? "").isEmpty {
            var mono = NSFont.monospacedSystemFont(ofSize: pt, weight: bold ? .semibold : .regular)
            if italic {
                let desc = mono.fontDescriptor.withSymbolicTraits(mono.fontDescriptor.symbolicTraits.union(.italic))
                if let slanted = NSFont(descriptor: desc, size: pt), slanted.fontDescriptor.symbolicTraits.contains(.italic) {
                    mono = slanted
                    return (mono, false)
                }
                return (mono, true)
            }
            return (mono, false)
        }

        var matchedBase: NSFont?
        if let raw = name?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let lower = raw.lowercased()
            var candidates: [String] = [raw]
            if let mapped = fallbackFamilyMap[lower], mapped.caseInsensitiveCompare(raw) != .orderedSame {
                candidates.append(mapped)
            }
            for candidate in candidates {
                if let f = NSFontManager.shared.font(
                    withFamily: candidate,
                    traits: bold ? .boldFontMask : [],
                    weight: bold ? 9 : 5,
                    size: pt
                ) {
                    matchedBase = f
                    break
                }
                if let f = NSFont(name: candidate, size: pt) {
                    matchedBase = bold ? NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) : f
                    break
                }
            }
        }

        var font = matchedBase ?? (
            monospaced
                ? NSFont.monospacedSystemFont(ofSize: pt, weight: bold ? .semibold : .regular)
                : NSFont.systemFont(ofSize: pt, weight: bold ? .semibold : .regular)
        )

        guard italic else {
            return (font, false)
        }

        if matchedBase == nil {
            let desc = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.italic))
            if let slanted = NSFont(descriptor: desc, size: pt), slanted.fontDescriptor.symbolicTraits.contains(.italic) {
                return (slanted, false)
            }
            return (font, true)
        }

        let converted = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        if converted.fontDescriptor.symbolicTraits.contains(.italic),
           converted.familyName == font.familyName {
            font = converted
            return (font, false)
        }
        return (font, true)
    }
}

// MARK: - Theme SAX Parser

private final class ThemeSAXDelegate: NSObject, XMLParserDelegate {
    var colors: [UInt32] = Array(repeating: 0, count: 12)
    private var inClrScheme = false
    private var currentSlot: Int?

    private static let slotMap: [String: Int] = [
        "lt1": 0, "dk1": 1, "lt2": 2, "dk2": 3,
        "accent1": 4, "accent2": 5, "accent3": 6,
        "accent4": 7, "accent5": 8, "accent6": 9,
        "hlink": 10, "folHlink": 11
    ]

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if name == "clrScheme" {
            inClrScheme = true
            colors = XLSXStyleParser.defaultThemeRGB
        } else if inClrScheme, let slot = Self.slotMap[name] {
            currentSlot = slot
        } else if inClrScheme, let slot = currentSlot {
            if name == "srgbClr", let val = attributes["val"], let hex = UInt32(val, radix: 16) {
                colors[slot] = hex & 0xFFFFFF
            } else if name == "sysClr", let last = attributes["lastClr"], let hex = UInt32(last, radix: 16) {
                colors[slot] = hex & 0xFFFFFF
            }
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        if name == "clrScheme" {
            inClrScheme = false
        } else if Self.slotMap[name] != nil {
            currentSlot = nil
        }
    }
}

// MARK: - Stylesheet SAX Parser

private final class StylesSAXDelegate: NSObject, XMLParserDelegate {
    struct RawFont {
        var name: String?
        var size: CGFloat = 13.0
        var bold = false
        var italic = false
        var underline = false
        var strike = false
        var colorRGBA: UInt32?
    }
    struct RawFill {
        var patternType: String = "none"
        var fgRGBA: UInt32?
    }
    struct RawXf {
        var numFmtId: Int = 0
        var fontId: Int = 0
        var fillId: Int = 0
        var borderId: Int = 0
        var alignment: GridHorizontalAlignment = .general
        var wrapText: Bool = false
    }

    let themeRGB: [UInt32]
    var numFmts: [Int: String] = [:]
    var fonts: [RawFont] = []
    var fills: [RawFill] = []
    var borders: [GridCellBorders] = []
    var cellXfs: [RawXf] = []

    private var section = ""
    private var curFont: RawFont?
    private var curFill: RawFill?
    private var curBorders: GridCellBorders?
    private var curBorderSide = ""
    private var curBorderStyle = ""
    private var curXf: RawXf?

    init(themeRGB: [UInt32]) {
        self.themeRGB = themeRGB
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        switch name {
        case "numFmts", "fonts", "fills", "borders", "cellXfs", "cellStyleXfs":
            section = name
        case "numFmt" where section == "numFmts":
            if let id = attributes["numFmtId"].flatMap(Int.init), let code = attributes["formatCode"] {
                numFmts[id] = String(decoding: code.utf8, as: UTF8.self)
            }
        case "font" where section == "fonts":
            curFont = RawFont()
        case "name" where curFont != nil, "rFont" where curFont != nil:
            if let val = attributes["val"]?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                curFont?.name = String(decoding: val.utf8, as: UTF8.self)
            }
        case "b" where curFont != nil:
            curFont?.bold = attributes["val"] != "0" && attributes["val"] != "false"
        case "i" where curFont != nil:
            curFont?.italic = attributes["val"] != "0" && attributes["val"] != "false"
        case "u" where curFont != nil:
            curFont?.underline = attributes["val"] != "none"
        case "strike" where curFont != nil:
            curFont?.strike = attributes["val"] != "0" && attributes["val"] != "false"
        case "sz" where curFont != nil:
            if let v = attributes["val"].flatMap(Double.init), v > 4 {
                curFont?.size = XLSXStyleParser.readablePointSize(fromExcelSize: v)
            }
        case "color" where curFont != nil:
            curFont?.colorRGBA = XLSXStyleParser.resolveColor(attributes: attributes, themeRGB: themeRGB)
        case "fill" where section == "fills":
            curFill = RawFill()
        case "patternFill" where curFill != nil:
            curFill?.patternType = attributes["patternType"] ?? "none"
        case "fgColor" where curFill != nil:
            curFill?.fgRGBA = XLSXStyleParser.resolveColor(attributes: attributes, themeRGB: themeRGB)
        case "border" where section == "borders":
            curBorders = GridCellBorders()
        case "left", "right", "top", "bottom":
            if curBorders != nil {
                curBorderSide = name
                curBorderStyle = attributes["style"] ?? ""
            }
        case "color" where curBorders != nil && !curBorderSide.isEmpty && !curBorderStyle.isEmpty && curBorderStyle != "none":
            let rgba = XLSXStyleParser.resolveColor(attributes: attributes, themeRGB: themeRGB) ?? 0x999999B0
            let width: CGFloat = (curBorderStyle.contains("medium") || curBorderStyle.contains("thick") || curBorderStyle == "double") ? 1.5 : 0.85
            let edge = GridBorderEdge(width: width, rgba: rgba)
            switch curBorderSide {
            case "top": curBorders?.top = edge
            case "bottom": curBorders?.bottom = edge
            case "left": curBorders?.left = edge
            case "right": curBorders?.right = edge
            default: break
            }
        case "xf" where section == "cellXfs":
            var xf = RawXf()
            xf.numFmtId = attributes["numFmtId"].flatMap(Int.init) ?? 0
            xf.fontId = attributes["fontId"].flatMap(Int.init) ?? 0
            xf.fillId = attributes["fillId"].flatMap(Int.init) ?? 0
            xf.borderId = attributes["borderId"].flatMap(Int.init) ?? 0
            curXf = xf
        case "alignment" where section == "cellXfs" && curXf != nil:
            switch attributes["horizontal"] {
            case "left": curXf?.alignment = .left
            case "center", "centerContinuous": curXf?.alignment = .center
            case "right": curXf?.alignment = .right
            default: curXf?.alignment = .general
            }
            if attributes["wrapText"] == "1" || attributes["wrapText"] == "true" {
                curXf?.wrapText = true
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
        switch name {
        case "font" where section == "fonts":
            if let f = curFont { fonts.append(f) }
            curFont = nil
        case "fill" where section == "fills":
            if let f = curFill { fills.append(f) }
            curFill = nil
        case "left", "right", "top", "bottom":
            if curBorders != nil, !curBorderStyle.isEmpty, curBorderStyle != "none" {
                // Default border color when <left style="thin"/> has no inner <color/> child
                let fallback = GridBorderEdge(
                    width: (curBorderStyle.contains("medium") || curBorderStyle.contains("thick")) ? 1.5 : 0.85,
                    rgba: 0x8E8E9388
                )
                switch curBorderSide {
                case "top" where curBorders?.top == nil: curBorders?.top = fallback
                case "bottom" where curBorders?.bottom == nil: curBorders?.bottom = fallback
                case "left" where curBorders?.left == nil: curBorders?.left = fallback
                case "right" where curBorders?.right == nil: curBorders?.right = fallback
                default: break
                }
            }
            curBorderSide = ""
            curBorderStyle = ""
        case "border" where section == "borders":
            if let b = curBorders { borders.append(b) }
            curBorders = nil
        case "xf" where section == "cellXfs":
            if let x = curXf { cellXfs.append(x) }
            curXf = nil
        case "numFmts", "fonts", "fills", "borders", "cellXfs", "cellStyleXfs":
            section = ""
        default:
            break
        }
    }

    func buildResolvedStyles() -> [GridCellStyle] {
        cellXfs.map { xf in
            var s = GridCellStyle()
            if fonts.indices.contains(xf.fontId) {
                let f = fonts[xf.fontId]
                s.fontName = f.name
                s.fontSize = f.size
                s.bold = f.bold
                s.italic = f.italic
                s.underline = f.underline
                s.strikethrough = f.strike
                // Avoid forcing pure black text if cell has no background fill so Dark Mode stays legible!
                if let c = f.colorRGBA {
                    let isNearBlack = ((c >> 24) & 0xFF) < 28 && ((c >> 16) & 0xFF) < 28 && ((c >> 8) & 0xFF) < 28
                    if !isNearBlack {
                        s.textRGBA = c
                    } else {
                        // Keep dark text if cell explicitly has a light background fill
                        if fills.indices.contains(xf.fillId), fills[xf.fillId].patternType == "solid", fills[xf.fillId].fgRGBA != nil {
                            s.textRGBA = c
                        }
                    }
                }
            }
            if fills.indices.contains(xf.fillId) {
                let fl = fills[xf.fillId]
                if fl.patternType == "solid", let fg = fl.fgRGBA {
                    // Ignore pure white fill (0xFFFFFFFF) so alternating/dark mode stays clean unless tinted
                    let r = (fg >> 24) & 0xFF, g = (fg >> 16) & 0xFF, b = (fg >> 8) & 0xFF
                    if !(r >= 253 && g >= 253 && b >= 253) {
                        s.fillRGBA = fg
                    }
                }
            }
            if borders.indices.contains(xf.borderId) {
                s.borders = borders[xf.borderId]
            }
            s.alignment = xf.alignment
            s.wrapText = xf.wrapText
            s.numFmtId = xf.numFmtId
            s.numFmtCode = numFmts[xf.numFmtId]
            return s
        }
    }
}
