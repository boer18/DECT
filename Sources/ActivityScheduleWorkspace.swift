import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - ViewModel

enum ScheduleDragMode: Equatable {
    case move
    case resizeStart
    case resizeEnd
}

struct ScheduleActiveDrag: Equatable {
    let itemID: UUID
    let occurrenceID: String
    let occurrenceStart: ScheduleDay
    let occurrenceEnd: ScheduleDay
    let mode: ScheduleDragMode
    var deltaDays: Int
}

@MainActor
final class ActivityScheduleViewModel: ObservableObject {
    @Published private(set) var layout: ActivityScheduleLayout?
    @Published var variant: ActivityScheduleVariant = .main
    @Published private(set) var document: LoadedScheduleDocument?
    @Published private(set) var items: [ScheduleItem] = [] { didSet { if !isBatchUpdating { recomputeItemCachesAndProjection() } } }
    @Published private(set) var originalByID: [UUID: ScheduleItem] = [:] { didSet { if !isBatchUpdating { recomputeItemCachesAndProjection() } } }

    // Cached O(1) lookup tables & projection (ZERO recomputation on hover / drag / select / deselect!)
    @Published private(set) var projection: TimelineProjection = TimelineProjection(
        windowStart: ScheduleDay.today.addingDays(-30),
        windowEnd: ScheduleDay.today.addingDays(149),
        lanes: [],
        hiddenOutsideWindowCount: 0,
        holidays: [],
        dailyBigActivityCounts: [:],
        maxDailyConcurrency: 0,
        conflictDaysCount: 0
    )
    private(set) var itemByID: [UUID: ScheduleItem] = [:]
    private(set) var occurrenceByID: [String: TimelineOccurrence] = [:]
    private(set) var modifiedItemIDs: Set<UUID> = []
    private(set) var pendingStats: (modified: Int, added: Int, deleted: Int) = (0, 0, 0)
    private(set) var retiredItemsCount: Int = 0
    private(set) var shieldedItemsCount: Int = 0
    let upcomingMajorHolidays: [USHoliday] = {
        let today = ScheduleDay.today
        return USHolidayCalendar.holidays(in: today.addingDays(-60)...today.addingDays(420)).filter(\.isMajor)
    }()

    // Selection & collapsible slim inspector (closed by default so Gantt gets 100% width)
    @Published var selectedItemID: UUID?
    @Published var selectedOccurrenceID: String?
    @Published var showInspector: Bool = false

    // Timeline viewport & display preferences (bigger, crisp typography by default)
    @Published var windowStart: ScheduleDay = ScheduleDay.today.addingDays(-30) { didSet { if !isBatchUpdating { recomputeProjection() } } }
    @Published var windowDays: Int = 180 { didSet { if !isBatchUpdating { recomputeProjection() } } }
    @Published var dayWidth: CGFloat = 28
    @Published var showWeekly: Bool = false { didSet { if !isBatchUpdating { recomputeProjection() } } }
    @Published var showPermanent: Bool = true { didSet { if !isBatchUpdating { recomputeProjection() } } }
    @Published var showExtendTail: Bool = true
    @Published var showIssueNumber: Bool = false
    @Published var hideRetired: Bool = true { didSet { if !isBatchUpdating { recomputeProjection() } } }
    @Published var hideOutsideWindow: Bool = true { didSet { if !isBatchUpdating { recomputeProjection() } } }
    @Published var searchText: String = "" { didSet { if !isBatchUpdating { recomputeProjection() } } }

    // Local persistent preferences (never modifies Excel IDs or rows)
    @Published private(set) var customLaneOrder: [String] = [] { didSet { if !isBatchUpdating { recomputeProjection() } } }
    @Published private(set) var shieldedKeys: Set<String> = [] { didSet { if !isBatchUpdating { recomputeItemCachesAndProjection() } } }

    // Transient UI state
    @Published var activeDrag: ScheduleActiveDrag?
    @Published var draggingLaneKey: String?
    @Published var showsAddSheet: Bool = false
    @Published var showsShieldPopover: Bool = false
    @Published var showsConflictOverview: Bool = false
    @Published var inspectedConcurrencyDay: ScheduleDay?
    @Published var externalChangeDetected: Bool = false
    @Published var addPresetKind: ActivityScheduleTableKind = .oldActivity
    @Published var addPresetStartDay: ScheduleDay = ScheduleDay.today
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var isWriting: Bool = false
    @Published var loadError: String?
    @Published var statusMessage: String?

    private var isBatchUpdating = false
    private var undoStack: [[ScheduleItem]] = []
    private var redoStack: [[ScheduleItem]] = []
    private var loadToken = UUID()
    private var observedFileStamps: [URL: String] = [:]
    private var activeObserver: NSObjectProtocol?
    private(set) var loadedProjectID: String?

    init() {
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkExternalFileChanges() }
        }
    }

    deinit {
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    }

    var windowEnd: ScheduleDay { windowStart.addingDays(max(30, windowDays) - 1) }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var hasCustomLaneOrder: Bool { !customLaneOrder.isEmpty }

    var selectedItem: ScheduleItem? {
        guard let id = selectedItemID, let item = itemByID[id], !item.isDeleted else { return nil }
        return item
    }

    var selectedOccurrence: TimelineOccurrence? {
        guard let occID = selectedOccurrenceID else { return nil }
        return occurrenceByID[occID]
    }

    var hasPendingChanges: Bool {
        let s = pendingStats
        return s.modified > 0 || s.added > 0 || s.deleted > 0
    }

    var pendingSummaryText: String {
        let s = pendingStats
        var parts: [String] = []
        if s.modified > 0 { parts.append("改 \(s.modified)") }
        if s.added > 0 { parts.append("增 \(s.added)") }
        if s.deleted > 0 { parts.append("删 \(s.deleted)") }
        return parts.joined(separator: " · ")
    }

    private func batchUpdate(_ body: () -> Void) {
        isBatchUpdating = true
        body()
        isBatchUpdating = false
        recomputeItemCachesAndProjection()
    }

    private func recomputeItemCachesAndProjection() {
        let today = ScheduleDay.today
        var map: [UUID: ScheduleItem] = Dictionary(minimumCapacity: items.count)
        var modSet: Set<UUID> = []
        var mod = 0, add = 0, del = 0, retired = 0
        var aliveKeys: Set<String> = []
        for item in items {
            map[item.id] = item
            if item.isDeleted {
                if item.sourceRowIndex != nil { del += 1 }
            } else {
                aliveKeys.insert(item.stableKey)
                if item.isRetired(asOf: today) { retired += 1 }
                if item.sourceRowIndex == nil {
                    add += 1
                    modSet.insert(item.id)
                } else if let orig = originalByID[item.id], orig != item {
                    mod += 1
                    modSet.insert(item.id)
                }
            }
        }
        itemByID = map
        modifiedItemIDs = modSet
        pendingStats = (mod, add, del)
        retiredItemsCount = retired
        shieldedItemsCount = shieldedKeys.intersection(aliveKeys).count
        recomputeProjection()
    }

    private func recomputeProjection() {
        let proj = ActivityScheduleIO.project(
            items: items,
            originalByID: originalByID,
            windowStart: windowStart,
            windowEnd: windowEnd,
            showWeekly: showWeekly,
            showPermanent: showPermanent,
            hideRetired: hideRetired,
            hideOutsideWindow: hideOutsideWindow,
            shieldedKeys: shieldedKeys,
            customLaneOrder: customLaneOrder,
            searchText: searchText
        )
        var occMap: [String: TimelineOccurrence] = [:]
        for lane in proj.lanes {
            for occ in lane.occurrences {
                occMap[occ.id] = occ
            }
        }
        occurrenceByID = occMap
        projection = proj
    }

    var dragBannerText: String? {
        guard let drag = activeDrag, let orig = itemByID[drag.itemID] else { return nil }
        let d = drag.deltaDays
        let deltaLabel = d == 0 ? "未偏移" : (d > 0 ? "+\(d)天" : "\(d)天")
        let curDur = max(1, drag.occurrenceStart.days(until: drag.occurrenceEnd) + 1)
        let previewStart: ScheduleDay
        let previewEnd: ScheduleDay
        let actionName: String
        switch drag.mode {
        case .move:
            actionName = orig.isOneShot ? "移动" : "平移周期"
            previewStart = drag.occurrenceStart.addingDays(d)
            previewEnd = drag.occurrenceEnd.addingDays(d)
        case .resizeStart:
            actionName = "调起点"
            let clamped = min(d, curDur - 1)
            previewStart = drag.occurrenceStart.addingDays(clamped)
            previewEnd = drag.occurrenceEnd
        case .resizeEnd:
            actionName = "调时长"
            let newDur = max(1, curDur + d)
            previewStart = drag.occurrenceStart
            previewEnd = drag.occurrenceStart.addingDays(newDur - 1)
        }
        let previewDur = max(1, previewStart.days(until: previewEnd) + 1)
        if orig.tableKind == .oldActivity && !orig.startWeekdays.isEmpty {
            let previewItem = Self.applying(drag: drag, to: orig)
            return "\(actionName) · \(orig.name)：\(previewItem.subtitleSummary) · 持续 \(previewDur)天（\(deltaLabel)）"
        }
        if orig.isPermanent {
            return "调整常驻开启日 · \(orig.name)：自 \(previewStart.displayYMD) 起持续开启（∞，\(deltaLabel)）"
        }
        let cycleHint = orig.isOneShot ? "" : " · 整条周期同步"
        return "\(actionName) · \(orig.name)：\(previewStart.displayYMD) ~ \(previewEnd.displayYMD)（\(previewDur)天，\(deltaLabel)\(cycleHint)）"
    }

    func tableURL(for kind: ActivityScheduleTableKind) -> URL? {
        document?.tables[kind]?.file.fileURL
    }

    func selectOccurrence(itemID: UUID, occurrenceID: String?, openInspector: Bool = true) {
        selectedItemID = itemID
        selectedOccurrenceID = occurrenceID
        if openInspector {
            showInspector = true
        }
    }

    func clearSelection() {
        selectedItemID = nil
        selectedOccurrenceID = nil
        showInspector = false
    }

    // MARK: - Loading & Persistence of Local View Preferences

    private func loadViewPreferences() {
        guard let root = layout?.projectRootURL.path else {
            customLaneOrder = []
            shieldedKeys = []
            return
        }
        let prefs = ScheduleViewPreferences.load(projectPath: root, variant: variant)
        customLaneOrder = prefs.customLaneOrder
        shieldedKeys = prefs.shieldedKeys
    }

    private func persistViewPreferences() {
        guard let root = layout?.projectRootURL.path else { return }
        let prefs = ScheduleViewPreferences(customLaneOrder: customLaneOrder, shieldedKeys: shieldedKeys)
        prefs.save(projectPath: root, variant: variant)
    }

    func load(project: ExportProject?, forceReload: Bool = false) {
        guard !isWriting else { return }
        guard let project else {
            loadedProjectID = nil
            layout = nil
            document = nil
            items = []
            originalByID = [:]
            selectedItemID = nil
            selectedOccurrenceID = nil
            showInspector = false
            customLaneOrder = []
            shieldedKeys = []
            undoStack = []
            redoStack = []
            loadError = nil
            return
        }
        let resolved = ActivityScheduleResolver.resolve(project)
        if !forceReload, loadedProjectID == project.id, layout == resolved, document != nil {
            return
        }
        loadedProjectID = project.id
        layout = resolved
        guard let resolved else {
            document = nil
            items = []
            originalByID = [:]
            selectedItemID = nil
            selectedOccurrenceID = nil
            showInspector = false
            customLaneOrder = []
            shieldedKeys = []
            undoStack = []
            redoStack = []
            loadError = nil
            return
        }
        if !resolved.availableVariants.contains(variant) {
            variant = resolved.availableVariants.first ?? .main
        }
        loadViewPreferences()
        reloadCurrentVariant()
    }

    func switchVariant(_ newVariant: ActivityScheduleVariant) {
        guard newVariant != variant, !isWriting else { return }
        if hasPendingChanges {
            let alert = NSAlert()
            alert.messageText = "切换表变体前有未保存修改"
            alert.informativeText = "当前有 \(pendingSummaryText) 处排期修改尚未写回配置表，切换将放弃这些修改。"
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "放弃并切换")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        variant = newVariant
        loadViewPreferences()
        reloadCurrentVariant()
    }

    func reloadCurrentVariant() {
        guard let layout else { return }
        let targetVariant = variant
        let token = UUID()
        loadToken = token
        isLoading = true
        loadError = nil
        statusMessage = nil

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try ActivityScheduleIO.load(layout: layout, variant: targetVariant) }
            }.value
            guard loadToken == token else { return }
            isLoading = false
            switch result {
            case .success(let loaded):
                batchUpdate {
                    document = loaded
                    items = loaded.items
                    originalByID = Dictionary(uniqueKeysWithValues: loaded.items.map { ($0.id, $0) })
                    undoStack = []
                    redoStack = []
                    if let currentSelected = selectedItemID, !loaded.items.contains(where: { $0.id == currentSelected }) {
                        selectedItemID = nil
                        selectedOccurrenceID = nil
                    }
                    focusReasonableWindow(for: loaded.items)
                }
                recordObservedFileStamps(for: loaded)
                externalChangeDetected = false
            case .failure(let error):
                batchUpdate {
                    document = nil
                    items = []
                    originalByID = [:]
                    loadError = error.localizedDescription
                }
            }
        }
    }

    private func focusReasonableWindow(for loadedItems: [ScheduleItem]) {
        let today = ScheduleDay.today
        let validDates = loadedItems.compactMap(\.startDay).filter { !$0.isDisabledSentinel }
        let hasNearToday = validDates.contains { abs(today.days(until: $0)) <= 220 }
        if hasNearToday || validDates.isEmpty {
            windowStart = today.addingDays(-30)
        } else if let latest = validDates.max() {
            windowStart = latest.addingDays(-30)
        }
    }

    // MARK: - Custom Vertical Ordering (Local Only, Never Modifies Excel IDs!)

    private func materializeCurrentLaneKeys() -> [String] {
        let visibleKeys = projection.lanes.map(\.laneKey)
        var merged = customLaneOrder.filter { visibleKeys.contains($0) }
        for k in visibleKeys where !merged.contains(k) {
            merged.append(k)
        }
        return merged
    }

    func moveLane(laneKey: String, by offset: Int) {
        var order = materializeCurrentLaneKeys()
        guard let idx = order.firstIndex(of: laneKey) else { return }
        let target = max(0, min(order.count - 1, idx + offset))
        guard target != idx else { return }
        let key = order.remove(at: idx)
        order.insert(key, at: target)
        customLaneOrder = order
        persistViewPreferences()
    }

    func moveLaneToTop(laneKey: String) {
        var order = materializeCurrentLaneKeys()
        guard let idx = order.firstIndex(of: laneKey), idx > 0 else { return }
        let key = order.remove(at: idx)
        order.insert(key, at: 0)
        customLaneOrder = order
        persistViewPreferences()
    }

    func reorderLane(fromKey: String, toKey: String) {
        guard fromKey != toKey else { return }
        var order = materializeCurrentLaneKeys()
        guard let src = order.firstIndex(of: fromKey),
              let dst = order.firstIndex(of: toKey) else { return }
        let moved = order.remove(at: src)
        order.insert(moved, at: dst)
        customLaneOrder = order
        persistViewPreferences()
    }

    func resetLaneOrderToID() {
        guard !customLaneOrder.isEmpty else { return }
        customLaneOrder = []
        persistViewPreferences()
        statusMessage = "已恢复默认 ID 排序（配置表 ID 未做任何修改）"
    }

    // MARK: - Per-Activity Shielding (Local Hide Only, Never Modifies Excel!)

    func isShielded(_ stableKey: String) -> Bool {
        shieldedKeys.contains(stableKey)
    }

    func setShielded(_ stableKey: String, shielded: Bool) {
        if shielded {
            shieldedKeys.insert(stableKey)
            if let sel = selectedItem, sel.stableKey == stableKey {
                selectedItemID = nil
                selectedOccurrenceID = nil
            }
        } else {
            shieldedKeys.remove(stableKey)
        }
        persistViewPreferences()
    }

    func toggleShield(_ stableKey: String) {
        setShielded(stableKey, shielded: !shieldedKeys.contains(stableKey))
    }

    func shieldAllRetired() {
        let today = ScheduleDay.today
        for item in items where !item.isDeleted && item.isRetired(asOf: today) {
            shieldedKeys.insert(item.stableKey)
        }
        persistViewPreferences()
    }

    func unshieldAll() {
        shieldedKeys.removeAll()
        persistViewPreferences()
    }

    // MARK: - Mutations with Undo / Redo

    private func commitMutation(_ mutate: (inout [ScheduleItem]) -> Void) {
        let snapshot = items
        var next = items
        mutate(&next)
        guard next != snapshot else { return }
        undoStack.append(snapshot)
        if undoStack.count > 80 { undoStack.removeFirst() }
        redoStack.removeAll()
        items = next
        statusMessage = nil
    }

    func undo() {
        guard let prev = undoStack.popLast() else { return }
        redoStack.append(items)
        items = prev
        if let sel = selectedItemID, !items.contains(where: { $0.id == sel && !$0.isDeleted }) {
            selectedItemID = nil
            selectedOccurrenceID = nil
        }
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(items)
        items = next
    }

    func discardChanges() {
        guard hasPendingChanges else { return }
        reloadCurrentVariant()
    }

    private static func rotateWeekdays(_ days: [Int], by delta: Int) -> [Int] {
        var set = Set<Int>()
        for w in days {
            let rotated = ((w - 1 + delta) % 7 + 7) % 7 + 1
            set.insert(rotated)
        }
        return set.sorted()
    }

    /// Applies any drag (move / resizeStart / resizeEnd) to ANY ScheduleItem type:
    /// - BattlePass & CardSeason: moves/resizes both startDay & endDay
    /// - TbOldActivity Weekly (`StartWeekTime`): move rotates weekdays; resize adjusts duration
    /// - TbOldActivity & TbActivity (one-shot, cyclic, AND Loop): move shifts startDay AND finite endDay together (preventing jump-back!)
    static func applying(drag: ScheduleActiveDrag, to item: ScheduleItem) -> ScheduleItem {
        var copy = item
        let d = drag.deltaDays
        guard d != 0 else { return copy }

        // 1. Weekly StartWeekTime activity (no fixed StartDateTime required)
        if copy.tableKind == .oldActivity && !copy.startWeekdays.isEmpty {
            switch drag.mode {
            case .move:
                copy.startWeekdays = rotateWeekdays(copy.startWeekdays, by: d)
            case .resizeStart:
                let curDur = max(1, copy.durationDays)
                let clamped = min(d, curDur - 1)
                copy.durationDays = max(1, curDur - clamped)
                copy.startWeekdays = rotateWeekdays(copy.startWeekdays, by: clamped)
            case .resizeEnd:
                copy.durationDays = max(1, copy.durationDays + d)
            }
            return copy
        }

        // 2. Date-anchored activities (BattlePass, CardSeason, OldActivity, NewActivity Single/Loop)
        guard let start = copy.startDay else { return copy }

        switch drag.mode {
        case .move:
            let newStart = start.addingDays(d)
            copy.startDay = newStart
            switch copy.tableKind {
            case .cardSeason, .battlePass:
                if let end = copy.endDay {
                    copy.endDay = end.addingDays(d)
                } else {
                    copy.endDay = newStart.addingDays(max(1, copy.durationDays) - 1)
                }
            case .newActivity, .oldActivity:
                // Shift any finite EndDateTime alongside StartDateTime so moving a cyclic or seasonal activity
                // right past its old EndDateTime (e.g. 方块活动2 id=6 ended 2026-07-12) never clips/jumps backwards!
                if let end = copy.endDay, !end.isDisabledSentinel, end.year < 2090 {
                    copy.endDay = end.addingDays(d)
                }
            }

        case .resizeStart:
            let curDur = copy.effectiveDurationDays
            let clampedDelta = min(d, curDur - 1)
            let newStart = start.addingDays(clampedDelta)
            let newDur = max(1, curDur - clampedDelta)
            copy.startDay = newStart
            copy.durationDays = newDur
            if copy.tableKind == .cardSeason || copy.tableKind == .battlePass {
                copy.endDay = newStart.addingDays(newDur - 1)
            } else if copy.isOneShot, let end = copy.endDay, !end.isDisabledSentinel, end.year < 2090 {
                copy.endDay = newStart.addingDays(newDur - 1)
            }

        case .resizeEnd:
            let curDur = copy.effectiveDurationDays
            let newDur = max(1, curDur + d)
            copy.durationDays = newDur
            if copy.tableKind == .cardSeason || copy.tableKind == .battlePass {
                copy.endDay = start.addingDays(newDur - 1)
            } else if copy.isOneShot, let end = copy.endDay, !end.isDisabledSentinel, end.year < 2090 {
                copy.endDay = start.addingDays(newDur - 1)
            } else if let end = copy.endDay, !end.isDisabledSentinel, end.year < 2090 {
                let minEnd = start.addingDays(newDur - 1)
                if end < minEnd { copy.endDay = minEnd }
            }
        }
        return copy
    }

    /// Whether a given item moves visually together with the active drag (handles TbActivity Loop groups!)
    func isVisuallyAffectedByDrag(_ item: ScheduleItem) -> Bool {
        guard let drag = activeDrag else { return false }
        if item.id == drag.itemID { return true }
        guard drag.mode == .move,
              item.tableKind == .newActivity,
              item.groupID > 0,
              item.groupType.caseInsensitiveCompare("Loop") == .orderedSame,
              let dragged = itemByID[drag.itemID],
              dragged.tableKind == .newActivity,
              dragged.groupID == item.groupID,
              dragged.groupType.caseInsensitiveCompare("Loop") == .orderedSame else {
            return false
        }
        return true
    }

    func commitDirectDrag(item: ScheduleItem, occurrence: TimelineOccurrence, mode: ScheduleDragMode, deltaDays: Int) {
        selectedItemID = item.id
        selectedOccurrenceID = occurrence.id
        guard deltaDays != 0 else { return }
        activeDrag = ScheduleActiveDrag(
            itemID: item.id,
            occurrenceID: occurrence.id,
            occurrenceStart: occurrence.startDay,
            occurrenceEnd: occurrence.endDay,
            mode: mode,
            deltaDays: deltaDays
        )
        commitActiveDrag()
    }

    func commitActiveDrag() {
        guard let drag = activeDrag else { return }
        activeDrag = nil
        guard drag.deltaDays != 0 else { return }
        commitMutation { list in
            guard let idx = list.firstIndex(where: { $0.id == drag.itemID }) else { return }
            let target = list[idx]
            if drag.mode == .move,
               target.tableKind == .newActivity,
               target.groupID > 0,
               target.groupType.caseInsensitiveCompare("Loop") == .orderedSame {
                let gid = target.groupID
                for i in list.indices where list[i].tableKind == .newActivity
                    && list[i].groupID == gid
                    && list[i].groupType.caseInsensitiveCompare("Loop") == .orderedSame
                    && !list[i].isDeleted {
                    list[i] = Self.applying(drag: drag, to: list[i])
                }
            } else {
                list[idx] = Self.applying(drag: drag, to: target)
            }
        }
        // Keep exact occurrence selection locked onto the moved bar (important for weekly date-keyed IDs)
        if let item = items.first(where: { $0.id == drag.itemID }),
           item.tableKind == .oldActivity && !item.startWeekdays.isEmpty {
            let newDay = drag.occurrenceStart.addingDays(drag.mode == .resizeEnd ? 0 : drag.deltaDays)
            selectedOccurrenceID = "\(item.id.uuidString)-w-\(newDay.daysSinceEpoch)"
        }
    }

    func moveItem(_ id: UUID, byDays delta: Int) {
        guard delta != 0 else { return }
        commitMutation { list in
            guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
            let dummy = ScheduleActiveDrag(
                itemID: id,
                occurrenceID: selectedOccurrenceID ?? "",
                occurrenceStart: list[idx].startDay ?? ScheduleDay.today,
                occurrenceEnd: list[idx].primaryEndDay ?? ScheduleDay.today,
                mode: .move,
                deltaDays: delta
            )
            let target = list[idx]
            if target.tableKind == .newActivity,
               target.groupID > 0,
               target.groupType.caseInsensitiveCompare("Loop") == .orderedSame {
                let gid = target.groupID
                for i in list.indices where list[i].tableKind == .newActivity
                    && list[i].groupID == gid
                    && list[i].groupType.caseInsensitiveCompare("Loop") == .orderedSame
                    && !list[i].isDeleted {
                    list[i] = Self.applying(drag: dummy, to: list[i])
                }
            } else {
                list[idx] = Self.applying(drag: dummy, to: target)
            }
        }
    }

    func setDuration(_ id: UUID, days: Int) {
        let target = max(1, days)
        commitMutation { list in
            guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
            var item = list[idx]
            item.durationDays = target
            if let start = item.startDay {
                if item.tableKind == .cardSeason || item.tableKind == .battlePass {
                    item.endDay = start.addingDays(target - 1)
                } else if item.isOneShot, let end = item.endDay, !end.isDisabledSentinel, end.year < 2090 {
                    item.endDay = start.addingDays(target - 1)
                } else if target < 365, let end = item.endDay, !end.isDisabledSentinel, end.year >= 2050 {
                    item.endDay = nil
                }
            }
            list[idx] = item
        }
    }

    func setPermanent(_ id: UUID, permanent: Bool) {
        commitMutation { list in
            guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
            var item = list[idx]
            guard item.tableKind == .oldActivity || item.tableKind == .newActivity else { return }
            if permanent {
                item.startWeekdays = []
                item.durationDays = item.tableKind == .oldActivity ? 4167 : 9999 // writes 99999h / 9999d
                if item.tableKind == .oldActivity { item.cdDays = 99999 }
                item.endDay = nil
                item.extendDays = 0
            } else {
                item.durationDays = 7
                if let end = item.endDay, end.year >= 2050 { item.endDay = nil }
            }
            list[idx] = item
        }
    }

    func updateItem(_ updated: ScheduleItem) {
        commitMutation { list in
            guard let idx = list.firstIndex(where: { $0.id == updated.id }) else { return }
            list[idx] = updated
        }
    }

    func deleteItem(_ id: UUID) {
        commitMutation { list in
            guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
            if list[idx].sourceRowIndex == nil {
                list.remove(at: idx)
            } else {
                list[idx].isDeleted = true
            }
        }
        if selectedItemID == id {
            selectedItemID = nil
            selectedOccurrenceID = nil
            showInspector = false
        }
    }

    func disableItem(_ id: UUID) {
        commitMutation { list in
            guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
            if list[idx].tableKind == .newActivity {
                list[idx].forbidden = true
            } else if list[idx].tableKind == .oldActivity {
                list[idx].startDay = ScheduleDay(year: 3000, month: 1, day: 1)
                list[idx].startLevel = 999_999
            }
        }
    }

    func reactivateItem(_ id: UUID, on day: ScheduleDay) {
        commitMutation { list in
            guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
            list[idx].forbidden = false
            if list[idx].startLevel >= 99_999 { list[idx].startLevel = 20 }
            list[idx].startDay = day
            if list[idx].tableKind == .cardSeason || list[idx].tableKind == .battlePass {
                list[idx].endDay = day.addingDays(max(1, list[idx].durationDays) - 1)
            } else if let end = list[idx].endDay, end < day {
                list[idx].endDay = nil
            }
        }
    }

    func nextSuggestedID(for kind: ActivityScheduleTableKind, preferredBase: Int? = nil) -> String {
        let existingInts = items
            .filter { $0.tableKind == kind && !$0.isDeleted }
            .compactMap { Int($0.configID) }
        if let base = preferredBase {
            var candidate = base + 1
            while existingInts.contains(candidate) { candidate += 1 }
            return String(candidate)
        }
        let maxID = existingInts.max() ?? (kind == .oldActivity || kind == .newActivity ? 1020 : 0)
        return String(maxID + 1)
    }

    func duplicateItem(_ id: UUID) {
        guard let source = items.first(where: { $0.id == id && !$0.isDeleted }) else { return }
        let newID = nextSuggestedID(for: source.tableKind, preferredBase: Int(source.configID))
        var clonedCells = source.clonedRowCells
        if let srcRow = source.sourceRowIndex, let table = document?.tables[source.tableKind] {
            clonedCells = ActivityScheduleIO.captureRowCells(from: table, rowIndex: srcRow)
        }
        let nextStart: ScheduleDay
        if let end = source.primaryEndDay {
            nextStart = end.addingDays(1)
        } else if let start = source.startDay, !start.isDisabledSentinel {
            nextStart = start.addingDays(max(1, source.durationDays))
        } else {
            nextStart = ScheduleDay.today
        }
        let newUUID = UUID()
        let copy = ScheduleItem(
            id: newUUID,
            tableKind: source.tableKind,
            sourceRowIndex: nil,
            configID: newID,
            name: source.tableKind == .battlePass ? "BattlePass #\(newID)" : "\(source.name)（新）",
            activityType: source.activityType,
            windowGroupName: source.windowGroupName,
            startDay: nextStart,
            endDay: (source.tableKind == .cardSeason || source.tableKind == .battlePass || (source.endDay != nil && source.isOneShot))
                ? nextStart.addingDays(source.effectiveDurationDays - 1) : source.endDay,
            durationDays: source.effectiveDurationDays,
            cdDays: source.cdDays,
            extendDays: source.extendDays,
            startWeekdays: source.startWeekdays,
            groupID: source.groupID,
            groupOrder: source.groupOrder,
            groupType: source.groupType,
            startLevel: source.startLevel >= 99_999 ? 20 : source.startLevel,
            forbidden: false,
            extraFields: source.extraFields,
            clonedRowCells: clonedCells,
            isDeleted: false
        )
        addItem(copy)
    }

    /// Breaks out a single cyclic occurrence into an independent one-shot row so the user can edit that exact period alone!
    func extractOccurrenceAsOneShot(itemID: UUID, occurrence: TimelineOccurrence) {
        guard let source = items.first(where: { $0.id == itemID && !$0.isDeleted }) else { return }
        let newID = nextSuggestedID(for: source.tableKind, preferredBase: max(1020, Int(source.configID) ?? 1020))
        var clonedCells = source.clonedRowCells
        if let srcRow = source.sourceRowIndex, let table = document?.tables[source.tableKind] {
            clonedCells = ActivityScheduleIO.captureRowCells(from: table, rowIndex: srcRow)
        }
        let newUUID = UUID()
        let oneShot = ScheduleItem(
            id: newUUID,
            tableKind: source.tableKind,
            sourceRowIndex: nil,
            configID: newID,
            name: "\(source.name)（单期 \(occurrence.startDay.displayMD)）",
            activityType: source.activityType,
            windowGroupName: source.windowGroupName,
            startDay: occurrence.startDay,
            endDay: source.tableKind == .newActivity ? occurrence.endDay : nil,
            durationDays: occurrence.durationDays,
            cdDays: source.tableKind == .oldActivity ? 99999 : 0,
            extendDays: source.extendDays,
            startWeekdays: [],
            groupID: source.tableKind == .newActivity ? 0 : source.groupID,
            groupOrder: source.tableKind == .newActivity ? 0 : source.groupOrder,
            groupType: source.tableKind == .newActivity ? "Single" : "",
            startLevel: source.startLevel >= 99_999 ? 20 : source.startLevel,
            forbidden: false,
            extraFields: source.extraFields,
            clonedRowCells: clonedCells,
            isDeleted: false
        )
        addItem(oneShot)
        statusMessage = "已将 \(source.name)（\(occurrence.startDay.displayYMD)）拆出为独立单期 #\(newID)"
    }

    func addItem(_ item: ScheduleItem) {
        commitMutation { list in
            list.append(item)
        }
        selectedItemID = item.id
        selectedOccurrenceID = "\(item.id.uuidString)-0"
        showInspector = true
        if let start = item.startDay, !start.isDisabledSentinel, (start < windowStart || start > windowEnd) {
            windowStart = start.addingDays(-14)
        }
    }

    func jumpToItem(_ id: UUID, lane: TimelineSwimlane? = nil) {
        selectedItemID = id
        showInspector = true
        if let lane, let firstVisible = lane.occurrences.first {
            selectedOccurrenceID = firstVisible.id
            return
        }
        selectedOccurrenceID = "\(id.uuidString)-0"
        guard let item = items.first(where: { $0.id == id }),
              let start = item.startDay, !start.isDisabledSentinel else { return }
        if start < windowStart || start > windowEnd {
            windowStart = start.addingDays(-14)
        }
    }

    func jumpToDay(_ day: ScheduleDay) {
        windowStart = day.addingDays(-14)
    }

    // MARK: - Save Back to Excel

    func save(afterSave: (() -> Void)? = nil) {
        guard hasPendingChanges, !isWriting, let doc = document else {
            afterSave?()
            return
        }
        let snapshotItems = items
        let snapshotOrig = originalByID
        isWriting = true
        loadError = nil
        statusMessage = nil

        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    try ActivityScheduleIO.save(
                        document: doc,
                        currentItems: snapshotItems,
                        originalByID: snapshotOrig
                    )
                }
            }.value
            isWriting = false
            switch result {
            case .success(let summary):
                let filesText = summary.updatedFiles.joined(separator: "、")
                let detail = "已写回 \(filesText)（改 \(summary.modifiedRows) · 增 \(summary.insertedRows) · 删 \(summary.deletedRows)）"
                reloadCurrentVariantAfterSave(message: detail, afterSave: afterSave)
            case .failure(let error):
                loadError = "写回失败：\(error.localizedDescription)"
            }
        }
    }

    private func reloadCurrentVariantAfterSave(message: String, afterSave: (() -> Void)?) {
        guard let layout else { afterSave?(); return }
        let targetVariant = variant
        let token = UUID()
        loadToken = token
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try ActivityScheduleIO.load(layout: layout, variant: targetVariant) }
            }.value
            guard loadToken == token else { return }
            if case .success(let loaded) = result {
                batchUpdate {
                    document = loaded
                    items = loaded.items
                    originalByID = Dictionary(uniqueKeysWithValues: loaded.items.map { ($0.id, $0) })
                    undoStack = []
                    redoStack = []
                    statusMessage = message
                }
                recordObservedFileStamps(for: loaded)
                externalChangeDetected = false
            }
            afterSave?()
        }
    }

    // MARK: - External Change Detection, Conflict Inspection & Export

    private static func fileStamp(for url: URL) -> String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else { return "missing" }
        return "\(attrs[.modificationDate] ?? "")/\(attrs[.size] ?? "")/\(attrs[.systemFileNumber] ?? "")"
    }

    private func recordObservedFileStamps(for loaded: LoadedScheduleDocument) {
        var stamps: [URL: String] = [:]
        for table in loaded.tables.values {
            stamps[table.file.fileURL] = Self.fileStamp(for: table.file.fileURL)
        }
        observedFileStamps = stamps
    }

    func checkExternalFileChanges() {
        guard !isLoading, !isWriting, let doc = document, !observedFileStamps.isEmpty else { return }
        let changed = doc.tables.values.contains { table in
            let url = table.file.fileURL
            return observedFileStamps[url] != Self.fileStamp(for: url)
        }
        guard changed else { return }
        if hasPendingChanges {
            externalChangeDetected = true
        } else {
            externalChangeDetected = false
            reloadCurrentVariant()
            statusMessage = "检测到外部修改了排期表，已自动刷新。"
        }
    }

    func activeOccurrences(on day: ScheduleDay) -> [(lane: TimelineSwimlane, occurrence: TimelineOccurrence, item: ScheduleItem)] {
        var result: [(lane: TimelineSwimlane, occurrence: TimelineOccurrence, item: ScheduleItem)] = []
        for lane in projection.lanes {
            for occ in lane.occurrences where occ.startDay <= day && day <= occ.endDay {
                if let item = itemByID[occ.itemID] {
                    result.append((lane: lane, occurrence: occ, item: item))
                }
            }
        }
        return result.sorted { lhs, rhs in
            let lhsBig = lhs.lane.group == .seasonal || lhs.lane.group == .recurring || lhs.lane.group == .newActivity
            let rhsBig = rhs.lane.group == .seasonal || rhs.lane.group == .recurring || rhs.lane.group == .newActivity
            if lhsBig != rhsBig { return lhsBig }
            return lhs.lane.title.localizedStandardCompare(rhs.lane.title) == .orderedAscending
        }
    }

    var conflictDaysList: [(day: ScheduleDay, count: Int)] {
        projection.dailyBigActivityCounts
            .filter { $0.value >= 3 }
            .sorted { $0.key < $1.key }
            .map { ($0.key, $0.value) }
    }

    func exportCSV() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "活动排期_\(windowStart.displayYMD)_\(windowEnd.displayYMD).csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let csv = ActivityScheduleExporter.csvString(projection: projection, itemsByID: itemByID)
        do {
            try csv.write(to: url, atomically: true, encoding: .utf8)
            statusMessage = "已导出排期 CSV：\(url.lastPathComponent)"
        } catch {
            loadError = "导出 CSV 失败：\(error.localizedDescription)"
        }
    }

    func exportPNG(chunkedPoster: Bool = true) {
        let panel = NSSavePanel()
        let suffix = chunkedPoster ? "海报" : "全景"
        panel.nameFieldStringValue = "活动排期\(suffix)_\(windowStart.displayYMD)_\(windowEnd.displayYMD).png"
        panel.allowedContentTypes = [.png]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let projectName = layout?.projectRootURL.lastPathComponent ?? ""
        guard let png = ActivityScheduleExporter.renderPNG(
            projection: projection,
            itemsByID: itemByID,
            projectTitle: projectName,
            dayWidth: dayWidth,
            showIssueNumber: showIssueNumber,
            chunkedPoster: chunkedPoster
        ) else {
            loadError = "生成排期 PNG 图片失败。"
            return
        }
        do {
            try png.write(to: url, options: .atomic)
            statusMessage = "已导出高清排期图：\(url.lastPathComponent)"
        } catch {
            loadError = "导出 PNG 失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - Vertical Scroll Synchronizer (AppKit NSClipView bounds bridge)

@MainActor
final class VerticalScrollSync: ObservableObject {
    private weak var leftScroll: NSScrollView?
    private weak var rightScroll: NSScrollView?
    private var leftObservers: [NSObjectProtocol] = []
    private var rightObservers: [NSObjectProtocol] = []
    private var syncing = false

    deinit {
        leftObservers.forEach { NotificationCenter.default.removeObserver($0) }
        rightObservers.forEach { NotificationCenter.default.removeObserver($0) }
    }

    func register(scrollView: NSScrollView, side: Int) {
        scrollView.contentView.postsBoundsChangedNotifications = true
        if side == 0 {
            guard leftScroll !== scrollView else { return }
            leftObservers.forEach { NotificationCenter.default.removeObserver($0) }
            leftObservers = []
            leftScroll = scrollView
            leftObservers.append(NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.sync(from: 0) }
            })
            leftObservers.append(NotificationCenter.default.addObserver(
                forName: NSScrollView.didLiveScrollNotification,
                object: scrollView,
                queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.sync(from: 0) }
            })
        } else {
            guard rightScroll !== scrollView else { return }
            rightObservers.forEach { NotificationCenter.default.removeObserver($0) }
            rightObservers = []
            rightScroll = scrollView
            rightObservers.append(NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.sync(from: 1) }
            })
            rightObservers.append(NotificationCenter.default.addObserver(
                forName: NSScrollView.didLiveScrollNotification,
                object: scrollView,
                queue: nil
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.sync(from: 1) }
            })
        }
    }

    private func sync(from sourceSide: Int) {
        guard !syncing else { return }
        guard let source = (sourceSide == 0 ? leftScroll : rightScroll),
              let target = (sourceSide == 0 ? rightScroll : leftScroll) else { return }
        let y = source.contentView.bounds.origin.y
        let targetOrigin = target.contentView.bounds.origin
        guard abs(targetOrigin.y - y) > 0.25 else { return }
        syncing = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        target.contentView.setBoundsOrigin(NSPoint(x: targetOrigin.x, y: y))
        target.reflectScrolledClipView(target.contentView)
        CATransaction.commit()
        syncing = false
    }
}

private struct ScrollSyncAnchor: NSViewRepresentable {
    let coordinator: VerticalScrollSync
    let side: Int

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { attach(from: view) }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if nsView.window != nil {
            attach(from: nsView)
        }
    }

    private func attach(from view: NSView) {
        var cursor: NSView? = view.superview
        while let current = cursor {
            if let scroll = current as? NSScrollView {
                coordinator.register(scrollView: scroll, side: side)
                return
            }
            cursor = current.superview
        }
    }
}

// MARK: - Sidebar Row Drag-and-Drop Reorder Delegate

private struct LaneReorderDropDelegate: DropDelegate {
    let targetLaneKey: String
    @ObservedObject var model: ActivityScheduleViewModel

    func dropEntered(info: DropInfo) {
        guard let dragged = model.draggingLaneKey, dragged != targetLaneKey else { return }
        withAnimation(.easeInOut(duration: 0.14)) {
            model.reorderLane(fromKey: dragged, toKey: targetLaneKey)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        model.draggingLaneKey = nil
        return true
    }
}

// MARK: - Main Workspace View

struct ActivityScheduleWorkspaceView: View {
    let project: ExportProject?
    @ObservedObject var model: ActivityScheduleViewModel
    let openTableFile: (URL, String) -> Void

    @StateObject private var scrollSync = VerticalScrollSync()

    // Generous, comfortable sizing for effortless reading
    private let sidebarWidth: CGFloat = 298
    private let headerHeight: CGFloat = 66
    private let holidayBandHeight: CGFloat = 48
    private let laneHeight: CGFloat = 50
    private let footerHeight: CGFloat = 36

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let status = model.statusMessage {
                banner(text: status, color: .green, icon: "checkmark.circle.fill") { model.statusMessage = nil }
            }
            if let err = model.loadError {
                banner(text: err, color: .red, icon: "exclamationmark.triangle.fill") { model.loadError = nil }
            }
            if model.externalChangeDetected {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill").foregroundStyle(.orange)
                    Text("检测到外部（Excel / Git）已修改排期表，当前保留了你的未保存草稿。")
                        .font(.system(size: 12.5))
                    Spacer()
                    Button("放弃草稿并重新加载") {
                        model.externalChangeDetected = false
                        model.reloadCurrentVariant()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    Button("稍后处理") { model.externalChangeDetected = false }
                        .controlSize(.small)
                }
                .padding(.horizontal, 14).padding(.vertical, 6)
                .background(Color.orange.opacity(0.12))
            }

            if model.isLoading {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.regular)
                    Text("正在读取活动排期配置表…")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else if model.layout == nil {
                ContentUnavailableView(
                    "当前项目未识别到活动排期表",
                    systemImage: "calendar.badge.exclamationmark",
                    description: Text("请切换到包含 TbOldActivity.xlsx / TbActivity.xlsx / TbBattlePass.xlsx / TbCollectionCardSeason.xlsx 的项目。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let proj = model.projection
                HStack(spacing: 0) {
                    ganttBoard(proj)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if model.showInspector, let item = model.selectedItem {
                        Divider().opacity(0.55)
                        ScheduleInspectorPanel(
                            item: item,
                            selectedOccurrence: model.selectedOccurrence,
                            model: model,
                            openTableFile: openTableFile
                        )
                        .frame(width: 310)
                        .frame(maxHeight: .infinity)
                        .background(Color(nsColor: .textBackgroundColor))
                    }
                }
            }
        }
        .dectContentSurface(cornerRadius: 12)
        .task(id: project?.id) {
            model.load(project: project)
        }
        .onAppear {
            model.checkExternalFileChanges()
        }
        .sheet(isPresented: $model.showsAddSheet) {
            AddScheduleItemSheet(model: model)
        }
        .sheet(item: Binding(
            get: { model.inspectedConcurrencyDay.map { InspectedDayBox(day: $0) } },
            set: { model.inspectedConcurrencyDay = $0?.day }
        )) { box in
            ConcurrencyDayDetailSheet(day: box.day, model: model) {
                model.inspectedConcurrencyDay = nil
            }
        }
        .background {
            if model.selectedItemID != nil {
                Button("") { model.clearSelection() }
                    .keyboardShortcut(.escape, modifiers: [])
                    .opacity(0)
                    .frame(width: 0, height: 0)
            }
        }
    }

    // MARK: - Top 2-Row Toolbar (Clean, Never Clipped on Any Screen Width)

    private var toolbar: some View {
        VStack(spacing: 0) {
            // Row 1: Navigation, Range, Zoom & Primary Write-Back Actions
            HStack(spacing: 10) {
                if let layout = model.layout, layout.availableVariants.count > 1 {
                    Picker("", selection: Binding(
                        get: { model.variant },
                        set: { model.switchVariant($0) }
                    )) {
                        ForEach(layout.availableVariants) { v in
                            Text(v.displayName).tag(v)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 170)
                }

                // Date navigation
                DECTGlassContainer(spacing: 4) {
                    HStack(spacing: 4) {
                        Button { model.windowStart = model.windowStart.addingDays(-28) } label: {
                            Image(systemName: "chevron.left")
                        }.dectGlassButton(prominent: false).help("前移 4 周")
                        Button("今天") { model.windowStart = ScheduleDay.today.addingDays(-30) }
                            .dectGlassButton(prominent: false)
                        Button { model.windowStart = model.windowStart.addingDays(28) } label: {
                            Image(systemName: "chevron.right")
                        }.dectGlassButton(prominent: false).help("后移 4 周")
                    }
                }

                // Window range presets
                Picker("", selection: $model.windowDays) {
                    Text("3个月").tag(90)
                    Text("半年").tag(180)
                    Text("全年").tag(365)
                }
                .pickerStyle(.segmented)
                .frame(width: 186)

                // Column width zoom
                HStack(spacing: 5) {
                    Image(systemName: "minus.magnifyingglass").font(.system(size: 12.5)).foregroundStyle(.secondary)
                    Slider(value: $model.dayWidth, in: 16...48, step: 2).frame(width: 92)
                    Image(systemName: "plus.magnifyingglass").font(.system(size: 12.5)).foregroundStyle(.secondary)
                }.help("缩放每日列宽")

                Spacer(minLength: 8)

                // Undo / Redo / Reload + Actions in Liquid Glass cluster
                DECTGlassContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        HStack(spacing: 3) {
                            Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                                .dectGlassButton(prominent: false)
                                .disabled(!model.canUndo).keyboardShortcut("z", modifiers: .command).help("撤销 (⌘Z)")
                            Button { model.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                                .dectGlassButton(prominent: false)
                                .disabled(!model.canRedo).keyboardShortcut("z", modifiers: [.command, .shift]).help("重做 (⇧⌘Z)")
                            Button { model.reloadCurrentVariant() } label: { Image(systemName: "arrow.clockwise") }
                                .dectGlassButton(prominent: false)
                                .disabled(model.isLoading || model.isWriting).help("从磁盘重新读取排期表")
                        }

                        Button {
                            model.addPresetStartDay = max(ScheduleDay.today, model.windowStart.addingDays(14))
                            model.showsAddSheet = true
                        } label: {
                            Label("新增排期", systemImage: "plus")
                        }
                        .dectGlassButton(prominent: false)

                        Menu {
                            Button { model.exportPNG(chunkedPoster: true) } label: { Label("导出排期海报图 (PNG，自动分段)…", systemImage: "photo.on.rectangle") }
                            Button { model.exportPNG(chunkedPoster: false) } label: { Label("导出单行全景长图 (PNG)…", systemImage: "photo") }
                            Divider()
                            Button { model.exportCSV() } label: { Label("导出排期明细表 (CSV)…", systemImage: "tablecells") }
                        } label: {
                            Label("导出", systemImage: "square.and.arrow.up")
                        }
                        .disabled(model.projection.lanes.isEmpty)
                        .help("导出适合飞书评审的自动分段高清排期海报、单行全景长图或 CSV 明细")

                        if model.hasPendingChanges {
                            Button("放弃") { model.discardChanges() }
                                .dectGlassButton(prominent: false)
                                .disabled(model.isWriting)
                        }

                        Button {
                            model.save()
                        } label: {
                            if model.isWriting {
                                Label("写回中…", systemImage: "square.and.arrow.down")
                            } else if model.hasPendingChanges {
                                Label("写回表 (\(model.pendingSummaryText))", systemImage: "square.and.arrow.down.fill")
                            } else {
                                Label("写回配置表", systemImage: "square.and.arrow.down")
                            }
                        }
                        .dectGlassButton(prominent: true, tint: model.hasPendingChanges ? .orange : .accentColor)
                        .disabled(!model.hasPendingChanges || model.isWriting)
                        .keyboardShortcut("s", modifiers: .command)
                    }
                }
            }
            .font(.system(size: 12.5, weight: .medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 9)

            Divider().opacity(0.45)

            // Row 2: Search, Display Toggles & Shield Manager
            HStack(spacing: 14) {
                GlassSearchField(placeholder: "筛选活动名 / ID", text: $model.searchText)
                    .frame(width: 196)

                Toggle("仅看本窗口", isOn: $model.hideOutsideWindow).toggleStyle(.checkbox)
                    .help("隐藏在当前时间窗口内无排期的轨道（搜索时自动显示匹配项）")
                Toggle("隐藏已结束", isOn: $model.hideRetired).toggleStyle(.checkbox)
                    .help("自动隐藏已停用、已过期及已结束的一次性历史活动")
                Toggle("显示期号", isOn: $model.showIssueNumber).toggleStyle(.checkbox)
                    .help("在排期条中显示期号/编号（如 #25、BP#23）；取消勾选可留出更多名称显示面积")
                Toggle("常驻", isOn: $model.showPermanent).toggleStyle(.checkbox)
                    .help("显示或隐藏超长/常驻持续活动（如 Duration ≥ 365 天 / 99999h）")
                Toggle("周循环", isOn: $model.showWeekly).toggleStyle(.checkbox)
                Toggle("延长期", isOn: $model.showExtendTail).toggleStyle(.checkbox)

                Spacer(minLength: 6)

                Button {
                    model.showsShieldPopover.toggle()
                } label: {
                    let count = model.shieldedItemsCount
                    Label(count > 0 ? "屏蔽管理 (\(count))" : "屏蔽管理", systemImage: count > 0 ? "eye.slash.fill" : "eye.slash")
                }
                .dectGlassButton(prominent: false, tint: model.shieldedItemsCount > 0 ? .orange : nil)
                .popover(isPresented: $model.showsShieldPopover, arrowEdge: .bottom) {
                    ShieldManagerPopover(model: model)
                }
                .help("勾选屏蔽已停用或暂不关注的活动（仅本地隐藏，不改配置表）")
            }
            .font(.system(size: 13))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
        .background(Color.primary.opacity(0.022))
    }

    private func banner(text: String, color: Color, icon: String, dismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text).font(.system(size: 12.5))
            Spacer()
            Button(action: dismiss) { Image(systemName: "xmark").font(.system(size: 11)) }.buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(color.opacity(0.10))
    }

    // MARK: - Synchronized Gantt Board

    private func ganttBoard(_ proj: TimelineProjection) -> some View {
        let totalDays = proj.windowStart.days(until: proj.windowEnd) + 1

        return HStack(spacing: 0) {
            // Left fixed lane labels column
            VStack(spacing: 0) {
                // Top-left header + 1-click Reset ID Sort button
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("活动 / 赛季轨道")
                            .font(.system(size: 14.5, weight: .bold))
                        Text(proj.hiddenOutsideWindowCount > 0
                             ? "显示 \(proj.lanes.count) 行 · 窗外藏 \(proj.hiddenOutsideWindowCount) 行"
                             : "共 \(proj.lanes.count) 行 · 拖左侧可调序")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Button {
                        model.resetLaneOrderToID()
                    } label: {
                        Label("恢复ID排序", systemImage: "arrow.up.arrow.down.circle")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .controlSize(.small)
                    .dectGlassButton(prominent: false, tint: model.hasCustomLaneOrder ? .orange : nil)
                    .disabled(!model.hasCustomLaneOrder)
                    .help("一键按配置表原始 ID 恢复默认上下排序（排序本身不会修改表内 ID）")
                }
                .padding(.horizontal, 10)
                .frame(width: sidebarWidth, height: headerHeight)
                .background(Color(nsColor: .controlBackgroundColor))

                Divider()

                // Left header for US Holiday Reference Band + Quick Jump Dropdown
                HStack(spacing: 6) {
                    Text("🇺🇸 美国节假日")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color(red: 0.72, green: 0.44, blue: 0.04))
                    Spacer()
                    Menu {
                        ForEach(model.upcomingMajorHolidays) { h in
                            Button("\(h.day.displayYMD)  \(h.shortNameZH)（\(h.fullName)）") {
                                model.jumpToDay(h.day)
                            }
                        }
                    } label: {
                        Text("跳转节日")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
                .padding(.horizontal, 10)
                .frame(width: sidebarWidth, height: holidayBandHeight)
                .background(Color.orange.opacity(0.08))

                Divider()

                // Left scrollable lanes (non-lazy VStack: zero row creation/teardown stutter during vertical scroll!)
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        ForEach(Array(proj.lanes.enumerated()), id: \.element.id) { idx, lane in
                            LeftLaneCellView(
                                lane: lane,
                                rowIndex: idx,
                                totalRows: proj.lanes.count,
                                accent: Color(nsColor: scheduleLaneAccentNSColor(for: lane.group, title: lane.title)),
                                isSelected: isLaneSelected(lane),
                                isDragging: model.draggingLaneKey == lane.laneKey,
                                onTap: {
                                    if let id = lane.primaryItemID {
                                        if lane.itemStableKey != nil && model.selectedItemID == id {
                                            model.clearSelection()
                                        } else {
                                            model.jumpToItem(id, lane: lane)
                                        }
                                    }
                                },
                                onMoveUp: { model.moveLane(laneKey: lane.laneKey, by: -1) },
                                onMoveDown: { model.moveLane(laneKey: lane.laneKey, by: 1) },
                                onMoveTop: { model.moveLaneToTop(laneKey: lane.laneKey) },
                                onShield: {
                                    if let key = lane.itemStableKey {
                                        model.setShielded(key, shielded: true)
                                    }
                                },
                                onResetOrder: { model.resetLaneOrderToID() }
                            )
                            .frame(width: sidebarWidth, height: laneHeight)
                            .onDrag {
                                model.draggingLaneKey = lane.laneKey
                                return NSItemProvider(object: lane.laneKey as NSString)
                            }
                            .onDrop(of: [UTType.plainText], delegate: LaneReorderDropDelegate(targetLaneKey: lane.laneKey, model: model))
                            Divider()
                        }
                        Spacer(minLength: 0)
                    }
                    .background(ScrollSyncAnchor(coordinator: scrollSync, side: 0))
                }
                .frame(width: sidebarWidth)
                .background(Color(nsColor: .textBackgroundColor))

                Divider()

                // Bottom-left concurrency summary label (clickable to inspect all conflict days)
                Button {
                    model.showsConflictOverview.toggle()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: proj.conflictDaysCount > 0 ? "exclamationmark.triangle.fill" : "checkmark.shield.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(proj.conflictDaysCount > 0 ? .red : .green)
                        Text("大活动日并发")
                            .font(.system(size: 13, weight: .semibold))
                        Spacer()
                        Text(proj.conflictDaysCount > 0 ? "拥挤 \(proj.conflictDaysCount)天 · 峰\(proj.maxDailyConcurrency)" : "峰值 \(proj.maxDailyConcurrency)")
                            .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(proj.maxDailyConcurrency >= 3 ? Color.red : Color.secondary)
                    }
                    .padding(.horizontal, 10)
                    .frame(width: sidebarWidth, height: footerHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(Color(nsColor: .controlBackgroundColor))
                .help("点击查看所有大活动并发 ≥3 的拥挤日期；也可直接点击右侧底部任意日期格")
                .popover(isPresented: $model.showsConflictOverview, arrowEdge: .top) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("大活动高并发日期（≥3 并发）").font(.headline)
                        let conflicts = model.conflictDaysList
                        if conflicts.isEmpty {
                            Label("当前窗口内没有 ≥3 个大活动同日并发", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green).padding(.vertical, 8)
                        } else {
                            List(conflicts, id: \.day) { item in
                                Button {
                                    model.showsConflictOverview = false
                                    model.jumpToDay(item.day)
                                    model.inspectedConcurrencyDay = item.day
                                } label: {
                                    HStack {
                                        Text("\(item.day.displayYMD)（周\(item.day.weekdayShortZH)）").font(.system(size: 12.5, design: .monospaced))
                                        Spacer()
                                        Text("\(item.count) 个大活动").font(.caption.weight(.semibold)).foregroundStyle(.red)
                                    }
                                }.buttonStyle(.plain)
                            }.frame(width: 270, height: 240)
                        }
                    }.padding(14)
                }
            }
            .frame(width: sidebarWidth)

            Divider()

            // Right native AppKit 120fps dirtyRect-culled timeline (Frozen Ruler + Holiday Band + 2D Scroll Canvas + Concurrency Strip)
            GanttTimelineRepresentable(
                payload: buildRenderPayload(for: proj, totalDays: totalDays),
                callbacks: GanttTimelineCallbacks(
                    onJumpOutside: { id in model.jumpToItem(id) },
                    onSelect: { itemID, occID in
                        model.selectOccurrence(itemID: itemID, occurrenceID: occID, openInspector: true)
                    },
                    onDeselect: { model.clearSelection() },
                    onSelectConcurrencyDay: { day in model.inspectedConcurrencyDay = day },
                    onCommitDrag: { item, occ, mode, delta in
                        model.commitDirectDrag(item: item, occurrence: occ, mode: mode, deltaDays: delta)
                    },
                    onZoomChange: { newDayWidth in
                        let clamped = min(48, max(16, (newDayWidth * 2).rounded() / 2))
                        if abs(model.dayWidth - clamped) >= 0.4 {
                            model.dayWidth = clamped
                        }
                    },
                    onQuickDuration: { id, days in model.setDuration(id, days: days) },
                    onTogglePermanent: { item in model.setPermanent(item.id, permanent: !item.isPermanent) },
                    onShift: { id, delta in model.moveItem(id, byDays: delta) },
                    onExtractOneShot: { itemID, occ in model.extractOccurrenceAsOneShot(itemID: itemID, occurrence: occ) },
                    onDuplicate: { id in model.duplicateItem(id) },
                    onShield: { key in model.setShielded(key, shielded: true) },
                    onDisable: { id in model.disableItem(id) },
                    onDelete: { id in model.deleteItem(id) }
                ),
                scrollSync: scrollSync
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func isLaneSelected(_ lane: TimelineSwimlane) -> Bool {
        guard let selID = model.selectedItemID else { return false }
        if lane.primaryItemID == selID { return true }
        return lane.occurrences.contains { $0.itemID == selID }
    }

    private func buildRenderPayload(for proj: TimelineProjection, totalDays: Int) -> GanttTimelineRenderPayload {
        let hasAnySelection = model.selectedOccurrenceID != nil || model.selectedItemID != nil
        let laneModels: [GanttLaneDrawModel] = proj.lanes.enumerated().map { idx, lane in
            var outsidePill: GanttOutsidePill? = nil
            if lane.occurrences.isEmpty,
               let pid = lane.primaryItemID,
               let item = model.itemByID[pid],
               let start = item.startDay, !start.isDisabledSentinel {
                let isBefore = start < proj.windowStart
                let text = "\(isBefore ? "早于当前窗口" : "晚于当前窗口")（\(start.displayYMD)）· 点击定位"
                outsidePill = GanttOutsidePill(
                    itemID: item.id,
                    isBefore: isBefore,
                    text: text,
                    rect: CGRect(x: 12, y: (laneHeight - 28) / 2, width: 304, height: 28)
                )
            }
            return GanttLaneDrawModel(
                laneID: lane.id,
                rowIndex: idx,
                rowHighlight: isLaneSelected(lane),
                rowModified: lane.isModified,
                outsidePill: outsidePill,
                bars: buildDrawBars(for: lane, windowStart: proj.windowStart, windowEnd: proj.windowEnd, hasAnySelection: hasAnySelection)
            )
        }
        return GanttTimelineRenderPayload(
            windowStart: proj.windowStart,
            windowEnd: proj.windowEnd,
            totalDays: totalDays,
            dayWidth: model.dayWidth,
            headerHeight: headerHeight,
            holidayBandHeight: holidayBandHeight,
            rowHeight: laneHeight,
            footerHeight: footerHeight,
            holidays: proj.holidays,
            majorHolidayDays: Set(proj.holidays.filter(\.isMajor).map(\.day)),
            dailyCounts: proj.dailyBigActivityCounts,
            lanes: laneModels
        )
    }

    private func buildDrawBars(
        for lane: TimelineSwimlane,
        windowStart: ScheduleDay,
        windowEnd: ScheduleDay,
        hasAnySelection: Bool
    ) -> [GanttBarDrawModel] {
        guard !lane.occurrences.isEmpty else { return [] }
        let dw = model.dayWidth
        let barH = laneHeight - 12
        let barY = (laneHeight - barH) / 2
        let showExt = model.showExtendTail
        let showIssue = model.showIssueNumber

        var out: [GanttBarDrawModel] = []
        out.reserveCapacity(lane.occurrences.count)

        for occ in lane.occurrences {
            guard let item = model.itemByID[occ.itemID] else { continue }
            let drag: ScheduleActiveDrag? = model.isVisuallyAffectedByDrag(item) ? model.activeDrag : nil

            let previewStart: ScheduleDay
            let previewEnd: ScheduleDay
            let previewExtEnd: ScheduleDay?
            if let drag, drag.deltaDays != 0 {
                let d = drag.deltaDays
                let curDur = occ.durationDays
                switch drag.mode {
                case .move:
                    previewStart = occ.startDay.addingDays(d)
                    previewEnd = occ.endDay.addingDays(d)
                    previewExtEnd = occ.extendEndDay?.addingDays(d)
                case .resizeStart:
                    let clamped = min(d, curDur - 1)
                    previewStart = occ.startDay.addingDays(clamped)
                    previewEnd = occ.endDay
                    previewExtEnd = occ.extendEndDay
                case .resizeEnd:
                    let newDur = max(1, curDur + d)
                    previewStart = occ.startDay
                    previewEnd = occ.startDay.addingDays(newDur - 1)
                    let extSpan = occ.extendEndDay.map { occ.endDay.days(until: $0) } ?? 0
                    previewExtEnd = extSpan > 0 ? previewEnd.addingDays(extSpan) : nil
                }
            } else {
                previewStart = occ.startDay
                previewEnd = occ.endDay
                previewExtEnd = occ.extendEndDay
            }

            let previewDur = max(1, previewStart.days(until: previewEnd) + 1)
            let visStart = max(windowStart, previewStart)
            let visEnd = min(windowEnd, previewEnd)

            var extRect: CGRect? = nil
            var extDays = 0
            if showExt, let extEnd = previewExtEnd, extEnd > previewEnd {
                let extStart = previewEnd.addingDays(1)
                let vExtStart = max(windowStart, extStart)
                let vExtEnd = min(windowEnd, extEnd)
                if vExtStart <= vExtEnd {
                    let ex = CGFloat(windowStart.days(until: vExtStart)) * dw + 1
                    let ew = max(10, CGFloat(vExtStart.days(until: vExtEnd) + 1) * dw - 2)
                    extRect = CGRect(x: ex, y: barY + 2, width: ew, height: barH - 4)
                    extDays = previewEnd.days(until: extEnd)
                }
            }

            guard visStart <= visEnd else { continue }
            let clippedLeft = previewStart < windowStart
            let clippedRight = previewEnd > windowEnd
            let x = CGFloat(windowStart.days(until: visStart)) * dw + 1
            let visDays = max(1, visStart.days(until: visEnd) + 1)
            let barW = max(dw - 2, CGFloat(visDays) * dw - 2)
            let barRect = CGRect(x: x, y: barY, width: barW, height: barH)

            let isExactSelected = model.selectedOccurrenceID == occ.id
                || (model.selectedOccurrenceID == nil && model.selectedItemID == item.id)
            let isSecondarySameItem = !isExactSelected && model.selectedItemID == item.id
            let isDimmed = hasAnySelection && !isExactSelected && !isSecondarySameItem
            let isModified = model.modifiedItemIDs.contains(item.id)
            let nsColor = scheduleLaneAccentNSColor(for: item.laneGroup, title: item.name, type: item.activityType)

            let compact = Self.compactShortLabel(for: item, barW: barW, showIssueNumber: showIssue)
            let full = Self.barLabel(for: item, occurrence: occ, duration: previewDur, barW: barW, showIssueNumber: showIssue)
            let dateRange = "\(previewStart.displayMD)~\(previewEnd.displayMD)"
            let tooltip: String = item.isPermanent
                ? "\(item.name) (#\(item.configID)) · 常驻持续活动\n开启日期：\(previewStart.displayYMD)（原配时长 \(previewDur) 天）\n拖动可平移开启日期 · 再次点击或点空白处取消选中"
                : "\(item.name) (#\(item.configID))\n\(previewStart.displayYMD) ~ \(previewEnd.displayYMD)（\(previewDur)天\(extDays > 0 ? " + 延长期\(extDays)天" : "")）\n点击选中/取消 · 拖动中部平移 · 拖动两端调时长"

            out.append(GanttBarDrawModel(
                item: item,
                occurrence: occ,
                previewStart: previewStart,
                previewEnd: previewEnd,
                previewDur: previewDur,
                barRect: barRect,
                extRect: extRect,
                extDays: extDays,
                clippedLeft: clippedLeft,
                clippedRight: clippedRight,
                canResizeLeft: !clippedLeft,
                canResizeRight: !clippedRight && !item.isPermanent,
                isExactSelected: isExactSelected,
                isSecondarySameItem: isSecondarySameItem,
                isDimmed: isDimmed,
                isModified: isModified,
                nsColor: nsColor,
                compactLabel: compact,
                fullLabel: full,
                dateRangeLabel: dateRange,
                tooltip: tooltip
            ))
        }
        return out
    }

    /// Crisp 1–2 char glyph for narrow 1-day bars (including weekly activities) so they NEVER render blank!
    private static func compactShortLabel(for item: ScheduleItem, barW: CGFloat, showIssueNumber: Bool) -> String {
        if item.tableKind == .battlePass {
            return showIssueNumber ? "#\(item.configID)" : "BP"
        }
        if item.tableKind == .cardSeason {
            return showIssueNumber ? "S\(item.configID)" : String(item.name.prefix(barW >= 24 ? 2 : 1))
        }
        let maxChars = barW >= 24 ? 2 : 1
        let lower = (item.activityType + item.name).lowercased()
        if lower.contains("boat") || item.name.contains("小黄鸭") {
            return maxChars >= 2 ? "划船" : "鸭"
        }
        if lower.contains("rush") && item.name.contains("天堂") {
            return maxChars >= 2 ? "天堂" : "岛"
        }
        if lower.contains("colorwar") || item.name.contains("颜色") {
            return maxChars >= 2 ? "颜色" : "色"
        }
        if lower.contains("infinite") || item.name.contains("无限") {
            return maxChars >= 2 ? "无限" : "无"
        }
        let cleaned = item.name.replacingOccurrences(of: "活动", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        let base = cleaned.isEmpty ? item.name : cleaned
        return String(base.prefix(maxChars))
    }

    private static func barLabel(
        for item: ScheduleItem,
        occurrence: TimelineOccurrence,
        duration: Int,
        barW: CGFloat,
        showIssueNumber: Bool
    ) -> String {
        let showDur = barW >= 132
        if item.tableKind == .battlePass {
            let head = showIssueNumber ? "BP#\(item.configID)" : (barW >= 108 ? "BattlePass" : "BP")
            return showDur ? "\(head) (\(duration)天)" : head
        }
        if item.tableKind == .cardSeason {
            let head = showIssueNumber ? "\(item.name) (#\(item.configID))" : item.name
            return showDur ? "\(head) (\(duration)天)" : head
        }
        if showIssueNumber && !item.isOneShot {
            return "\(item.name) #\(occurrence.occurrenceIndex + 1)"
        }
        if showIssueNumber && item.isOneShot {
            return "\(item.name) (#\(item.configID))"
        }
        return showDur ? "\(item.name) (\(duration)天)" : item.name
    }
}

// MARK: - Left Sidebar Lane Cell (with Drag Grip, Quick Reorder ↑/↓ & Quick Shield)

private struct LeftLaneCellView: View {
    let lane: TimelineSwimlane
    let rowIndex: Int
    let totalRows: Int
    let accent: Color
    let isSelected: Bool
    let isDragging: Bool
    let onTap: () -> Void
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    let onMoveTop: () -> Void
    let onShield: () -> Void
    let onResetOrder: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 11))
                .foregroundStyle(hovering ? Color.primary.opacity(0.65) : Color.secondary.opacity(0.35))
                .frame(width: 12)
                .help("按住拖动可自由调整上下排序（不修改表内 ID）")

            RoundedRectangle(cornerRadius: 2.5)
                .fill(lane.isModified ? Color.orange : (lane.isRetired ? Color.secondary.opacity(0.4) : accent))
                .frame(width: 4.5, height: 26)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(lane.title)
                        .font(.system(size: 14, weight: isSelected || lane.isModified ? .bold : .semibold))
                        .foregroundStyle(lane.isRetired ? .secondary : .primary)
                        .lineLimit(1)
                    if lane.isModified {
                        Text("已改")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.orange, in: Capsule())
                            .help("该排期有尚未写回配置表的改动")
                    }
                    if lane.group == .permanent {
                        Text("∞ 常驻")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(accent.opacity(0.15), in: Capsule())
                    }
                    if lane.isRetired {
                        Text("已停")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                }
                HStack(spacing: 5) {
                    Text(lane.badge)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(accent)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 3.5))
                    Text(lane.subtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 2)

            if hovering {
                HStack(spacing: 2) {
                    Button(action: onMoveUp) {
                        Image(systemName: "chevron.up").font(.system(size: 10.5, weight: .bold))
                    }
                    .buttonStyle(.plain)
                    .disabled(rowIndex == 0)
                    .frame(width: 18, height: 22)
                    .help("上移一行")

                    Button(action: onMoveDown) {
                        Image(systemName: "chevron.down").font(.system(size: 10.5, weight: .bold))
                    }
                    .buttonStyle(.plain)
                    .disabled(rowIndex >= totalRows - 1)
                    .frame(width: 18, height: 22)
                    .help("下移一行")

                    if lane.itemStableKey != nil {
                        Button(action: onShield) {
                            Image(systemName: "eye.slash").font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .frame(width: 20, height: 22)
                        .help("屏蔽隐藏此行（可在上方“屏蔽管理”恢复）")
                    }
                }
                .padding(.horizontal, 3)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.95), in: RoundedRectangle(cornerRadius: 5))
            }
        }
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(
            isSelected
                ? Color.accentColor.opacity(0.14)
                : (lane.isModified ? Color.orange.opacity(0.10) : (hovering ? Color.secondary.opacity(0.05) : Color.clear))
        )
        .opacity(isDragging ? 0.55 : 1.0)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: onTap)
        .contextMenu {
            Button("上移一行", action: onMoveUp).disabled(rowIndex == 0)
            Button("下移一行", action: onMoveDown).disabled(rowIndex >= totalRows - 1)
            Button("置顶显示", action: onMoveTop).disabled(rowIndex == 0)
            Divider()
            if lane.itemStableKey != nil {
                Button("屏蔽此行（仅本地隐藏）", action: onShield)
            }
            Button("恢复默认 ID 排序", action: onResetOrder)
        }
    }
}

// MARK: - Shield Manager Popover (Checkboxes for Retired & Active Activities)

private struct ShieldManagerPopover: View {
    @ObservedObject var model: ActivityScheduleViewModel
    @State private var filterText: String = ""

    private var filteredItems: [ScheduleItem] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.items.filter { item in
            guard !item.isDeleted else { return false }
            guard item.tableKind == .oldActivity || item.tableKind == .newActivity else { return false }
            if !q.isEmpty {
                return item.name.localizedCaseInsensitiveContains(q)
                    || item.configID.localizedCaseInsensitiveContains(q)
                    || item.activityType.localizedCaseInsensitiveContains(q)
            }
            return true
        }
    }

    var body: some View {
        let today = ScheduleDay.today
        let retired = filteredItems.filter { $0.isRetired(asOf: today) }
        let active = filteredItems.filter { !$0.isRetired(asOf: today) }

        VStack(alignment: .leading, spacing: 12) {
            GlassSheetHeader(
                title: "活动屏蔽管理",
                subtitle: "勾选即隐藏 · 仅本地生效，不修改配置表",
                symbol: "eye.slash.fill",
                tint: .orange
            )

            GlassSearchField(placeholder: "搜索活动名或 ID…", text: $filterText)

            HStack(spacing: 8) {
                Button("一键屏蔽已停用 (\(model.retiredItemsCount))") {
                    model.shieldAllRetired()
                }
                .dectGlassButton(prominent: false, tint: .orange)
                .controlSize(.small)
                .disabled(model.retiredItemsCount == 0)

                Spacer()

                Button("全部恢复") {
                    model.unshieldAll()
                }
                .dectGlassButton(prominent: false)
                .controlSize(.small)
                .disabled(model.shieldedItemsCount == 0)
            }

            Divider().opacity(0.5)

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !retired.isEmpty {
                        Text("已停用 / 已过期活动（\(retired.count)）")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.orange)
                        ForEach(retired) { item in
                            shieldRow(item, isRetired: true)
                        }
                    }

                    if !active.isEmpty {
                        Text("当前活跃活动（\(active.count)）")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.top, retired.isEmpty ? 0 : 6)
                        ForEach(active) { item in
                            shieldRow(item, isRetired: false)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .dectSoftScrollEdges(.vertical)
            .frame(maxHeight: 340)
        }
        .padding(16)
        .frame(width: 360)
    }

    private func shieldRow(_ item: ScheduleItem, isRetired: Bool) -> some View {
        Toggle(isOn: Binding(
            get: { model.isShielded(item.stableKey) },
            set: { model.setShielded(item.stableKey, shielded: $0) }
        )) {
            HStack(spacing: 6) {
                Text("#\(item.configID)")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .frame(width: 48, alignment: .leading)
                Text(item.name)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Spacer()
                if isRetired {
                    Text(item.retiredStatusLabel() ?? "已结束")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.orange)
                } else {
                    Text(item.subtitleSummary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .toggleStyle(.checkbox)
    }
}

// MARK: - Slim Collapsible Right Inspector Panel (Opens on Bar Click, Easy Close)

private struct ScheduleInspectorPanel: View {
    let item: ScheduleItem
    let selectedOccurrence: TimelineOccurrence?
    @ObservedObject var model: ActivityScheduleViewModel
    let openTableFile: (URL, String) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Header + Close × Button
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.tableKind.displayName)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(item.name)
                            .font(.system(size: 15.5, weight: .bold))
                        Text(item.sourceRowIndex.map { "原表第 \($0 + 1) 行 · ID \(item.configID)" } ?? "新增排期（尚未写回）· ID \(item.configID)")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        model.showInspector = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("收起属性面板")
                }

                // Selected Period Callout (when clicking a specific occurrence)
                if let occ = selectedOccurrence, occ.itemID == item.id {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack {
                            Text(item.isPermanent ? "常驻持续活动" : (item.isOneShot ? "当前选中排期" : "当前选中第 \(occ.occurrenceIndex + 1) 期"))
                                .font(.system(size: 12.5, weight: .bold))
                                .foregroundStyle(Color.accentColor)
                            Spacer()
                            GlassStatusPill(text: item.isPermanent ? "∞ 持续" : "\(occ.durationDays) 天", color: .accentColor)
                        }
                        if item.isPermanent {
                            Text("自 \(occ.startDay.displayYMD)（周\(occ.startDay.weekdayShortZH)）起长期持续开启")
                                .font(.system(size: 12.5, design: .monospaced))
                        } else {
                            Text("\(occ.startDay.displayYMD)（周\(occ.startDay.weekdayShortZH)）~ \(occ.endDay.displayYMD)（周\(occ.endDay.weekdayShortZH)）")
                                .font(.system(size: 12.5, design: .monospaced))
                        }
                        if !item.isOneShot {
                            Button {
                                model.extractOccurrenceAsOneShot(itemID: item.id, occurrence: occ)
                            } label: {
                                Label("拆出本期为独立排期", systemImage: "scissors")
                                    .frame(maxWidth: .infinity)
                            }
                            .dectGlassButton(prominent: false)
                            .controlSize(.small)
                        }
                    }
                    .padding(10)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.accentColor.opacity(0.22), lineWidth: 0.7))
                }

                if item.isDisabled {
                    Button("启用并排到当前窗口") {
                        model.reactivateItem(item.id, on: max(ScheduleDay.today, model.windowStart.addingDays(14)))
                    }
                    .dectGlassButton(prominent: true)
                    .controlSize(.small)
                }

                // Basic Info Card
                VStack(alignment: .leading, spacing: 8) {
                    Text("基础信息").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                    labeledField("ID") {
                        TextField("ID", text: binding(item, \.configID)).textFieldStyle(.roundedBorder)
                    }
                    if item.tableKind != .battlePass {
                        labeledField("描述名") {
                            TextField("名称", text: binding(item, \.name)).textFieldStyle(.roundedBorder)
                        }
                    }
                    if item.tableKind == .oldActivity || item.tableKind == .newActivity {
                        labeledField("活动类型") {
                            let catalog = model.document?.activityTypeCatalog(for: model.items, preferredKind: item.tableKind) ?? (currentTable: [], otherDefined: [])
                            let allOpts = catalog.currentTable + catalog.otherDefined
                            let hasKnown = allOpts.contains(where: { $0.code == item.activityType })
                            VStack(alignment: .leading, spacing: 4) {
                                Picker("", selection: Binding<String>(
                                    get: { item.activityType },
                                    set: { newCode in
                                        var updated = item
                                        let oldCode = updated.activityType
                                        updated.activityType = newCode
                                        if let opt = allOpts.first(where: { $0.code == newCode }) {
                                            if updated.windowGroupName.isEmpty || updated.windowGroupName == "Activity\(oldCode)" {
                                                updated.windowGroupName = opt.defaultWindowGroupName
                                            }
                                        }
                                        model.updateItem(updated)
                                    }
                                )) {
                                    if !hasKnown && !item.activityType.isEmpty {
                                        Text("\(item.activityType)（自定义）").tag(item.activityType)
                                        Divider()
                                    }
                                    if !catalog.currentTable.isEmpty {
                                        Section("本表已有活动") {
                                            ForEach(catalog.currentTable) { opt in
                                                Text(opt.pickerLabel).tag(opt.code)
                                            }
                                        }
                                    }
                                    if !catalog.otherDefined.isEmpty {
                                        Section("其他已定义类型") {
                                            ForEach(catalog.otherDefined) { opt in
                                                Text(opt.pickerLabel).tag(opt.code)
                                            }
                                        }
                                    }
                                }
                                .labelsHidden()
                                if !item.activityType.isEmpty {
                                    Text("枚举：\(item.activityType)\(item.windowGroupName.isEmpty ? "" : " · \(item.windowGroupName)")")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        labeledField("解锁关") {
                            TextField("StartLevel", value: binding(item, \.startLevel), format: .number).textFieldStyle(.roundedBorder)
                        }
                    }
                }
                .dectGroupedCard(cornerRadius: 10, padding: 12)

                // Schedule Dates & Duration Card
                VStack(alignment: .leading, spacing: 10) {
                    Text("排期时间").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)

                    if item.tableKind == .oldActivity && !item.startWeekdays.isEmpty {
                        Text("每周开启日").font(.system(size: 13))
                        weekdayPicker(item)
                        HStack {
                            Text("单次天数").font(.system(size: 13)).frame(width: 64, alignment: .leading)
                            Stepper(value: Binding(
                                get: { item.effectiveDurationDays },
                                set: { model.setDuration(item.id, days: $0) }
                            ), in: 1...7) {
                                Text("\(item.effectiveDurationDays) 天 (\(item.effectiveDurationDays * 24)h)")
                                    .font(.system(size: 13, design: .monospaced))
                            }
                        }
                    } else {
                        // Start Date
                        HStack {
                            Text("开始日期").font(.system(size: 13)).frame(width: 64, alignment: .leading)
                            DatePicker(
                                "",
                                selection: Binding(
                                    get: { (item.startDay ?? ScheduleDay.today).localDate },
                                    set: { newDate in
                                        var updated = item
                                        let newStart = ScheduleDay(date: newDate)
                                        let oldDur = max(1, updated.effectiveDurationDays)
                                        updated.startDay = newStart
                                        if updated.tableKind == .cardSeason || updated.tableKind == .battlePass {
                                            updated.endDay = newStart.addingDays(oldDur - 1)
                                            updated.durationDays = oldDur
                                        }
                                        model.updateItem(updated)
                                    }
                                ),
                                displayedComponents: .date
                            )
                            .labelsHidden()
                        }

                        // Quick shift
                        HStack(spacing: 4) {
                            Text("平移").font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
                            ForEach([-7, -1, 1, 7], id: \.self) { delta in
                                Button(delta > 0 ? "+\(delta)天" : "\(delta)天") {
                                    model.moveItem(item.id, byDays: delta)
                                }
                                .font(.system(size: 12))
                                .controlSize(.small)
                            }
                        }

                        // Permanent mode toggle for Old/New activities
                        if item.tableKind == .oldActivity || item.tableKind == .newActivity {
                            Toggle("常驻持续开启（∞ / 99999h）", isOn: Binding(
                                get: { item.isPermanent },
                                set: { model.setPermanent(item.id, permanent: $0) }
                            ))
                        }

                        if item.isPermanent {
                            HStack(spacing: 6) {
                                Text("持续模式").font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
                                Text("∞ 常驻（配置 \(item.effectiveDurationDays) 天）")
                                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Color(red: 0.16, green: 0.50, blue: 0.58))
                            }
                        } else {
                            // Duration stepper + quick pills
                            HStack {
                                Text("持续天数").font(.system(size: 13)).frame(width: 64, alignment: .leading)
                                Stepper(
                                    value: Binding(
                                        get: { item.effectiveDurationDays },
                                        set: { model.setDuration(item.id, days: $0) }
                                    ),
                                    in: 1...9999
                                ) {
                                    Text("\(item.effectiveDurationDays) 天\(item.tableKind == .oldActivity ? " (\(item.effectiveDurationDays * 24)h)" : "")")
                                        .font(.system(size: 13, design: .monospaced))
                                }
                            }

                            HStack(spacing: 4) {
                                let presets = (item.tableKind == .battlePass) ? [14, 28, 30, 31] : ((item.tableKind == .cardSeason) ? [28, 42, 56, 60] : [3, 4, 7, 14, 28])
                                ForEach(presets, id: \.self) { days in
                                    Button("\(days)天") { model.setDuration(item.id, days: days) }
                                        .font(.system(size: 12))
                                        .controlSize(.small)
                                        .buttonStyle(.bordered)
                                        .tint(item.effectiveDurationDays == days ? .accentColor : .secondary)
                                }
                            }
                        }

                        // End Date (explicit for BP & CardSeason, optional cap for Old/New Activities)
                        if item.tableKind == .cardSeason || item.tableKind == .battlePass {
                            HStack {
                                Text("结束日期").font(.system(size: 13)).frame(width: 64, alignment: .leading)
                                DatePicker(
                                    "",
                                    selection: Binding(
                                        get: { (item.primaryEndDay ?? ScheduleDay.today).localDate },
                                        set: { newDate in
                                            var updated = item
                                            let newEnd = ScheduleDay(date: newDate)
                                            if let start = updated.startDay, newEnd >= start {
                                                updated.endDay = newEnd
                                                updated.durationDays = start.days(until: newEnd) + 1
                                                model.updateItem(updated)
                                            }
                                        }
                                    ),
                                    displayedComponents: .date
                                ).labelsHidden()
                            }
                        } else {
                            Toggle("设置截止日期 (EndDateTime)", isOn: Binding(
                                get: { item.endDay != nil },
                                set: { enabled in
                                    var updated = item
                                    updated.endDay = enabled ? (item.primaryEndDay ?? ScheduleDay.today.addingDays(6)) : nil
                                    model.updateItem(updated)
                                }
                            ))
                            if let end = item.endDay {
                                DatePicker(
                                    "截止日期",
                                    selection: Binding(
                                        get: { end.localDate },
                                        set: { newDate in
                                            var updated = item
                                            updated.endDay = ScheduleDay(date: newDate)
                                            model.updateItem(updated)
                                        }
                                    ),
                                    displayedComponents: .date
                                )
                            }
                        }
                    }

                    // CD & Extend for Old/New Activities (hidden when permanent)
                    if !item.isPermanent && ((item.tableKind == .oldActivity && item.startWeekdays.isEmpty) || item.tableKind == .newActivity) {
                        HStack {
                            Text("冷却 CD").font(.system(size: 13)).frame(width: 64, alignment: .leading)
                            Stepper(value: binding(item, \.cdDays), in: 0...99999) {
                                Text(item.cdDays >= 9999 ? "一次性" : "\(item.cdDays) 天")
                                    .font(.system(size: 13, design: .monospaced))
                            }
                        }
                        HStack(spacing: 4) {
                            Button("一次性") { updateField(item) { $0.cdDays = 99999 } }.font(.system(size: 12)).controlSize(.small).buttonStyle(.bordered)
                            ForEach([0, 7, 21, 24], id: \.self) { cd in
                                Button("CD\(cd)") { updateField(item) { $0.cdDays = cd } }.font(.system(size: 12)).controlSize(.small).buttonStyle(.bordered)
                            }
                        }
                        HStack {
                            Text("延长期").font(.system(size: 13)).frame(width: 64, alignment: .leading)
                            Stepper(value: binding(item, \.extendDays), in: 0...14) {
                                Text("\(item.extendDays) 天\(item.tableKind == .oldActivity ? " (\(item.extendDays * 24)h)" : "")")
                                    .font(.system(size: 13, design: .monospaced))
                            }
                        }
                    }
                }
                .dectGroupedCard(cornerRadius: 10, padding: 12)

                // Table-specific fields
                if item.tableKind == .oldActivity || item.tableKind == .newActivity {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("分组与开关").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                        HStack {
                            labeledField("GroupId") {
                                TextField("0", value: binding(item, \.groupID), format: .number).textFieldStyle(.roundedBorder)
                            }
                            labeledField("Order") {
                                TextField("0", value: binding(item, \.groupOrder), format: .number).textFieldStyle(.roundedBorder)
                            }
                        }
                        if item.tableKind == .newActivity {
                            Picker("组循环", selection: binding(item, \.groupType)) {
                                Text("Single（单轮）").tag("Single")
                                Text("Loop（组内轮转）").tag("Loop")
                            }
                            Toggle("强制关闭 (Forbidden)", isOn: binding(item, \.forbidden))
                        }
                    }
                    .dectGroupedCard(cornerRadius: 10, padding: 12)
                } else if item.tableKind == .battlePass {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("BattlePass 参数").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                        labeledField("奖励组") { TextField("groupId", text: extraBinding(item, "groupId")).textFieldStyle(.roundedBorder) }
                        labeledField("商品ID") { TextField("productId", text: extraBinding(item, "productId")).textFieldStyle(.roundedBorder) }
                        HStack {
                            labeledField("金币") { TextField("coin", text: extraBinding(item, "coin")).textFieldStyle(.roundedBorder) }
                            labeledField("宝箱") { TextField("box", text: extraBinding(item, "box")).textFieldStyle(.roundedBorder) }
                        }
                    }
                    .dectGroupedCard(cornerRadius: 10, padding: 12)
                } else if item.tableKind == .cardSeason {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("卡牌赛季参数").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                        labeledField("多语言") { TextField("Name", text: extraBinding(item, "Name")).textFieldStyle(.roundedBorder) }
                        labeledField("轮次Turns") { TextField("15,16", text: extraBinding(item, "Turns")).textFieldStyle(.roundedBorder) }
                        labeledField("图标") { TextField("InfoIcon", text: extraBinding(item, "InfoIcon")).textFieldStyle(.roundedBorder) }
                    }
                    .dectGroupedCard(cornerRadius: 10, padding: 12)
                }

                // Actions
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Button { model.duplicateItem(item.id) } label: {
                            Label("复制新一期", systemImage: "doc.on.doc").frame(maxWidth: .infinity)
                        }
                        .dectGlassButton(prominent: false)
                        if let fileURL = model.tableURL(for: item.tableKind) {
                            Button {
                                openTableFile(fileURL, item.tableKind.displayName)
                            } label: {
                                Label("打开原表", systemImage: "tablecells").frame(maxWidth: .infinity)
                            }
                            .dectGlassButton(prominent: false)
                        }
                    }
                    if item.tableKind == .oldActivity || item.tableKind == .newActivity {
                        Button {
                            model.setShielded(item.stableKey, shielded: true)
                            model.showInspector = false
                        } label: {
                            Label("本地屏蔽隐藏此行", systemImage: "eye.slash").frame(maxWidth: .infinity)
                        }
                        .dectGlassButton(prominent: false)
                    }
                    Button(role: .destructive) {
                        model.deleteItem(item.id)
                    } label: {
                        Label("删除该条排期", systemImage: "trash").frame(maxWidth: .infinity)
                    }
                    .dectGlassButton(prominent: false, tint: .red)
                }
            }
            .font(.system(size: 13))
            .padding(14)
        }
        .dectSoftScrollEdges(.vertical)
    }

    private func weekdayPicker(_ item: ScheduleItem) -> some View {
        let labels = ["一", "二", "三", "四", "五", "六", "日"]
        return HStack(spacing: 4) {
            ForEach(1...7, id: \.self) { day in
                let active = item.startWeekdays.contains(day)
                Button(labels[day - 1]) {
                    var updated = item
                    if active {
                        updated.startWeekdays.removeAll { $0 == day }
                    } else {
                        updated.startWeekdays.append(day)
                        updated.startWeekdays.sort()
                    }
                    model.updateItem(updated)
                }
                .buttonStyle(.borderedProminent)
                .tint(active ? .accentColor : .secondary.opacity(0.3))
                .controlSize(.small)
            }
        }
    }

    private func labeledField<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 6) {
            Text(label).font(.system(size: 13)).foregroundStyle(.secondary).frame(width: 60, alignment: .leading)
            content()
        }
    }

    private func binding<T>(_ item: ScheduleItem, _ keyPath: WritableKeyPath<ScheduleItem, T>) -> Binding<T> {
        Binding(
            get: { item[keyPath: keyPath] },
            set: { newValue in
                var updated = item
                updated[keyPath: keyPath] = newValue
                model.updateItem(updated)
            }
        )
    }

    private func extraBinding(_ item: ScheduleItem, _ key: String) -> Binding<String> {
        Binding(
            get: { item.extraFields[key] ?? "" },
            set: { newValue in
                var updated = item
                updated.extraFields[key] = newValue
                model.updateItem(updated)
            }
        )
    }

    private func updateField(_ item: ScheduleItem, _ edit: (inout ScheduleItem) -> Void) {
        var updated = item
        edit(&updated)
        model.updateItem(updated)
    }
}

// MARK: - Add New Schedule Item Sheet

private struct AddScheduleItemSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: ActivityScheduleViewModel

    private static let customTypeTag = "__CUSTOM_ACTIVITY_TYPE__"

    @State private var kind: ActivityScheduleTableKind = .oldActivity
    @State private var pendingKindSwitchCode: String?
    @State private var selectedActivityTypeTag: String = ""
    @State private var customActivityType: String = ""
    @State private var windowGroupName: String = ""
    @State private var templateItemID: UUID?
    @State private var configID: String = ""
    @State private var name: String = ""
    @State private var startDate: Date = Date()
    @State private var durationDays: Int = 7
    @State private var isPermanent: Bool = false
    @State private var isCyclic: Bool = false
    @State private var cdDays: Int = 21
    @State private var extendDays: Int = 2

    private var availableKinds: [ActivityScheduleTableKind] {
        ActivityScheduleTableKind.allCases.filter { model.document?.tables[$0] != nil }
    }

    private var isActivityKind: Bool {
        kind == .oldActivity || kind == .newActivity
    }

    private var allTemplatesInKind: [ScheduleItem] {
        model.items.filter { $0.tableKind == kind && !$0.isDeleted }
    }

    private var typeCatalog: (currentTable: [ActivityTypeOption], otherDefined: [ActivityTypeOption]) {
        model.document?.activityTypeCatalog(for: model.items, preferredKind: kind) ?? ([], [])
    }

    private var allTypeOptions: [ActivityTypeOption] {
        typeCatalog.currentTable + typeCatalog.otherDefined
    }

    private var effectiveActivityType: String {
        if selectedActivityTypeTag == Self.customTypeTag {
            return customActivityType.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return selectedActivityTypeTag.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var selectedTypeOption: ActivityTypeOption? {
        allTypeOptions.first(where: { $0.code == effectiveActivityType })
    }

    /// For activity tables, filters templates to historical rows matching the bound ActivityType!
    private var matchingTemplates: [ScheduleItem] {
        guard isActivityKind else { return allTemplatesInKind }
        let code = effectiveActivityType
        guard !code.isEmpty else { return [] }
        return allTemplatesInKind
            .filter { $0.activityType.caseInsensitiveCompare(code) == .orderedSame }
            .reversed()
    }

    /// If user chose an ActivityType that lives in the sibling activity table, offer a one-click jump.
    private var siblingTableSuggestion: ActivityScheduleTableKind? {
        guard isActivityKind, matchingTemplates.isEmpty, let opt = selectedTypeOption else { return nil }
        let other: ActivityScheduleTableKind = (kind == .oldActivity) ? .newActivity : .oldActivity
        guard availableKinds.contains(other), opt.sourceTableKinds.contains(other) else { return nil }
        return other
    }

    private var canSubmit: Bool {
        guard !configID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if isActivityKind && effectiveActivityType.isEmpty { return false }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassSheetHeader(
                title: "新增活动 / 赛季排期",
                subtitle: "选择活动类型自动绑定 ActivityType 与复刻模板，确认后点「写回配置表」落盘",
                symbol: "calendar.badge.plus"
            )

            VStack(alignment: .leading, spacing: 12) {
                Picker("目标配置表", selection: $kind) {
                    ForEach(availableKinds) { k in
                        Text(k.displayName).tag(k)
                    }
                }
                .onChange(of: kind) { _, _ in applyDefaultsForKind() }

                if isActivityKind {
                    VStack(alignment: .leading, spacing: 6) {
                        Picker("活动类型", selection: $selectedActivityTypeTag) {
                            if !typeCatalog.currentTable.isEmpty {
                                Section("本表已有活动（复刻 / 再开一期）") {
                                    ForEach(typeCatalog.currentTable) { opt in
                                        Text(opt.pickerLabel).tag(opt.code)
                                    }
                                }
                            }
                            if !typeCatalog.otherDefined.isEmpty {
                                Section("其他已定义类型（__enums__.xlsx）") {
                                    ForEach(typeCatalog.otherDefined) { opt in
                                        Text(opt.pickerLabel).tag(opt.code)
                                    }
                                }
                            }
                            Divider()
                            Text("自定义新 ActivityType…").tag(Self.customTypeTag)
                        }
                        .onChange(of: selectedActivityTypeTag) { _, newTag in
                            applyBindingsForSelectedActivityType(newTag)
                        }

                        if selectedActivityTypeTag == Self.customTypeTag {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("自定义 ActivityType").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                                    TextField("例如：SpringHunt", text: $customActivityType)
                                        .textFieldStyle(.roundedBorder)
                                        .onChange(of: customActivityType) { oldVal, newVal in
                                            let trimmedOld = oldVal.trimmingCharacters(in: .whitespacesAndNewlines)
                                            let trimmedNew = newVal.trimmingCharacters(in: .whitespacesAndNewlines)
                                            if windowGroupName.isEmpty || windowGroupName == "Activity\(trimmedOld)" {
                                                windowGroupName = trimmedNew.isEmpty ? "" : "Activity\(trimmedNew)"
                                            }
                                        }
                                }
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("WindowGroupName").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                                    TextField("Activity...", text: $windowGroupName)
                                        .textFieldStyle(.roundedBorder)
                                }
                            }
                        } else if !effectiveActivityType.isEmpty {
                            HStack(spacing: 8) {
                                GlassStatusPill(text: "ActivityType: \(effectiveActivityType)", color: .accentColor)
                                if !windowGroupName.isEmpty {
                                    GlassStatusPill(text: "窗口组: \(windowGroupName)", color: .secondary)
                                }
                                Spacer()
                                if let sibling = siblingTableSuggestion {
                                    Button("切至 \(sibling.displayName)") {
                                        pendingKindSwitchCode = effectiveActivityType
                                        kind = sibling
                                    }
                                    .font(.system(size: 11.5, weight: .medium))
                                    .controlSize(.small)
                                }
                            }
                        }
                    }

                    if !matchingTemplates.isEmpty {
                        Picker("复用历史配置行（保留 Luban 字段）", selection: $templateItemID) {
                            ForEach(matchingTemplates) { tpl in
                                Text("#\(tpl.configID) · \(tpl.name)").tag(Optional(tpl.id))
                            }
                            Divider()
                            Text("不复制模板行（空白新建）").tag(UUID?.none)
                        }
                        .onChange(of: templateItemID) { _, tplID in
                            applyTemplateRow(tplID)
                        }
                    }
                } else if !allTemplatesInKind.isEmpty {
                    Picker("基于模板复制（保留Luban字段）", selection: $templateItemID) {
                        Text("空白新建").tag(UUID?.none)
                        ForEach(allTemplatesInKind) { tpl in
                            Text("#\(tpl.configID) · \(tpl.name)").tag(Optional(tpl.id))
                        }
                    }
                    .onChange(of: templateItemID) { _, tplID in
                        applyTemplateRow(tplID)
                    }
                }

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("ID").font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary)
                        TextField("ID", text: $configID).textFieldStyle(.roundedBorder)
                    }.frame(width: 110)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(kind == .battlePass ? "展示名（自动生成）" : "描述名称 (#des)").font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary)
                        TextField("例如：情人节甜蜜寻宝", text: $name)
                            .textFieldStyle(.roundedBorder)
                            .disabled(kind == .battlePass)
                    }
                }
            }
            .dectGroupedCard(cornerRadius: 12, padding: 14)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 16) {
                    DatePicker("开始日期", selection: $startDate, displayedComponents: .date)
                    if !isPermanent {
                        Stepper("持续 \(durationDays) 天", value: $durationDays, in: 1...9999)
                    } else {
                        GlassStatusPill(text: "∞ 常驻持续 (99999h)", color: Color(red: 0.16, green: 0.50, blue: 0.58))
                    }
                }

                if !isPermanent {
                    HStack(spacing: 6) {
                        Text("常用时长：").font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary)
                        ForEach([3, 4, 7, 14, 28, 56], id: \.self) { d in
                            Button("\(d)天") { durationDays = d }
                                .dectGlassButton(prominent: durationDays == d)
                                .controlSize(.small)
                        }
                    }
                }

                if isActivityKind {
                    HStack(spacing: 16) {
                        Toggle("常驻持续 (∞)", isOn: $isPermanent)
                            .onChange(of: isPermanent) { _, perm in
                                if perm { isCyclic = false; extendDays = 0 }
                            }
                        if !isPermanent {
                            Toggle("周期循环", isOn: $isCyclic)
                            if isCyclic {
                                Stepper("CD \(cdDays) 天", value: $cdDays, in: 0...365)
                            }
                            Stepper("延长期 \(extendDays) 天", value: $extendDays, in: 0...14)
                        }
                    }
                }
            }
            .dectGroupedCard(cornerRadius: 12, padding: 14)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .dectGlassButton(prominent: false)
                    .keyboardShortcut(.cancelAction)
                Button("添加到时间轴") {
                    createAndDismiss()
                }
                .dectGlassButton(prominent: true)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmit)
            }
        }
        .padding(22)
        .frame(width: 580)
        .onAppear {
            if let selID = model.selectedItemID,
               let selItem = model.items.first(where: { $0.id == selID && !$0.isDeleted }),
               availableKinds.contains(selItem.tableKind) {
                kind = selItem.tableKind
                if selItem.tableKind == .oldActivity || selItem.tableKind == .newActivity {
                    pendingKindSwitchCode = selItem.activityType
                }
            } else {
                kind = availableKinds.contains(model.addPresetKind) ? model.addPresetKind : (availableKinds.first ?? .oldActivity)
            }
            startDate = model.addPresetStartDay.localDate
            applyDefaultsForKind()
        }
    }

    private func applyTemplateRow(_ tplID: UUID?) {
        guard let tplID, let tpl = allTemplatesInKind.first(where: { $0.id == tplID }) else {
            if let opt = selectedTypeOption {
                windowGroupName = opt.defaultWindowGroupName
            }
            return
        }
        if kind != .battlePass {
            let base = tpl.name.replacingOccurrences(of: "（新）", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
            name = "\(base)（新）"
        }
        if !tpl.windowGroupName.isEmpty {
            windowGroupName = tpl.windowGroupName
        } else if let opt = selectedTypeOption {
            windowGroupName = opt.defaultWindowGroupName
        }
        durationDays = tpl.effectiveDurationDays
        extendDays = tpl.extendDays
        isPermanent = tpl.isPermanent
        isCyclic = !tpl.isOneShot && !tpl.isPermanent
        if !tpl.isOneShot { cdDays = tpl.cdDays }
    }

    private func applyBindingsForSelectedActivityType(_ tag: String) {
        guard isActivityKind else { return }
        if tag == Self.customTypeTag {
            templateItemID = nil
            customActivityType = ""
            windowGroupName = ""
            name = "新活动 \(configID)"
            durationDays = 7
            isPermanent = false
            isCyclic = false
            extendDays = 2
            return
        }

        let matched = allTemplatesInKind
            .filter { $0.activityType.caseInsensitiveCompare(tag) == .orderedSame }
            .reversed()
        if let latest = matched.first {
            templateItemID = latest.id
            applyTemplateRow(latest.id)
        } else {
            templateItemID = nil
            let opt = allTypeOptions.first(where: { $0.code == tag })
            let label = opt?.displayName ?? tag
            name = label == tag ? "\(tag)（新）" : "\(label)（新）"
            windowGroupName = opt?.defaultWindowGroupName ?? "Activity\(tag)"
            durationDays = 7
            isPermanent = false
            isCyclic = false
            cdDays = (kind == .oldActivity) ? 21 : 0
            extendDays = 2
        }
    }

    private func applyDefaultsForKind() {
        configID = model.nextSuggestedID(for: kind)
        isPermanent = false
        switch kind {
        case .battlePass:
            templateItemID = allTemplatesInKind.last?.id
            durationDays = 28
            isCyclic = false
            extendDays = 0
            name = "BattlePass #\(configID)"
            if let lastEnd = allTemplatesInKind.compactMap(\.primaryEndDay).max() {
                startDate = lastEnd.addingDays(1).localDate
            }
        case .cardSeason:
            templateItemID = allTemplatesInKind.last?.id
            durationDays = 56
            isCyclic = false
            extendDays = 0
            name = "赛季\(configID)"
            if let lastEnd = allTemplatesInKind.compactMap(\.primaryEndDay).max() {
                startDate = lastEnd.addingDays(1).localDate
            }
        case .newActivity, .oldActivity:
            let preferredCode = pendingKindSwitchCode
                ?? allTemplatesInKind.last?.activityType
                ?? typeCatalog.currentTable.last?.code
                ?? typeCatalog.otherDefined.first?.code
                ?? Self.customTypeTag
            pendingKindSwitchCode = nil
            selectedActivityTypeTag = preferredCode
            applyBindingsForSelectedActivityType(preferredCode)
        }
    }

    private func createAndDismiss() {
        let start = ScheduleDay(date: startDate)
        let tpl = templateItemID.flatMap { id in allTemplatesInKind.first(where: { $0.id == id }) }
        var clonedCells: [Int: String] = [:]
        if let tpl, let srcRow = tpl.sourceRowIndex, let table = model.document?.tables[kind] {
            clonedCells = ActivityScheduleIO.captureRowCells(from: table, rowIndex: srcRow)
        }

        let trimmedID = configID.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName = kind == .battlePass ? "BattlePass #\(trimmedID)" : (name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "活动 \(trimmedID)" : name)
        let finalType: String = isActivityKind
            ? (effectiveActivityType.isEmpty ? (tpl?.activityType ?? kind.shortBadge) : effectiveActivityType)
            : kind.shortBadge
        let finalWindowGroup: String = {
            guard isActivityKind else { return "" }
            let trimmed = windowGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            if let tplWin = tpl?.windowGroupName, !tplWin.isEmpty { return tplWin }
            return finalType.isEmpty ? "" : "Activity\(finalType)"
        }()
        let endDay: ScheduleDay? = (kind == .battlePass || kind == .cardSeason || (kind == .newActivity && !isCyclic && !isPermanent))
            ? start.addingDays(max(1, durationDays) - 1) : nil
        let finalDuration = isPermanent ? (kind == .oldActivity ? 4167 : 9999) : max(1, durationDays)

        var extras = tpl?.extraFields ?? [:]
        if kind == .battlePass {
            if extras["groupId"]?.isEmpty ?? true { extras["groupId"] = "3" }
            if extras["coin"]?.isEmpty ?? true { extras["coin"] = "10000" }
            if extras["box"]?.isEmpty ?? true { extras["box"] = "66" }
            if extras["productId"]?.isEmpty ?? true { extras["productId"] = "battle_pass_1" }
        } else if kind == .cardSeason {
            extras["Name"] = String(format: "cardseason_%02d", Int(trimmedID) ?? 9)
        }

        let item = ScheduleItem(
            id: UUID(),
            tableKind: kind,
            sourceRowIndex: nil,
            configID: trimmedID,
            name: finalName,
            activityType: finalType,
            windowGroupName: finalWindowGroup,
            startDay: start,
            endDay: endDay,
            durationDays: finalDuration,
            cdDays: (kind == .oldActivity && (!isCyclic || isPermanent)) ? 99999 : (isCyclic ? max(0, cdDays) : 0),
            extendDays: (!isPermanent && isActivityKind) ? max(0, extendDays) : 0,
            startWeekdays: [],
            groupID: tpl?.groupID ?? 0,
            groupOrder: tpl?.groupOrder ?? 0,
            groupType: kind == .newActivity ? (isCyclic ? "Loop" : "Single") : "",
            startLevel: (tpl?.startLevel ?? 20) >= 99_999 ? 20 : (tpl?.startLevel ?? 20),
            forbidden: false,
            extraFields: extras,
            clonedRowCells: clonedCells,
            isDeleted: false
        )
        model.addItem(item)
        dismiss()
    }
}

private struct InspectedDayBox: Identifiable {
    let day: ScheduleDay
    var id: Int { day.daysSinceEpoch }
}

private struct ConcurrencyDayDetailSheet: View {
    let day: ScheduleDay
    @ObservedObject var model: ActivityScheduleViewModel
    let close: () -> Void

    var body: some View {
        let active = model.activeOccurrences(on: day)
        let bigCount = model.projection.dailyBigActivityCounts[day] ?? 0
        VStack(alignment: .leading, spacing: 14) {
            GlassSheetHeader(
                title: "\(day.displayYMD)（周\(day.weekdayShortZH)）活动并发详情",
                subtitle: "当日大活动并发 \(bigCount) 个 · 全部活跃轨道 \(active.count) 条",
                symbol: bigCount >= 3 ? "exclamationmark.triangle.fill" : "calendar.badge.clock",
                tint: bigCount >= 3 ? .red : .accentColor,
                trailing: AnyView(
                    Button("关闭", action: close)
                        .dectGlassButton(prominent: false)
                        .keyboardShortcut(.cancelAction)
                )
            )
            Divider().opacity(0.5)
            if active.isEmpty {
                ContentUnavailableView("当日暂无活动", systemImage: "calendar")
            } else {
                List(active, id: \.occurrence.id) { entry in
                    HStack(spacing: 10) {
                        Circle()
                            .fill(Color(nsColor: scheduleLaneAccentNSColor(for: entry.lane.group, title: entry.lane.title, type: entry.item.activityType)))
                            .frame(width: 9, height: 9)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(entry.item.name).font(.body.weight(.medium))
                                GlassStatusPill(text: entry.lane.group.title)
                            }
                            Text("\(entry.occurrence.startDay.displayYMD) ~ \(entry.item.isPermanent ? "持续开启" : entry.occurrence.endDay.displayYMD) · \(entry.item.tableKind.shortBadge) #\(entry.item.configID)")
                                .font(.system(size: 12.5)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("定位并调整") {
                            close()
                            model.jumpToDay(day)
                            model.selectOccurrence(itemID: entry.item.id, occurrenceID: entry.occurrence.id, openInspector: true)
                        }
                        .controlSize(.small)
                        .dectGlassButton(prominent: false)
                    }
                    .padding(.vertical, 3)
                }
                .listStyle(.inset)
                .dectSoftScrollEdges(.vertical)
            }
        }
        .padding(22)
        .frame(width: 580, height: 430)
    }
}
