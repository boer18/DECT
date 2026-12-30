import AppKit
import CoreText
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
    let onCommitDrag: (ScheduleItem, TimelineOccurrence, ScheduleDragMode, Int) -> Void
    let onZoomChange: (CGFloat) -> Void
    let onQuickDuration: (UUID, Int) -> Void
    let onTogglePermanent: (ScheduleItem) -> Void
    let onShift: (UUID, Int) -> Void
    let onExtractOneShot: (UUID, TimelineOccurrence) -> Void
    let onDuplicate: (UUID) -> Void
    let onShield: (String) -> Void
    let onDisable: (UUID) -> Void
    let onDelete: (UUID) -> Void
}

// MARK: - Precomputed O(1) Day Render Metadata (Eliminates Per-Frame Calendar & String Allocations!)

private struct GanttDayMeta {
    let day: ScheduleDay
    let isWeekend: Bool
    let isMonday: Bool
    let isToday: Bool
    let isMajorHoliday: Bool
    let dayNum: Int
    let dayNumStr: String
    let weekdayStr: String
}

private struct GanttMonthSpan {
    let startDayIndex: Int
    let endDayIndex: Int // exclusive
    let title: String
}

// MARK: - CoreText CTLine Cache & Zero-Alloc CGPath Helpers for Locked 120Hz Gantt Rendering

@MainActor
private enum GanttFastText {
    private struct LineKey: Hashable {
        let text: String
        let fontTag: UInt16
        let colorTag: UInt64
    }
    private struct TruncKey: Hashable {
        let base: LineKey
        let maxWidthPx: Int
    }
    private struct TokenKey: Hashable {
        let fontTag: UInt16
        let colorTag: UInt64
    }
    private struct Entry {
        let line: CTLine
        let width: CGFloat
    }

    private static var appearanceName: NSAppearance.Name?
    private static var lineCache: [LineKey: Entry] = [:]
    private static var truncCache: [TruncKey: Entry] = [:]
    private static var tokenCache: [TokenKey: CTLine] = [:]

    private static func syncAppearance(_ name: NSAppearance.Name?) {
        guard appearanceName != name else { return }
        appearanceName = name
        lineCache.removeAll(keepingCapacity: true)
        truncCache.removeAll(keepingCapacity: true)
        tokenCache.removeAll(keepingCapacity: true)
    }

    private static func entry(for text: String, font: NSFont, fontTag: UInt16, color: NSColor, colorTag: UInt64, appearance: NSAppearance.Name?) -> Entry {
        syncAppearance(appearance)
        let key = LineKey(text: text, fontTag: fontTag, colorTag: colorTag)
        if let hit = lineCache[key] { return hit }
        if lineCache.count >= 4_000 { lineCache.removeAll(keepingCapacity: true) }
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: color
        ]))
        let w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let created = Entry(line: line, width: w)
        lineCache[key] = created
        return created
    }

    static func measureWidth(_ text: String, font: NSFont, fontTag: UInt16, color: NSColor, colorTag: UInt64, appearance: NSAppearance.Name?) -> CGFloat {
        entry(for: text, font: font, fontTag: fontTag, color: color, colorTag: colorTag, appearance: appearance).width
    }

    static func draw(
        _ text: String,
        font: NSFont,
        fontTag: UInt16,
        color: NSColor,
        colorTag: UInt64,
        alignment: NSTextAlignment = .left,
        in rect: CGRect,
        truncate: Bool = true,
        appearance: NSAppearance.Name?,
        in ctx: CGContext
    ) {
        guard !text.isEmpty, rect.width > 1 else { return }
        let base = entry(for: text, font: font, fontTag: fontTag, color: color, colorTag: colorTag, appearance: appearance)
        let drawLine: CTLine
        let drawWidth: CGFloat

        if !truncate || base.width <= rect.width + 0.5 {
            drawLine = base.line
            drawWidth = base.width
        } else {
            let tKey = TruncKey(base: LineKey(text: text, fontTag: fontTag, colorTag: colorTag), maxWidthPx: Int(rect.width.rounded(.down)))
            if let hit = truncCache[tKey] {
                drawLine = hit.line
                drawWidth = hit.width
            } else {
                if truncCache.count >= 2_000 { truncCache.removeAll(keepingCapacity: true) }
                let tokKey = TokenKey(fontTag: fontTag, colorTag: colorTag)
                let tok: CTLine
                if let hitTok = tokenCache[tokKey] {
                    tok = hitTok
                } else {
                    if tokenCache.count >= 256 { tokenCache.removeAll(keepingCapacity: true) }
                    tok = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [
                        .font: font,
                        .foregroundColor: color
                    ]))
                    tokenCache[tokKey] = tok
                }
                if let truncated = CTLineCreateTruncatedLine(base.line, Double(rect.width), .end, tok) {
                    let tw = CGFloat(CTLineGetTypographicBounds(truncated, nil, nil, nil))
                    truncCache[tKey] = Entry(line: truncated, width: tw)
                    drawLine = truncated
                    drawWidth = tw
                } else {
                    drawLine = base.line
                    drawWidth = base.width
                }
            }
        }

        let x: CGFloat
        switch alignment {
        case .center:
            x = rect.minX + floor((rect.width - drawWidth) * 0.5)
        case .right:
            x = rect.maxX - drawWidth
        default:
            x = rect.minX
        }
        let asc = font.ascender
        let lineH = ceil(asc - font.descender + font.leading)
        let baselineY = rect.minY + floor((rect.height - lineH) * 0.5) + asc

        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: x, y: baselineY)
        CTLineDraw(drawLine, ctx)
    }

    static func colorTag(_ color: NSColor) -> UInt64 {
        guard let rgb = color.usingColorSpace(.sRGB) else { return UInt64(bitPattern: Int64(color.hash)) }
        let r = UInt64(max(0, min(255, Int((rgb.redComponent * 255).rounded()))))
        let g = UInt64(max(0, min(255, Int((rgb.greenComponent * 255).rounded()))))
        let b = UInt64(max(0, min(255, Int((rgb.blueComponent * 255).rounded()))))
        let a = UInt64(max(0, min(255, Int((rgb.alphaComponent * 255).rounded()))))
        return 0x8000_0000_0000 | (r << 24) | (g << 16) | (b << 8) | a
    }

    static func roundedPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
        let r = min(radius, min(rect.width, rect.height) * 0.5)
        return CGPath(roundedRect: rect, cornerWidth: max(0, r), cornerHeight: max(0, r), transform: nil)
    }
}

private final class GanttWindowCalendarCache {
    let windowStart: ScheduleDay
    let totalDays: Int
    let majorHolidayDays: Set<ScheduleDay>
    let today: ScheduleDay
    let days: [GanttDayMeta]
    let months: [GanttMonthSpan]

    init(windowStart: ScheduleDay, totalDays: Int, majorHolidayDays: Set<ScheduleDay>) {
        self.windowStart = windowStart
        self.totalDays = totalDays
        self.majorHolidayDays = majorHolidayDays
        let todayDay = ScheduleDay.today
        self.today = todayDay

        var list: [GanttDayMeta] = []
        list.reserveCapacity(max(0, totalDays))
        var monthList: [GanttMonthSpan] = []

        var curMonthYear = -1
        var curMonthNum = -1
        var curMonthStart = 0

        for i in 0..<max(0, totalDays) {
            let d = windowStart.addingDays(i)
            let c = d.components
            let iso = d.isoWeekday
            if c.year != curMonthYear || c.month != curMonthNum {
                if curMonthYear >= 0 {
                    monthList.append(GanttMonthSpan(
                        startDayIndex: curMonthStart,
                        endDayIndex: i,
                        title: "\(curMonthYear)年\(curMonthNum)月"
                    ))
                }
                curMonthYear = c.year
                curMonthNum = c.month
                curMonthStart = i
            }
            list.append(GanttDayMeta(
                day: d,
                isWeekend: iso >= 6,
                isMonday: iso == 1,
                isToday: d == todayDay,
                isMajorHoliday: majorHolidayDays.contains(d),
                dayNum: c.day,
                dayNumStr: "\(c.day)",
                weekdayStr: d.weekdayShortZH
            ))
        }
        if curMonthYear >= 0 && totalDays > curMonthStart {
            monthList.append(GanttMonthSpan(
                startDayIndex: curMonthStart,
                endDayIndex: totalDays,
                title: "\(curMonthYear)年\(curMonthNum)月"
            ))
        }
        self.days = list
        self.months = monthList
    }
}

private final class GanttScrollView: NSScrollView {
    // Keep synchronized with left lane sidebar & top date ruler on every VSync frame without off-thread drift.
    override class var isCompatibleWithResponsiveScrolling: Bool { false }
    var currentDayWidth: (() -> CGFloat)?
    var onZoomChange: ((CGFloat) -> Void)?

    override func magnify(with event: NSEvent) {
        guard let cur = currentDayWidth?() else { return }
        onZoomChange?(cur * (1 + event.magnification))
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) {
            if let cur = currentDayWidth?() {
                onZoomChange?(cur * exp(event.scrollingDeltaY * 0.012))
            }
            return
        }
        super.scrollWheel(with: event)
    }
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
    private let scrollView = GanttScrollView()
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
    private var lastTotalDays: Int
    private var lastDayWidth: CGFloat
    private var lastDailyCounts: [ScheduleDay: Int] = [:]
    private var calendarCache: GanttWindowCalendarCache

    override var isFlipped: Bool { true }

    init(payload: GanttTimelineRenderPayload, callbacks: GanttTimelineCallbacks, scrollSync: VerticalScrollSync) {
        self.payload = payload
        self.callbacks = callbacks
        self.scrollSync = scrollSync
        self.lastWindowStart = payload.windowStart
        self.lastTotalDays = payload.totalDays
        self.lastDayWidth = payload.dayWidth
        self.calendarCache = GanttWindowCalendarCache(
            windowStart: payload.windowStart,
            totalDays: payload.totalDays,
            majorHolidayDays: payload.majorHolidayDays
        )
        super.init(frame: .zero)
        clipsToBounds = true
        wantsLayer = true

        for div in [divTop1, divTop2, divBottom] {
            div.wantsLayer = true
            div.layer?.backgroundColor = NSColor.separatorColor.cgColor
            addSubview(div)
        }

        for v in [rulerView, holidayView, concurrencyView, canvasView] as [NSView] {
            v.clipsToBounds = true
            v.wantsLayer = true
            v.layerContentsRedrawPolicy = .onSetNeedsDisplay
        }

        scrollView.wantsLayer = true
        scrollView.contentView.wantsLayer = true
        scrollView.hasHorizontalScroller = true
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.documentView = canvasView
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.currentDayWidth = { [weak self] in self?.payload.dayWidth ?? 28 }
        scrollView.onZoomChange = { [weak self] w in self?.callbacks.onZoomChange(w) }

        addSubview(rulerView)
        addSubview(holidayView)
        addSubview(scrollView)
        addSubview(concurrencyView)

        scrollObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleHorizontalScroll() }
        }

        scrollSync.register(scrollView: scrollView, side: 1)
        applyPayload(resetHorizontalScroll: false, forceHeaderRedraw: true)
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
        let daysChanged = (payload.totalDays != lastTotalDays)
        let zoomed = (payload.dayWidth != lastDayWidth)
        let oldDayWidth = lastDayWidth
        self.payload = payload
        self.callbacks = callbacks
        self.scrollSync = scrollSync
        self.lastWindowStart = payload.windowStart
        self.lastTotalDays = payload.totalDays
        self.lastDayWidth = payload.dayWidth
        if calendarCache.windowStart != payload.windowStart ||
            calendarCache.totalDays != payload.totalDays ||
            calendarCache.majorHolidayDays != payload.majorHolidayDays {
            calendarCache = GanttWindowCalendarCache(
                windowStart: payload.windowStart,
                totalDays: payload.totalDays,
                majorHolidayDays: payload.majorHolidayDays
            )
        }
        scrollSync.register(scrollView: scrollView, side: 1)

        let oldCenterDayOffset: CGFloat? = zoomed && oldDayWidth > 0
            ? (scrollView.contentView.bounds.origin.x + scrollView.contentView.bounds.width * 0.5) / oldDayWidth
            : nil

        applyPayload(resetHorizontalScroll: windowMoved, forceHeaderRedraw: windowMoved || daysChanged || zoomed)

        if let centerDay = oldCenterDayOffset, !windowMoved {
            let maxScrollX = max(0, canvasView.frame.width - scrollView.contentView.bounds.width)
            let newX = min(maxScrollX, max(0, centerDay * payload.dayWidth - scrollView.contentView.bounds.width * 0.5))
            let curY = scrollView.contentView.bounds.origin.y
            scrollView.contentView.scroll(to: NSPoint(x: newX, y: curY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            handleHorizontalScroll()
        }
    }

    private func applyPayload(resetHorizontalScroll: Bool, forceHeaderRedraw: Bool) {
        rulerView.calendarCache = calendarCache
        rulerView.windowStart = payload.windowStart
        rulerView.totalDays = payload.totalDays
        rulerView.dayWidth = payload.dayWidth
        rulerView.onBlankClick = callbacks.onDeselect

        let holidayDirty = holidayView.update(
            windowStart: payload.windowStart,
            totalDays: payload.totalDays,
            dayWidth: payload.dayWidth,
            holidays: payload.holidays,
            onBlankClick: callbacks.onDeselect
        )

        let countsChanged = forceHeaderRedraw || (lastDailyCounts != payload.dailyCounts)
        lastDailyCounts = payload.dailyCounts
        concurrencyView.windowStart = payload.windowStart
        concurrencyView.totalDays = payload.totalDays
        concurrencyView.dayWidth = payload.dayWidth
        concurrencyView.counts = payload.dailyCounts
        concurrencyView.onBlankClick = callbacks.onDeselect
        concurrencyView.onSelectDay = callbacks.onSelectConcurrencyDay

        canvasView.calendarCache = calendarCache
        canvasView.payload = payload
        canvasView.callbacks = callbacks

        updateCanvasDocumentFrame()

        if resetHorizontalScroll {
            let curY = scrollView.contentView.bounds.origin.y
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: curY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        let ox = scrollView.contentView.bounds.origin.x
        let scrollShifted = abs(rulerView.scrollOffsetX - ox) > 0.25
        rulerView.scrollOffsetX = ox
        holidayView.scrollOffsetX = ox
        concurrencyView.scrollOffsetX = ox

        if forceHeaderRedraw || scrollShifted { rulerView.needsDisplay = true }
        if forceHeaderRedraw || holidayDirty || scrollShifted { holidayView.needsDisplay = true }
        if countsChanged || scrollShifted { concurrencyView.needsDisplay = true }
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
    override class var isCompatibleWithResponsiveScrolling: Bool { true }
    var calendarCache: GanttWindowCalendarCache?
    var windowStart: ScheduleDay = ScheduleDay.today
    var totalDays: Int = 180
    var dayWidth: CGFloat = 28
    var scrollOffsetX: CGFloat = 0
    var onBlankClick: (() -> Void)?

    private static let monthFont = NSFont.systemFont(ofSize: 14, weight: .bold)
    private static let dayRegLarge = NSFont.systemFont(ofSize: 13.5, weight: .medium)
    private static let dayBoldLarge = NSFont.systemFont(ofSize: 13.5, weight: .bold)
    private static let dayRegSmall = NSFont.systemFont(ofSize: 12, weight: .medium)
    private static let dayBoldSmall = NSFont.systemFont(ofSize: 12, weight: .bold)
    private static let wkRegFont = NSFont.systemFont(ofSize: 12, weight: .regular)
    private static let wkBoldFont = NSFont.systemFont(ofSize: 12, weight: .semibold)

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

        guard let cache = calendarCache, totalDays > 0, dayWidth > 0 else { return }
        let firstDay = max(0, Int(floor((dirtyRect.minX + scrollOffsetX) / dayWidth)) - 1)
        let lastDay = min(cache.days.count - 1, Int(ceil((dirtyRect.maxX + scrollOffsetX) / dayWidth)) + 1)
        guard firstDay <= lastDay else { return }

        // 1. Visible month headers (precomputed O(1) month spans + CoreText CTLine cache!)
        let appName = effectiveAppearance.name
        NSColor.separatorColor.setFill()
        for span in cache.months {
            guard span.endDayIndex > firstDay && span.startDayIndex <= lastDay else { continue }
            let spanStartX = CGFloat(span.startDayIndex) * dayWidth - scrollOffsetX
            let spanEndX = CGFloat(span.endDayIndex) * dayWidth - scrollOffsetX
            let labelX = max(8, spanStartX + 8)
            let monthWidth = GanttFastText.measureWidth(span.title, font: Self.monthFont, fontTag: 10, color: .labelColor, colorTag: 1, appearance: appName)
            if labelX + monthWidth + 8 <= spanEndX {
                GanttFastText.draw(span.title, font: Self.monthFont, fontTag: 10, color: .labelColor, colorTag: 1, alignment: .left, in: CGRect(x: labelX, y: 2, width: monthWidth + 2, height: monthH - 4), truncate: false, appearance: appName, in: ctx)
            }
            NSColor.separatorColor.setFill()
            ctx.fill(CGRect(x: spanEndX - 0.5, y: 0, width: 1, height: monthH))
        }

        // 2. Visible day ticks + numbers + weekdays (precomputed O(1) lookup + CoreText CTLine cache!)
        let useLarge = dayWidth >= 24
        let dayRegFont = useLarge ? Self.dayRegLarge : Self.dayRegSmall
        let dayBoldFont = useLarge ? Self.dayBoldLarge : Self.dayBoldSmall
        let dayRegTag: UInt16 = useLarge ? 11 : 13
        let dayBoldTag: UInt16 = useLarge ? 12 : 14
        let wkWeekendColor = NSColor.systemOrange.withAlphaComponent(0.9)

        let weekendFill = NSColor.secondaryLabelColor.withAlphaComponent(0.08)
        let todayFill = NSColor.systemRed.withAlphaComponent(0.20)
        let monLine = NSColor.secondaryLabelColor.withAlphaComponent(0.35)
        let minorLine = NSColor.secondaryLabelColor.withAlphaComponent(0.18)

        let showEveryDay = dayWidth >= 20
        for i in firstDay...lastDay {
            let meta = cache.days[i]
            let x = CGFloat(i) * dayWidth - scrollOffsetX

            if meta.isToday {
                todayFill.setFill()
                ctx.fill(CGRect(x: x, y: dayTop, width: dayWidth, height: dayH))
            } else if meta.isWeekend {
                weekendFill.setFill()
                ctx.fill(CGRect(x: x, y: dayTop, width: dayWidth, height: dayH))
            }

            if meta.isMonday {
                monLine.setFill()
                ctx.fill(CGRect(x: x, y: dayTop, width: 1, height: dayH))
            } else {
                minorLine.setFill()
                ctx.fill(CGRect(x: x, y: h - 6, width: 0.5, height: 6))
            }

            if showEveryDay || meta.isMonday || meta.dayNum == 1 || meta.isToday {
                let isBold = meta.isToday || meta.isMonday
                let fg: NSColor = meta.isToday ? .systemRed : (meta.isMonday ? .labelColor : (meta.isWeekend ? .systemOrange : .labelColor))
                let fgTag: UInt64 = meta.isToday ? 2 : (meta.isMonday ? 1 : (meta.isWeekend ? 3 : 1))
                GanttFastText.draw(
                    meta.dayNumStr,
                    font: isBold ? dayBoldFont : dayRegFont,
                    fontTag: isBold ? dayBoldTag : dayRegTag,
                    color: fg,
                    colorTag: fgTag,
                    alignment: .center,
                    in: CGRect(x: x, y: dayTop + 2, width: dayWidth, height: 17),
                    truncate: false,
                    appearance: appName,
                    in: ctx
                )
            }
            if showEveryDay {
                let fg: NSColor = meta.isToday ? .systemRed : (meta.isWeekend ? wkWeekendColor : .secondaryLabelColor)
                let fgTag: UInt64 = meta.isToday ? 2 : (meta.isWeekend ? 4 : 5)
                GanttFastText.draw(
                    meta.weekdayStr,
                    font: meta.isToday ? Self.wkBoldFont : Self.wkRegFont,
                    fontTag: meta.isToday ? 16 : 15,
                    color: fg,
                    colorTag: fgTag,
                    alignment: .center,
                    in: CGRect(x: x, y: dayTop + 19, width: dayWidth, height: 16),
                    truncate: false,
                    appearance: appName,
                    in: ctx
                )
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

    override class var isCompatibleWithResponsiveScrolling: Bool { true }
    private static let majorFont = NSFont.systemFont(ofSize: 12.5, weight: .bold)
    private static let minorFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    @discardableResult
    func update(windowStart: ScheduleDay, totalDays: Int, dayWidth: CGFloat, holidays: [USHoliday], onBlankClick: @escaping () -> Void) -> Bool {
        self.onBlankClick = onBlankClick
        let changed = (self.windowStart != windowStart) || (self.totalDays != totalDays) || (self.dayWidth != dayWidth) || (self.holidays != holidays)
        guard changed else { return false }
        self.windowStart = windowStart
        self.totalDays = totalDays
        self.dayWidth = dayWidth
        self.holidays = holidays
        recomputeLayout()
        return true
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

        let majorFill = NSColor.systemOrange.withAlphaComponent(0.22).cgColor
        let majorStroke = NSColor.systemOrange.withAlphaComponent(0.55).cgColor
        let majorText = NSColor(calibratedRed: 0.62, green: 0.34, blue: 0.02, alpha: 1)
        let minorFill = NSColor.secondaryLabelColor.withAlphaComponent(0.12).cgColor
        let minorStroke = NSColor.secondaryLabelColor.withAlphaComponent(0.28).cgColor
        let tickColor = NSColor.systemOrange.withAlphaComponent(0.52)

        let majorFont = Self.majorFont
        let minorFont = Self.minorFont
        let appName = effectiveAppearance.name

        for pill in placedPills {
            guard pill.x + pill.width >= visMinX && pill.x <= visMaxX else { continue }
            let screenRect = CGRect(x: pill.x - scrollOffsetX, y: pill.row == 0 ? 2.5 : 25, width: pill.width, height: 20)

            // Connector ticks pointing to exact holiday date column
            tickColor.setFill()
            let tickH: CGFloat = pill.row == 0 ? 3 : 25
            for ax in pill.anchorXs {
                ctx.fill(CGRect(x: ax - scrollOffsetX - 0.5, y: 0, width: 1.5, height: tickH))
            }

            let pillPath = GanttFastText.roundedPath(screenRect, radius: 5)
            ctx.setFillColor(pill.isMajor ? majorFill : minorFill)
            ctx.addPath(pillPath)
            ctx.fillPath()
            ctx.setStrokeColor(pill.isMajor ? majorStroke : minorStroke)
            ctx.setLineWidth(1)
            ctx.addPath(pillPath)
            ctx.strokePath()

            let text = pill.isMajor ? "★ \(pill.label)" : pill.label
            GanttFastText.draw(
                text,
                font: pill.isMajor ? majorFont : minorFont,
                fontTag: pill.isMajor ? 20 : 21,
                color: pill.isMajor ? majorText : .secondaryLabelColor,
                colorTag: pill.isMajor ? 6 : 5,
                alignment: .center,
                in: CGRect(x: screenRect.minX + 3, y: screenRect.minY + 1, width: screenRect.width - 6, height: screenRect.height - 2),
                truncate: true,
                appearance: appName,
                in: ctx
            )
        }
    }
}

// MARK: - Bottom Concurrency Heatmap Strip NSView (Draws ONLY Visible Days!)

private final class GanttConcurrencyNSView: NSView {
    override class var isCompatibleWithResponsiveScrolling: Bool { true }
    private static let boldFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .bold)
    private static let semiFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)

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
        let greenFill = NSColor.systemGreen.withAlphaComponent(0.34).cgColor
        let orangeFill = NSColor.systemOrange.withAlphaComponent(0.48).cgColor
        let redFill = NSColor.systemRed.withAlphaComponent(0.78).cgColor
        let boldFont = Self.boldFont
        let semiFont = Self.semiFont
        let appName = effectiveAppearance.name

        for i in firstDay...lastDay {
            let day = windowStart.addingDays(i)
            let c = counts[day] ?? 0
            guard c > 0 else { continue }
            let x = CGFloat(i) * dayWidth - scrollOffsetX
            let rect = CGRect(x: x + 1, y: 4, width: max(2, dayWidth - 2), height: h - 8)
            ctx.setFillColor(c >= 3 ? redFill : (c == 2 ? orangeFill : greenFill))
            ctx.addPath(GanttFastText.roundedPath(rect, radius: 4))
            ctx.fillPath()

            if dayWidth >= 16 {
                GanttFastText.draw(
                    "\(c)",
                    font: c >= 3 ? boldFont : semiFont,
                    fontTag: c >= 3 ? 25 : 26,
                    color: c >= 3 ? .white : .labelColor,
                    colorTag: c >= 3 ? 7 : 1,
                    alignment: .center,
                    in: CGRect(x: x, y: 2, width: dayWidth, height: h - 4),
                    truncate: false,
                    appearance: appName,
                    in: ctx
                )
            }
        }
    }
}

// MARK: - Main 2D Gantt Canvas NSView (DirtyRect-Culled Grid + ALL Bars + Native Drag/Resize/Click/ContextMenu!)

private final class GanttCanvasNSView: NSView {
    override class var isCompatibleWithResponsiveScrolling: Bool { true }
    private enum CursorKind: Equatable { case arrow, openHand, resizeLR, pointingHand }

    var calendarCache: GanttWindowCalendarCache?
    var payload: GanttTimelineRenderPayload?
    var callbacks: GanttTimelineCallbacks?

    private static let outsidePillFont = NSFont.systemFont(ofSize: 12.5, weight: .medium)
    private static let extFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private static let permBadgeFont = NSFont.systemFont(ofSize: 11.5, weight: .bold)
    private static let permNameFont = NSFont.systemFont(ofSize: 13.5, weight: .bold)
    private static let permSinceFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
    private static let permTailFont = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
    private static let compactLargeFont = NSFont.systemFont(ofSize: 12.5, weight: .bold)
    private static let compactSmallFont = NSFont.systemFont(ofSize: 11.5, weight: .bold)
    private static let barTitleMedFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let barTitleLargeFont = NSFont.systemFont(ofSize: 14, weight: .semibold)
    private static let barDateFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
    private static let barEchoFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let arrowGlyphFont = NSFont.systemFont(ofSize: 11, weight: .bold)

    private let edgeWidth: CGFloat = 10
    private var trackingAreaRef: NSTrackingArea?
    private var currentCursor: CursorKind = .arrow
    private var hoveredKey: String?

    private var activeBar: GanttBarDrawModel?
    private var wasAlreadySelectedAtMouseDown = false
    private var didMoveBeyondThreshold = false
    private var dragMode: ScheduleDragMode = .move
    private var startScreenX: CGFloat = 0
    private var localDragRawDx: CGFloat = 0
    private var localDragDeltaDays: Int = 0
    private var pushedCursor = false

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func isAffectedByLocalDrag(_ item: ScheduleItem) -> Bool {
        guard didMoveBeyondThreshold, let dragged = activeBar?.item else { return false }
        if item.id == dragged.id { return true }
        return dragMode == .move &&
            item.tableKind == .newActivity &&
            item.groupID > 0 &&
            item.groupType.caseInsensitiveCompare("Loop") == .orderedSame &&
            dragged.tableKind == .newActivity &&
            dragged.groupID == item.groupID &&
            dragged.groupType.caseInsensitiveCompare("Loop") == .orderedSame
    }

    private func invalidateAffectedDragRows() {
        guard let payload, let dragged = activeBar?.item else { return }
        let rowStride = payload.rowHeight + 1
        let vis = visibleRect
        for (idx, lane) in payload.lanes.enumerated() {
            let matches = lane.bars.contains { bar in
                bar.item.id == dragged.id || (
                    dragMode == .move &&
                    bar.item.tableKind == .newActivity &&
                    bar.item.groupID > 0 &&
                    bar.item.groupType.caseInsensitiveCompare("Loop") == .orderedSame &&
                    dragged.tableKind == .newActivity &&
                    dragged.groupID == bar.item.groupID &&
                    dragged.groupType.caseInsensitiveCompare("Loop") == .orderedSame
                )
            }
            if matches {
                let rowRect = CGRect(x: vis.minX, y: CGFloat(idx) * rowStride - 2, width: vis.width, height: rowStride + 4)
                setNeedsDisplay(rowRect)
            }
        }
    }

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
            localDragRawDx = 0
            localDragDeltaDays = 0
            if !wasAlreadySelectedAtMouseDown {
                callbacks?.onSelect(bar.item.id, bar.occurrence.id)
            }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard activeBar != nil, let payload else { return }
        let dx = NSEvent.mouseLocation.x - startScreenX
        if !didMoveBeyondThreshold {
            guard abs(dx) >= 3 else { return }
            didMoveBeyondThreshold = true
            let cursor: NSCursor = dragMode == .move ? .closedHand : .resizeLeftRight
            cursor.push()
            pushedCursor = true
        }
        // Pure-AppKit 120Hz local preview: ZERO SwiftUI body rebuilds while dragging!
        localDragRawDx = dx
        localDragDeltaDays = Int((dx / max(1, payload.dayWidth)).rounded())
        invalidateAffectedDragRows()
    }

    override func mouseUp(with event: NSEvent) {
        guard let bar = activeBar else { return }
        let hadDrag = didMoveBeyondThreshold
        let mode = dragMode
        let finalDelta = localDragDeltaDays
        let wasSelected = wasAlreadySelectedAtMouseDown

        if pushedCursor {
            NSCursor.pop()
            pushedCursor = false
        }
        invalidateAffectedDragRows()
        activeBar = nil
        didMoveBeyondThreshold = false
        localDragRawDx = 0
        localDragDeltaDays = 0
        wasAlreadySelectedAtMouseDown = false

        if hadDrag {
            if finalDelta != 0 {
                callbacks?.onCommitDrag(bar.item, bar.occurrence, mode, finalDelta)
            }
        } else if wasSelected {
            // Clicking an already-selected bar without dragging toggles selection OFF!
            callbacks?.onDeselect()
        }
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

        // 1. Visible vertical grid (ONLY days inside dirtyRect, O(1) cached lookup!)
        let firstDay = max(0, Int(floor(dirtyRect.minX / dw)) - 1)
        let lastDay = min(payload.totalDays - 1, Int(ceil(dirtyRect.maxX / dw)) + 1)
        let dayMetas = calendarCache?.days

        let weekendFill = NSColor.secondaryLabelColor.withAlphaComponent(0.05)
        let holidayFill = NSColor.systemOrange.withAlphaComponent(0.07)
        let holidayDashColor = NSColor.systemOrange.withAlphaComponent(0.35)
        let monColor = NSColor.secondaryLabelColor.withAlphaComponent(0.18)
        let dayColor = NSColor.secondaryLabelColor.withAlphaComponent(0.07)
        let todayColor = NSColor.systemRed.withAlphaComponent(0.60)

        if firstDay <= lastDay, let dayMetas, dayMetas.count > lastDay {
            for i in firstDay...lastDay {
                let meta = dayMetas[i]
                let x = CGFloat(i) * dw
                if meta.isWeekend {
                    weekendFill.setFill()
                    ctx.fill(CGRect(x: x, y: dirtyRect.minY, width: dw, height: dirtyRect.height))
                }
                if meta.isMajorHoliday {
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
                if meta.isMonday {
                    monColor.setFill()
                    ctx.fill(CGRect(x: x, y: dirtyRect.minY, width: 1, height: dirtyRect.height))
                } else if dw >= 18 {
                    dayColor.setFill()
                    ctx.fill(CGRect(x: x, y: dirtyRect.minY, width: 0.5, height: dirtyRect.height))
                }
                if meta.isToday {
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
                    ctx.setFillColor(NSColor.secondaryLabelColor.withAlphaComponent(0.11).cgColor)
                    ctx.addPath(GanttFastText.roundedPath(pr, radius: pr.height * 0.5))
                    ctx.fillPath()
                    let prefix = pill.isBefore ? "◀ " : "▶ "
                    GanttFastText.draw(
                        prefix + pill.text,
                        font: Self.outsidePillFont,
                        fontTag: 30,
                        color: .secondaryLabelColor,
                        colorTag: 5,
                        alignment: .left,
                        in: CGRect(x: pr.minX + 10, y: pr.minY, width: max(0, pr.width - 20), height: pr.height),
                        truncate: true,
                        appearance: effectiveAppearance.name,
                        in: ctx
                    )
                }
            }

            // Draw non-selected bars first, then selected/dragged bars on top!
            var selectedBars: [GanttBarDrawModel] = []
            for bar in lane.bars {
                let dragged = isAffectedByLocalDrag(bar.item)
                if !dragged {
                    let r = bar.barRect.offsetBy(dx: 0, dy: rowY)
                    let er = bar.extRect?.offsetBy(dx: 0, dy: rowY)
                    let hitsDirty = r.insetBy(dx: -4, dy: -4).intersects(dirtyRect) || (er?.intersects(dirtyRect) ?? false)
                    guard hitsDirty else { continue }
                }
                if bar.isExactSelected || dragged {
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
        let isDraggingThis = isAffectedByLocalDrag(bar.item)
        let dw = payload?.dayWidth ?? 28
        var rect = bar.barRect.offsetBy(dx: 0, dy: rowY)
        var effectiveExtRect = bar.extRect?.offsetBy(dx: 0, dy: rowY)
        var liveDateRange = bar.dateRangeLabel

        if isDraggingThis {
            let snappedDx = CGFloat(localDragDeltaDays) * dw
            // Draw crisp snapped day-grid destination ghost so user sees exact landing slot while dragging smoothly!
            var snappedRect = rect
            switch dragMode {
            case .move:
                snappedRect.origin.x += snappedDx
                rect.origin.x += localDragRawDx
                if var er = effectiveExtRect {
                    er.origin.x += localDragRawDx
                    effectiveExtRect = er
                }
                let ns = bar.previewStart.addingDays(localDragDeltaDays)
                let ne = bar.previewEnd.addingDays(localDragDeltaDays)
                liveDateRange = "\(ns.displayMD)~\(ne.displayMD)"
            case .resizeStart:
                let clampedDelta = min(localDragDeltaDays, bar.previewDur - 1)
                let maxShrinkPx = max(0, rect.width - max(12, dw - 2))
                let clampedPx = min(localDragRawDx, maxShrinkPx)
                snappedRect.origin.x += CGFloat(clampedDelta) * dw
                snappedRect.size.width = max(dw - 2, snappedRect.size.width - CGFloat(clampedDelta) * dw)
                rect.origin.x += clampedPx
                rect.size.width = max(12, rect.size.width - clampedPx)
                let ns = bar.previewStart.addingDays(clampedDelta)
                liveDateRange = "\(ns.displayMD)~\(bar.previewEnd.displayMD)"
            case .resizeEnd:
                let newDur = max(1, bar.previewDur + localDragDeltaDays)
                let deltaD = newDur - bar.previewDur
                snappedRect.size.width = max(dw - 2, snappedRect.size.width + CGFloat(deltaD) * dw)
                rect.size.width = max(12, rect.size.width + localDragRawDx)
                if var er = effectiveExtRect {
                    er.origin.x = rect.maxX + 2
                    effectiveExtRect = er
                }
                let ne = bar.previewStart.addingDays(newDur - 1)
                liveDateRange = "\(bar.previewStart.displayMD)~\(ne.displayMD)"
            }
            // Subtle landing slot outline at snapped day boundaries
            if abs(localDragRawDx - snappedDx) > 1.5 || localDragDeltaDays != 0 {
                ctx.saveGState()
                let ghostPath = CGPath(roundedRect: snappedRect, cornerWidth: 6, cornerHeight: 6, transform: nil)
                ctx.setFillColor(NSColor.controlAccentColor.withAlphaComponent(0.10).cgColor)
                ctx.addPath(ghostPath)
                ctx.fillPath()
                ctx.setStrokeColor(NSColor.controlAccentColor.withAlphaComponent(0.55).cgColor)
                ctx.setLineWidth(1.2)
                ctx.setLineDash(phase: 0, lengths: [4, 3])
                ctx.addPath(ghostPath)
                ctx.strokePath()
                ctx.restoreGState()
            }
        }

        // 1. Extend tail
        let appName = effectiveAppearance.name
        if let extRect = effectiveExtRect {
            let extPath = GanttFastText.roundedPath(extRect, radius: 6)
            ctx.setFillColor(bar.nsColor.withAlphaComponent(0.18).cgColor)
            ctx.addPath(extPath)
            ctx.fillPath()
            ctx.saveGState()
            ctx.setStrokeColor(bar.nsColor.withAlphaComponent(0.50).cgColor)
            ctx.setLineWidth(1)
            ctx.setLineDash(phase: 0, lengths: [3, 2])
            ctx.addPath(extPath)
            ctx.strokePath()
            ctx.restoreGState()
            if extRect.width >= 28 {
                GanttFastText.draw(
                    "+\(bar.extDays)d",
                    font: Self.extFont,
                    fontTag: 31,
                    color: bar.nsColor,
                    colorTag: GanttFastText.colorTag(bar.nsColor),
                    alignment: .center,
                    in: extRect,
                    truncate: false,
                    appearance: appName,
                    in: ctx
                )
            }
        }

        let cornerR: CGFloat = (bar.clippedLeft || bar.clippedRight || bar.item.isPermanent) ? 4 : 7
        let barCGPath = GanttFastText.roundedPath(rect, radius: cornerR)

        ctx.saveGState()
        if bar.isDimmed {
            ctx.setAlpha(0.72)
        }

        if bar.item.isPermanent {
            // Permanent / Always-On sleek translucent dashed ribbon (switches to vivid orange tint when modified!)
            let permColor: NSColor = bar.isModified ? NSColor.systemOrange : bar.nsColor
            let permColorTag = GanttFastText.colorTag(permColor)
            ctx.setFillColor(permColor.withAlphaComponent(bar.isExactSelected ? 0.26 : (bar.isModified ? 0.20 : 0.13)).cgColor)
            ctx.addPath(barCGPath)
            ctx.fillPath()

            ctx.saveGState()
            if bar.isExactSelected {
                ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
                ctx.setLineWidth(2.2)
            } else if bar.isModified {
                ctx.setStrokeColor(NSColor.systemOrange.cgColor)
                ctx.setLineWidth(2.0)
                ctx.setLineDash(phase: 0, lengths: [6, 3])
            } else {
                ctx.setStrokeColor(bar.nsColor.withAlphaComponent(0.65).cgColor)
                ctx.setLineWidth(1.4)
                ctx.setLineDash(phase: 0, lengths: [6, 4])
            }
            ctx.addPath(barCGPath)
            ctx.strokePath()
            ctx.restoreGState()

            if !bar.clippedLeft {
                ctx.setFillColor(permColor.cgColor)
                ctx.addPath(GanttFastText.roundedPath(CGRect(x: rect.minX, y: rect.minY, width: 6, height: rect.height), radius: 3))
                ctx.fillPath()
            }

            // Clipped repeating legible pills across long ribbons
            ctx.saveGState()
            ctx.clip(to: rect.insetBy(dx: 2, dy: 0))

            let tileStep: CGFloat = 460
            let tileCount = max(1, Int(rect.width / tileStep))
            let effectiveStart = isDraggingThis ? bar.previewStart.addingDays(localDragDeltaDays) : bar.previewStart

            for idx in 0..<tileCount {
                var cx = rect.minX + CGFloat(idx) * tileStep + (idx == 0 ? (bar.clippedLeft ? 10 : 14) : 16)
                if idx == 0 && bar.clippedLeft {
                    GanttFastText.draw("◀", font: Self.permBadgeFont, fontTag: 32, color: permColor, colorTag: permColorTag, alignment: .left, in: CGRect(x: cx, y: rect.minY, width: 14, height: rect.height), truncate: false, appearance: appName, in: ctx)
                    cx += 14
                }
                let badgeRect = CGRect(x: cx, y: rect.midY - 10, width: 54, height: 20)
                ctx.setFillColor(permColor.cgColor)
                ctx.addPath(GanttFastText.roundedPath(badgeRect, radius: 10))
                ctx.fillPath()
                GanttFastText.draw("∞ 常驻", font: Self.permBadgeFont, fontTag: 32, color: .white, colorTag: 7, alignment: .center, in: badgeRect, truncate: false, appearance: appName, in: ctx)
                cx += 60

                let nw = GanttFastText.measureWidth(bar.item.name, font: Self.permNameFont, fontTag: 33, color: .labelColor, colorTag: 1, appearance: appName)
                GanttFastText.draw(bar.item.name, font: Self.permNameFont, fontTag: 33, color: .labelColor, colorTag: 1, alignment: .left, in: CGRect(x: cx, y: rect.minY, width: nw + 2, height: rect.height), truncate: false, appearance: appName, in: ctx)
                cx += nw + 8

                if rect.width >= 240 {
                    let sinceText = "自 \(effectiveStart.displayYMD) 起"
                    GanttFastText.draw(sinceText, font: Self.permSinceFont, fontTag: 34, color: .secondaryLabelColor, colorTag: 5, alignment: .left, in: CGRect(x: cx, y: rect.minY, width: 140, height: rect.height), truncate: false, appearance: appName, in: ctx)
                }
            }
            if rect.width >= 190 {
                let tailStr = "持续开启 → ∞"
                let tw = GanttFastText.measureWidth(tailStr, font: Self.permTailFont, fontTag: 35, color: permColor, colorTag: permColorTag, appearance: appName)
                GanttFastText.draw(tailStr, font: Self.permTailFont, fontTag: 35, color: permColor, colorTag: permColorTag, alignment: .left, in: CGRect(x: rect.maxX - 10 - tw, y: rect.minY, width: tw + 2, height: rect.height), truncate: false, appearance: appName, in: ctx)
            }
            ctx.restoreGState()
        } else {
            // Unified finite bar (CardSeason, BattlePass, NewActivity, Seasonal, Recurring AND Weekly!)
            if bar.isExactSelected {
                let outerPath = GanttFastText.roundedPath(rect.insetBy(dx: -1.5, dy: -1.5), radius: cornerR + 1.5)
                ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
                ctx.setLineWidth(2.2)
                ctx.addPath(outerPath)
                ctx.strokePath()
            }

            let alpha: CGFloat
            if bar.item.isDisabled { alpha = 0.38 }
            else if bar.isExactSelected { alpha = 1.0 }
            else if bar.isModified { alpha = 0.96 }
            else if bar.item.laneGroup == .weekly || bar.occurrence.isPrimary || bar.item.isOneShot { alpha = 0.90 }
            else { alpha = 0.78 }

            // Modified (unsaved) bars switch to a clearly distinct vivid amber-orange color + subtle diagonal sheen
            let modifiedFillColor = NSColor(calibratedRed: 0.96, green: 0.44, blue: 0.06, alpha: alpha)
            let baseFill: NSColor
            if bar.item.isDisabled {
                baseFill = NSColor.secondaryLabelColor.withAlphaComponent(alpha)
            } else if bar.isModified {
                baseFill = modifiedFillColor
            } else {
                baseFill = bar.nsColor.withAlphaComponent(alpha)
            }
            ctx.setFillColor(baseFill.cgColor)
            ctx.addPath(barCGPath)
            ctx.fillPath()

            // Crisp subtle diagonal stripes on modified bars
            if bar.isModified {
                ctx.saveGState()
                ctx.addPath(barCGPath)
                ctx.clip()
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

            ctx.saveGState()
            if bar.isExactSelected {
                ctx.setStrokeColor(NSColor.white.cgColor)
                ctx.setLineWidth(2.2)
            } else if bar.isSecondarySameItem {
                ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.80).cgColor)
                ctx.setLineWidth(1.5)
                ctx.setLineDash(phase: 0, lengths: [4, 3])
            } else if bar.isModified {
                ctx.setStrokeColor(NSColor(calibratedRed: 1.0, green: 0.86, blue: 0.25, alpha: 1).cgColor)
                ctx.setLineWidth(2.0)
            } else {
                ctx.setStrokeColor(NSColor.black.withAlphaComponent(0.14).cgColor)
                ctx.setLineWidth(1)
            }
            ctx.addPath(barCGPath)
            ctx.strokePath()
            ctx.restoreGState()

            // Resize grip capsules when selected
            if bar.isExactSelected && rect.width >= 28 {
                ctx.setFillColor(NSColor.white.withAlphaComponent(0.92).cgColor)
                if bar.canResizeLeft {
                    ctx.addPath(GanttFastText.roundedPath(CGRect(x: rect.minX + 3.5, y: rect.midY - 7, width: 3, height: 14), radius: 1.5))
                    ctx.fillPath()
                }
                if bar.canResizeRight {
                    ctx.addPath(GanttFastText.roundedPath(CGRect(x: rect.maxX - 6.5, y: rect.midY - 7, width: 3, height: 14), radius: 1.5))
                    ctx.fillPath()
                }
            }

            // Adaptive clipped label via CoreText CTLine cache
            ctx.saveGState()
            ctx.clip(to: rect.insetBy(dx: 1.5, dy: 0))
            if rect.width < 44 {
                let useLargeCompact = rect.width >= 24
                GanttFastText.draw(
                    bar.compactLabel,
                    font: useLargeCompact ? Self.compactLargeFont : Self.compactSmallFont,
                    fontTag: useLargeCompact ? 36 : 37,
                    color: .white,
                    colorTag: 7,
                    alignment: .center,
                    in: CGRect(x: rect.minX + 1, y: rect.minY, width: rect.width - 2, height: rect.height),
                    truncate: false,
                    appearance: appName,
                    in: ctx
                )
            } else {
                let hPad: CGFloat = rect.width < 88 ? 5 : 9
                var cx = rect.minX + hPad
                let rightReserve: CGFloat = bar.clippedRight ? 18 : 6
                let white90 = NSColor.white.withAlphaComponent(0.9)

                if bar.clippedLeft {
                    GanttFastText.draw("◀", font: Self.arrowGlyphFont, fontTag: 42, color: white90, colorTag: 8, alignment: .left, in: CGRect(x: cx, y: rect.minY, width: 14, height: rect.height), truncate: false, appearance: appName, in: ctx)
                    cx += 14
                }

                let useMedTitle = rect.width < 88
                let titleFont = useMedTitle ? Self.barTitleMedFont : Self.barTitleLargeFont
                let titleTag: UInt16 = useMedTitle ? 38 : 39
                let maxTitleW = max(12, rect.maxX - rightReserve - cx)
                let naturalTitleW = GanttFastText.measureWidth(bar.fullLabel, font: titleFont, fontTag: titleTag, color: .white, colorTag: 7, appearance: appName)
                let drawTitleW = min(maxTitleW, naturalTitleW + 2)
                GanttFastText.draw(
                    bar.fullLabel,
                    font: titleFont,
                    fontTag: titleTag,
                    color: .white,
                    colorTag: 7,
                    alignment: .left,
                    in: CGRect(x: cx, y: rect.minY, width: drawTitleW, height: rect.height),
                    truncate: true,
                    appearance: appName,
                    in: ctx
                )
                cx += drawTitleW + 6

                if rect.width >= 165 || isDraggingThis {
                    let white94 = NSColor.white.withAlphaComponent(0.94)
                    let dw = GanttFastText.measureWidth(liveDateRange, font: Self.barDateFont, fontTag: 40, color: white94, colorTag: 9, appearance: appName)
                    if cx + dw <= rect.maxX - rightReserve - 4 {
                        GanttFastText.draw(liveDateRange, font: Self.barDateFont, fontTag: 40, color: white94, colorTag: 9, alignment: .left, in: CGRect(x: cx, y: rect.minY, width: dw + 2, height: rect.height), truncate: false, appearance: appName, in: ctx)
                    }
                }

                if rect.width >= 620 {
                    let white85 = NSColor.white.withAlphaComponent(0.85)
                    let ew = GanttFastText.measureWidth(bar.fullLabel, font: Self.barEchoFont, fontTag: 41, color: white85, colorTag: 10, appearance: appName)
                    GanttFastText.draw(bar.fullLabel, font: Self.barEchoFont, fontTag: 41, color: white85, colorTag: 10, alignment: .left, in: CGRect(x: rect.maxX - rightReserve - ew - 4, y: rect.minY, width: ew + 2, height: rect.height), truncate: false, appearance: appName, in: ctx)
                }

                if bar.clippedRight {
                    GanttFastText.draw("▶", font: Self.arrowGlyphFont, fontTag: 42, color: white90, colorTag: 8, alignment: .left, in: CGRect(x: rect.maxX - 16, y: rect.minY, width: 14, height: rect.height), truncate: false, appearance: appName, in: ctx)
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
