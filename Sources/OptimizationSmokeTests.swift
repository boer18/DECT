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

        print("全套 P0/P1/P2 优化回归通过：可重入写锁、动态 sheet2.xml 多语言读写、单遍 SAX 解析、Luban 冻结/体检/列排序、查找替换、跨 Sheet 暂存与保存、排期 PNG/CSV 导出及单遍 SAX 差异对比全部正常。")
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
