#if SMOKE_TEST
import Foundation

enum ActivityScheduleSmokeTests {
    @MainActor static func run(projectPaths: [String]) throws {
        // 1. Date parsing, pure-integer leap year validation & weekday round-trip
        let d1 = try unwrap(ScheduleDay.parse("2026,7,13"), "无法解析逗号日期")
        try WorkspaceSmokeTests.require(d1.year == 2026 && d1.month == 7 && d1.day == 13 && d1.formatted(.commaYMD) == "2026,7,13" && d1.formatted(.dashYMD) == "2026-7-13",
                                        "ScheduleDay 格式化往返错误")
        let d2 = try unwrap(ScheduleDay.parse("2027-1-16"), "无法解析横杠日期")
        try WorkspaceSmokeTests.require(d2.isoWeekday == 6, "2027-01-16 应为周六 (6)，实际 \(d2.isoWeekday)")
        try WorkspaceSmokeTests.require(ScheduleDay(year: 2026, month: 2, day: 29) == nil && ScheduleDay(year: 2028, month: 2, day: 29) != nil,
                                        "闰年校验错误")

        // 2. US Holiday Calendar verification (fixed + Nth weekday + Easter Computus!)
        let holidays2027 = USHolidayCalendar.holidays(forYear: 2027)
        try WorkspaceSmokeTests.require(holidays2027.contains(where: { $0.shortNameZH == "情人节" && $0.day == ScheduleDay(year: 2027, month: 2, day: 14)! }), "2027 情人节日期不对")
        try WorkspaceSmokeTests.require(holidays2027.contains(where: { $0.shortNameZH == "复活节" && $0.day == ScheduleDay(year: 2027, month: 3, day: 28)! }), "2027 复活节计算不对")
        try WorkspaceSmokeTests.require(holidays2027.contains(where: { $0.shortNameZH == "母亲节" && $0.day == ScheduleDay(year: 2027, month: 5, day: 9)! }), "2027 母亲节计算不对")
        try WorkspaceSmokeTests.require(holidays2027.contains(where: { $0.shortNameZH == "黑五" && $0.day == ScheduleDay(year: 2027, month: 11, day: 26)! }), "2027 黑五计算不对")

        // 3. Resolver rejects directory without schedule tables
        let manager = FileManager.default
        let emptyRoot = manager.temporaryDirectory.appendingPathComponent("DECT-schedule-empty-\(UUID().uuidString)")
        try manager.createDirectory(at: emptyRoot, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: emptyRoot) }
        try WorkspaceSmokeTests.require(ActivityScheduleResolver.resolve(projectRootURL: emptyRoot, dataRootURL: emptyRoot) == nil,
                                        "空目录不应识别为含活动排期结构")

        // 4. Real TCST / project read + V2 projection + drag all types + permanent + lossless write-back!
        guard let firstPath = projectPaths.first else {
            print("活动排期回归（基础日期、美国节假日与空目录检测）通过；传入项目路径可测真实表格读写。")
            return
        }
        let srcRoot = URL(fileURLWithPath: firstPath, isDirectory: true)
        let srcData = srcRoot.appendingPathComponent("Config/Datas", isDirectory: true)
        let srcLayout = try unwrap(ActivityScheduleResolver.resolve(projectRootURL: srcRoot, dataRootURL: srcData),
                                   "未在 \(firstPath) 识别出活动排期结构")
        try WorkspaceSmokeTests.require(srcLayout.mainTables[.oldActivity] != nil && srcLayout.mainTables[.battlePass] != nil && srcLayout.mainTables[.cardSeason] != nil,
                                        "TCST 主表缺少预期排期表")

        // Copy real Excel files into isolated temp workspace so we NEVER dirty the user's repo!
        let tempRoot = manager.temporaryDirectory.appendingPathComponent("DECT-schedule-rw-\(UUID().uuidString)")
        let tempData = tempRoot.appendingPathComponent("Config/Datas", isDirectory: true)
        try manager.createDirectory(at: tempData.appendingPathComponent("IAA"), withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: tempRoot) }
        for file in srcLayout.mainTables.values {
            try manager.copyItem(at: file.fileURL, to: tempData.appendingPathComponent(file.relativePath))
        }
        for file in srcLayout.iaaTables.values {
            let dst = tempData.appendingPathComponent(file.relativePath)
            if !manager.fileExists(atPath: dst.path) {
                try manager.copyItem(at: file.fileURL, to: dst)
            }
        }

        let srcEnums = srcData.appendingPathComponent("__enums__.xlsx")
        if manager.fileExists(atPath: srcEnums.path) {
            try manager.copyItem(at: srcEnums, to: tempData.appendingPathComponent("__enums__.xlsx"))
        }

        let tempLayout = try unwrap(ActivityScheduleResolver.resolve(projectRootURL: tempRoot, dataRootURL: tempData), "临时副本识别失败")
        let loaded = try ActivityScheduleIO.load(layout: tempLayout, variant: .main)
        try WorkspaceSmokeTests.require(!loaded.items.isEmpty, "读取到的排期条目为空")
        if manager.fileExists(atPath: srcEnums.path) {
            try WorkspaceSmokeTests.require(
                loaded.activityTypeEnums.contains(where: { $0.code == "Match" && $0.alias.contains("记忆配对") }) &&
                loaded.activityTypeEnums.contains(where: { $0.code == "Sudoku" && $0.alias.contains("数独") }),
                "未从 __enums__.xlsx 正确解析 ActivityType 枚举绑定"
            )
            let oldCat = loaded.activityTypeCatalog(for: loaded.items, preferredKind: .oldActivity)
            try WorkspaceSmokeTests.require(
                oldCat.currentTable.contains(where: { $0.code == "Match" && $0.defaultWindowGroupName == "ActivityMatch" }) &&
                oldCat.otherDefined.contains(where: { $0.code == "Sudoku" && $0.defaultWindowGroupName == "ActivitySudoku" }),
                "活动类型目录未能正确绑定本表 ActivityType 与窗口组"
            )
        }

        let origByID = Dictionary(uniqueKeysWithValues: loaded.items.map { ($0.id, $0) })
        let refToday = ScheduleDay(year: 2026, month: 12, day: 28)!
        let windowStart = ScheduleDay(year: 2026, month: 11, day: 1)!
        let windowEnd = ScheduleDay(year: 2027, month: 5, day: 31)!

        // 4a. Check retired detection (cyclic `id=6 方块活动2` ended 2026-07-12, plus any ended one-shot activity), shielding, hideOutsideWindow & custom order!
        let cube2 = try unwrap(loaded.items.first(where: { $0.tableKind == .oldActivity && $0.configID == "6" }), "缺少方块活动2 id=6")
        try WorkspaceSmokeTests.require(cube2.isRetired(asOf: refToday), "方块活动2 (止于 2026-07-12) 应被识别为已停用/已过期")
        let endedOneShot = try unwrap(
            loaded.items.first(where: { $0.tableKind == .oldActivity && $0.isOneShot && $0.isRetired(asOf: refToday) }),
            "缺少已结束的一次性活动样本"
        )

        let projHiddenRetired = ActivityScheduleIO.project(
            items: loaded.items,
            originalByID: origByID,
            windowStart: windowStart,
            windowEnd: windowEnd,
            showWeekly: true,
            showPermanent: true,
            hideRetired: true,
            hideOutsideWindow: true,
            shieldedKeys: ["oldActivity:12"],
            customLaneOrder: ["oldActivity:14", "oldActivity:13"],
            searchText: "",
            referenceToday: refToday
        )
        try WorkspaceSmokeTests.require(!projHiddenRetired.lanes.contains(where: { $0.itemStableKey == "oldActivity:6" }), "hideRetired=true 时应隐藏已过期的方块活动2")
        try WorkspaceSmokeTests.require(!projHiddenRetired.lanes.contains(where: { $0.itemStableKey == endedOneShot.stableKey }), "hideRetired=true 时应隐藏已结束的一次性活动 \(endedOneShot.configID)")
        try WorkspaceSmokeTests.require(!projHiddenRetired.lanes.contains(where: { $0.itemStableKey == "oldActivity:12" }), "手动屏蔽的 oldActivity:12 应被隐藏")
        try WorkspaceSmokeTests.require(projHiddenRetired.lanes.prefix(2).map(\.laneKey) == ["oldActivity:14", "oldActivity:13"], "自定义上下排序未生效")
        try WorkspaceSmokeTests.require(projHiddenRetired.holidays.contains(where: { $0.shortNameZH == "情人节" }), "投影结果应包含窗口内的美国节假日")

        // Verify hideOutsideWindow hides activities scheduled outside the window when hideRetired=false
        let projOutsideFiltered = ActivityScheduleIO.project(
            items: loaded.items,
            originalByID: origByID,
            windowStart: ScheduleDay(year: 2027, month: 2, day: 1)!,
            windowEnd: ScheduleDay(year: 2027, month: 4, day: 30)!,
            showWeekly: false,
            showPermanent: true,
            hideRetired: false,
            hideOutsideWindow: true,
            shieldedKeys: [],
            customLaneOrder: [],
            searchText: "",
            referenceToday: refToday
        )
        try WorkspaceSmokeTests.require(!projOutsideFiltered.lanes.contains(where: { $0.itemStableKey == "oldActivity:1003" }) && projOutsideFiltered.hiddenOutsideWindowCount > 0,
                                        "hideOutsideWindow=true 时应隐藏不在当前窗口的 2026-12 圣诞树活动")

        // Reset custom order restores ID order cleanly without mutating configIDs
        let projDefaultOrder = ActivityScheduleIO.project(
            items: loaded.items,
            originalByID: origByID,
            windowStart: windowStart,
            windowEnd: windowEnd,
            showWeekly: false,
            showPermanent: true,
            hideRetired: true,
            shieldedKeys: [],
            customLaneOrder: [],
            searchText: "",
            referenceToday: refToday
        )
        let recurringIDs = projDefaultOrder.lanes.filter { $0.group == .recurring }.map(\.badge)
        let recurringNums = recurringIDs.compactMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: "#"))) }
        try WorkspaceSmokeTests.require(!recurringNums.isEmpty && recurringNums == recurringNums.sorted(), "恢复默认ID排序未按升序排列：\(recurringIDs)")

        // 4b. Check permanent activity detection in IAA variant (id=1011 LuckySpin Duration=99999h)
        if !tempLayout.iaaTables.isEmpty {
            let loadedIAA = try ActivityScheduleIO.load(layout: tempLayout, variant: .iaa)
            let spin = try unwrap(loadedIAA.items.first(where: { $0.tableKind == .oldActivity && $0.configID == "1011" }), "IAA 表缺少幸运转盘 id=1011")
            try WorkspaceSmokeTests.require(spin.isPermanent && spin.laneGroup == .permanent, "幸运转盘 (99999h) 应识别为常驻持续活动 (.permanent)")
            let projIAA = ActivityScheduleIO.project(
                items: loadedIAA.items,
                originalByID: Dictionary(uniqueKeysWithValues: loadedIAA.items.map { ($0.id, $0) }),
                windowStart: windowStart,
                windowEnd: windowEnd,
                showWeekly: false,
                showPermanent: true,
                hideRetired: true,
                shieldedKeys: [],
                customLaneOrder: [],
                searchText: "",
                referenceToday: refToday
            )
            try WorkspaceSmokeTests.require(projIAA.lanes.contains(where: { $0.group == .permanent && $0.itemStableKey == "oldActivity:1011" }), "IAA 投影应包含常驻轨道 幸运转盘")
        }

        // 4c. Regression test for 方块活动2 dragging > 1 week (+14d) — must shift BOTH startDay & endDay with ZERO jump-back!
        let cube2Dragged = ActivityScheduleViewModel.applying(
            drag: ScheduleActiveDrag(
                itemID: cube2.id,
                occurrenceID: "\(cube2.id.uuidString)-c-24",
                occurrenceStart: ScheduleDay(year: 2026, month: 7, day: 6)!,
                occurrenceEnd: ScheduleDay(year: 2026, month: 7, day: 12)!,
                mode: .move,
                deltaDays: 14
            ),
            to: cube2
        )
        try WorkspaceSmokeTests.require(cube2Dragged.startDay == cube2.startDay?.addingDays(14)
                                        && cube2Dragged.endDay == cube2.endDay?.addingDays(14),
                                        "方块活动2 滑动超过一周(+14天)后 startDay 与 endDay 应同步后移防止闪回")
        let cube2OccsAfter = ActivityScheduleIO.projectOccurrences(
            for: cube2Dragged,
            windowStart: ScheduleDay(year: 2026, month: 7, day: 1)!,
            windowEnd: ScheduleDay(year: 2026, month: 8, day: 1)!
        )
        try WorkspaceSmokeTests.require(cube2OccsAfter.contains(where: { $0.startDay == ScheduleDay(year: 2026, month: 7, day: 20)! }),
                                        "方块活动2 后移14天后 2026-07-20 期应正常存在而非被旧 EndDateTime 裁切")

        // 4d. Weekly activity drag rotates StartWeekTime cleanly!
        var weeklySample = try unwrap(loaded.items.first(where: { $0.tableKind == .oldActivity && $0.configID == "1" }), "缺少小黄鸭划船 id=1")
        weeklySample.startWeekdays = [1, 3, 5]
        let boatDragged = ActivityScheduleViewModel.applying(
            drag: ScheduleActiveDrag(
                itemID: weeklySample.id, occurrenceID: "w",
                occurrenceStart: ScheduleDay(year: 2026, month: 12, day: 28)!,
                occurrenceEnd: ScheduleDay(year: 2026, month: 12, day: 28)!,
                mode: .move, deltaDays: 1
            ),
            to: weeklySample
        )
        try WorkspaceSmokeTests.require(boatDragged.startWeekdays == [2, 4, 6], "周循环活动拖动 +1 天应由 [1,3,5] 旋转为 [2,4,6]，实际 \(boatDragged.startWeekdays)")

        // 4e. Mutate & write back to real Excel copies:
        // - Drag move BakeRoom (id=12) +7d AND stretch to 14d (2 weeks)
        // - Drag move & resize BattlePass #23 (+3d start, +7d duration)
        // - Add a new BattlePass row (#99), new Card Season (#9), new OldActivity (#1099), new Permanent OldActivity (#1098)
        // - Delete deprecated row (id=5 Cube1)
        var edited = loaded.items
        let bakeIdx = try unwrap(edited.firstIndex(where: { $0.tableKind == .oldActivity && $0.configID == "12" }), "未找到烘焙二合 id=12")
        let origBakeStart = try unwrap(edited[bakeIdx].startDay, "烘焙二合缺少开始日期")
        edited[bakeIdx] = ActivityScheduleViewModel.applying(
            drag: ScheduleActiveDrag(itemID: edited[bakeIdx].id, occurrenceID: "0", occurrenceStart: origBakeStart, occurrenceEnd: origBakeStart.addingDays(6), mode: .move, deltaDays: 7),
            to: edited[bakeIdx]
        )
        edited[bakeIdx].durationDays = 14

        let bp23Idx = try unwrap(edited.firstIndex(where: { $0.tableKind == .battlePass && $0.configID == "23" }), "未找到 BattlePass #23")
        let origBP23Start = try unwrap(edited[bp23Idx].startDay, "BP #23 缺少 startTime")
        let origBP23End = try unwrap(edited[bp23Idx].endDay, "BP #23 缺少 endTime")
        edited[bp23Idx] = ActivityScheduleViewModel.applying(
            drag: ScheduleActiveDrag(itemID: edited[bp23Idx].id, occurrenceID: "0", occurrenceStart: origBP23Start, occurrenceEnd: origBP23End, mode: .move, deltaDays: 3),
            to: edited[bp23Idx]
        )
        edited[bp23Idx] = ActivityScheduleViewModel.applying(
            drag: ScheduleActiveDrag(itemID: edited[bp23Idx].id, occurrenceID: "0", occurrenceStart: origBP23Start.addingDays(3), occurrenceEnd: origBP23End.addingDays(3), mode: .resizeEnd, deltaDays: 7),
            to: edited[bp23Idx]
        )

        let delIdx = try unwrap(edited.firstIndex(where: { $0.tableKind == .oldActivity && $0.configID == "5" }), "未找到待删行 id=5")
        edited[delIdx].isDeleted = true

        if let matchTpl = edited.first(where: { $0.tableKind == .oldActivity && $0.configID == "1004" }),
           let matchRow = matchTpl.sourceRowIndex,
           let oldTable = loaded.tables[.oldActivity] {
            let cloned = ActivityScheduleIO.captureRowCells(from: oldTable, rowIndex: matchRow)
            edited.append(ScheduleItem(
                id: UUID(), tableKind: .oldActivity, sourceRowIndex: nil,
                configID: "1099", name: "冬季记忆配对复刻测试", activityType: "Match",
                windowGroupName: "ActivityMatch", startDay: ScheduleDay(year: 2027, month: 1, day: 23),
                endDay: nil, durationDays: 7, cdDays: 99999, extendDays: 2, startWeekdays: [],
                groupID: 0, groupOrder: 0, groupType: "", startLevel: 20, forbidden: false,
                extraFields: [:], clonedRowCells: cloned, isDeleted: false
            ))
            edited.append(ScheduleItem(
                id: UUID(), tableKind: .oldActivity, sourceRowIndex: nil,
                configID: "1098", name: "常驻测试转盘", activityType: "LuckySpin",
                windowGroupName: "ActivitySpin", startDay: ScheduleDay(year: 2027, month: 1, day: 16),
                endDay: nil, durationDays: 4167, cdDays: 99999, extendDays: 0, startWeekdays: [],
                groupID: 0, groupOrder: 0, groupType: "", startLevel: 20, forbidden: false,
                extraFields: [:], clonedRowCells: cloned, isDeleted: false
            ))
        }

        edited.append(ScheduleItem(
            id: UUID(), tableKind: .battlePass, sourceRowIndex: nil,
            configID: "99", name: "BattlePass #99", activityType: "BattlePass",
            windowGroupName: "", startDay: ScheduleDay(year: 2027, month: 3, day: 16),
            endDay: ScheduleDay(year: 2027, month: 4, day: 12), durationDays: 28,
            cdDays: 0, extendDays: 0, startWeekdays: [], groupID: 3, groupOrder: 0,
            groupType: "", startLevel: 0, forbidden: false,
            extraFields: ["groupId": "3", "coin": "10000", "box": "66", "productId": "battle_pass_1"],
            clonedRowCells: [:], isDeleted: false
        ))

        edited.append(ScheduleItem(
            id: UUID(), tableKind: .cardSeason, sourceRowIndex: nil,
            configID: "9", name: "赛季9测试", activityType: "CardSeason",
            windowGroupName: "", startDay: ScheduleDay(year: 2027, month: 1, day: 16),
            endDay: ScheduleDay(year: 2027, month: 3, day: 12), durationDays: 56,
            cdDays: 0, extendDays: 0, startWeekdays: [], groupID: 0, groupOrder: 0,
            groupType: "", startLevel: 0, forbidden: false,
            extraFields: ["Name": "cardseason_09", "Turns": "17,18", "Points": "100,250,500", "PointsReward": "22001,22002,22003", "InfoIcon": "winter_cards_icon_info2"],
            clonedRowCells: [:], isDeleted: false
        ))

        let summary = try ActivityScheduleIO.save(document: loaded, currentItems: edited, originalByID: origByID)
        try WorkspaceSmokeTests.require(summary.updatedFiles.count == 3 && summary.modifiedRows == 2 && summary.insertedRows == 4 && summary.deletedRows == 1,
                                        "写回统计不符：\(summary)")

        // Re-read from disk and verify round-trip fidelity!
        let reloaded = try ActivityScheduleIO.load(layout: tempLayout, variant: .main)
        let bakeAfter = try unwrap(reloaded.items.first(where: { $0.tableKind == .oldActivity && $0.configID == "12" }), "写回后找不到烘焙二合")
        try WorkspaceSmokeTests.require(bakeAfter.startDay == origBakeStart.addingDays(7) && bakeAfter.durationDays == 14,
                                        "烘焙二合平移+拉2周写回校验失败")
        let bp23After = try unwrap(reloaded.items.first(where: { $0.tableKind == .battlePass && $0.configID == "23" }), "写回后找不到 BP #23")
        try WorkspaceSmokeTests.require(bp23After.startDay == origBP23Start.addingDays(3) && bp23After.endDay == origBP23End.addingDays(10),
                                        "BP #23 拖拽平移+拉长写回校验失败：\(String(describing: bp23After.startDay)) ~ \(String(describing: bp23After.endDay))")
        let permAfter = try unwrap(reloaded.items.first(where: { $0.tableKind == .oldActivity && $0.configID == "1098" }), "写回后找不到常驻活动 #1098")
        try WorkspaceSmokeTests.require(permAfter.isPermanent, "常驻活动 #1098 写回重读后应仍为常驻")
        try WorkspaceSmokeTests.require(!reloaded.items.contains(where: { $0.tableKind == .oldActivity && $0.configID == "5" }), "删除行 id=5 写回后仍存在")

        // Verify untouched row kept all fields cleanly
        let petAfter = try unwrap(reloaded.items.first(where: { $0.tableKind == .oldActivity && $0.configID == "13" }), "未改行 id=13 丢失")
        try WorkspaceSmokeTests.require(petAfter.durationDays == 7 && petAfter.cdDays == 21, "未改行 id=13 字段被误改")

        print("活动排期 V2 回归通过：美国节假日、已停用识别与屏蔽、自定义上下排序、常驻活动(∞)、方块活动2防闪回、周循环拖拽、BP拖拽改时、新增删除与无损写回全部通过。")
    }

    private static func unwrap<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw WorkspaceError(message: message) }
        return value
    }
}
#endif
