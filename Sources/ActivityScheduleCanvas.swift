import AppKit
import SwiftUI

// MARK: - Shared Cohesive Activity Color Palette (Single Source of Truth for Sidebar & Gantt Canvas)

func scheduleLaneAccentNSColor(for group: ScheduleLaneGroup, title: String, type: String = "") -> NSColor {
    let key = (type + title).lowercased()
    switch group {
    case .cardSeason: return NSColor(calibratedRed: 0.40, green: 0.34, blue: 0.86, alpha: 1) // Indigo
    case .battlePass: return NSColor(calibratedRed: 0.08, green: 0.50, blue: 0.84, alpha: 1) // Ocean Blue
    case .newActivity: return NSColor(calibratedRed: 0.06, green: 0.58, blue: 0.54, alpha: 1) // Teal
    case .seasonal: return NSColor(calibratedRed: 0.86, green: 0.30, blue: 0.28, alpha: 1) // Coral Red
    case .permanent: return NSColor(calibratedRed: 0.20, green: 0.54, blue: 0.62, alpha: 1) // Calm Slate-Teal
    case .weekly:
        if key.contains("boat") || key.contains("小黄鸭") || key.contains("划船") {
            return NSColor(calibratedRed: 0.85, green: 0.58, blue: 0.10, alpha: 1) // Warm Duck Gold
        }
        if key.contains("rush") || key.contains("天堂") {
            return NSColor(calibratedRed: 0.09, green: 0.60, blue: 0.64, alpha: 1) // Tropical Teal
        }
        if key.contains("order") || key.contains("订单") {
            return NSColor(calibratedRed: 0.82, green: 0.40, blue: 0.26, alpha: 1) // Terracotta Coral
        }
        if key.contains("color") || key.contains("颜色") {
            return NSColor(calibratedRed: 0.68, green: 0.32, blue: 0.72, alpha: 1) // Vivid Plum
        }
        if key.contains("infinite") || key.contains("无限") {
            return NSColor(calibratedRed: 0.24, green: 0.48, blue: 0.84, alpha: 1) // Cobalt Blue
        }
        return NSColor(calibratedRed: 0.36, green: 0.48, blue: 0.70, alpha: 1)
    case .recurring:
        if key.contains("bake") || key.contains("二合") || key.contains("merge") {
            return NSColor(calibratedRed: 0.84, green: 0.50, blue: 0.10, alpha: 1) // Amber
        }
        if key.contains("pet") || key.contains("宠物") {
            return NSColor(calibratedRed: 0.14, green: 0.60, blue: 0.34, alpha: 1) // Emerald
        }
        if key.contains("cube") || key.contains("方块") {
            return NSColor(calibratedRed: 0.14, green: 0.52, blue: 0.80, alpha: 1) // Sky Blue
        }
        if key.contains("team") || key.contains("公会") {
            return NSColor(calibratedRed: 0.18, green: 0.60, blue: 0.66, alpha: 1) // Cyan
        }
        return NSColor(calibratedRed: 0.54, green: 0.38, blue: 0.80, alpha: 1) // Violet
    }
}

// MARK: - Precomputed Row / Bar Snapshot Passed into Native AppKit Engine

struct GanttOutsidePill {
    let itemID: UUID
    let isBefore: Bool
    let text: String
    let rect: CGRect
}

struct GanttBarDrawModel {
    let item: ScheduleItem
    let occurrence: TimelineOccurrence
    let previewStart: ScheduleDay
    let previewEnd: ScheduleDay
    let previewDur: Int
    let barRect: CGRect
    let extRect: CGRect?
    let extDays: Int
    let clippedLeft: Bool
    let clippedRight: Bool
    let canResizeLeft: Bool
    let canResizeRight: Bool
    let isExactSelected: Bool
    let isSecondarySameItem: Bool
    let isDimmed: Bool
    let isModified: Bool
    let nsColor: NSColor
    let compactLabel: String
    let fullLabel: String
    let dateRangeLabel: String
    let tooltip: String
}

struct GanttLaneDrawModel {
    let laneID: String
    let rowIndex: Int
    let rowHighlight: Bool
    let rowModified: Bool
    let outsidePill: GanttOutsidePill?
    let bars: [GanttBarDrawModel]
}

struct GanttTimelineRenderPayload {
    let windowStart: ScheduleDay
    let windowEnd: ScheduleDay
    let totalDays: Int
    let dayWidth: CGFloat
    let headerHeight: CGFloat
    let holidayBandHeight: CGFloat
    let rowHeight: CGFloat
    let footerHeight: CGFloat
    let holidays: [USHoliday]
    let majorHolidayDays: Set<ScheduleDay>
    let dailyCounts: [ScheduleDay: Int]
    let lanes: [GanttLaneDrawModel]
}

struct GanttTimelineCallbacks {
    let onJumpOutside: (UUID) -> Void
    let onSelect: (UUID, String) -> Void
    let onDeselect: () -> Void
    let onSelectConcurrencyDay: (ScheduleDay) -> Void
    let onDragChange: (ScheduleItem, TimelineOccurrence, ScheduleDragMode, Int) -> Void
    let onDragEnd: () -> Void
    let onQuickDuration: (UUID, Int) -> Void
    let onTogglePermanent: (ScheduleItem) -> Void
    let onShift: (UUID, Int) -> Void
    let onExtractOneShot: (UUID, TimelineOccurrence) -> Void
    let onDuplicate: (UUID) -> Void
    let onShield: (String) -> Void
    let onDisable: (UUID) -> Void
    let onDelete: (UUID) -> Void
}

// MARK: - SwiftUI Bridge for Native AppKit 120fps Gantt Board

struct GanttTimelineRepresentable: NSViewRepresentable {
    let payload: GanttTimelineRenderPayload
    let callbacks: GanttTimelineCallbacks
    let scrollSync: VerticalScrollSync

    func makeNSView(context: Context) -> GanttTimelineContainerView {
        let view = GanttTimelineContainerView(payload: payload, callbacks: callbacks, scrollSync: scrollSync)
        return view
    }

    func updateNSView(_ nsView: GanttTimelineContainerView, context: Context) {
        nsView.update(payload: payload, callbacks: callbacks, scrollSync: scrollSync)
    }
}

// MARK: - Container View (Frozen Top Ruler + Frozen Holiday Band + 2D Scrollable Canvas + Frozen Concurrency Strip)

final class GanttTimelineContainerView: NSView {
    private let rulerView = GanttRulerNSView()
    private let holidayView = GanttHolidayNSView()
    private let scrollView = NSScrollView()
    private let canvasView = GanttCanvasNSView()
    private let concurrencyView = GanttConcurrencyNSView()

    private let divTop1 = NSView()
    private let divTop2 = NSView()
    private let divBottom = NSView()

    private var payload: GanttTimelineRenderPayload
    private var callbacks: GanttTimelineCallbacks
    private weak var scrollSync: VerticalScrollSync?
    private var scrollObserver: NSObjectProtocol?
    private var lastWindowStart: ScheduleDay
    private var lastDayWidth: CGFloat

    override var isFlipped: Bool { true }

    init(payload: GanttTimelineRenderPayload, callbacks: GanttTimelineCallbacks, scrollSync: VerticalScrollSync) {
        self.payload = payload
        self.callbacks = callbacks
        self.scrollSync = scrollSync
        self.lastWindowStart = payload.windowStart
        self.lastDayWidth = payload.dayWidth
        super.init(frame: .zero)
        clipsToBounds = true

        for div in [divTop1, divTop2, divBottom] {
            div.wantsLayer = true
            div.layer?.backgroundColor = NSColor.separatorColor.cgColor
            addSubview(div)
        }

        rulerView.clipsToBounds = true
        holidayView.clipsToBounds = true
        concurrencyView.clipsToBounds = true

        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.documentView = canvasView
        scrollView.contentView.postsBoundsChangedNotifications = true

        addSubview(rulerView)
        addSubview(holidayView)
        addSubview(scrollView)
        addSubview(concurrencyView)

        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleHorizontalScroll() }
        }

        scrollSync.register(scrollView: scrollView, side: 1)
        applyPayload(resetHorizontalScroll: false, preserveZoomCenter: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        for div in [divTop1, divTop2, divBottom] {
            div.layer?.backgroundColor = NSColor.separatorColor.cgColor
        }
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let h = bounds.height
        let hdrH = payload.headerHeight
        let holH = payload.holidayBandHeight
        let ftrH = payload.footerHeight

        rulerView.frame = CGRect(x: 0, y: 0, width: w, height: hdrH)
        divTop1.frame = CGRect(x: 0, y: hdrH, width: w, height: 1)
        holidayView.frame = CGRect(x: 0, y: hdrH + 1, width: w, height: holH)
        divTop2.frame = CGRect(x: 0, y: hdrH + 1 + holH, width: w, height: 1)

        let bodyY = hdrH + 1 + holH + 1
        let bodyH = max(0, h - bodyY - 1 - ftrH)
        scrollView.frame = CGRect(x: 0, y: bodyY, width: w, height: bodyH)
        divBottom.frame = CGRect(x: 0, y: h - ftrH - 1, width: w, height: 1)
        concurrencyView.frame = CGRect(x: 0, y: h - ftrH, width: w, height: ftrH)

        updateCanvasDocumentFrame()
    }

    func update(payload: GanttTimelineRenderPayload, callbacks: GanttTimelineCallbacks, scrollSync: VerticalScrollSync) {
        let windowMoved = (payload.windowStart != lastWindowStart)
        let zoomed = (payload.dayWidth != lastDayWidth)
        let oldDayWidth = lastDayWidth
        self.payload = payload
        self.callbacks = callbacks
        self.scrollSync = scrollSync
        self.lastWindowStart = payload.windowStart
        self.lastDayWidth = payload.dayWidth
        scrollSync.register(scrollView: scrollView, side: 1)

        let oldCenterDayOffset: CGFloat? = zoomed && oldDayWidth > 0
            ? (scrollView.contentView.bounds.origin.x + scrollView.contentView.bounds.width * 0.5) / oldDayWidth
            : nil

        applyPayload(resetHorizontalScroll: windowMoved, preserveZoomCenter: false)

        if let centerDay = oldCenterDayOffset, !windowMoved {
            let maxScrollX = max(0, canvasView.frame.width - scrollView.contentView.bounds.width)
            let newX = min(maxScrollX, max(0, centerDay * payload.dayWidth - scrollView.contentView.bounds.width * 0.5))
            let curY = scrollView.contentView.bounds.origin.y
            scrollView.contentView.scroll(to: NSPoint(x: newX, y: curY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            handleHorizontalScroll()
        }
    }

    private func applyPayload(resetHorizontalScroll: Bool, preserveZoomCenter: Bool) {
        rulerView.windowStart = payload.windowStart
        rulerView.totalDays = payload.totalDays
        rulerView.dayWidth = payload.dayWidth
        rulerView.onBlankClick = callbacks.onDeselect

        holidayView.update(
            windowStart: payload.windowStart,
            totalDays: payload.totalDays,
            dayWidth: payload.dayWidth,
            holidays: payload.holidays,
            onBlankClick: callbacks.onDeselect
        )

        concurrencyView.windowStart = payload.windowStart
        concurrencyView.totalDays = payload.totalDays
        concurrencyView.dayWidth = payload.dayWidth
        concurrencyView.counts = payload.dailyCounts
        concurrencyView.onBlankClick = callbacks.onDeselect
        concurrencyView.onSelectDay = callbacks.onSelectConcurrencyDay

        canvasView.payload = payload
        canvasView.callbacks = callbacks

        updateCanvasDocumentFrame()

        if resetHorizontalScroll {
            let curY = scrollView.contentView.bounds.origin.y
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: curY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        let ox = scrollView.contentView.bounds.origin.x
        rulerView.scrollOffsetX = ox
        holidayView.scrollOffsetX = ox
        concurrencyView.scrollOffsetX = ox

        rulerView.needsDisplay = true
        holidayView.needsDisplay = true
        concurrencyView.needsDisplay = true
        canvasView.needsDisplay = true
    }

    private func updateCanvasDocumentFrame() {
        let totalW = max(scrollView.contentSize.width, CGFloat(payload.totalDays) * payload.dayWidth)
        let rowStride = payload.rowHeight + 1
        let contentH = CGFloat(payload.lanes.count) * rowStride
        let totalH = max(scrollView.contentSize.height, contentH)
        let newSize = CGSize(width: totalW, height: totalH)
        if abs(canvasView.frame.width - newSize.width) > 0.5 || abs(canvasView.frame.height - newSize.height) > 0.5 {
            canvasView.frame = CGRect(origin: .zero, size: newSize)
        }
    }

    private func handleHorizontalScroll() {
        let ox = scrollView.contentView.bounds.origin.x
        if abs(rulerView.scrollOffsetX - ox) > 0.25 {
            rulerView.scrollOffsetX = ox
            rulerView.needsDisplay = true
            holidayView.scrollOffsetX = ox
            holidayView.needsDisplay = true
            concurrencyView.scrollOffsetX = ox
            concurrencyView.needsDisplay = true
        }
    }
}

// MARK: - Top Date Ruler NSView (Draws ONLY Visible Days!)

private final class GanttRulerNSView: NSView {
    var windowStart: ScheduleDay = ScheduleDay.today
    var totalDays: Int = 180
    var dayWidth: CGFloat = 28
    var scrollOffsetX: CGFloat = 0
    var onBlankClick: (() -> Void)?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override func mouseDown(with event: NSEvent) {
        onBlankClick?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let w = bounds.width
        let h = bounds.height
        let monthH: CGFloat = 27
        let dayTop: CGFloat = monthH + 1
        let dayH = h - dayTop

        // Backgrounds
        NSColor.controlBackgroundColor.setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: monthH))
        NSColor.separatorColor.setFill()
        ctx.fill(CGRect(x: 0, y: monthH, width: w, height: 1))
        NSColor.windowBackgroundColor.setFill()
        ctx.fill(CGRect(x: 0, y: dayTop, width: w, height: dayH))

        guard totalDays > 0, dayWidth > 0 else { return }
        let firstDay = max(0, Int(floor((dirtyRect.minX + scrollOffsetX) / dayWidth)) - 1)
        let lastDay = min(totalDays - 1, Int(ceil((dirtyRect.maxX + scrollOffsetX) / dayWidth)) + 1)
        guard firstDay <= lastDay else { return }

        let today = ScheduleDay.today

        // 1. Visible month headers
        let monthAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14, weight: .bold),
            .foregroundColor: NSColor.labelColor
        ]
        var cursor = firstDay
        // Walk back to start of month of firstDay so pinned month label stays neat
        let firstC = windowStart.addingDays(firstDay).components
        while cursor > 0 {
            let prevC = windowStart.addingDays(cursor - 1).components
            if prevC.year != firstC.year || prevC.month != firstC.month { break }
            cursor -= 1
        }
        while cursor <= lastDay {
            let c = windowStart.addingDays(cursor).components
            var count = 1
            while cursor + count < totalDays {
                let nc = windowStart.addingDays(cursor + count).components
                if nc.year != c.year || nc.month != c.month { break }
                count += 1
            }
            let spanStartX = CGFloat(cursor) * dayWidth - scrollOffsetX
            let spanEndX = CGFloat(cursor + count) * dayWidth - scrollOffsetX
            let labelX = max(8, spanStartX + 8)
            let monthTitle = "\(c.year)年\(c.month)月" as NSString
            let monthWidth = monthTitle.size(withAttributes: monthAttrs).width
            if labelX + monthWidth + 8 <= spanEndX {
                monthTitle.draw(at: NSPoint(x: labelX, y: 4.5), withAttributes: monthAttrs)
            }
            NSColor.separatorColor.setFill()
            ctx.fill(CGRect(x: spanEndX - 0.5, y: 0, width: 1, height: monthH))
            cursor += count
        }

        // 2. Visible day ticks + numbers + weekdays
        let dayFontSize: CGFloat = dayWidth >= 24 ? 13.5 : 12
        let dayRegFont = NSFont.systemFont(ofSize: dayFontSize, weight: .medium)
        let dayBoldFont = NSFont.systemFont(ofSize: dayFontSize, weight: .bold)
        let wkRegFont = NSFont.systemFont(ofSize: 12, weight: .regular)
        let wkBoldFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let centerPara = NSMutableParagraphStyle()
        centerPara.alignment = .center

        let weekendFill = NSColor.secondaryLabelColor.withAlphaComponent(0.08)
        let todayFill = NSColor.systemRed.withAlphaComponent(0.20)
        let monLine = NSColor.secondaryLabelColor.withAlphaComponent(0.35)
        let minorLine = NSColor.secondaryLabelColor.withAlphaComponent(0.18)

        for i in firstDay...lastDay {
            let day = windowStart.addingDays(i)
            let x = CGFloat(i) * dayWidth - scrollOffsetX
            let isToday = (day == today)
            let isMon = (day.isoWeekday == 1)

            if isToday {
                todayFill.setFill()
                ctx.fill(CGRect(x: x, y: dayTop, width: dayWidth, height: dayH))
            } else if day.isWeekend {
                weekendFill.setFill()
                ctx.fill(CGRect(x: x, y: dayTop, width: dayWidth, height: dayH))
            }

            if isMon {
                monLine.setFill()
                ctx.fill(CGRect(x: x, y: dayTop, width: 1, height: dayH))
            } else {
                minorLine.setFill()
                ctx.fill(CGRect(x: x, y: h - 6, width: 0.5, height: 6))
            }

            let dNum = day.day
            if dayWidth >= 20 || isMon || dNum == 1 || isToday {
                let color: NSColor = isToday ? .systemRed : (day.isWeekend ? .systemOrange : .labelColor)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: (isToday || isMon) ? dayBoldFont : dayRegFont,
                    .foregroundColor: color,
                    .paragraphStyle: centerPara
                ]
                ("\(dNum)" as NSString).draw(in: CGRect(x: x, y: dayTop + 2, width: dayWidth, height: 17), withAttributes: attrs)
            }
            if dayWidth >= 20 {
                let color: NSColor = isToday ? .systemRed : (day.isWeekend ? NSColor.systemOrange.withAlphaComponent(0.9) : .secondaryLabelColor)
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: isToday ? wkBoldFont : wkRegFont,
                    .foregroundColor: color,
                    .paragraphStyle: centerPara
                ]
                (day.weekdayShortZH as NSString).draw(in: CGRect(x: x, y: dayTop + 19, width: dayWidth, height: 16), withAttributes: attrs)
            }
        }
    }
}

// MARK: - Anti-Overlap 2-Row US Holiday Band NSView (Draws ONLY Visible Pills + Native Tooltip!)

private final class GanttHolidayNSView: NSView {
    struct PlacedPill {
        let id: String
        var x: CGFloat
        var width: CGFloat
        let row: Int // 0 = top, 1 = bottom
        var anchorXs: [CGFloat]
        var items: [USHoliday]

        var isMajor: Bool { items.contains(where: \.isMajor) }
        var label: String { items.map(\.shortNameZH).joined(separator: "·") }
        var tooltip: String {
            items.map { "\($0.day.displayYMD)（周\($0.day.weekdayShortZH)）\($0.fullName)" }.joined(separator: "\n")
        }
        var rect: CGRect { CGRect(x: x, y: row == 0 ? 2.5 : 25, width: width, height: 20) }
    }

    private var windowStart: ScheduleDay = ScheduleDay.today
    private var totalDays: Int = 180
    private var dayWidth: CGFloat = 28
    private var holidays: [USHoliday] = []
    private var placedPills: [PlacedPill] = []
    var scrollOffsetX: CGFloat = 0
    var onBlankClick: (() -> Void)?

    private var trackingAreaRef: NSTrackingArea?
    private var hoveredPillID: String?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    func update(windowStart: ScheduleDay, totalDays: Int, dayWidth: CGFloat, holidays: [USHoliday], onBlankClick: @escaping () -> Void) {
        self.onBlankClick = onBlankClick
        let changed = (self.windowStart != windowStart) || (self.totalDays != totalDays) || (self.dayWidth != dayWidth) || (self.holidays != holidays)
        guard changed else { return }
        self.windowStart = windowStart
        self.totalDays = totalDays
        self.dayWidth = dayWidth
        self.holidays = holidays
        recomputeLayout()
    }

    private func recomputeLayout() {
        guard !holidays.isEmpty, totalDays > 0, dayWidth > 0 else {
            placedPills = []
            return
        }
        let totalW = CGFloat(totalDays) * dayWidth
        let sorted = holidays.sorted { lhs, rhs in
            if lhs.day != rhs.day { return lhs.day < rhs.day }
            return lhs.isMajor && !rhs.isMajor
        }

        func estimateW(label: String, isMajor: Bool) -> CGFloat {
            ceil(CGFloat(label.count) * 12.6 + (isMajor ? 16 : 0) + 16)
        }

        var rows: [[PlacedPill]] = [[], []]
        let gap: CGFloat = 5

        for h in sorted {
            let offset = windowStart.days(until: h.day)
            let centerX = (CGFloat(offset) + 0.5) * dayWidth
            let w = estimateW(label: h.shortNameZH, isMajor: h.isMajor)
            let idealX = min(max(2, centerX - w / 2), max(2, totalW - w - 2))

            let r0 = rows[0].last.map { $0.x + $0.width } ?? -1000
            let r1 = rows[1].last.map { $0.x + $0.width } ?? -1000

            if idealX >= r0 + gap {
                rows[0].append(PlacedPill(id: h.id, x: idealX, width: w, row: 0, anchorXs: [centerX], items: [h]))
            } else if idealX >= r1 + gap {
                rows[1].append(PlacedPill(id: h.id, x: idealX, width: w, row: 1, anchorXs: [centerX], items: [h]))
            } else {
                let pick = r0 <= r1 ? 0 : 1
                let minX = (pick == 0 ? r0 : r1) + gap
                let nudge = minX - idealX
                if nudge <= max(26, dayWidth * 1.4), minX + w <= totalW - 2 {
                    rows[pick].append(PlacedPill(id: h.id, x: minX, width: w, row: pick, anchorXs: [centerX], items: [h]))
                } else if !rows[pick].isEmpty {
                    let idx = rows[pick].count - 1
                    rows[pick][idx].items.append(h)
                    rows[pick][idx].anchorXs.append(centerX)
                    let merged = rows[pick][idx]
                    let newW = estimateW(label: merged.label, isMajor: merged.isMajor)
                    rows[pick][idx].width = newW
                    rows[pick][idx].x = min(merged.x, max(2, totalW - newW - 2))
                }
            }
        }
        placedPills = rows[0] + rows[1]
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let contentPoint = CGPoint(x: p.x + scrollOffsetX, y: p.y)
        if let pill = placedPills.first(where: { $0.rect.contains(contentPoint) }) {
            if hoveredPillID != pill.id {
                hoveredPillID = pill.id
                self.toolTip = pill.tooltip
            }
        } else if hoveredPillID != nil {
            hoveredPillID = nil
            self.toolTip = nil
        }
    }

    override func mouseExited(with event: NSEvent) {
        hoveredPillID = nil
        self.toolTip = nil
    }

    override func mouseDown(with event: NSEvent) {
        onBlankClick?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        NSColor.windowBackgroundColor.setFill()
        ctx.fill(dirtyRect)
        NSColor.systemOrange.withAlphaComponent(0.055).setFill()
        ctx.fill(dirtyRect)

        guard totalDays > 0, dayWidth > 0 else { return }
        let firstDay = max(0, Int(floor((dirtyRect.minX + scrollOffsetX) / dayWidth)) - 1)
        let lastDay = min(totalDays - 1, Int(ceil((dirtyRect.maxX + scrollOffsetX) / dayWidth)) + 1)

        // Monday lines
        NSColor.systemOrange.withAlphaComponent(0.18).setFill()
        if firstDay <= lastDay {
            for i in firstDay...lastDay where windowStart.addingDays(i).isoWeekday == 1 {
                ctx.fill(CGRect(x: CGFloat(i) * dayWidth - scrollOffsetX, y: 0, width: 1, height: bounds.height))
            }
        }

        // Visible holiday pills + exact-date vertical ticks
        let visMinX = dirtyRect.minX + scrollOffsetX - 20
        let visMaxX = dirtyRect.maxX + scrollOffsetX + 20

        let majorFill = NSColor.systemOrange.withAlphaComponent(0.22)
        let majorStroke = NSColor.systemOrange.withAlphaComponent(0.55)
        let majorText = NSColor(calibratedRed: 0.62, green: 0.34, blue: 0.02, alpha: 1)
        let minorFill = NSColor.secondaryLabelColor.withAlphaComponent(0.12)
        let minorStroke = NSColor.secondaryLabelColor.withAlphaComponent(0.28)
        let tickColor = NSColor.systemOrange.withAlphaComponent(0.52)

        let majorFont = NSFont.systemFont(ofSize: 12.5, weight: .bold)
        let minorFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
        let centerPara = NSMutableParagraphStyle()
        centerPara.alignment = .center
        centerPara.lineBreakMode = .byTruncatingTail

        for pill in placedPills {
            guard pill.x + pill.width >= visMinX && pill.x <= visMaxX else { continue }
            let screenRect = CGRect(x: pill.x - scrollOffsetX, y: pill.row == 0 ? 2.5 : 25, width: pill.width, height: 20)

            // Connector ticks pointing to exact holiday date column
            tickColor.setFill()
            let tickH: CGFloat = pill.row == 0 ? 3 : 25
            for ax in pill.anchorXs {
                ctx.fill(CGRect(x: ax - scrollOffsetX - 0.5, y: 0, width: 1.5, height: tickH))
            }

            let path = NSBezierPath(roundedRect: screenRect, xRadius: 5, yRadius: 5)
            (pill.isMajor ? majorFill : minorFill).setFill()
            path.fill()
            (pill.isMajor ? majorStroke : minorStroke).setStroke()
            path.lineWidth = 1
            path.stroke()

            let text = pill.isMajor ? "★ \(pill.label)" : pill.label
            let attrs: [NSAttributedString.Key: Any] = [
                .font: pill.isMajor ? majorFont : minorFont,
                .foregroundColor: pill.isMajor ? majorText : NSColor.secondaryLabelColor,
                .paragraphStyle: centerPara
            ]
            (text as NSString).draw(in: CGRect(x: screenRect.minX + 3, y: screenRect.minY + 2, width: screenRect.width - 6, height: 17), withAttributes: attrs)
        }
    }
}

// MARK: - Bottom Concurrency Heatmap Strip NSView (Draws ONLY Visible Days!)

private final class GanttConcurrencyNSView: NSView {
    var windowStart: ScheduleDay = ScheduleDay.today
    var totalDays: Int = 180
    var dayWidth: CGFloat = 28
    var counts: [ScheduleDay: Int] = [:]
    var scrollOffsetX: CGFloat = 0
    var onBlankClick: (() -> Void)?
    var onSelectDay: ((ScheduleDay) -> Void)?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if dayWidth > 0, totalDays > 0 {
            let dayIndex = Int(floor((pt.x + scrollOffsetX) / dayWidth))
            if dayIndex >= 0 && dayIndex < totalDays {
                let day = windowStart.addingDays(dayIndex)
                if (counts[day] ?? 0) > 0 {
                    onSelectDay?(day)
                    return
                }
            }
        }
        onBlankClick?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        NSColor.controlBackgroundColor.setFill()
        ctx.fill(dirtyRect)

        guard totalDays > 0, dayWidth > 0 else { return }
        let firstDay = max(0, Int(floor((dirtyRect.minX + scrollOffsetX) / dayWidth)) - 1)
        let lastDay = min(totalDays - 1, Int(ceil((dirtyRect.maxX + scrollOffsetX) / dayWidth)) + 1)
        guard firstDay <= lastDay else { return }

        let h = bounds.height
        let greenFill = NSColor.systemGreen.withAlphaComponent(0.34)
        let orangeFill = NSColor.systemOrange.withAlphaComponent(0.48)
        let redFill = NSColor.systemRed.withAlphaComponent(0.78)
        let boldFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .bold)
        let semiFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        let centerPara = NSMutableParagraphStyle()
        centerPara.alignment = .center

        for i in firstDay...lastDay {
            let day = windowStart.addingDays(i)
            let c = counts[day] ?? 0
            guard c > 0 else { continue }
            let x = CGFloat(i) * dayWidth - scrollOffsetX
            let rect = CGRect(x: x + 1, y: 4, width: max(2, dayWidth - 2), height: h - 8)
            let fill = c >= 3 ? redFill : (c == 2 ? orangeFill : greenFill)
            fill.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()

            if dayWidth >= 16 {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: c >= 3 ? boldFont : semiFont,
                    .foregroundColor: c >= 3 ? NSColor.white : NSColor.labelColor,
                    .paragraphStyle: centerPara
                ]
                ("\(c)" as NSString).draw(in: CGRect(x: x, y: (h - 17) / 2, width: dayWidth, height: 17), withAttributes: attrs)
            }
        }
    }
}

// MARK: - Main 2D Gantt Canvas NSView (DirtyRect-Culled Grid + ALL Bars + Native Drag/Resize/Click/ContextMenu!)

private final class GanttCanvasNSView: NSView {
    private enum CursorKind: Equatable { case arrow, openHand, resizeLR, pointingHand }

    var payload: GanttTimelineRenderPayload?
    var callbacks: GanttTimelineCallbacks?

    private let edgeWidth: CGFloat = 10
    private var trackingAreaRef: NSTrackingArea?
    private var currentCursor: CursorKind = .arrow
    private var hoveredKey: String?

    private var activeBar: GanttBarDrawModel?
    private var wasAlreadySelectedAtMouseDown = false
    private var didMoveBeyondThreshold = false
    private var dragMode: ScheduleDragMode = .move
    private var startScreenX: CGFloat = 0
    private var lastReportedDelta: Int = 0
    private var pushedCursor = false

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    // MARK: - O(1) Row + Bar Hit Testing

    private enum HitResult {
        case bar(GanttBarDrawModel, ScheduleDragMode)
        case outsidePill(GanttOutsidePill)
        case blank
    }

    private func hitTest(at localPoint: NSPoint) -> HitResult {
        guard let payload else { return .blank }
        let rowStride = payload.rowHeight + 1
        let rowIdx = Int(floor(localPoint.y / rowStride))
        guard rowIdx >= 0 && rowIdx < payload.lanes.count else { return .blank }

        let lane = payload.lanes[rowIdx]
        let rowY = CGFloat(rowIdx) * rowStride
        let inRow = CGPoint(x: localPoint.x, y: localPoint.y - rowY)

        if let pill = lane.outsidePill, pill.rect.contains(inRow) {
            return .outsidePill(pill)
        }

        for bar in lane.bars.reversed() where bar.barRect.contains(inRow) {
            if bar.barRect.width >= 28 {
                if bar.canResizeLeft && inRow.x <= bar.barRect.minX + edgeWidth {
                    return .bar(bar, .resizeStart)
                }
                if bar.canResizeRight && inRow.x >= bar.barRect.maxX - edgeWidth {
                    return .bar(bar, .resizeEnd)
                }
            }
            return .bar(bar, .move)
        }
        return .blank
    }

    private func updateHover(at localPoint: NSPoint?) {
        let hit = localPoint.map { hitTest(at: $0) } ?? .blank
        let nextCursor: CursorKind
        switch hit {
        case .bar(let bar, let mode):
            nextCursor = (mode == .move) ? .openHand : .resizeLR
            if hoveredKey != bar.occurrence.id {
                hoveredKey = bar.occurrence.id
                self.toolTip = bar.tooltip
            }
        case .outsidePill(let pill):
            nextCursor = .pointingHand
            let key = "pill-\(pill.itemID.uuidString)"
            if hoveredKey != key {
                hoveredKey = key
                self.toolTip = "点击将时间窗口跳转到此活动的开启日期"
            }
        case .blank:
            nextCursor = .arrow
            if hoveredKey != nil {
                hoveredKey = nil
                self.toolTip = nil
            }
        }
        if nextCursor != currentCursor {
            currentCursor = nextCursor
            switch nextCursor {
            case .arrow: NSCursor.arrow.set()
            case .openHand: NSCursor.openHand.set()
            case .resizeLR: NSCursor.resizeLeftRight.set()
            case .pointingHand: NSCursor.pointingHand.set()
            }
        }
    }

    override func mouseEntered(with event: NSEvent) {
        guard activeBar == nil else { return }
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        guard activeBar == nil else { return }
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        guard activeBar == nil else { return }
        updateHover(at: nil)
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        switch hitTest(at: local) {
        case .blank:
            callbacks?.onDeselect()
        case .outsidePill(let pill):
            callbacks?.onJumpOutside(pill.itemID)
        case .bar(let bar, let mode):
            activeBar = bar
            dragMode = mode
            wasAlreadySelectedAtMouseDown = bar.isExactSelected
            didMoveBeyondThreshold = false
            startScreenX = NSEvent.mouseLocation.x
            lastReportedDelta = 0
            if !wasAlreadySelectedAtMouseDown {
                callbacks?.onSelect(bar.item.id, bar.occurrence.id)
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let bar = activeBar, let payload else { return }
        let dx = NSEvent.mouseLocation.x - startScreenX
        if !didMoveBeyondThreshold {
            guard abs(dx) >= 3 else { return }
            didMoveBeyondThreshold = true
            let cursor: NSCursor = dragMode == .move ? .closedHand : .resizeLeftRight
            cursor.push()
            pushedCursor = true
        }
        let deltaDays = Int((dx / max(1, payload.dayWidth)).rounded())
        if deltaDays != lastReportedDelta {
            lastReportedDelta = deltaDays
            callbacks?.onDragChange(bar.item, bar.occurrence, dragMode, deltaDays)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard activeBar != nil else { return }
        activeBar = nil
        if pushedCursor {
            NSCursor.pop()
            pushedCursor = false
        }
        let hadDrag = didMoveBeyondThreshold
        didMoveBeyondThreshold = false
        if hadDrag {
            callbacks?.onDragEnd()
        } else if wasAlreadySelectedAtMouseDown {
            // Clicking an already-selected bar without dragging toggles selection OFF!
            callbacks?.onDeselect()
        }
        wasAlreadySelectedAtMouseDown = false
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let local = convert(event.locationInWindow, from: nil)
        guard case .bar(let bar, _) = hitTest(at: local) else { return nil }
        let item = bar.item
        let occ = bar.occurrence
        callbacks?.onSelect(item.id, occ.id)

        let menu = NSMenu()
        menu.autoenablesItems = false

        func addAction(_ title: String, to targetMenu: NSMenu, action: @escaping () -> Void) {
            let mi = NSMenuItem(title: title, action: #selector(handleMenuAction(_:)), keyEquivalent: "")
            mi.target = self
            mi.representedObject = GanttMenuClosureBox(action)
            targetMenu.addItem(mi)
        }

        addAction("编辑详情", to: menu) { [weak self] in self?.callbacks?.onSelect(item.id, occ.id) }
        menu.addItem(.separator())

        let durItem = NSMenuItem(title: "快速调整时长", action: nil, keyEquivalent: "")
        let durSub = NSMenu()
        for (label, d) in [("设为 1 天", 1), ("设为 3 天", 3), ("设为 4 天", 4), ("设为 7 天（1周）", 7), ("设为 14 天（2周）", 14), ("设为 28 天（4周）", 28), ("设为 56 天（8周）", 56)] {
            addAction(label, to: durSub) { [weak self] in self?.callbacks?.onQuickDuration(item.id, d) }
        }
        if item.tableKind == .oldActivity || item.tableKind == .newActivity {
            durSub.addItem(.separator())
            addAction(item.isPermanent ? "取消常驻（转为 7 天限时）" : "设为常驻持续（∞ / 99999h）", to: durSub) { [weak self] in
                self?.callbacks?.onTogglePermanent(item)
            }
        }
        durItem.submenu = durSub
        menu.addItem(durItem)

        let shiftItem = NSMenuItem(title: "快速平移日期", action: nil, keyEquivalent: "")
        let shiftSub = NSMenu()
        for (label, delta) in [("前移 1 周（-7天）", -7), ("前移 1 天（-1天）", -1), ("后移 1 天（+1天）", 1), ("后移 1 周（+7天）", 7)] {
            addAction(label, to: shiftSub) { [weak self] in self?.callbacks?.onShift(item.id, delta) }
        }
        shiftItem.submenu = shiftSub
        menu.addItem(shiftItem)

        menu.addItem(.separator())
        if !item.isOneShot {
            addAction("拆出本期为独立单期", to: menu) { [weak self] in self?.callbacks?.onExtractOneShot(item.id, occ) }
        }
        addAction("复制为新一期", to: menu) { [weak self] in self?.callbacks?.onDuplicate(item.id) }
        if item.tableKind == .oldActivity || item.tableKind == .newActivity {
            addAction("屏蔽此行（仅本地隐藏）", to: menu) { [weak self] in self?.callbacks?.onShield(item.stableKey) }
            addAction("停用此活动（写入表）", to: menu) { [weak self] in self?.callbacks?.onDisable(item.id) }
        }
        menu.addItem(.separator())
        addAction("删除该条排期", to: menu) { [weak self] in self?.callbacks?.onDelete(item.id) }

        return menu
    }

    @objc private func handleMenuAction(_ sender: NSMenuItem) {
        (sender.representedObject as? GanttMenuClosureBox)?.run()
    }

    // MARK: - Ultra-Fast DirtyRect-Culled CoreGraphics Renderer (< 0.3ms/frame!)

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        NSColor.textBackgroundColor.setFill()
        ctx.fill(dirtyRect)

        guard let payload, payload.totalDays > 0, payload.dayWidth > 0 else { return }
        let dw = payload.dayWidth
        let rowH = payload.rowHeight
        let rowStride = rowH + 1

        // 1. Visible vertical grid (ONLY days inside dirtyRect!)
        let firstDay = max(0, Int(floor(dirtyRect.minX / dw)) - 1)
        let lastDay = min(payload.totalDays - 1, Int(ceil(dirtyRect.maxX / dw)) + 1)
        let today = ScheduleDay.today

        let weekendFill = NSColor.secondaryLabelColor.withAlphaComponent(0.05)
        let holidayFill = NSColor.systemOrange.withAlphaComponent(0.07)
        let holidayDashColor = NSColor.systemOrange.withAlphaComponent(0.35)
        let monColor = NSColor.secondaryLabelColor.withAlphaComponent(0.18)
        let dayColor = NSColor.secondaryLabelColor.withAlphaComponent(0.07)
        let todayColor = NSColor.systemRed.withAlphaComponent(0.60)

        if firstDay <= lastDay {
            for i in firstDay...lastDay {
                let day = payload.windowStart.addingDays(i)
                let x = CGFloat(i) * dw
                if day.isWeekend {
                    weekendFill.setFill()
                    ctx.fill(CGRect(x: x, y: dirtyRect.minY, width: dw, height: dirtyRect.height))
                }
                if payload.majorHolidayDays.contains(day) {
                    holidayFill.setFill()
                    ctx.fill(CGRect(x: x, y: dirtyRect.minY, width: dw, height: dirtyRect.height))
                    ctx.saveGState()
                    ctx.setStrokeColor(holidayDashColor.cgColor)
                    ctx.setLineWidth(1)
                    ctx.setLineDash(phase: 0, lengths: [4, 4])
                    ctx.move(to: CGPoint(x: x + dw * 0.5, y: dirtyRect.minY))
                    ctx.addLine(to: CGPoint(x: x + dw * 0.5, y: dirtyRect.maxY))
                    ctx.strokePath()
                    ctx.restoreGState()
                }
                if day.isoWeekday == 1 {
                    monColor.setFill()
                    ctx.fill(CGRect(x: x, y: dirtyRect.minY, width: 1, height: dirtyRect.height))
                } else if dw >= 18 {
                    dayColor.setFill()
                    ctx.fill(CGRect(x: x, y: dirtyRect.minY, width: 0.5, height: dirtyRect.height))
                }
                if day == today {
                    todayColor.setFill()
                    ctx.fill(CGRect(x: x + dw * 0.5 - 1, y: dirtyRect.minY, width: 2, height: dirtyRect.height))
                }
            }
        }

        // 2. Visible rows & bars (ONLY rows and bars intersecting dirtyRect!)
        guard !payload.lanes.isEmpty else { return }
        let firstRow = max(0, Int(floor(dirtyRect.minY / rowStride)))
        let lastRow = min(payload.lanes.count - 1, Int(ceil(dirtyRect.maxY / rowStride)))
        guard firstRow <= lastRow else { return }

        let rowSelectFill = NSColor.controlAccentColor.withAlphaComponent(0.06)
        let rowModifiedFill = NSColor.systemOrange.withAlphaComponent(0.06)
        let sepColor = NSColor.separatorColor

        for rowIdx in firstRow...lastRow {
            let lane = payload.lanes[rowIdx]
            let rowY = CGFloat(rowIdx) * rowStride

            if lane.rowHighlight {
                rowSelectFill.setFill()
                ctx.fill(CGRect(x: dirtyRect.minX, y: rowY, width: dirtyRect.width, height: rowH))
            } else if lane.rowModified {
                rowModifiedFill.setFill()
                ctx.fill(CGRect(x: dirtyRect.minX, y: rowY, width: dirtyRect.width, height: rowH))
            }

            // Bottom row divider
            sepColor.setFill()
            ctx.fill(CGRect(x: dirtyRect.minX, y: rowY + rowH, width: dirtyRect.width, height: 1))

            // Out-of-window jump pill if applicable
            if let pill = lane.outsidePill {
                let pr = pill.rect.offsetBy(dx: 0, dy: rowY)
                if pr.intersects(dirtyRect) {
                    NSColor.secondaryLabelColor.withAlphaComponent(0.11).setFill()
                    NSBezierPath(roundedRect: pr, xRadius: pr.height / 2, yRadius: pr.height / 2).fill()
                    let attrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
                        .foregroundColor: NSColor.secondaryLabelColor
                    ]
                    let prefix = pill.isBefore ? "◀ " : "▶ "
                    ((prefix + pill.text) as NSString).draw(at: NSPoint(x: pr.minX + 10, y: pr.minY + 5.5), withAttributes: attrs)
                }
            }

            // Draw non-selected bars first, then selected bar on top!
            var selectedBars: [GanttBarDrawModel] = []
            for bar in lane.bars {
                let r = bar.barRect.offsetBy(dx: 0, dy: rowY)
                let er = bar.extRect?.offsetBy(dx: 0, dy: rowY)
                let hitsDirty = r.insetBy(dx: -4, dy: -4).intersects(dirtyRect) || (er?.intersects(dirtyRect) ?? false)
                guard hitsDirty else { continue }
                if bar.isExactSelected {
                    selectedBars.append(bar)
                } else {
                    drawBar(bar, rowY: rowY, in: ctx)
                }
            }
            for bar in selectedBars {
                drawBar(bar, rowY: rowY, in: ctx)
            }
        }
    }

    private func drawBar(_ bar: GanttBarDrawModel, rowY: CGFloat, in ctx: CGContext) {
        // 1. Extend tail
        if let rawExt = bar.extRect {
            let extRect = rawExt.offsetBy(dx: 0, dy: rowY)
            let extPath = NSBezierPath(roundedRect: extRect, xRadius: 6, yRadius: 6)
            bar.nsColor.withAlphaComponent(0.18).setFill()
            extPath.fill()
            ctx.saveGState()
            bar.nsColor.withAlphaComponent(0.50).setStroke()
            extPath.lineWidth = 1
            let dash: [CGFloat] = [3, 2]
            extPath.setLineDash(dash, count: 2, phase: 0)
            extPath.stroke()
            ctx.restoreGState()
            if extRect.width >= 28 {
                let para = NSMutableParagraphStyle()
                para.alignment = .center
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                    .foregroundColor: bar.nsColor,
                    .paragraphStyle: para
                ]
                ("+\(bar.extDays)d" as NSString).draw(in: CGRect(x: extRect.minX, y: extRect.midY - 8, width: extRect.width, height: 16), withAttributes: attrs)
            }
        }

        let rect = bar.barRect.offsetBy(dx: 0, dy: rowY)
        let cornerR: CGFloat = (bar.clippedLeft || bar.clippedRight || bar.item.isPermanent) ? 4 : 7
        let barPath = NSBezierPath(roundedRect: rect, xRadius: cornerR, yRadius: cornerR)

        ctx.saveGState()
        if bar.isDimmed {
            ctx.setAlpha(0.72)
        }

        if bar.item.isPermanent {
            // Permanent / Always-On sleek translucent dashed ribbon (switches to vivid orange tint when modified!)
            let permColor: NSColor = bar.isModified ? NSColor.systemOrange : bar.nsColor
            permColor.withAlphaComponent(bar.isExactSelected ? 0.26 : (bar.isModified ? 0.20 : 0.13)).setFill()
            barPath.fill()

            if bar.isExactSelected {
                NSColor.controlAccentColor.setStroke()
                barPath.lineWidth = 2.2
                barPath.stroke()
            } else if bar.isModified {
                NSColor.systemOrange.setStroke()
                barPath.lineWidth = 2.0
                let d: [CGFloat] = [6, 3]
                barPath.setLineDash(d, count: 2, phase: 0)
                barPath.stroke()
            } else {
                bar.nsColor.withAlphaComponent(0.65).setStroke()
                barPath.lineWidth = 1.4
                let d: [CGFloat] = [6, 4]
                barPath.setLineDash(d, count: 2, phase: 0)
                barPath.stroke()
            }

            if !bar.clippedLeft {
                permColor.setFill()
                NSBezierPath(roundedRect: CGRect(x: rect.minX, y: rect.minY, width: 6, height: rect.height), xRadius: 3, yRadius: 3).fill()
            }

            // Clipped repeating legible pills across long ribbons
            ctx.saveGState()
            ctx.clip(to: rect.insetBy(dx: 2, dy: 0))

            let tileStep: CGFloat = 460
            let tileCount = max(1, Int(rect.width / tileStep))
            let badgeFont = NSFont.systemFont(ofSize: 11.5, weight: .bold)
            let nameFont = NSFont.systemFont(ofSize: 13.5, weight: .bold)
            let sinceFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
            let centerPara = NSMutableParagraphStyle()
            centerPara.alignment = .center

            for idx in 0..<tileCount {
                var cx = rect.minX + CGFloat(idx) * tileStep + (idx == 0 ? (bar.clippedLeft ? 10 : 14) : 16)
                if idx == 0 && bar.clippedLeft {
                    ("◀" as NSString).draw(at: NSPoint(x: cx, y: rect.midY - 7.5), withAttributes: [.font: badgeFont, .foregroundColor: permColor])
                    cx += 14
                }
                let badgeRect = CGRect(x: cx, y: rect.midY - 10, width: 54, height: 20)
                permColor.setFill()
                NSBezierPath(roundedRect: badgeRect, xRadius: 10, yRadius: 10).fill()
                ("∞ 常驻" as NSString).draw(in: CGRect(x: badgeRect.minX, y: badgeRect.minY + 2, width: badgeRect.width, height: 16), withAttributes: [
                    .font: badgeFont, .foregroundColor: NSColor.white, .paragraphStyle: centerPara
                ])
                cx += 60

                let nameAttrs: [NSAttributedString.Key: Any] = [.font: nameFont, .foregroundColor: NSColor.labelColor]
                let nameStr = bar.item.name as NSString
                nameStr.draw(at: NSPoint(x: cx, y: rect.midY - 8.5), withAttributes: nameAttrs)
                cx += nameStr.size(withAttributes: nameAttrs).width + 8

                if rect.width >= 240 {
                    ("自 \(bar.previewStart.displayYMD) 起" as NSString).draw(at: NSPoint(x: cx, y: rect.midY - 8), withAttributes: [
                        .font: sinceFont, .foregroundColor: NSColor.secondaryLabelColor
                    ])
                }
            }
            if rect.width >= 190 {
                let tailStr = "持续开启 → ∞" as NSString
                let tailAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12.5, weight: .semibold), .foregroundColor: permColor]
                let tw = tailStr.size(withAttributes: tailAttrs).width
                tailStr.draw(at: NSPoint(x: rect.maxX - 10 - tw, y: rect.midY - 8), withAttributes: tailAttrs)
            }
            ctx.restoreGState()
        } else {
            // Unified finite bar (CardSeason, BattlePass, NewActivity, Seasonal, Recurring AND Weekly!)
            if bar.isExactSelected {
                let outerRect = rect.insetBy(dx: -1.5, dy: -1.5)
                let outerPath = NSBezierPath(roundedRect: outerRect, xRadius: cornerR + 1.5, yRadius: cornerR + 1.5)
                NSColor.controlAccentColor.setStroke()
                outerPath.lineWidth = 2.2
                outerPath.stroke()
            }

            let alpha: CGFloat
            if bar.item.isDisabled { alpha = 0.38 }
            else if bar.isExactSelected { alpha = 1.0 }
            else if bar.isModified { alpha = 0.96 }
            else if bar.item.laneGroup == .weekly || bar.occurrence.isPrimary || bar.item.isOneShot { alpha = 0.90 }
            else { alpha = 0.78 }

            // Modified (unsaved) bars switch to a clearly distinct vivid amber-orange color + subtle diagonal sheen
            // so you can tell at a single glance which bars you touched before writing back to Excel!
            let modifiedFillColor = NSColor(calibratedRed: 0.96, green: 0.44, blue: 0.06, alpha: alpha)
            let baseFill: NSColor
            if bar.item.isDisabled {
                baseFill = NSColor.secondaryLabelColor.withAlphaComponent(alpha)
            } else if bar.isModified {
                baseFill = modifiedFillColor
            } else {
                baseFill = bar.nsColor.withAlphaComponent(alpha)
            }
            baseFill.setFill()
            barPath.fill()

            // Crisp subtle diagonal stripes on modified bars so they stand out unmistakably even next to warm-colored activities!
            if bar.isModified {
                ctx.saveGState()
                barPath.addClip()
                ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
                ctx.setLineWidth(3)
                let step: CGFloat = 12
                var sx = rect.minX - rect.height
                while sx < rect.maxX + rect.height {
                    ctx.move(to: CGPoint(x: sx, y: rect.maxY))
                    ctx.addLine(to: CGPoint(x: sx + rect.height, y: rect.minY))
                    sx += step
                }
                ctx.strokePath()
                ctx.restoreGState()
            }

            if bar.isExactSelected {
                NSColor.white.setStroke()
                barPath.lineWidth = 2.2
                barPath.stroke()
            } else if bar.isSecondarySameItem {
                NSColor.white.withAlphaComponent(0.80).setStroke()
                barPath.lineWidth = 1.5
                let d: [CGFloat] = [4, 3]
                barPath.setLineDash(d, count: 2, phase: 0)
                barPath.stroke()
            } else if bar.isModified {
                NSColor(calibratedRed: 1.0, green: 0.86, blue: 0.25, alpha: 1).setStroke()
                barPath.lineWidth = 2.0
                barPath.stroke()
            } else {
                NSColor.black.withAlphaComponent(0.14).setStroke()
                barPath.lineWidth = 1
                barPath.stroke()
            }

            // Resize grip capsules when selected
            if bar.isExactSelected && rect.width >= 28 {
                NSColor.white.withAlphaComponent(0.92).setFill()
                if bar.canResizeLeft {
                    NSBezierPath(roundedRect: CGRect(x: rect.minX + 3.5, y: rect.midY - 7, width: 3, height: 14), xRadius: 1.5, yRadius: 1.5).fill()
                }
                if bar.canResizeRight {
                    NSBezierPath(roundedRect: CGRect(x: rect.maxX - 6.5, y: rect.midY - 7, width: 3, height: 14), xRadius: 1.5, yRadius: 1.5).fill()
                }
            }

            // Adaptive clipped label (EVEN 1-day bars ALWAYS render crisp 1–2 char white text!)
            ctx.saveGState()
            ctx.clip(to: rect.insetBy(dx: 1.5, dy: 0))
            if rect.width < 44 {
                let fontSize: CGFloat = rect.width >= 24 ? 12.5 : 11.5
                let para = NSMutableParagraphStyle()
                para.alignment = .center
                para.lineBreakMode = .byClipping
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: fontSize, weight: .bold),
                    .foregroundColor: NSColor.white,
                    .paragraphStyle: para
                ]
                (bar.compactLabel as NSString).draw(in: CGRect(x: rect.minX + 1, y: rect.midY - (fontSize * 0.65), width: rect.width - 2, height: fontSize + 4), withAttributes: attrs)
            } else {
                let hPad: CGFloat = rect.width < 88 ? 5 : 9
                let fontSize: CGFloat = rect.width < 88 ? 13 : 14
                var cx = rect.minX + hPad
                let rightReserve: CGFloat = bar.clippedRight ? 18 : 6

                if bar.clippedLeft {
                    ("◀" as NSString).draw(at: NSPoint(x: cx, y: rect.midY - 7.5), withAttributes: [
                        .font: NSFont.systemFont(ofSize: 11, weight: .bold),
                        .foregroundColor: NSColor.white.withAlphaComponent(0.9)
                    ])
                    cx += 14
                }

                let truncPara = NSMutableParagraphStyle()
                truncPara.lineBreakMode = .byTruncatingTail
                let titleAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
                    .foregroundColor: NSColor.white,
                    .paragraphStyle: truncPara
                ]
                let titleStr = bar.fullLabel as NSString
                let maxTitleW = max(12, rect.maxX - rightReserve - cx)
                let naturalTitleW = titleStr.size(withAttributes: titleAttrs).width
                let drawTitleW = min(maxTitleW, naturalTitleW + 2)
                titleStr.draw(in: CGRect(x: cx, y: rect.midY - (fontSize * 0.62), width: drawTitleW, height: fontSize + 5), withAttributes: titleAttrs)
                cx += drawTitleW + 6

                if rect.width >= 175 {
                    let dateAttrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium),
                        .foregroundColor: NSColor.white.withAlphaComponent(0.92)
                    ]
                    let dateStr = bar.dateRangeLabel as NSString
                    let dw = dateStr.size(withAttributes: dateAttrs).width
                    if cx + dw <= rect.maxX - rightReserve - 4 {
                        dateStr.draw(at: NSPoint(x: cx, y: rect.midY - 8), withAttributes: dateAttrs)
                    }
                }

                if rect.width >= 620 {
                    let echoAttrs: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
                        .foregroundColor: NSColor.white.withAlphaComponent(0.85)
                    ]
                    let echoStr = bar.fullLabel as NSString
                    let ew = echoStr.size(withAttributes: echoAttrs).width
                    echoStr.draw(at: NSPoint(x: rect.maxX - rightReserve - ew - 4, y: rect.midY - 8), withAttributes: echoAttrs)
                }

                if bar.clippedRight {
                    ("▶" as NSString).draw(at: NSPoint(x: rect.maxX - 16, y: rect.midY - 7.5), withAttributes: [
                        .font: NSFont.systemFont(ofSize: 11, weight: .bold),
                        .foregroundColor: NSColor.white.withAlphaComponent(0.9)
                    ])
                }
            }
            ctx.restoreGState()
        }

        ctx.restoreGState()
    }
}

private final class GanttMenuClosureBox: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}

// MARK: - High-Resolution PNG & CSV Schedule Exporter

enum ActivityScheduleExporter {
    static func csvString(projection: TimelineProjection, itemsByID: [UUID: ScheduleItem]) -> String {
        func quote(_ value: String) -> String {
            "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        var rows: [[String]] = [["轨道", "分组", "配置表", "配置ID", "活动名称", "期号/说明", "开始日期", "结束日期", "天数", "延长期(天)", "常驻"]]
        for lane in projection.lanes {
            for occ in lane.occurrences {
                let item = itemsByID[occ.itemID]
                let isPermanent = item?.isPermanent ?? false
                let periodLabel = occ.occurrenceIndex == 0 ? "第1期" : "第\(occ.occurrenceIndex + 1)期"
                rows.append([
                    lane.title,
                    lane.group.title,
                    item?.tableKind.displayName ?? "",
                    item?.configID ?? "",
                    item?.name ?? lane.title,
                    periodLabel,
                    occ.startDay.displayYMD,
                    isPermanent ? "持续开启" : occ.endDay.displayYMD,
                    isPermanent ? "∞" : String(occ.durationDays),
                    String(item?.extendDays ?? 0),
                    isPermanent ? "是" : "否"
                ])
            }
        }
        return "\u{feff}" + rows.map { $0.map(quote).joined(separator: ",") }.joined(separator: "\r\n")
    }

    static func renderPNG(
        projection: TimelineProjection,
        itemsByID: [UUID: ScheduleItem],
        projectTitle: String = "",
        dayWidth: CGFloat = 22,
        showIssueNumber: Bool = false,
        chunkedPoster: Bool = true
    ) -> Data? {
        let totalWindowDays = max(1, projection.windowStart.days(until: projection.windowEnd) + 1)

        // Split long windows (>95 days) into ~90-day stacked blocks in poster mode
        // so 6-month / 1-year exports stay crisp and readable in Preview & Feishu
        // instead of becoming an unreadable 15:1 thin strip.
        let segments: [(start: ScheduleDay, end: ScheduleDay)]
        if chunkedPoster && totalWindowDays > 95 {
            let chunkCount = Int(ceil(Double(totalWindowDays) / 92.0))
            let chunkLen = Int(ceil(Double(totalWindowDays) / Double(chunkCount)))
            var list: [(ScheduleDay, ScheduleDay)] = []
            var cursor = projection.windowStart
            while cursor <= projection.windowEnd {
                let segEnd = min(projection.windowEnd, cursor.addingDays(chunkLen - 1))
                list.append((cursor, segEnd))
                cursor = segEnd.addingDays(1)
            }
            segments = list
        } else {
            segments = [(projection.windowStart, projection.windowEnd)]
        }

        let maxSegDays = segments.map { $0.start.days(until: $0.end) + 1 }.max() ?? totalWindowDays
        let outerPad: CGFloat = 24
        let bannerH: CGFloat = 58
        let segGap: CGFloat = 26
        let segTitleH: CGFloat = segments.count > 1 ? 30 : 0
        let sidebarW: CGFloat = 236
        let rulerH: CGFloat = 46
        let holidayH: CGFloat = 40
        let rowH: CGFloat = 44
        let footerH: CGFloat = 34

        let targetTimelineW: CGFloat = chunkedPoster ? 1620 : CGFloat(maxSegDays) * max(16, min(32, dayWidth))
        let segDayW: CGFloat = chunkedPoster
            ? max(16, min(28, floor(targetTimelineW / CGFloat(max(1, maxSegDays)))))
            : max(16, min(32, dayWidth))
        let boardW = ceil(sidebarW + CGFloat(maxSegDays) * segDayW)
        let lanesCount = max(1, projection.lanes.count)
        let singleBoardH = segTitleH + rulerH + holidayH + CGFloat(lanesCount) * rowH + footerH

        let totalW = boardW + outerPad * 2
        let totalH = outerPad * 2 + bannerH + CGFloat(segments.count) * singleBoardH + CGFloat(max(0, segments.count - 1)) * segGap

        // Cap bitmap pixels safely under CoreGraphics limits while staying 2x Retina crisp
        let scale: CGFloat = (totalW * 2 <= 12_000 && totalH * 2 <= 12_000) ? 2.0 : 1.0
        let pixelW = max(1, Int(ceil(totalW * scale)))
        let pixelH = max(1, Int(ceil(totalH * scale)))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: totalW, height: totalH)

        guard let rawContext = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        let cgCtx = rawContext.cgContext
        // Flip CoreGraphics coordinate space AND wrap in a flipped NSGraphicsContext
        // so both CG drawing AND NSString.draw render upright with crisp Retina text.
        cgCtx.translateBy(x: 0, y: totalH)
        cgCtx.scaleBy(x: 1, y: -1)
        let flippedContext = NSGraphicsContext(cgContext: cgCtx, flipped: true)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = flippedContext
        defer { NSGraphicsContext.restoreGraphicsState() }

        let bgCanvas = NSColor(calibratedRed: 0.965, green: 0.970, blue: 0.980, alpha: 1)
        let cardBg = NSColor.white
        let headerBg = NSColor(calibratedRed: 0.955, green: 0.962, blue: 0.975, alpha: 1)
        let holidayBg = NSColor(calibratedRed: 1.0, green: 0.965, blue: 0.910, alpha: 1)
        let borderColor = NSColor(calibratedWhite: 0.82, alpha: 1)
        let gridLine = NSColor(calibratedWhite: 0.90, alpha: 1)
        let mondayLine = NSColor(calibratedWhite: 0.82, alpha: 1)
        let weekendFill = NSColor(calibratedRed: 0.95, green: 0.96, blue: 0.98, alpha: 0.70)
        let holidayColFill = NSColor(calibratedRed: 1.0, green: 0.62, blue: 0.12, alpha: 0.08)
        let textPrimary = NSColor(calibratedWhite: 0.12, alpha: 1)
        let textSecondary = NSColor(calibratedWhite: 0.44, alpha: 1)

        bgCanvas.setFill()
        cgCtx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))

        let truncPara = NSMutableParagraphStyle()
        truncPara.lineBreakMode = .byTruncatingTail
        let centerPara = NSMutableParagraphStyle()
        centerPara.alignment = .center
        centerPara.lineBreakMode = .byTruncatingTail

        // Top poster banner (completely separate from timeline headers!)
        let titlePrefix = projectTitle.isEmpty ? "活动排期总览" : "\(projectTitle) · 活动排期总览"
        let bannerTitleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 20, weight: .bold),
            .foregroundColor: textPrimary
        ]
        let bannerSubAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium),
            .foregroundColor: textSecondary
        ]
        (titlePrefix as NSString).draw(at: NSPoint(x: outerPad, y: outerPad + 2), withAttributes: bannerTitleAttrs)
        let subtitle = "\(projection.windowStart.displayYMD) ~ \(projection.windowEnd.displayYMD)（共 \(totalWindowDays) 天 · \(projection.lanes.count) 条轨道 · 大活动日并发峰值 \(projection.maxDailyConcurrency)）"
        (subtitle as NSString).draw(at: NSPoint(x: outerPad, y: outerPad + 30), withAttributes: bannerSubAttrs)

        // Right-aligned color legend
        let legendItems: [(String, NSColor)] = [
            ("卡牌赛季", scheduleLaneAccentNSColor(for: .cardSeason, title: "")),
            ("BattlePass", scheduleLaneAccentNSColor(for: .battlePass, title: "")),
            ("周期活动", scheduleLaneAccentNSColor(for: .recurring, title: "")),
            ("季节活动", scheduleLaneAccentNSColor(for: .seasonal, title: "")),
            ("新框架活动", scheduleLaneAccentNSColor(for: .newActivity, title: "")),
            ("美国节日", NSColor(calibratedRed: 0.85, green: 0.45, blue: 0.05, alpha: 1))
        ]
        let legendAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: textSecondary
        ]
        var legendX = totalW - outerPad
        for (name, color) in legendItems.reversed() {
            let textW = (name as NSString).size(withAttributes: legendAttrs).width
            legendX -= textW
            (name as NSString).draw(at: NSPoint(x: legendX, y: outerPad + 18), withAttributes: legendAttrs)
            legendX -= 16
            color.setFill()
            NSBezierPath(roundedRect: CGRect(x: legendX, y: outerPad + 20, width: 11, height: 11), xRadius: 3, yRadius: 3).fill()
            legendX -= 14
        }

        let monthAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13.5, weight: .bold),
            .foregroundColor: textPrimary
        ]
        let dayAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: textSecondary
        ]
        let laneTitleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13.5, weight: .semibold),
            .foregroundColor: textPrimary,
            .paragraphStyle: truncPara
        ]
        let laneSubAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
            .foregroundColor: textSecondary,
            .paragraphStyle: truncPara
        ]
        let barLabelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
            .foregroundColor: NSColor.white,
            .paragraphStyle: truncPara
        ]
        let barCompactAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .bold),
            .foregroundColor: NSColor.white,
            .paragraphStyle: centerPara
        ]
        let barDateAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.90)
        ]

        let today = ScheduleDay.today
        let majorHolidayDays = Set(projection.holidays.filter(\.isMajor).map(\.day))

        for (segIdx, seg) in segments.enumerated() {
            let segDays = seg.start.days(until: seg.end) + 1
            let segTimelineW = CGFloat(segDays) * segDayW
            let segBoardW = sidebarW + segTimelineW
            let originX = outerPad
            let originY = outerPad + bannerH + CGFloat(segIdx) * (singleBoardH + segGap)

            // Segment header label when chunked
            if segments.count > 1 {
                let segLabel = "第 \(segIdx + 1)/\(segments.count) 段 · \(seg.start.displayYMD) ~ \(seg.end.displayYMD)（\(segDays) 天）"
                (segLabel as NSString).draw(
                    at: NSPoint(x: originX + 2, y: originY + 6),
                    withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .bold), .foregroundColor: textPrimary]
                )
            }

            let cardTop = originY + segTitleH
            let cardH = singleBoardH - segTitleH
            let cardRect = CGRect(x: originX, y: cardTop, width: segBoardW, height: cardH)

            // Rounded card container
            cgCtx.saveGState()
            let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 8, yRadius: 8)
            cardBg.setFill()
            cardPath.fill()
            cardPath.addClip()

            let bodyTop = cardTop + rulerH + holidayH
            let bodyH = CGFloat(lanesCount) * rowH
            let footTop = bodyTop + bodyH

            // 1. Ruler band
            headerBg.setFill()
            cgCtx.fill(CGRect(x: originX, y: cardTop, width: segBoardW, height: rulerH))
            ("活动 / 赛季轨道" as NSString).draw(
                at: NSPoint(x: originX + 12, y: cardTop + 8),
                withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .bold), .foregroundColor: textPrimary]
            )
            ("共 \(projection.lanes.count) 行" as NSString).draw(
                at: NSPoint(x: originX + 12, y: cardTop + 26),
                withAttributes: [.font: NSFont.systemFont(ofSize: 10.5, weight: .regular), .foregroundColor: textSecondary]
            )

            // Vertical day grid + month/date ruler
            var lastMonthLabelMaxX: CGFloat = -1000
            for i in 0..<segDays {
                let day = seg.start.addingDays(i)
                let x = originX + sidebarW + CGFloat(i) * segDayW
                if day.isWeekend {
                    weekendFill.setFill()
                    cgCtx.fill(CGRect(x: x, y: bodyTop, width: segDayW, height: bodyH))
                }
                if majorHolidayDays.contains(day) {
                    holidayColFill.setFill()
                    cgCtx.fill(CGRect(x: x, y: bodyTop, width: segDayW, height: bodyH))
                }
                let isMonthBoundary = (day.day == 1)
                let shouldShowStartMonth = (i == 0 && seg.start.addingDays(4).month == day.month)
                if isMonthBoundary || shouldShowStartMonth {
                    let monthStr = "\(day.year)年\(day.month)月"
                    let labelW = (monthStr as NSString).size(withAttributes: monthAttrs).width
                    if x + 4 >= lastMonthLabelMaxX + 8 {
                        (monthStr as NSString).draw(at: NSPoint(x: x + 4, y: cardTop + 5), withAttributes: monthAttrs)
                        lastMonthLabelMaxX = x + 4 + labelW
                    }
                    mondayLine.setFill()
                    cgCtx.fill(CGRect(x: x, y: cardTop, width: 1, height: rulerH))
                }
                if day.isoWeekday == 1 {
                    mondayLine.setFill()
                    cgCtx.fill(CGRect(x: x, y: bodyTop, width: 1, height: bodyH))
                    ("\(day.month)/\(day.day)" as NSString).draw(at: NSPoint(x: x + 3, y: cardTop + 26), withAttributes: dayAttrs)
                } else if segDayW >= 22 && i % 2 == 0 {
                    gridLine.setFill()
                    cgCtx.fill(CGRect(x: x, y: bodyTop, width: 0.5, height: bodyH))
                }
                if day == today {
                    NSColor.systemRed.withAlphaComponent(0.65).setFill()
                    cgCtx.fill(CGRect(x: x + segDayW * 0.5 - 1, y: cardTop + rulerH, width: 2, height: holidayH + bodyH))
                }
            }

            // 2. US Holiday band (2-row anti-overlap layout)
            holidayBg.setFill()
            cgCtx.fill(CGRect(x: originX, y: cardTop + rulerH, width: segBoardW, height: holidayH))
            ("🇺🇸 美国节假日" as NSString).draw(
                at: NSPoint(x: originX + 12, y: cardTop + rulerH + 12),
                withAttributes: [
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
                    .foregroundColor: NSColor(calibratedRed: 0.72, green: 0.40, blue: 0.04, alpha: 1)
                ]
            )
            let segHolidays = projection.holidays
                .filter { $0.day >= seg.start && $0.day <= seg.end }
                .sorted { $0.day == $1.day ? ($0.isMajor && !$1.isMajor) : $0.day < $1.day }
            var rowEndX: [CGFloat] = [-1000, -1000]
            let holMajorAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10.5, weight: .bold),
                .foregroundColor: NSColor(calibratedRed: 0.72, green: 0.34, blue: 0.02, alpha: 1),
                .paragraphStyle: centerPara
            ]
            let holMinorAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10, weight: .medium),
                .foregroundColor: NSColor(calibratedWhite: 0.38, alpha: 1),
                .paragraphStyle: centerPara
            ]
            for h in segHolidays {
                let offset = seg.start.days(until: h.day)
                let centerX = originX + sidebarW + (CGFloat(offset) + 0.5) * segDayW
                let label = h.isMajor ? "★ \(h.shortNameZH)" : h.shortNameZH
                let attrs = h.isMajor ? holMajorAttrs : holMinorAttrs
                let pillW = ceil((label as NSString).size(withAttributes: attrs).width + 12)
                let minX = originX + sidebarW + 2
                let maxX = originX + segBoardW - pillW - 2
                let idealX = min(max(minX, centerX - pillW / 2), max(minX, maxX))
                let chosenRow: Int
                if idealX >= rowEndX[0] + 4 { chosenRow = 0 }
                else if idealX >= rowEndX[1] + 4 { chosenRow = 1 }
                else { chosenRow = rowEndX[0] <= rowEndX[1] ? 0 : 1 }
                let px = max(idealX, rowEndX[chosenRow] + 4)
                guard px + pillW <= originX + segBoardW - 1 else { continue }
                rowEndX[chosenRow] = px + pillW
                let py = cardTop + rulerH + (chosenRow == 0 ? 3 : 21)
                let pillRect = CGRect(x: px, y: py, width: pillW, height: 16)
                (h.isMajor ? NSColor.systemOrange.withAlphaComponent(0.22) : NSColor.secondaryLabelColor.withAlphaComponent(0.10)).setFill()
                let pPath = NSBezierPath(roundedRect: pillRect, xRadius: 4, yRadius: 4)
                pPath.fill()
                (h.isMajor ? NSColor.systemOrange.withAlphaComponent(0.55) : NSColor.secondaryLabelColor.withAlphaComponent(0.28)).setStroke()
                pPath.lineWidth = 0.8
                pPath.stroke()
                (label as NSString).draw(in: CGRect(x: pillRect.minX + 4, y: pillRect.minY + 1.5, width: pillRect.width - 8, height: 14), withAttributes: attrs)
            }

            // 3. Swimlanes & Bars
            for (idx, lane) in projection.lanes.enumerated() {
                let y = bodyTop + CGFloat(idx) * rowH
                if idx % 2 == 1 {
                    NSColor(calibratedWhite: 0.985, alpha: 1).setFill()
                    cgCtx.fill(CGRect(x: originX, y: y, width: sidebarW, height: rowH))
                }
                gridLine.setFill()
                cgCtx.fill(CGRect(x: originX, y: y + rowH - 1, width: segBoardW, height: 1))

                // Accent dot + lane title & subtitle
                let dotColor = scheduleLaneAccentNSColor(for: lane.group, title: lane.title)
                dotColor.setFill()
                NSBezierPath(ovalIn: CGRect(x: originX + 10, y: y + 10, width: 8, height: 8)).fill()
                (lane.title as NSString).draw(
                    in: CGRect(x: originX + 24, y: y + 6, width: sidebarW - 32, height: 17),
                    withAttributes: laneTitleAttrs
                )
                (lane.subtitle as NSString).draw(
                    in: CGRect(x: originX + 24, y: y + 24, width: sidebarW - 32, height: 15),
                    withAttributes: laneSubAttrs
                )

                for occ in lane.occurrences {
                    let item = itemsByID[occ.itemID]
                    let visStart = max(seg.start, occ.startDay)
                    let visEnd = min(seg.end, occ.endDay)
                    guard visStart <= visEnd else { continue }
                    let x = originX + sidebarW + CGFloat(seg.start.days(until: visStart)) * segDayW + 1.5
                    let w = max(8, CGFloat(visStart.days(until: visEnd) + 1) * segDayW - 3)
                    let rect = CGRect(x: x, y: y + 7, width: w, height: rowH - 15)
                    let color = scheduleLaneAccentNSColor(for: lane.group, title: lane.title, type: item?.activityType ?? "")
                    color.setFill()
                    NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()

                    let baseName = item?.name ?? lane.title
                    let fullLabel = showIssueNumber && item != nil ? "\(baseName) #\(item!.configID)" : baseName
                    let dateRange = item?.isPermanent == true ? "∞ 常驻" : "\(occ.startDay.displayMD)~\(occ.endDay.displayMD)"

                    cgCtx.saveGState()
                    cgCtx.clip(to: rect.insetBy(dx: 1.5, dy: 0))
                    if rect.width < 26 {
                        let single = String(baseName.prefix(1))
                        let tinyAttrs: [NSAttributedString.Key: Any] = [
                            .font: NSFont.systemFont(ofSize: 9.5, weight: .bold),
                            .foregroundColor: NSColor.white,
                            .paragraphStyle: centerPara
                        ]
                        (single as NSString).draw(
                            in: CGRect(x: rect.minX + 1, y: rect.midY - 6, width: rect.width - 2, height: 14),
                            withAttributes: tinyAttrs
                        )
                    } else if rect.width < 46 {
                        let compact = String(baseName.prefix(2))
                        (compact as NSString).draw(
                            in: CGRect(x: rect.minX + 1, y: rect.midY - 7, width: rect.width - 2, height: 15),
                            withAttributes: barCompactAttrs
                        )
                    } else if rect.width < 72 {
                        let mediumAttrs: [NSAttributedString.Key: Any] = [
                            .font: NSFont.systemFont(ofSize: 10, weight: .semibold),
                            .foregroundColor: NSColor.white,
                            .paragraphStyle: centerPara
                        ]
                        (fullLabel as NSString).draw(
                            in: CGRect(x: rect.minX + 2, y: rect.midY - 6.5, width: rect.width - 4, height: 14),
                            withAttributes: mediumAttrs
                        )
                    } else {
                        let titleSize = (fullLabel as NSString).size(withAttributes: barLabelAttrs)
                        let drawW = min(rect.width - 12, titleSize.width + 2)
                        (fullLabel as NSString).draw(
                            in: CGRect(x: rect.minX + 7, y: rect.midY - 7.5, width: drawW, height: 16),
                            withAttributes: barLabelAttrs
                        )
                        let dateX = rect.minX + 7 + drawW + 8
                        let dateW = (dateRange as NSString).size(withAttributes: barDateAttrs).width
                        if dateX + dateW <= rect.maxX - 6 {
                            (dateRange as NSString).draw(
                                at: NSPoint(x: dateX, y: rect.midY - 6.5),
                                withAttributes: barDateAttrs
                            )
                        }
                    }
                    cgCtx.restoreGState()
                }
            }

            // 4. Bottom concurrency footer
            headerBg.setFill()
            cgCtx.fill(CGRect(x: originX, y: footTop, width: segBoardW, height: footerH))
            let segPeak = (0..<segDays).compactMap { projection.dailyBigActivityCounts[seg.start.addingDays($0)] }.max() ?? 0
            ("大活动日并发 · 本段峰值 \(segPeak)" as NSString).draw(
                at: NSPoint(x: originX + 12, y: footTop + 9),
                withAttributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .semibold), .foregroundColor: segPeak >= 3 ? NSColor.systemRed : textPrimary]
            )
            for i in 0..<segDays {
                let day = seg.start.addingDays(i)
                let c = projection.dailyBigActivityCounts[day] ?? 0
                guard c > 0 else { continue }
                let x = originX + sidebarW + CGFloat(i) * segDayW
                let fill: NSColor = c >= 3
                    ? NSColor.systemRed.withAlphaComponent(0.84)
                    : (c == 2 ? NSColor.systemOrange.withAlphaComponent(0.55) : NSColor.systemGreen.withAlphaComponent(0.36))
                fill.setFill()
                NSBezierPath(roundedRect: CGRect(x: x + 1, y: footTop + 5, width: max(3, segDayW - 2), height: footerH - 10), xRadius: 4, yRadius: 4).fill()
                if segDayW >= 15 {
                    ("\(c)" as NSString).draw(
                        in: CGRect(x: x, y: footTop + 9.5, width: segDayW, height: 15),
                        withAttributes: [
                            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: c >= 3 ? .bold : .semibold),
                            .foregroundColor: c >= 3 ? NSColor.white : textPrimary,
                            .paragraphStyle: centerPara
                        ]
                    )
                }
            }

            // Crisp section borders
            borderColor.setFill()
            cgCtx.fill(CGRect(x: originX, y: cardTop + rulerH, width: segBoardW, height: 1))
            cgCtx.fill(CGRect(x: originX, y: bodyTop, width: segBoardW, height: 1))
            cgCtx.fill(CGRect(x: originX, y: footTop, width: segBoardW, height: 1))
            cgCtx.fill(CGRect(x: originX + sidebarW - 1, y: cardTop, width: 1, height: cardH))
            cgCtx.restoreGState()

            // Outer card stroke
            borderColor.setStroke()
            cardPath.lineWidth = 1
            cardPath.stroke()
        }

        return rep.representation(using: .png, properties: [:])
    }
}
