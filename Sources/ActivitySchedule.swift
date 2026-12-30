import Foundation

// MARK: - Calendar Day Value (UTC-pure, zero timezone drift)

struct ScheduleDay: Hashable, Comparable, Codable, Sendable {
    let daysSinceEpoch: Int // days since 1970-01-01 UTC

    /// Pure integer Gregorian conversion (Howard Hinnant's algorithm) — O(1), zero Calendar locks/allocations.
    private static func daysFromCivil(year y: Int, month m: Int, day d: Int) -> Int {
        let yr = y - (m <= 2 ? 1 : 0)
        let era = (yr >= 0 ? yr : yr - 399) / 400
        let yoe = yr - era * 400
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func civilFromDays(_ z: Int) -> (year: Int, month: Int, day: Int) {
        let zShift = z + 719_468
        let era = (zShift >= 0 ? zShift : zShift - 146_096) / 146_097
        let doe = zShift - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let yr = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp + (mp < 10 ? 3 : -9)
        return (yr + (m <= 2 ? 1 : 0), m, d)
    }

    init(daysSinceEpoch: Int) {
        self.daysSinceEpoch = daysSinceEpoch
    }

    init?(year: Int, month: Int, day: Int) {
        guard (1...9999).contains(year), (1...12).contains(month), (1...31).contains(day) else { return nil }
        let days = Self.daysFromCivil(year: year, month: month, day: day)
        let check = Self.civilFromDays(days)
        guard check.year == year, check.month == month, check.day == day else { return nil }
        self.daysSinceEpoch = days
    }

    init(date: Date, timeZone: TimeZone = .current) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month, .day], from: date)
        self = ScheduleDay(year: c.year ?? 2026, month: c.month ?? 1, day: c.day ?? 1) ?? ScheduleDay(daysSinceEpoch: 0)
    }

    static var today: ScheduleDay {
        ScheduleDay(date: Date(), timeZone: .current)
    }

    var utcDate: Date {
        Date(timeIntervalSince1970: TimeInterval(daysSinceEpoch * 86_400 + 43_200))
    }

    var localDate: Date {
        let c = components
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        return cal.date(from: DateComponents(year: c.year, month: c.month, day: c.day, hour: 12)) ?? utcDate
    }

    var components: (year: Int, month: Int, day: Int) {
        Self.civilFromDays(daysSinceEpoch)
    }

    var year: Int { components.year }
    var month: Int { components.month }
    var day: Int { components.day }

    /// 1 = 周一 ... 7 = 周日 (1970-01-01 was Thursday = 4; pure integer O(1))
    var isoWeekday: Int {
        ((daysSinceEpoch + 3) % 7 + 7) % 7 + 1
    }

    var weekdayShortZH: String {
        switch isoWeekday {
        case 1: return "一"
        case 2: return "二"
        case 3: return "三"
        case 4: return "四"
        case 5: return "五"
        case 6: return "六"
        default: return "日"
        }
    }

    var isWeekend: Bool { isoWeekday >= 6 }
    var isDisabledSentinel: Bool { year >= 2999 }

    func addingDays(_ delta: Int) -> ScheduleDay {
        ScheduleDay(daysSinceEpoch: daysSinceEpoch + delta)
    }

    func days(until other: ScheduleDay) -> Int {
        other.daysSinceEpoch - daysSinceEpoch
    }

    static func < (lhs: ScheduleDay, rhs: ScheduleDay) -> Bool {
        lhs.daysSinceEpoch < rhs.daysSinceEpoch
    }

    enum DateFormatStyle: String, Codable, Sendable {
        case commaYMD // "2026,7,13"
        case dashYMD  // "2026-7-13"
    }

    func formatted(_ style: DateFormatStyle) -> String {
        let c = components
        switch style {
        case .commaYMD: return "\(c.year),\(c.month),\(c.day)"
        case .dashYMD: return "\(c.year)-\(c.month)-\(c.day)"
        }
    }

    var displayYMD: String {
        let c = components
        return String(format: "%04d-%02d-%02d", c.year, c.month, c.day)
    }

    var displayMD: String {
        let c = components
        return "\(c.month)/\(c.day)"
    }

    static func parse(_ raw: String) -> ScheduleDay? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let serial = Double(trimmed), serial > 20_000, serial < 400_000 {
            let days = Int(floor(serial)) - 25_569
            return ScheduleDay(daysSinceEpoch: days)
        }
        let dateToken = trimmed.split(whereSeparator: { $0 == " " || $0 == "T" }).first.map(String.init) ?? trimmed
        let parts = dateToken.split(whereSeparator: { $0 == "," || $0 == "-" || $0 == "/" || $0 == "." })
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count >= 3 else { return nil }
        return ScheduleDay(year: parts[0], month: parts[1], day: parts[2])
    }
}

// MARK: - US Holiday Calendar (Exact Fixed + Nth-Weekday + Easter Computus)

struct USHoliday: Identifiable, Hashable, Sendable {
    let day: ScheduleDay
    let shortNameZH: String
    let fullName: String
    let isMajor: Bool // Core commercial/gaming promotion nodes (Valentine's, Easter, Mother's, July 4, Halloween, Black Friday, Christmas...)

    var id: String { "\(day.daysSinceEpoch)-\(shortNameZH)" }
}

enum USHolidayCalendar {
    static func holidays(in range: ClosedRange<ScheduleDay>) -> [USHoliday] {
        let startYear = max(2000, range.lowerBound.year)
        let endYear = min(2100, range.upperBound.year)
        guard startYear <= endYear else { return [] }
        var out: [USHoliday] = []
        for y in startYear...endYear {
            out.append(contentsOf: holidays(forYear: y))
        }
        return out
            .filter { range.contains($0.day) }
            .sorted { lhs, rhs in
                if lhs.day != rhs.day { return lhs.day < rhs.day }
                return lhs.isMajor && !rhs.isMajor
            }
    }

    static func holidays(forYear year: Int) -> [USHoliday] {
        var list: [USHoliday] = []
        func addFixed(_ m: Int, _ d: Int, _ short: String, _ full: String, major: Bool) {
            if let day = ScheduleDay(year: year, month: m, day: d) {
                list.append(USHoliday(day: day, shortNameZH: short, fullName: full, isMajor: major))
            }
        }
        func nthWeekday(month: Int, isoWeekday: Int, nth: Int) -> ScheduleDay? {
            guard let first = ScheduleDay(year: year, month: month, day: 1) else { return nil }
            let offset = (isoWeekday - first.isoWeekday + 7) % 7
            return first.addingDays(offset + (nth - 1) * 7)
        }
        func lastWeekday(month: Int, isoWeekday: Int) -> ScheduleDay? {
            let nextMonthFirst = month == 12
                ? ScheduleDay(year: year + 1, month: 1, day: 1)
                : ScheduleDay(year: year, month: month + 1, day: 1)
            guard let last = nextMonthFirst?.addingDays(-1) else { return nil }
            let back = (last.isoWeekday - isoWeekday + 7) % 7
            return last.addingDays(-back)
        }
        func easterSunday(year y: Int) -> ScheduleDay? {
            // Anonymous Gregorian algorithm (Meeus/Jones/Butcher)
            let a = y % 19
            let b = y / 100
            let c = y % 100
            let d = b / 4
            let e = b % 4
            let f = (b + 8) / 25
            let g = (b - f + 1) / 3
            let h = (19 * a + b - d - g + 15) % 30
            let i = c / 4
            let k = c % 4
            let l = (32 + 2 * e + 2 * i - h - k) % 7
            let m = (a + 11 * h + 22 * l) / 451
            let month = (h + l - 7 * m + 114) / 31
            let day = ((h + l - 7 * m + 114) % 31) + 1
            return ScheduleDay(year: y, month: month, day: day)
        }

        // Fixed US & LiveOps Holidays
        addFixed(1, 1, "元旦", "元旦 New Year's Day", major: true)
        addFixed(2, 2, "土拨鼠日", "土拨鼠日 Groundhog Day", major: false)
        addFixed(2, 14, "情人节", "情人节 Valentine's Day", major: true)
        addFixed(3, 17, "圣帕节", "圣帕特里克节 St. Patrick's Day", major: true)
        addFixed(4, 1, "愚人节", "愚人节 April Fools' Day", major: false)
        addFixed(4, 22, "地球日", "地球日 Earth Day", major: false)
        addFixed(5, 5, "五月五日", "五月五日节 Cinco de Mayo", major: false)
        addFixed(6, 19, "六月节", "六月节 Juneteenth", major: false)
        addFixed(7, 4, "独立日", "美国独立日 Independence Day", major: true)
        addFixed(10, 31, "万圣节", "万圣节 Halloween", major: true)
        addFixed(11, 11, "老兵节", "老兵节 Veterans Day", major: false)
        addFixed(12, 24, "平安夜", "平安夜 Christmas Eve", major: false)
        addFixed(12, 25, "圣诞节", "圣诞节 Christmas Day", major: true)
        addFixed(12, 31, "跨年夜", "跨年夜 New Year's Eve", major: false)

        // Floating US Holidays
        if let d = nthWeekday(month: 1, isoWeekday: 1, nth: 3) {
            list.append(USHoliday(day: d, shortNameZH: "MLK日", fullName: "马丁·路德·金纪念日 MLK Day", isMajor: false))
        }
        if let d = nthWeekday(month: 2, isoWeekday: 1, nth: 3) {
            list.append(USHoliday(day: d, shortNameZH: "总统日", fullName: "总统日 Presidents' Day（3天长假）", isMajor: true))
        }
        if let d = easterSunday(year: year) {
            list.append(USHoliday(day: d, shortNameZH: "复活节", fullName: "复活节 Easter Sunday", isMajor: true))
        }
        if let d = nthWeekday(month: 5, isoWeekday: 7, nth: 2) {
            list.append(USHoliday(day: d, shortNameZH: "母亲节", fullName: "母亲节 Mother's Day", isMajor: true))
        }
        if let d = lastWeekday(month: 5, isoWeekday: 1) {
            list.append(USHoliday(day: d, shortNameZH: "阵亡纪念", fullName: "阵亡将士纪念日 Memorial Day（3天长假）", isMajor: true))
        }
        if let d = nthWeekday(month: 6, isoWeekday: 7, nth: 3) {
            list.append(USHoliday(day: d, shortNameZH: "父亲节", fullName: "父亲节 Father's Day", isMajor: false))
        }
        if let d = nthWeekday(month: 9, isoWeekday: 1, nth: 1) {
            list.append(USHoliday(day: d, shortNameZH: "劳动节", fullName: "美国劳动节 Labor Day（3天长假）", isMajor: true))
        }
        if let d = nthWeekday(month: 10, isoWeekday: 1, nth: 2) {
            list.append(USHoliday(day: d, shortNameZH: "哥伦布日", fullName: "哥伦布日 Columbus Day", isMajor: false))
        }
        if let tg = nthWeekday(month: 11, isoWeekday: 4, nth: 4) {
            list.append(USHoliday(day: tg, shortNameZH: "感恩节", fullName: "感恩节 Thanksgiving", isMajor: true))
            list.append(USHoliday(day: tg.addingDays(1), shortNameZH: "黑五", fullName: "黑色星期五 Black Friday", isMajor: true))
            list.append(USHoliday(day: tg.addingDays(4), shortNameZH: "网一", fullName: "网购星期一 Cyber Monday", isMajor: true))
        }
        return list
    }
}

// MARK: - Schedule Project Layout & Discovery

enum ActivityScheduleVariant: String, CaseIterable, Identifiable, Sendable {
    case main
    case iaa

    var id: String { rawValue }
    var displayName: String { self == .main ? "主表 (IAP)" : "IAA 变体" }
}

enum ActivityScheduleTableKind: String, CaseIterable, Identifiable, Hashable, Sendable {
    case cardSeason
    case battlePass
    case newActivity
    case oldActivity

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .cardSeason: return "卡牌赛季表"
        case .battlePass: return "BattlePass 表"
        case .newActivity: return "新活动表 (TbActivity)"
        case .oldActivity: return "活动表 (TbOldActivity)"
        }
    }

    var shortBadge: String {
        switch self {
        case .cardSeason: return "卡牌"
        case .battlePass: return "BP"
        case .newActivity: return "新活动"
        case .oldActivity: return "活动"
        }
    }

    var dateStyle: ScheduleDay.DateFormatStyle {
        self == .battlePass ? .dashYMD : .commaYMD
    }
}

struct ActivityScheduleTableFile: Hashable, Sendable {
    let kind: ActivityScheduleTableKind
    let fileURL: URL
    let relativePath: String
}

struct ActivityScheduleLayout: Hashable, Sendable {
    let projectRootURL: URL
    let dataRootURL: URL
    let mainTables: [ActivityScheduleTableKind: ActivityScheduleTableFile]
    let iaaTables: [ActivityScheduleTableKind: ActivityScheduleTableFile]

    var availableVariants: [ActivityScheduleVariant] {
        var result: [ActivityScheduleVariant] = []
        if !mainTables.isEmpty { result.append(.main) }
        if !iaaTables.isEmpty { result.append(.iaa) }
        return result
    }

    func tables(for variant: ActivityScheduleVariant) -> [ActivityScheduleTableKind: ActivityScheduleTableFile] {
        switch variant {
        case .main: return mainTables
        case .iaa:
            var merged = iaaTables
            if merged[.battlePass] == nil, let bp = mainTables[.battlePass] {
                merged[.battlePass] = bp
            }
            return merged
        }
    }
}

enum ActivityScheduleResolver {
    private static let mainCandidates: [(ActivityScheduleTableKind, [String])] = [
        (.oldActivity, ["TbOldActivity.xlsx"]),
        (.newActivity, ["TbActivity.xlsx"]),
        (.battlePass, ["TbBattlePass.xlsx"]),
        (.cardSeason, ["TbCollectionCardSeason.xlsx"]),
    ]

    private static let iaaCandidates: [(ActivityScheduleTableKind, [String])] = [
        (.oldActivity, ["IAA/TbOldActivity_IAA.xlsx", "TbOldActivity_IAA.xlsx"]),
        (.newActivity, ["IAA/TbActivity_IAA.xlsx", "TbActivity_IAA.xlsx"]),
        (.battlePass, ["IAA/TbBattlePass_IAA.xlsx", "TbBattlePass_IAA.xlsx"]),
        (.cardSeason, ["IAA/TbCollectionCardSeason_IAA.xlsx", "TbCollectionCardSeason_IAA.xlsx"]),
    ]

    static func resolve(_ project: ExportProject?) -> ActivityScheduleLayout? {
        guard let project else { return nil }
        return resolve(projectRootURL: project.rootURL, dataRootURL: project.dataRootURL)
    }

    static func resolve(projectRootURL: URL, dataRootURL: URL) -> ActivityScheduleLayout? {
        let manager = FileManager.default
        var mainMap: [ActivityScheduleTableKind: ActivityScheduleTableFile] = [:]
        var iaaMap: [ActivityScheduleTableKind: ActivityScheduleTableFile] = [:]

        func locate(_ kind: ActivityScheduleTableKind, _ candidates: [String]) -> ActivityScheduleTableFile? {
            for rel in candidates {
                let url = dataRootURL.appendingPathComponent(rel, isDirectory: false).standardizedFileURL
                if manager.isReadableFile(atPath: url.path) {
                    return ActivityScheduleTableFile(kind: kind, fileURL: url, relativePath: rel)
                }
            }
            return nil
        }

        for (kind, names) in mainCandidates {
            if let found = locate(kind, names) { mainMap[kind] = found }
        }
        for (kind, names) in iaaCandidates {
            if let found = locate(kind, names) { iaaMap[kind] = found }
        }

        guard !mainMap.isEmpty || !iaaMap.isEmpty else { return nil }
        return ActivityScheduleLayout(
            projectRootURL: projectRootURL.standardizedFileURL,
            dataRootURL: dataRootURL.standardizedFileURL,
            mainTables: mainMap,
            iaaTables: iaaMap
        )
    }
}

// MARK: - Persistent Local Preferences (Custom Row Order & Shielded Rows, Never Modifies Excel IDs)

struct ScheduleViewPreferences: Codable, Equatable, Sendable {
    var customLaneOrder: [String] = []   // Ordered stable laneKeys
    var shieldedKeys: Set<String> = []   // Manually hidden stable itemKeys

    private static func storageKey(projectPath: String, variant: ActivityScheduleVariant) -> String {
        "activitySchedulePrefs::\(projectPath)::\(variant.rawValue)"
    }

    static func load(projectPath: String, variant: ActivityScheduleVariant, defaults: UserDefaults = .standard) -> Self {
        let key = storageKey(projectPath: projectPath, variant: variant)
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(Self.self, from: data) else {
            return Self()
        }
        return decoded
    }

    func save(projectPath: String, variant: ActivityScheduleVariant, defaults: UserDefaults = .standard) {
        let key = Self.storageKey(projectPath: projectPath, variant: variant)
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: key)
        }
    }
}

// MARK: - Schedule Domain Model

enum ScheduleLaneGroup: String, CaseIterable, Identifiable, Sendable {
    case cardSeason
    case battlePass
    case newActivity
    case seasonal
    case recurring
    case permanent
    case weekly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cardSeason: return "卡牌赛季"
        case .battlePass: return "BattlePass"
        case .newActivity: return "新框架活动"
        case .seasonal: return "季节 / 一次性活动"
        case .recurring: return "周期循环活动"
        case .permanent: return "常驻持续活动"
        case .weekly: return "周循环短活动"
        }
    }
}

struct ScheduleItem: Identifiable, Equatable, Hashable, Sendable {
    let id: UUID
    let tableKind: ActivityScheduleTableKind
    var sourceRowIndex: Int?
    var configID: String
    var name: String
    var activityType: String
    var windowGroupName: String
    var startDay: ScheduleDay?
    var endDay: ScheduleDay?
    var durationDays: Int
    var cdDays: Int
    var extendDays: Int
    var startWeekdays: [Int]
    var groupID: Int
    var groupOrder: Int
    var groupType: String
    var startLevel: Int
    var forbidden: Bool
    var extraFields: [String: String]
    var clonedRowCells: [Int: String]
    var isDeleted: Bool

    /// Stable key used for local custom row ordering & shielding across reloads
    var stableKey: String { "\(tableKind.rawValue):\(configID)" }

    /// Explicitly disabled in table (`Forbidden`, `StartLevel >= 99999`, or `StartDateTime >= 2999`)
    var isDisabled: Bool {
        if forbidden { return true }
        if startLevel >= 99_999 { return true }
        if let startDay, startDay.isDisabledSentinel { return true }
        return false
    }

    /// Retired / already ended:
    /// - Explicitly disabled (`Forbidden`, `StartLevel >= 99999`, `StartDateTime >= 2999`)
    /// - Explicit `EndDateTime < referenceDay` (e.g. old Cube1/Cube2/Pet ended 2026-07-12)
    /// - One-shot non-permanent activity whose `primaryEndDay + extendDays < referenceDay` (e.g. past 2025/2026 seasonal events!)
    func isRetired(asOf referenceDay: ScheduleDay = ScheduleDay.today) -> Bool {
        if isDisabled { return true }
        if tableKind == .oldActivity || tableKind == .newActivity {
            if let end = endDay, !end.isDisabledSentinel, end < referenceDay {
                return true
            }
            if isOneShot && !isPermanent, let end = primaryEndDay {
                let effectiveEnd = end.addingDays(max(0, extendDays))
                if effectiveEnd < referenceDay {
                    return true
                }
            }
        }
        return false
    }

    /// Human-readable reason for retired status in Shield Manager
    func retiredStatusLabel(asOf referenceDay: ScheduleDay = ScheduleDay.today) -> String? {
        if isDisabled { return "已停用" }
        if tableKind == .oldActivity || tableKind == .newActivity {
            if let end = endDay, !end.isDisabledSentinel, end < referenceDay {
                return "已止 \(end.displayMD)"
            }
            if isOneShot && !isPermanent, let end = primaryEndDay {
                let effectiveEnd = end.addingDays(max(0, extendDays))
                if effectiveEnd < referenceDay {
                    return "已结束 \(end.displayMD)"
                }
            }
        }
        return nil
    }

    /// Long-running / always-on activity (e.g. Duration >= 365 days such as 99999h LuckySpin, or one-shot with EndDateTime >= 2050)
    var isPermanent: Bool {
        guard tableKind == .oldActivity || tableKind == .newActivity else { return false }
        guard startWeekdays.isEmpty else { return false }
        if durationDays >= 365 { return true }
        let singleRun = (tableKind == .oldActivity && (cdDays >= 9_999 || cdDays <= 0))
            || (tableKind == .newActivity && groupType.caseInsensitiveCompare("Loop") != .orderedSame && cdDays <= 0)
        if singleRun, let end = endDay, !end.isDisabledSentinel, end.year >= 2050 {
            return true
        }
        return false
    }

    var isOneShot: Bool {
        if isPermanent { return true }
        switch tableKind {
        case .cardSeason, .battlePass:
            return true
        case .oldActivity:
            if !startWeekdays.isEmpty { return false }
            return cdDays >= 9_999 || cdDays <= 0
        case .newActivity:
            return groupType.caseInsensitiveCompare("Loop") != .orderedSame && cdDays <= 0
        }
    }

    var laneGroup: ScheduleLaneGroup {
        if isPermanent { return .permanent }
        switch tableKind {
        case .cardSeason: return .cardSeason
        case .battlePass: return .battlePass
        case .newActivity: return .newActivity
        case .oldActivity:
            if !startWeekdays.isEmpty { return .weekly }
            if cdDays >= 9_999 || cdDays <= 0 { return .seasonal }
            return .recurring
        }
    }

    var primaryEndDay: ScheduleDay? {
        guard let startDay else { return nil }
        switch tableKind {
        case .cardSeason, .battlePass:
            if let endDay, endDay >= startDay { return endDay }
            return startDay.addingDays(max(1, durationDays) - 1)
        case .oldActivity, .newActivity:
            if isPermanent {
                if let endDay, !endDay.isDisabledSentinel, endDay >= startDay {
                    return endDay
                }
                return startDay.addingDays(min(36_500, max(365, durationDays)) - 1)
            }
            return startDay.addingDays(max(1, durationDays) - 1)
        }
    }

    var effectiveDurationDays: Int {
        switch tableKind {
        case .cardSeason, .battlePass:
            if let s = startDay, let e = endDay, e >= s {
                return s.days(until: e) + 1
            }
            return max(1, durationDays)
        case .oldActivity, .newActivity:
            return max(1, durationDays)
        }
    }

    var subtitleSummary: String {
        if isPermanent {
            if let s = startDay, !s.isDisabledSentinel {
                return "∞ 常驻 · 自 \(s.displayYMD) 起"
            }
            return "∞ 常驻持续开启"
        }
        switch tableKind {
        case .cardSeason:
            let turns = extraFields["Turns"].flatMap { $0.isEmpty ? nil : " · T:\($0)" } ?? ""
            return "\(effectiveDurationDays)天\(turns)"
        case .battlePass:
            let grp = extraFields["groupId"].flatMap { $0.isEmpty ? nil : "组\($0) · " } ?? ""
            return "\(grp)\(effectiveDurationDays)天"
        case .newActivity:
            let grp = groupID > 0 ? "G\(groupID)(\(groupType.isEmpty ? "Single" : groupType))" : "独立"
            let ext = extendDays > 0 ? "+\(extendDays)d" : ""
            return "\(effectiveDurationDays)天\(ext) · \(grp)"
        case .oldActivity:
            if !startWeekdays.isEmpty {
                let names = startWeekdays.sorted().map { d -> String in
                    ["一", "二", "三", "四", "五", "六", "日"][max(0, min(6, d - 1))]
                }.joined(separator: ",")
                return "\(effectiveDurationDays)天 · 每周\(names)"
            }
            let ext = extendDays > 0 ? "+\(extendDays)d" : ""
            if isOneShot {
                return "\(effectiveDurationDays)天\(ext) · 一次性"
            }
            if let end = endDay, end.year < 2090 {
                return "\(effectiveDurationDays)天 · CD\(cdDays) · 止\(end.displayMD)"
            }
            return "\(effectiveDurationDays)天\(ext) · CD\(cdDays)天"
        }
    }
}

struct LoadedScheduleTable: Sendable {
    let file: ActivityScheduleTableFile
    let snapshot: GridSnapshot
    let headerRowIndex: Int
    let columnMap: [String: Int]
    let originalColumnNames: [String: Int]
    let lastDataRowIndex: Int

    func column(named name: String) -> Int? {
        originalColumnNames[name] ?? columnMap[name.lowercased()]
    }
}

struct ActivityTypeEnumDef: Identifiable, Hashable, Sendable {
    let code: String
    let alias: String
    var id: String { code }
}

struct ActivityTypeOption: Identifiable, Hashable, Sendable {
    let code: String
    let displayName: String
    let sourceTableKinds: Set<ActivityScheduleTableKind>
    let defaultWindowGroupName: String

    var id: String { code }

    var pickerLabel: String {
        let clean = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty || clean.caseInsensitiveCompare(code) == .orderedSame {
            return code
        }
        return "\(clean)（\(code)）"
    }
}

struct LoadedScheduleDocument: Sendable {
    let layout: ActivityScheduleLayout
    let variant: ActivityScheduleVariant
    let tables: [ActivityScheduleTableKind: LoadedScheduleTable]
    let items: [ScheduleItem]
    let activityTypeEnums: [ActivityTypeEnumDef]

    /// Builds a deduplicated, human-readable ActivityType catalog bound to existing activities + `__enums__.xlsx`.
    /// `currentTable` lists types already used in `preferredKind` (best for reruns/new issues);
    /// `otherDefined` lists remaining types from `__enums__.xlsx` or the sibling activity table.
    func activityTypeCatalog(
        for liveItems: [ScheduleItem],
        preferredKind: ActivityScheduleTableKind
    ) -> (currentTable: [ActivityTypeOption], otherDefined: [ActivityTypeOption]) {
        let activeItems = liveItems.filter { !$0.isDeleted && ($0.tableKind == .oldActivity || $0.tableKind == .newActivity) }
        var enumAliasByCode: [String: String] = [:]
        for def in activityTypeEnums where !def.code.isEmpty {
            if enumAliasByCode[def.code] == nil && !def.alias.isEmpty {
                enumAliasByCode[def.code] = def.alias
            }
        }

        var kindsByCode: [String: Set<ActivityScheduleTableKind>] = [:]
        var nameByCode: [String: String] = [:]
        var winByCode: [String: String] = [:]
        var orderedCurrentCodes: [String] = []
        var orderedOtherCodes: [String] = []
        var seen = Set<String>()

        func cleanSeriesName(_ raw: String) -> String {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let range = s.range(of: "（新）") { s.removeSubrange(range) }
            // Strip trailing single digits like "方块活动3" -> "方块活动" when multiple issues share one type
            let stripped = s.replacingOccurrences(of: #"\s*\d+$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return stripped.isEmpty ? s : stripped
        }

        // 1. Collect all ActivityTypes present in active table items (newest row wins for preferred windowGroupName)
        for item in activeItems {
            let code = item.activityType.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty else { continue }
            kindsByCode[code, default: []].insert(item.tableKind)
            if !item.windowGroupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                winByCode[code] = item.windowGroupName.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if nameByCode[code] == nil || item.tableKind == preferredKind {
                let candidate = cleanSeriesName(item.name)
                if !candidate.isEmpty && candidate.caseInsensitiveCompare(code) != .orderedSame {
                    nameByCode[code] = candidate
                }
            }
        }

        // Order current-table types in natural table order (with newest/higher-ID seasonal items kept clear)
        for item in activeItems where item.tableKind == preferredKind {
            let code = item.activityType.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty, seen.insert(code).inserted else { continue }
            orderedCurrentCodes.append(code)
        }

        // Remaining types from the sibling activity table first, then `__enums__.xlsx`
        for item in activeItems where item.tableKind != preferredKind {
            let code = item.activityType.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty, seen.insert(code).inserted else { continue }
            orderedOtherCodes.append(code)
        }
        for def in activityTypeEnums {
            let code = def.code.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty, seen.insert(code).inserted else { continue }
            orderedOtherCodes.append(code)
        }

        func makeOption(_ code: String) -> ActivityTypeOption {
            let display = nameByCode[code] ?? enumAliasByCode[code] ?? code
            let win = winByCode[code] ?? "Activity\(code)"
            return ActivityTypeOption(
                code: code,
                displayName: display,
                sourceTableKinds: kindsByCode[code] ?? [],
                defaultWindowGroupName: win
            )
        }

        return (orderedCurrentCodes.map(makeOption), orderedOtherCodes.map(makeOption))
    }
}

// MARK: - Projected Timeline Occurrences & Swimlanes

struct TimelineOccurrence: Identifiable, Hashable, Sendable {
    let id: String
    let itemID: UUID
    let occurrenceIndex: Int
    let startDay: ScheduleDay
    let endDay: ScheduleDay // inclusive
    let extendEndDay: ScheduleDay?
    let isPrimary: Bool
    let isLoopProjected: Bool

    var durationDays: Int { max(1, startDay.days(until: endDay) + 1) }
}

struct TimelineSwimlane: Identifiable, Sendable {
    let id: String
    /// Stable key across reloads so user custom row ordering persists cleanly
    let laneKey: String
    let group: ScheduleLaneGroup
    let title: String
    let badge: String
    let subtitle: String
    let primaryItemID: UUID?
    let itemStableKey: String?
    let isModified: Bool
    let isRetired: Bool
    let occurrences: [TimelineOccurrence]
}

struct TimelineProjection: Sendable {
    let windowStart: ScheduleDay
    let windowEnd: ScheduleDay
    let lanes: [TimelineSwimlane]
    let hiddenOutsideWindowCount: Int
    let holidays: [USHoliday]
    let dailyBigActivityCounts: [ScheduleDay: Int]
    let maxDailyConcurrency: Int
    let conflictDaysCount: Int
}

// MARK: - Workbook Reader & Projection Engine

enum ActivityScheduleIO {
    static func load(layout: ActivityScheduleLayout, variant: ActivityScheduleVariant) throws -> LoadedScheduleDocument {
        let tableFiles = layout.tables(for: variant)
        var loadedTables: [ActivityScheduleTableKind: LoadedScheduleTable] = [:]
        var allItems: [ScheduleItem] = []

        for kind in ActivityScheduleTableKind.allCases {
            guard let tableFile = tableFiles[kind] else { continue }
            let snapshot = try GridWorkbookIO.read(tableFile.fileURL)
            let table = parseTableMetadata(file: tableFile, snapshot: snapshot)
            loadedTables[kind] = table
            allItems.append(contentsOf: parseItems(from: table))
        }

        let activityTypeEnums = parseActivityTypeEnums(in: layout.dataRootURL)

        return LoadedScheduleDocument(
            layout: layout,
            variant: variant,
            tables: loadedTables,
            items: allItems,
            activityTypeEnums: activityTypeEnums
        )
    }

    private static func parseActivityTypeEnums(in dataRootURL: URL) -> [ActivityTypeEnumDef] {
        let enumsURL = dataRootURL.appendingPathComponent("__enums__.xlsx")
        guard FileManager.default.fileExists(atPath: enumsURL.path),
              let snapshot = try? GridWorkbookIO.read(enumsURL) else {
            return []
        }

        var fullNameCol = 1
        var itemNameCol = 7
        var aliasCol = 8
        var dataStartRow = 3

        for r in 0..<min(5, snapshot.rowCount) {
            let tag = snapshot.cells[GridAddress(row: r, column: 0)]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if tag == "##var" {
                for c in 1..<snapshot.columnCount {
                    let v = snapshot.cells[GridAddress(row: r, column: c)]?.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                    if v == "full_name" { fullNameCol = c }
                    else if v == "*items" || v == "name" { itemNameCol = c }
                    else if v == "alias" { aliasCol = c }
                }
                dataStartRow = max(dataStartRow, r + 1)
            } else if tag.hasPrefix("#") {
                dataStartRow = max(dataStartRow, r + 1)
            }
        }

        var result: [ActivityTypeEnumDef] = []
        var seen = Set<String>()
        var inActivityType = false

        for r in dataStartRow..<snapshot.rowCount {
            let marker = snapshot.cells[GridAddress(row: r, column: 0)]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if marker.hasPrefix("#") { continue }
            let fullName = snapshot.cells[GridAddress(row: r, column: fullNameCol)]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !fullName.isEmpty {
                if fullName.caseInsensitiveCompare("ActivityType") == .orderedSame || fullName.hasSuffix(".ActivityType") {
                    inActivityType = true
                } else if inActivityType {
                    break
                }
            }
            guard inActivityType else { continue }
            let code = snapshot.cells[GridAddress(row: r, column: itemNameCol)]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !code.isEmpty else { continue }
            let alias = snapshot.cells[GridAddress(row: r, column: aliasCol)]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if seen.insert(code).inserted {
                result.append(ActivityTypeEnumDef(code: code, alias: alias))
            }
        }
        return result
    }

    private static func parseTableMetadata(file: ActivityScheduleTableFile, snapshot: GridSnapshot) -> LoadedScheduleTable {
        var headerRow = 0
        for r in 0..<min(5, snapshot.rowCount) {
            let first = snapshot.cells[GridAddress(row: r, column: 0)]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if first == "##var" {
                headerRow = r
                break
            }
        }
        var lowerMap: [String: Int] = [:]
        var exactMap: [String: Int] = [:]
        for c in 0..<snapshot.columnCount {
            guard let raw = snapshot.cells[GridAddress(row: headerRow, column: c)]?.text else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("##") else { continue }
            exactMap[trimmed] = c
            lowerMap[trimmed.lowercased()] = c
        }

        let idCol = exactMap["id"] ?? lowerMap["id"] ?? 1
        var lastDataRow = headerRow + 2
        for r in (headerRow + 1)..<snapshot.rowCount {
            let marker = snapshot.cells[GridAddress(row: r, column: 0)]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if marker.hasPrefix("#") { continue }
            let idVal = snapshot.cells[GridAddress(row: r, column: idCol)]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !idVal.isEmpty { lastDataRow = max(lastDataRow, r) }
        }

        return LoadedScheduleTable(
            file: file,
            snapshot: snapshot,
            headerRowIndex: headerRow,
            columnMap: lowerMap,
            originalColumnNames: exactMap,
            lastDataRowIndex: lastDataRow
        )
    }

    private static func cellText(_ table: LoadedScheduleTable, row: Int, column name: String) -> String {
        guard let col = table.column(named: name) else { return "" }
        return table.snapshot.cells[GridAddress(row: row, column: col)]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func cellInt(_ table: LoadedScheduleTable, row: Int, column name: String, default fallback: Int = 0) -> Int {
        let txt = cellText(table, row: row, column: name)
        if let v = Int(txt) { return v }
        if let d = Double(txt) { return Int(d.rounded()) }
        return fallback
    }

    private static func cellBool(_ table: LoadedScheduleTable, row: Int, column name: String) -> Bool {
        let txt = cellText(table, row: row, column: name).lowercased()
        return txt == "true" || txt == "1" || txt == "yes"
    }

    private static func parseItems(from table: LoadedScheduleTable) -> [ScheduleItem] {
        var items: [ScheduleItem] = []
        let snapshot = table.snapshot
        let idCol = table.column(named: "id") ?? 1

        for r in (table.headerRowIndex + 1)..<snapshot.rowCount {
            let col0 = snapshot.cells[GridAddress(row: r, column: 0)]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if col0.hasPrefix("#") { continue }
            let configID = snapshot.cells[GridAddress(row: r, column: idCol)]?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !configID.isEmpty else { continue }

            switch table.file.kind {
            case .cardSeason:
                let des = cellText(table, row: r, column: "#des")
                let start = ScheduleDay.parse(cellText(table, row: r, column: "StartDate"))
                let end = ScheduleDay.parse(cellText(table, row: r, column: "EndDate"))
                let dur = (start != nil && end != nil && end! >= start!) ? (start!.days(until: end!) + 1) : 56
                let extras: [String: String] = [
                    "Name": cellText(table, row: r, column: "Name"),
                    "Turns": cellText(table, row: r, column: "Turns"),
                    "Points": cellText(table, row: r, column: "Points"),
                    "PointsReward": cellText(table, row: r, column: "PointsReward"),
                    "InfoIcon": cellText(table, row: r, column: "InfoIcon"),
                ]
                items.append(ScheduleItem(
                    id: UUID(), tableKind: .cardSeason, sourceRowIndex: r, configID: configID,
                    name: des.isEmpty ? "卡牌赛季 \(configID)" : des, activityType: "CardSeason",
                    windowGroupName: "", startDay: start, endDay: end, durationDays: dur,
                    cdDays: 0, extendDays: 0, startWeekdays: [], groupID: 0, groupOrder: 0,
                    groupType: "", startLevel: 0, forbidden: false, extraFields: extras,
                    clonedRowCells: [:], isDeleted: false
                ))

            case .battlePass:
                let start = ScheduleDay.parse(cellText(table, row: r, column: "startTime"))
                let end = ScheduleDay.parse(cellText(table, row: r, column: "endTime"))
                let dur = (start != nil && end != nil && end! >= start!) ? (start!.days(until: end!) + 1) : 28
                let grp = cellText(table, row: r, column: "groupId")
                let extras: [String: String] = [
                    "groupId": grp,
                    "coin": cellText(table, row: r, column: "coin"),
                    "box": cellText(table, row: r, column: "box"),
                    "productId": cellText(table, row: r, column: "productId"),
                ]
                items.append(ScheduleItem(
                    id: UUID(), tableKind: .battlePass, sourceRowIndex: r, configID: configID,
                    name: "BattlePass #\(configID)", activityType: "BattlePass",
                    windowGroupName: "", startDay: start, endDay: end, durationDays: dur,
                    cdDays: 0, extendDays: 0, startWeekdays: [], groupID: Int(grp) ?? 0, groupOrder: 0,
                    groupType: "", startLevel: 0, forbidden: false, extraFields: extras,
                    clonedRowCells: [:], isDeleted: false
                ))

            case .newActivity:
                let des = cellText(table, row: r, column: "#des")
                let type = cellText(table, row: r, column: "ActivityType")
                let win = cellText(table, row: r, column: "WindowGroupName")
                let start = ScheduleDay.parse(cellText(table, row: r, column: "StartDateTime"))
                let end = ScheduleDay.parse(cellText(table, row: r, column: "EndDateTime"))
                let durDays = max(1, cellInt(table, row: r, column: "Duration", default: 7))
                let cd = cellInt(table, row: r, column: "CdTime", default: 0)
                let ext = cellInt(table, row: r, column: "ExtendTime", default: 0)
                let gid = cellInt(table, row: r, column: "GroupId", default: 0)
                let gorder = cellInt(table, row: r, column: "GroupOrder", default: 0)
                let gtype = cellText(table, row: r, column: "GroupType")
                let startLevel = cellInt(table, row: r, column: "StartLevel", default: 20)
                let forbidden = cellBool(table, row: r, column: "Forbidden")
                items.append(ScheduleItem(
                    id: UUID(), tableKind: .newActivity, sourceRowIndex: r, configID: configID,
                    name: des.isEmpty ? (type.isEmpty ? "活动 \(configID)" : type) : des,
                    activityType: type, windowGroupName: win, startDay: start, endDay: end,
                    durationDays: durDays, cdDays: cd, extendDays: ext, startWeekdays: [],
                    groupID: gid, groupOrder: gorder, groupType: gtype.isEmpty ? "Single" : gtype,
                    startLevel: startLevel, forbidden: forbidden, extraFields: [:],
                    clonedRowCells: [:], isDeleted: false
                ))

            case .oldActivity:
                let des = cellText(table, row: r, column: "#des")
                let type = cellText(table, row: r, column: "ActivityType")
                let win = cellText(table, row: r, column: "WindowGroupName")
                let start = ScheduleDay.parse(cellText(table, row: r, column: "StartDateTime"))
                let end = ScheduleDay.parse(cellText(table, row: r, column: "EndDateTime"))
                let weekStr = cellText(table, row: r, column: "StartWeekTime")
                let weekdays = weekStr.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }.filter { (1...7).contains($0) }
                let durHours = cellInt(table, row: r, column: "Duration", default: 168)
                let durDays = max(1, Int((Double(durHours) / 24.0).rounded()))
                let cd = cellInt(table, row: r, column: "CdTime", default: 0)
                let extHours = cellInt(table, row: r, column: "ExtendTime", default: 0)
                let extDays = max(0, Int((Double(extHours) / 24.0).rounded()))
                let gid = cellInt(table, row: r, column: "GroupId", default: 0)
                let gorder = cellInt(table, row: r, column: "GroupOrder", default: 0)
                let startLevel = cellInt(table, row: r, column: "StartLevel", default: 20)
                items.append(ScheduleItem(
                    id: UUID(), tableKind: .oldActivity, sourceRowIndex: r, configID: configID,
                    name: des.isEmpty ? (type.isEmpty ? "活动 \(configID)" : type) : des,
                    activityType: type, windowGroupName: win, startDay: start, endDay: end,
                    durationDays: durDays, cdDays: cd, extendDays: extDays, startWeekdays: weekdays,
                    groupID: gid, groupOrder: gorder, groupType: "", startLevel: startLevel,
                    forbidden: false, extraFields: [:], clonedRowCells: [:], isDeleted: false
                ))
            }
        }
        return items
    }

    static func captureRowCells(from table: LoadedScheduleTable, rowIndex: Int) -> [Int: String] {
        var result: [Int: String] = [:]
        for c in 0..<table.snapshot.columnCount {
            if let cell = table.snapshot.cells[GridAddress(row: rowIndex, column: c)], !cell.text.isEmpty {
                result[c] = cell.text
            }
        }
        return result
    }

    // MARK: - Timeline Projection Engine

    static func project(
        items: [ScheduleItem],
        originalByID: [UUID: ScheduleItem],
        windowStart: ScheduleDay,
        windowEnd: ScheduleDay,
        showWeekly: Bool,
        showPermanent: Bool = true,
        hideRetired: Bool,
        hideOutsideWindow: Bool = true,
        shieldedKeys: Set<String>,
        customLaneOrder: [String],
        searchText: String,
        referenceToday: ScheduleDay = ScheduleDay.today
    ) -> TimelineProjection {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeItems = items.filter { item in
            guard !item.isDeleted else { return false }
            if shieldedKeys.contains(item.stableKey) { return false }
            if hideRetired && item.isRetired(asOf: referenceToday) { return false }
            if !showWeekly && item.laneGroup == .weekly { return false }
            if !showPermanent && item.laneGroup == .permanent { return false }
            if !query.isEmpty {
                let matched = item.name.localizedCaseInsensitiveContains(query)
                    || item.configID.localizedCaseInsensitiveContains(query)
                    || item.activityType.localizedCaseInsensitiveContains(query)
                if !matched { return false }
            }
            return true
        }

        let loopOccurrencesByItem = projectNewActivityLoopGroups(
            activeItems.filter { $0.tableKind == .newActivity },
            windowStart: windowStart,
            windowEnd: windowEnd
        )

        var lanes: [TimelineSwimlane] = []
        var bigActivityCounts: [ScheduleDay: Int] = [:]

        func recordConcurrency(_ occs: [TimelineOccurrence], countsAsBig: Bool) {
            guard countsAsBig else { return }
            for occ in occs {
                let s = max(windowStart, occ.startDay)
                let e = min(windowEnd, occ.endDay)
                guard s <= e else { continue }
                for d in s.daysSinceEpoch...e.daysSinceEpoch {
                    let day = ScheduleDay(daysSinceEpoch: d)
                    bigActivityCounts[day, default: 0] += 1
                }
            }
        }

        func isModified(_ item: ScheduleItem) -> Bool {
            guard let orig = originalByID[item.id] else { return true }
            return orig != item
        }

        // 1. Packed swimlanes for Card Seasons
        var hiddenOutsideWindowCount = 0
        let cardSeasons = activeItems.filter { $0.laneGroup == .cardSeason }
            .sorted { ($0.startDay ?? windowStart) < ($1.startDay ?? windowStart) }
        if !cardSeasons.isEmpty {
            let packed = packSingleSpanLanes(
                items: cardSeasons, group: .cardSeason, baseTitle: "卡牌赛季", badge: "卡牌",
                windowStart: windowStart, windowEnd: windowEnd,
                hideIfEmpty: hideOutsideWindow && query.isEmpty,
                isModified: isModified
            )
            if packed.isEmpty { hiddenOutsideWindowCount += 1 }
            lanes.append(contentsOf: packed)
        }

        // 2. Packed swimlanes for BattlePass
        let battlePasses = activeItems.filter { $0.laneGroup == .battlePass }
            .sorted { ($0.startDay ?? windowStart) < ($1.startDay ?? windowStart) }
        if !battlePasses.isEmpty {
            let packed = packSingleSpanLanes(
                items: battlePasses, group: .battlePass, baseTitle: "BattlePass", badge: "BP",
                windowStart: windowStart, windowEnd: windowEnd,
                hideIfEmpty: hideOutsideWindow && query.isEmpty,
                isModified: isModified
            )
            if packed.isEmpty { hiddenOutsideWindowCount += 1 }
            lanes.append(contentsOf: packed)
        }

        // 3. Dedicated swimlanes for New Activities, Seasonal, Recurring, Permanent, Weekly (default sorted by ID!)
        let individualGroups: [ScheduleLaneGroup] = [.newActivity, .seasonal, .recurring, .permanent, .weekly]
        for group in individualGroups {
            let groupItems = activeItems.filter { $0.laneGroup == group }.sorted { lhs, rhs in
                let li = Int(lhs.configID) ?? Int.max
                let ri = Int(rhs.configID) ?? Int.max
                if li != ri { return li < ri }
                return lhs.configID.localizedStandardCompare(rhs.configID) == .orderedAscending
            }
            for item in groupItems {
                let occs: [TimelineOccurrence]
                if item.tableKind == .newActivity, let loopOccs = loopOccurrencesByItem[item.id] {
                    occs = loopOccs
                } else {
                    occs = projectOccurrences(for: item, windowStart: windowStart, windowEnd: windowEnd)
                }

                // Hide lanes with no occurrences in the current viewing window when hideOutsideWindow is ON
                // (Always keep search hits visible when user actively typed a search query!)
                if hideOutsideWindow && query.isEmpty && occs.isEmpty {
                    hiddenOutsideWindowCount += 1
                    continue
                }

                let countsAsBig = (group == .newActivity || group == .seasonal || group == .recurring)
                    && !item.isPermanent
                    && item.effectiveDurationDays >= 3
                    && item.activityType != "TeamAdventure"
                    && item.activityType != "SkyStreak"
                    && item.activityType != "GoldRank"
                    && item.activityType != "LuckySpin"
                recordConcurrency(occs, countsAsBig: countsAsBig)

                lanes.append(TimelineSwimlane(
                    id: "lane-\(item.id.uuidString)",
                    laneKey: item.stableKey,
                    group: group,
                    title: item.name,
                    badge: "#\(item.configID)",
                    subtitle: item.subtitleSummary,
                    primaryItemID: item.id,
                    itemStableKey: item.stableKey,
                    isModified: isModified(item),
                    isRetired: item.isRetired(asOf: referenceToday),
                    occurrences: occs
                ))
            }
        }

        // Apply custom vertical order if user reordered lanes (never modifies Excel IDs!)
        if !customLaneOrder.isEmpty {
            var rank: [String: Int] = [:]
            for (idx, key) in customLaneOrder.enumerated() where rank[key] == nil { rank[key] = idx }
            lanes = lanes.enumerated().sorted { lhs, rhs in
                let a = rank[lhs.element.laneKey] ?? (100_000 + lhs.offset)
                let b = rank[rhs.element.laneKey] ?? (100_000 + rhs.offset)
                return a < b
            }.map(\.element)
        }

        let holidays = USHolidayCalendar.holidays(in: windowStart...windowEnd)
        let maxConc = bigActivityCounts.values.max() ?? 0
        let conflicts = bigActivityCounts.values.filter { $0 >= 3 }.count
        return TimelineProjection(
            windowStart: windowStart,
            windowEnd: windowEnd,
            lanes: lanes,
            hiddenOutsideWindowCount: hiddenOutsideWindowCount,
            holidays: holidays,
            dailyBigActivityCounts: bigActivityCounts,
            maxDailyConcurrency: maxConc,
            conflictDaysCount: conflicts
        )
    }

    private static func packSingleSpanLanes(
        items: [ScheduleItem],
        group: ScheduleLaneGroup,
        baseTitle: String,
        badge: String,
        windowStart: ScheduleDay,
        windowEnd: ScheduleDay,
        hideIfEmpty: Bool = false,
        isModified: (ScheduleItem) -> Bool
    ) -> [TimelineSwimlane] {
        var rows: [[(item: ScheduleItem, occ: TimelineOccurrence)]] = []
        for item in items {
            guard let start = item.startDay, let end = item.primaryEndDay else { continue }
            guard end >= windowStart && start <= windowEnd else { continue }
            let occ = TimelineOccurrence(
                id: "\(item.id.uuidString)-0",
                itemID: item.id,
                occurrenceIndex: 0,
                startDay: start,
                endDay: end,
                extendEndDay: nil,
                isPrimary: true,
                isLoopProjected: false
            )
            var placed = false
            for idx in rows.indices {
                if let last = rows[idx].last, last.occ.endDay < occ.startDay {
                    rows[idx].append((item, occ))
                    placed = true
                    break
                }
            }
            if !placed { rows.append([(item, occ)]) }
        }
        if rows.isEmpty {
            if hideIfEmpty { return [] }
            return [TimelineSwimlane(
                id: "packed-\(group.rawValue)-0",
                laneKey: "packed:\(group.rawValue):0",
                group: group,
                title: baseTitle,
                badge: badge,
                subtitle: "窗口内无排期（共 \(items.count) 期）",
                primaryItemID: items.last?.id,
                itemStableKey: nil,
                isModified: items.contains(where: isModified),
                isRetired: false,
                occurrences: []
            )]
        }
        return rows.enumerated().map { idx, entries in
            TimelineSwimlane(
                id: "packed-\(group.rawValue)-\(idx)",
                laneKey: "packed:\(group.rawValue):\(idx)",
                group: group,
                title: rows.count > 1 ? "\(baseTitle)（重叠轨道 \(idx + 1)）" : baseTitle,
                badge: badge,
                subtitle: "窗口内 \(entries.count) 期 · 共 \(items.count) 期",
                primaryItemID: entries.first?.item.id,
                itemStableKey: nil,
                isModified: entries.contains { isModified($0.item) },
                isRetired: false,
                occurrences: entries.map(\.occ)
            )
        }
    }

    private static func projectNewActivityLoopGroups(
        _ newItems: [ScheduleItem],
        windowStart: ScheduleDay,
        windowEnd: ScheduleDay
    ) -> [UUID: [TimelineOccurrence]] {
        var result: [UUID: [TimelineOccurrence]] = [:]
        let byGroup = Dictionary(grouping: newItems.filter { $0.groupID > 0 }, by: \.groupID)

        for (_, members) in byGroup {
            let sorted = members.sorted { lhs, rhs in
                if lhs.groupOrder != rhs.groupOrder { return lhs.groupOrder < rhs.groupOrder }
                return (Int(lhs.configID) ?? 0) < (Int(rhs.configID) ?? 0)
            }
            guard let head = sorted.first,
                  head.groupType.caseInsensitiveCompare("Loop") == .orderedSame,
                  sorted.count >= 2 else { continue }

            let activeMembers = sorted.filter { !$0.isDisabled }
            guard let minStart = activeMembers.compactMap(\.startDay).min() else { continue }

            var cursor = minStart
            var occIndexByID: [UUID: Int] = [:]
            var safety = 0
            while cursor <= windowEnd && safety < 500 {
                safety += 1
                var advancedAny = false
                for member in activeMembers {
                    if let mEnd = member.endDay, cursor > mEnd { continue }
                    if let mStart = member.startDay, cursor < mStart { continue }
                    let dur = max(1, member.durationDays)
                    let end = cursor.addingDays(dur - 1)
                    let extEnd = member.extendDays > 0 ? end.addingDays(member.extendDays) : nil
                    let idx = occIndexByID[member.id, default: 0]
                    occIndexByID[member.id] = idx + 1
                    if (extEnd ?? end) >= windowStart && cursor <= windowEnd {
                        result[member.id, default: []].append(TimelineOccurrence(
                            id: "\(member.id.uuidString)-loop-\(idx)",
                            itemID: member.id,
                            occurrenceIndex: idx,
                            startDay: cursor,
                            endDay: end,
                            extendEndDay: extEnd,
                            isPrimary: idx == 0,
                            isLoopProjected: true
                        ))
                    }
                    cursor = cursor.addingDays(dur + max(0, member.cdDays))
                    advancedAny = true
                    if cursor > windowEnd { break }
                }
                if !advancedAny {
                    let nextStarts = activeMembers.compactMap(\.startDay).filter { $0 > cursor }
                    if let next = nextStarts.min() { cursor = next } else { break }
                }
            }
        }
        return result
    }

    static func projectOccurrences(
        for item: ScheduleItem,
        windowStart: ScheduleDay,
        windowEnd: ScheduleDay
    ) -> [TimelineOccurrence] {
        if item.tableKind == .oldActivity && !item.startWeekdays.isEmpty {
            if let s = item.startDay, s.isDisabledSentinel { return [] }
            let daySet = Set(item.startWeekdays)
            let dur = max(1, item.durationDays)
            var out: [TimelineOccurrence] = []
            var idx = 0
            // Scan slightly before windowStart so multi-day weekly runs starting before windowStart still render!
            let scanStart = windowStart.addingDays(-(dur - 1))
            for d in scanStart.daysSinceEpoch...windowEnd.daysSinceEpoch {
                let day = ScheduleDay(daysSinceEpoch: d)
                if let s = item.startDay, day < s { continue }
                if let e = item.endDay, day > e { continue }
                if daySet.contains(day.isoWeekday) {
                    let end = day.addingDays(dur - 1)
                    if end >= windowStart && day <= windowEnd {
                        out.append(TimelineOccurrence(
                            id: "\(item.id.uuidString)-w-\(d)",
                            itemID: item.id,
                            occurrenceIndex: idx,
                            startDay: day,
                            endDay: end,
                            extendEndDay: nil,
                            isPrimary: idx == 0,
                            isLoopProjected: false
                        ))
                        idx += 1
                    }
                }
            }
            return out
        }

        guard let start = item.startDay else { return [] }
        if start.isDisabledSentinel { return [] }

        let dur = item.effectiveDurationDays
        let ext = max(0, item.extendDays)

        if item.isOneShot {
            let end = item.primaryEndDay ?? start.addingDays(dur - 1)
            let extEnd = ext > 0 ? end.addingDays(ext) : nil
            guard (extEnd ?? end) >= windowStart && start <= windowEnd else { return [] }
            return [TimelineOccurrence(
                id: "\(item.id.uuidString)-0",
                itemID: item.id,
                occurrenceIndex: 0,
                startDay: start,
                endDay: end,
                extendEndDay: extEnd,
                isPrimary: true,
                isLoopProjected: false
            )]
        }

        let cycleDays = max(1, dur + max(0, item.cdDays))
        let capEnd = item.endDay.map { min($0, windowEnd) } ?? windowEnd
        guard start <= capEnd else { return [] }

        let firstCycle: Int
        if start.addingDays(dur + ext) < windowStart {
            let delta = windowStart.daysSinceEpoch - start.daysSinceEpoch - dur - ext
            firstCycle = max(0, delta / cycleDays)
        } else {
            firstCycle = 0
        }

        var out: [TimelineOccurrence] = []
        var k = firstCycle
        var safety = 0
        while safety < 400 {
            safety += 1
            let occStart = start.addingDays(k * cycleDays)
            if occStart > capEnd { break }
            let occEnd = occStart.addingDays(dur - 1)
            let occExtEnd = ext > 0 ? occEnd.addingDays(ext) : nil
            if (occExtEnd ?? occEnd) >= windowStart && occStart <= windowEnd {
                out.append(TimelineOccurrence(
                    id: "\(item.id.uuidString)-c-\(k)",
                    itemID: item.id,
                    occurrenceIndex: k,
                    startDay: occStart,
                    endDay: occEnd,
                    extendEndDay: occExtEnd,
                    isPrimary: k == 0,
                    isLoopProjected: false
                ))
            }
            k += 1
        }
        return out
    }

    // MARK: - Safe Atomic Write-Back to Source Excel Files

    struct SaveSummary: Sendable {
        let updatedFiles: [String]
        let modifiedRows: Int
        let insertedRows: Int
        let deletedRows: Int
    }

    static func save(
        document: LoadedScheduleDocument,
        currentItems: [ScheduleItem],
        originalByID: [UUID: ScheduleItem]
    ) throws -> SaveSummary {
        var updatedFiles: [String] = []
        var totalModified = 0
        var totalInserted = 0
        var totalDeleted = 0

        for kind in ActivityScheduleTableKind.allCases {
            guard let table = document.tables[kind] else { continue }
            let kindItems = currentItems.filter { $0.tableKind == kind }

            let deletedExisting = kindItems
                .filter { $0.isDeleted && $0.sourceRowIndex != nil }
                .compactMap(\.sourceRowIndex)
                .sorted(by: >)

            let modifiedExisting = kindItems.filter { item in
                guard !item.isDeleted, item.sourceRowIndex != nil else { return false }
                guard let orig = originalByID[item.id] else { return true }
                return orig != item
            }

            let addedNew = kindItems.filter { !$0.isDeleted && $0.sourceRowIndex == nil }

            guard !deletedExisting.isEmpty || !modifiedExisting.isEmpty || !addedNew.isEmpty else { continue }

            var operations: [GridInsertOperation] = deletedExisting.map { rowIdx in
                GridInsertOperation(axis: .rows, index: rowIdx, count: 1, kind: .delete)
            }

            let shiftedLastDataRow: Int
            if let mapped = GridWorkbookIO.addressAfterOperations(
                GridAddress(row: table.lastDataRowIndex, column: 0),
                operations: operations
            ) {
                shiftedLastDataRow = mapped.row
            } else {
                let deletedSet = Set(deletedExisting)
                var cursor = table.lastDataRowIndex
                while cursor > table.headerRowIndex + 2 && deletedSet.contains(cursor) { cursor -= 1 }
                shiftedLastDataRow = GridWorkbookIO.addressAfterOperations(
                    GridAddress(row: cursor, column: 0),
                    operations: operations
                )?.row ?? (table.headerRowIndex + 2)
            }

            let insertStartRow = shiftedLastDataRow + 1
            if !addedNew.isEmpty {
                operations.append(GridInsertOperation(axis: .rows, index: insertStartRow, count: addedNew.count, kind: .insert))
            }

            var changes: [GridAddress: String] = [:]

            for item in modifiedExisting {
                guard let srcRow = item.sourceRowIndex,
                      let mapped = GridWorkbookIO.addressAfterOperations(GridAddress(row: srcRow, column: 0), operations: operations)
                else { continue }
                let orig = originalByID[item.id]
                let rowUpdates = serializedFieldUpdates(for: item, original: orig, in: table)
                for (col, val) in rowUpdates {
                    changes[GridAddress(row: mapped.row, column: col)] = val
                }
            }

            for (offset, item) in addedNew.enumerated() {
                let targetRow = insertStartRow + offset
                var rowMap = item.clonedRowCells
                for (col, val) in serializedFieldUpdates(for: item, original: nil, in: table) {
                    rowMap[col] = val
                }
                for (col, val) in rowMap {
                    changes[GridAddress(row: targetRow, column: col)] = val
                }
            }

            // GridWorkbookIO.save already acquires ProjectWriteLock for snapshot.fileURL internally.
            _ = try GridWorkbookIO.save(table.snapshot, changes: changes, insertions: operations)

            updatedFiles.append(table.file.fileURL.lastPathComponent)
            totalModified += modifiedExisting.count
            totalInserted += addedNew.count
            totalDeleted += deletedExisting.count
        }

        return SaveSummary(
            updatedFiles: updatedFiles,
            modifiedRows: totalModified,
            insertedRows: totalInserted,
            deletedRows: totalDeleted
        )
    }

    private static func serializedFieldUpdates(
        for item: ScheduleItem,
        original: ScheduleItem?,
        in table: LoadedScheduleTable
    ) -> [Int: String] {
        var out: [Int: String] = [:]

        func setIfChanged(_ colName: String, newValue: String, oldValue: String?) {
            guard let col = table.column(named: colName) else { return }
            if original == nil || oldValue != newValue {
                out[col] = newValue
            }
        }

        let style = table.file.kind.dateStyle
        let newStartStr = item.startDay?.formatted(style) ?? ""
        let oldStartStr = original?.startDay?.formatted(style) ?? ""
        let newEndStr = item.endDay?.formatted(style) ?? ""
        let oldEndStr = original?.endDay?.formatted(style) ?? ""

        setIfChanged("id", newValue: item.configID, oldValue: original?.configID)

        switch table.file.kind {
        case .cardSeason:
            setIfChanged("#des", newValue: item.name, oldValue: original?.name)
            setIfChanged("StartDate", newValue: newStartStr, oldValue: oldStartStr)
            setIfChanged("EndDate", newValue: newEndStr, oldValue: oldEndStr)
            for key in ["Name", "Turns", "Points", "PointsReward", "InfoIcon"] {
                setIfChanged(key, newValue: item.extraFields[key] ?? "", oldValue: original?.extraFields[key] ?? "")
            }

        case .battlePass:
            setIfChanged("startTime", newValue: newStartStr, oldValue: oldStartStr)
            setIfChanged("endTime", newValue: newEndStr, oldValue: oldEndStr)
            for key in ["groupId", "coin", "box", "productId"] {
                setIfChanged(key, newValue: item.extraFields[key] ?? "", oldValue: original?.extraFields[key] ?? "")
            }

        case .newActivity:
            setIfChanged("#des", newValue: item.name, oldValue: original?.name)
            setIfChanged("ActivityType", newValue: item.activityType, oldValue: original?.activityType)
            setIfChanged("WindowGroupName", newValue: item.windowGroupName, oldValue: original?.windowGroupName)
            setIfChanged("StartLevel", newValue: String(item.startLevel), oldValue: original.map { String($0.startLevel) })
            setIfChanged("Forbidden", newValue: item.forbidden ? "TRUE" : "", oldValue: original.map { $0.forbidden ? "TRUE" : "" })
            setIfChanged("StartDateTime", newValue: newStartStr, oldValue: oldStartStr)
            setIfChanged("EndDateTime", newValue: newEndStr, oldValue: oldEndStr)
            setIfChanged("Duration", newValue: String(max(1, item.durationDays)), oldValue: original.map { String(max(1, $0.durationDays)) })
            setIfChanged("CdTime", newValue: String(max(0, item.cdDays)), oldValue: original.map { String(max(0, $0.cdDays)) })
            setIfChanged("ExtendTime", newValue: String(max(0, item.extendDays)), oldValue: original.map { String(max(0, $0.extendDays)) })
            setIfChanged("GroupId", newValue: String(item.groupID), oldValue: original.map { String($0.groupID) })
            setIfChanged("GroupType", newValue: item.groupType, oldValue: original?.groupType)
            setIfChanged("GroupOrder", newValue: String(item.groupOrder), oldValue: original.map { String($0.groupOrder) })

        case .oldActivity:
            setIfChanged("#des", newValue: item.name, oldValue: original?.name)
            setIfChanged("ActivityType", newValue: item.activityType, oldValue: original?.activityType)
            setIfChanged("WindowGroupName", newValue: item.windowGroupName, oldValue: original?.windowGroupName)
            setIfChanged("StartLevel", newValue: String(item.startLevel), oldValue: original.map { String($0.startLevel) })
            setIfChanged("StartDateTime", newValue: newStartStr, oldValue: oldStartStr)
            setIfChanged("EndDateTime", newValue: newEndStr, oldValue: oldEndStr)
            let newWeek = item.startWeekdays.sorted().map(String.init).joined(separator: ",")
            let oldWeek = (original?.startWeekdays ?? []).sorted().map(String.init).joined(separator: ",")
            setIfChanged("StartWeekTime", newValue: newWeek, oldValue: oldWeek)
            let newDurH = item.durationDays >= 4166 ? "99999" : String(max(1, item.durationDays) * 24)
            let oldDurH = original.map { $0.durationDays >= 4166 ? "99999" : String(max(1, $0.durationDays) * 24) }
            setIfChanged("Duration", newValue: newDurH, oldValue: oldDurH)
            let newCd = item.startWeekdays.isEmpty ? String(max(0, item.cdDays)) : ""
            let oldCd = original.map { $0.startWeekdays.isEmpty ? String(max(0, $0.cdDays)) : "" }
            setIfChanged("CdTime", newValue: newCd, oldValue: oldCd)
            let newExtH = item.extendDays > 0 ? String(item.extendDays * 24) : ""
            let oldExtH = original.map { $0.extendDays > 0 ? String($0.extendDays * 24) : "" }
            setIfChanged("ExtendTime", newValue: newExtH, oldValue: oldExtH)
            if item.groupID > 0 || (original?.groupID ?? 0) > 0 {
                setIfChanged("GroupId", newValue: String(item.groupID), oldValue: original.map { String($0.groupID) })
                setIfChanged("GroupOrder", newValue: String(item.groupOrder), oldValue: original.map { String($0.groupOrder) })
            }
            if original == nil && item.clonedRowCells.isEmpty {
                setIfChanged("CloseTip", newValue: "event_ended", oldValue: nil)
                setIfChanged("Name", newValue: "rush_event_title", oldValue: nil)
                setIfChanged("HideIconWhenPlayerEnd", newValue: "TRUE", oldValue: nil)
            }
        }

        return out
    }
}
