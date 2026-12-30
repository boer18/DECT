#if SMOKE_TEST
import Foundation

@MainActor
enum OptimizationSmokeTests {
    static func run() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("DECT-opt-smoke-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        // 1. Re-entrant ProjectWriteLock on same thread must not self-deadlock
        let lockTarget = root.appendingPathComponent("lock-test.xlsx")
        try Data("x".utf8).write(to: lockTarget)
        let nestedValue: Int = try ProjectWriteLock.withLock(for: lockTarget) {
            try ProjectWriteLock.withLock(for: lockTarget) {
                return 42
            }
        }
        try WorkspaceSmokeTests.require(nestedValue == 42, "ProjectWriteLock 同线程重入失败")

        // 2. Single-pass SheetCellsParser + non-sheet1.xml dynamic first-sheet resolution + single-pass LanguageWorkbookWriter
        let langFile = root.appendingPathComponent("TbLanguage.xlsx")
        try buildSyntheticWorkbook(
            at: langFile,
            sheets: [
                (name: "MainLang", archivePath: "xl/worksheets/sheet2.xml", rowsXML: """
                <row r="1"><c r="A1" t="inlineStr"><is><t>##var</t></is></c><c r="B1" t="inlineStr"><is><t>key</t></is></c><c r="C1" t="inlineStr"><is><t>English</t></is></c><c r="D1" t="inlineStr"><is><t>ChineseSimplified</t></is></c><c r="E1" t="inlineStr"><is><t>Japanese</t></is></c></row>
                <row r="2"><c r="A2" t="inlineStr"><is><t>##type</t></is></c><c r="B2" t="inlineStr"><is><t>string</t></is></c><c r="C2" t="inlineStr"><is><t>string</t></is></c><c r="D2" t="inlineStr"><is><t>string</t></is></c><c r="E2" t="inlineStr"><is><t>string</t></is></c></row>
                <row r="3"><c r="B3" t="inlineStr"><is><t>ui_ok</t></is></c><c r="C3" t="inlineStr"><is><t>OK</t></is></c><c r="D3" t="inlineStr"><is><t>确定</t></is></c></row>
                <row r="4"><c r="B4" t="inlineStr"><is><t>ui_cancel</t></is></c><c r="C4" t="inlineStr"><is><t>Cancel</t></is></c><c r="D4" t="inlineStr"><is><t>取消</t></is></c><c r="E4" t="inlineStr"><is><t>キャンセル</t></is></c></row>
                """)
            ]
        )
        let readLang = try LanguageWorkbookReader.read(fileURL: langFile)
        try WorkspaceSmokeTests.require(readLang.sheetName == "MainLang" && readLang.entries.count == 2,
                                        "动态工作表路径 (sheet2.xml) 多语言读取失败")
        let writtenLang = try LanguageWorkbookWriter.write(fileURL: langFile, updates: [
            LocalizationCellUpdate(rowIndex: 3, columnIndex: 4, languageCode: "ja", value: "はい <&> {0}"),
            LocalizationCellUpdate(rowIndex: 4, columnIndex: 2, languageCode: "en", value: "Cancel Now")
        ])
        try WorkspaceSmokeTests.require(
            writtenLang.entries.first(where: { $0.rowIndex == 3 })?.translations["ja"] == "はい <&> {0}" &&
            writtenLang.entries.first(where: { $0.rowIndex == 4 })?.translations["en"] == "Cancel Now",
            "单遍扫描 LanguageWorkbookWriter 写入或动态 sheet2.xml 校验失败"
        )

        // 3. Multi-sheet workbook: single-pass SheetCellsParser + cross-sheet drafts + Find&Replace + Luban freeze + health check + column sort
        let multiFile = root.appendingPathComponent("TbItems.xlsx")
        try buildSyntheticWorkbook(
            at: multiFile,
            sheets: [
                (name: "Items", archivePath: "xl/worksheets/sheet1.xml", rowsXML: """
                <row r="1"><c r="A1" t="inlineStr"><is><t>##var</t></is></c><c r="B1" t="inlineStr"><is><t>id</t></is></c><c r="C1" t="inlineStr"><is><t>name</t></is></c><c r="D1" t="inlineStr"><is><t>cost</t></is></c></row>
                <row r="2"><c r="A2" t="inlineStr"><is><t>##type</t></is></c><c r="B2" t="inlineStr"><is><t>int</t></is></c><c r="C2" t="inlineStr"><is><t>string</t></is></c><c r="D2" t="inlineStr"><is><t>int</t></is></c></row>
                <row r="3"><c r="B3"><v>20</v></c><c r="C3" t="inlineStr"><is><t>OldSword</t></is></c><c r="D3"><v>100</v></c></row>
                <row r="4"><c r="B4"><v>10</v></c><c r="C4" t="inlineStr"><is><t>OldShield</t></is></c><c r="D4" t="inlineStr"><is><t>bad_int</t></is></c></row>
                <row r="5"><c r="B5"><v>10</v></c><c r="C5" t="inlineStr"><is><t>Potion</t></is></c><c r="D5"><f>SUM(D3:D3)</f><v>100</v></c></row>
                """),
                (name: "Extra", archivePath: "xl/worksheets/sheet2.xml", rowsXML: """
                <row r="1"><c r="A1" t="inlineStr"><is><t>Note</t></is></c></row>
                <row r="2"><c r="A2" t="inlineStr"><is><t>Initial</t></is></c></row>
                """)
            ]
        )

        let editor = GridEditorModel()
        func waitEditor() throws {
            let deadline = Date(timeIntervalSinceNow: 6)
            while editor.isBusy && Date() < deadline { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01)) }
            try WorkspaceSmokeTests.require(!editor.isBusy, "GridEditorModel 操作超时")
        }
        editor.load(multiFile); try waitEditor()
        try WorkspaceSmokeTests.require(editor.snapshot?.cells[GridAddress(row: 4, column: 3)]?.formula == true &&
                                        editor.snapshot?.cells[GridAddress(row: 4, column: 3)]?.formulaText == "SUM(D3:D3)",
                                        "SheetCellsParser 单遍解析公式失败")

        // Luban header detection + freeze
        try WorkspaceSmokeTests.require(editor.lubanHeaderRowCount() == 2, "Luban ## 表头识别失败")
        editor.freezeLubanHeaders()
        try WorkspaceSmokeTests.require(editor.frozenRows == 2 && editor.frozenColumns == 2, "一键冻结 Luban 表头失败")

        // Health check: should flag duplicate ID (10) and int type mismatch (bad_int)
        editor.runHealthCheck()
        try WorkspaceSmokeTests.require(editor.healthIssues.contains(where: { $0.kind == "重复主键" }) &&
                                        editor.healthIssues.contains(where: { $0.kind == "类型不匹配" }),
                                        "表格体检未检出重复主键或类型不匹配")

        // Column sort (ascending by id column B=1, skipping 2 Luban header rows)
        editor.sortColumn(1, ascending: true)
        try WorkspaceSmokeTests.require(editor.text(GridAddress(row: 2, column: 1)) == "10" &&
                                        editor.text(GridAddress(row: 4, column: 1)) == "20",
                                        "列排序（跳过表头）结果错误")

        // Find & Replace all
        editor.searchText = "Old"
        editor.refreshSearch()
        let searchDeadline = Date(timeIntervalSinceNow: 3)
        while (editor.isSearching || editor.searchMatches.isEmpty) && Date() < searchDeadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        try WorkspaceSmokeTests.require(editor.searchMatches.count == 2, "异步搜索未找到 2 处 Old")
        editor.replaceText = "New"
        editor.replaceAllMatches()
        try WorkspaceSmokeTests.require(editor.text(GridAddress(row: 4, column: 2)) == "NewSword", "全部替换未生效")

        // Cross-sheet unsaved edits + atomic multi-sheet save
        editor.load(multiFile, sheetPath: "xl/worksheets/sheet2.xml"); try waitEditor()
        try WorkspaceSmokeTests.require(editor.dirtySheetCount == 1 && editor.hasDraft(forSheet: "xl/worksheets/sheet1.xml"),
                                        "切换工作表未暂存 Sheet1 未保存草稿")
        editor.edit([GridAddress(row: 1, column: 0): "UpdatedNote"])
        try WorkspaceSmokeTests.require(editor.dirtySheetCount == 2, "跨工作表脏表计数错误")
        var didSave = false
        editor.save { didSave = true }; try waitEditor()
        try WorkspaceSmokeTests.require(didSave && !editor.hasPendingChanges, "跨工作表联合保存失败")
        let verifyS1 = try GridWorkbookIO.read(multiFile, sheetPath: "xl/worksheets/sheet1.xml")
        let verifyS2 = try GridWorkbookIO.read(multiFile, sheetPath: "xl/worksheets/sheet2.xml")
        try WorkspaceSmokeTests.require(verifyS1.cells[GridAddress(row: 4, column: 2)]?.text == "NewSword" &&
                                        verifyS2.cells[GridAddress(row: 1, column: 0)]?.text == "UpdatedNote",
                                        "跨工作表联合保存内容未正确写盘")

        // 4. ActivityScheduleExporter CSV & PNG output
        let start = ScheduleDay(year: 2027, month: 1, day: 16)!
        let end = start.addingDays(29)
        let sampleItem = ScheduleItem(
            id: UUID(), tableKind: .oldActivity, sourceRowIndex: 5, configID: "1001",
            name: "测试活动", activityType: "Merge", windowGroupName: "",
            startDay: start.addingDays(2), endDay: start.addingDays(9),
            durationDays: 7, cdDays: 99999, extendDays: 1, startWeekdays: [],
            groupID: 0, groupOrder: 0, groupType: "", startLevel: 10,
            forbidden: false, extraFields: [:], clonedRowCells: [:], isDeleted: false
        )
        let proj = ActivityScheduleIO.project(
            items: [sampleItem], originalByID: [sampleItem.id: sampleItem],
            windowStart: start, windowEnd: end,
            showWeekly: false, showPermanent: true, hideRetired: false, hideOutsideWindow: false,
            shieldedKeys: [], customLaneOrder: [], searchText: ""
        )
        let csv = ActivityScheduleExporter.csvString(projection: proj, itemsByID: [sampleItem.id: sampleItem])
        try WorkspaceSmokeTests.require(csv.contains("测试活动") && csv.contains("2027-01-18"), "排期 CSV 导出内容错误")
        let png = ActivityScheduleExporter.renderPNG(projection: proj, itemsByID: [sampleItem.id: sampleItem])
        try WorkspaceSmokeTests.require(png != nil && png!.count > 1_000 && png!.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]),
                                        "排期 PNG 长图渲染失败")

        // 5. Parallel FolderComparer with single-pass SheetCellsParser
        let oldDir = root.appendingPathComponent("old", isDirectory: true)
        let newDir = root.appendingPathComponent("new", isDirectory: true)
        try fm.createDirectory(at: oldDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: newDir, withIntermediateDirectories: true)
        try fm.copyItem(at: multiFile, to: oldDir.appendingPathComponent("TbItems.xlsx"))
        try fm.copyItem(at: multiFile, to: newDir.appendingPathComponent("TbItems.xlsx"))
        let newSnap = try GridWorkbookIO.read(newDir.appendingPathComponent("TbItems.xlsx"))
        _ = try GridWorkbookIO.save(newSnap, changes: [GridAddress(row: 4, column: 2): "LegendarySword"])
        let diffFile = FolderComparer.compare(
            path: "TbItems.xlsx",
            oldURL: oldDir.appendingPathComponent("TbItems.xlsx"),
            newURL: newDir.appendingPathComponent("TbItems.xlsx"),
            alignKeys: false,
            cancellation: ComparisonCancellation()
        )
        try WorkspaceSmokeTests.require(diffFile.status == .changed && diffFile.differences.count == 1 &&
                                        diffFile.differences[0].new == "LegendarySword",
                                        "单遍 SAX 表格对比差异检测失败")

        // 6. XLSX Style & Theme Parser + Column Widths + Merges + Pro Spreadsheet Operations
        let themeData = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <a:theme xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" name="Office Theme">
          <a:themeElements>
            <a:clrScheme name="Office">
              <a:dk1><a:sysClr val="windowText" lastClr="000000"/></a:dk1>
              <a:lt1><a:sysClr val="window" lastClr="FFFFFF"/></a:lt1>
              <a:dk2><a:srgbClr val="44546A"/></a:dk2>
              <a:lt2><a:srgbClr val="E7E6E6"/></a:lt2>
              <a:accent1><a:srgbClr val="4472C4"/></a:accent1>
              <a:accent2><a:srgbClr val="ED7D31"/></a:accent2>
              <a:accent3><a:srgbClr val="A5A5A5"/></a:accent3>
              <a:accent4><a:srgbClr val="FFC000"/></a:accent4>
              <a:accent5><a:srgbClr val="5B9BD5"/></a:accent5>
              <a:accent6><a:srgbClr val="70AD47"/></a:accent6>
              <a:hlink><a:srgbClr val="0563C1"/></a:hlink>
              <a:folHlink><a:srgbClr val="954F72"/></a:folHlink>
            </a:clrScheme>
          </a:themeElements>
        </a:theme>
        """.utf8)
        let stylesData = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <fonts count="2">
            <font><sz val="10"/><name val="宋体-简"/></font>
            <font><b/><i/><sz val="14"/><name val="Arial"/><color rgb="FFFFFFFF"/></font>
          </fonts>
          <fills count="3">
            <fill><patternFill patternType="none"/></fill>
            <fill><patternFill patternType="gray125"/></fill>
            <fill><patternFill patternType="solid"><fgColor theme="4" tint="0.4"/></patternFill></fill>
          </fills>
          <borders count="2">
            <border><left/><right/><top/><bottom/></border>
            <border><left style="medium"><color rgb="FF224488"/></left><right style="thin"/><top style="thin"/><bottom style="medium"/></border>
          </borders>
          <cellXfs count="2">
            <xf numFmtId="0" fontId="0" fillId="0" borderId="0"/>
            <xf numFmtId="10" fontId="1" fillId="2" borderId="1" applyFont="1" applyFill="1" applyBorder="1" applyAlignment="1">
              <alignment horizontal="center" wrapText="1"/>
            </xf>
          </cellXfs>
        </styleSheet>
        """.utf8)
        let parsedTheme = XLSXStyleParser.parseThemeColors(themeData)
        let parsedStyles = XLSXStyleParser.parseStyles(stylesData, themeRGB: parsedTheme)
        try WorkspaceSmokeTests.require(parsedStyles.count == 2 &&
                                        parsedStyles[0].fontName == "宋体-简" &&
                                        parsedStyles[0].fontSize >= 13.0 &&
                                        parsedStyles[1].fontName == "Arial" &&
                                        parsedStyles[1].bold && parsedStyles[1].italic &&
                                        parsedStyles[1].fillRGBA != nil && parsedStyles[1].borders.left != nil &&
                                        parsedStyles[1].alignment == .center,
                                        "XLSXStyleParser 主题色/Tint/字体族/字号保底/填充/边框解析失败")
        let songResolved = XLSXStyleParser.resolveFont(name: "宋体-简", size: 13.5, bold: false, italic: true, monospaced: false)
        let arialResolved = XLSXStyleParser.resolveFont(name: "Arial", size: 14.0, bold: true, italic: true, monospaced: false)
        try WorkspaceSmokeTests.require(songResolved.font.pointSize == 13.5 && songResolved.needsSyntheticOblique &&
                                        arialResolved.font.fontDescriptor.symbolicTraits.contains(.italic) && !arialResolved.needsSyntheticOblique,
                                        "XLSXStyleParser 原生中英文字体样式与斜体解析失败")
        try WorkspaceSmokeTests.require(XLSXStyleParser.formatNumericDisplay("0.125", numFmtId: 10, formatCode: nil) == "12.50%",
                                        "XLSXStyleParser 百分比数值格式化失败")

        // Pro spreadsheet shortcuts & live selection stats (column B has sorted IDs 10, 10, 20 -> sum 40)
        editor.load(multiFile, sheetPath: "xl/worksheets/sheet1.xml"); try waitEditor()
        editor.select(row: 2, column: 1, extending: false)
        editor.select(row: 4, column: 1, extending: true)
        let stats = editor.selectionStats
        try WorkspaceSmokeTests.require(stats != nil && stats!.numericCount == 3 && abs(stats!.sum - 40) < 0.001,
                                        "实时选区统计（计数/求和/均值）计算失败")
        editor.duplicateRowBelow(2)
        try WorkspaceSmokeTests.require(editor.text(GridAddress(row: 3, column: 1)) == editor.text(GridAddress(row: 2, column: 1)),
                                        "克隆配置行到下方失败")
        editor.undo()
        try WorkspaceSmokeTests.require(editor.parseAndJump(to: "C3") && editor.anchor == GridAddress(row: 2, column: 2),
                                        "快速单元格跳转 (C3) 失败")

        // External `dect://open` URL scheme parsing, security validation, cross-sheet key locate & tab dedup
        let encodedMulti = multiFile.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
        let validURL = URL(string: "dect://open?file=\(encodedMulti)&key=10&sheet=Items&row=3&col=2")!
        guard case .request(let parsedReq) = ExternalOpenParser.parse(validURL) else {
            throw WorkspaceError(message: "有效的 dect://open 链接解析失败")
        }
        try WorkspaceSmokeTests.require(parsedReq.fileURL.path == multiFile.standardizedFileURL.path &&
                                        parsedReq.target.key == "10" &&
                                        parsedReq.target.sheetName == "Items" &&
                                        parsedReq.target.row == 3 &&
                                        parsedReq.target.col == 2,
                                        "dect://open 参数解析值不匹配")

        // Security checks: reject `..` traversal, non-.xlsx, missing file, non-absolute path
        let traversalURL = URL(string: "dect://open?file=%2Ftmp%2F..%2Fetc%2Fpasswd.xlsx")!
        guard case .invalid = ExternalOpenParser.parse(traversalURL) else {
            throw WorkspaceError(message: "dect://open 未拦截 .. 路径遍历")
        }
        let nonXlsxFile = root.appendingPathComponent("note.txt")
        try "hello".write(to: nonXlsxFile, atomically: true, encoding: .utf8)
        let badExtURL = URL(string: "dect://open?file=\(nonXlsxFile.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)")!
        guard case .invalid = ExternalOpenParser.parse(badExtURL) else {
            throw WorkspaceError(message: "dect://open 未拒绝非 .xlsx 文件")
        }
        let missingURL = URL(string: "dect://open?file=%2Ftmp%2Fdefinitely-missing-\(UUID().uuidString).xlsx")!
        guard case .invalid = ExternalOpenParser.parse(missingURL) else {
            throw WorkspaceError(message: "dect://open 未拒绝不存在的本地文件")
        }

        // Cross-sheet key locate: `UpdatedNote` lives only on Extra!A2 -> auto-switches to Extra and highlights it!
        editor.load(multiFile, sheetPath: "xl/worksheets/sheet1.xml"); try waitEditor()
        editor.applyExternalTarget(ExternalTableTarget(sheetName: nil, key: "UpdatedNote", row: nil, col: nil))
        let crossDeadline = Date().addingTimeInterval(5)
        while (editor.isBusy || editor.isSearching || editor.snapshot?.sheet.name != "Extra") && Date() < crossDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        try WorkspaceSmokeTests.require(editor.snapshot?.sheet.name == "Extra" &&
                                        editor.searchText == "UpdatedNote" &&
                                        editor.anchor == GridAddress(row: 1, column: 0),
                                        "dect://open 跨 Sheet 关键词自动定位失败：sheet=\(editor.snapshot?.sheet.name ?? "nil") anchor=\(editor.anchor.reference)")

        // Duplicate-tab prevention via TableWorkspaceModel.openResolvedTable
        let tabWorkspace = TableWorkspaceModel()
        let demoTable = ProjectTable(projectID: "p1", projectDisplayPath: "Demo", fileURL: multiFile,
                                     relativeDataPath: "Multi.xlsx", byteCount: 0, modifiedAt: nil)
        _ = tabWorkspace.openResolvedTable(demoTable)
        _ = tabWorkspace.openResolvedTable(demoTable)
        try WorkspaceSmokeTests.require(tabWorkspace.openIDs.count == 1 && tabWorkspace.activeID == demoTable.id,
                                        "重复唤起同一 .xlsx 打开了多个重复标签页")

        print("全套 P0/P1/P2 优化及专业表格引擎回归通过：可重入写锁、动态 sheet2.xml 多语言读写、单遍 SAX 解析、XLSX 样式/主题色/百分比、实时选区统计、克隆行、快速跳转、Luban 冻结/体检/列排序、查找替换、跨 Sheet 暂存与保存、dect:// 外部唤起定位、排期导出及差异对比全部正常。")
    }

    private static func buildSyntheticWorkbook(
        at destination: URL,
        sheets: [(name: String, archivePath: String, rowsXML: String)]
    ) throws {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("DECT-xlsx-stage-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging.appendingPathComponent("_rels"), withIntermediateDirectories: true)
        try fm.createDirectory(at: staging.appendingPathComponent("xl/_rels"), withIntermediateDirectories: true)
        try fm.createDirectory(at: staging.appendingPathComponent("xl/worksheets"), withIntermediateDirectories: true)

        let overrides = sheets.map {
            "<Override PartName=\"/\($0.archivePath)\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>"
        }.joined()
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
        <Default Extension="xml" ContentType="application/xml"/>
        <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
        \(overrides)
        </Types>
        """
        try contentTypes.write(to: staging.appendingPathComponent("[Content_Types].xml"), atomically: true, encoding: .utf8)

        let rootRels = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
        </Relationships>
        """
        try rootRels.write(to: staging.appendingPathComponent("_rels/.rels"), atomically: true, encoding: .utf8)

        let sheetDecls = sheets.enumerated().map { idx, sheet in
            "<sheet name=\"\(sheet.name)\" sheetId=\"\(idx + 1)\" r:id=\"rId\(idx + 1)\"/>"
        }.joined()
        let workbookXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
        <sheets>\(sheetDecls)</sheets>
        </workbook>
        """
        try workbookXML.write(to: staging.appendingPathComponent("xl/workbook.xml"), atomically: true, encoding: .utf8)

        let wbRelsItems = sheets.enumerated().map { idx, sheet in
            let target = sheet.archivePath.hasPrefix("xl/") ? String(sheet.archivePath.dropFirst(3)) : sheet.archivePath
            return "<Relationship Id=\"rId\(idx + 1)\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"\(target)\"/>"
        }.joined()
        let wbRels = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        \(wbRelsItems)
        </Relationships>
        """
        try wbRels.write(to: staging.appendingPathComponent("xl/_rels/workbook.xml.rels"), atomically: true, encoding: .utf8)

        for sheet in sheets {
            let xml = """
            <?xml version="1.0" encoding="UTF-8"?>
            <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
            <sheetData>\(sheet.rowsXML)</sheetData>
            </worksheet>
            """
            try xml.write(to: staging.appendingPathComponent(sheet.archivePath), atomically: true, encoding: .utf8)
        }

        _ = try GridWorkbookIO.capture("/usr/bin/zip", ["-q", "-r", destination.path, "."], directory: staging)
    }
}
#endif
