import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI

struct ExportProject: Identifiable, Hashable {
    let rootURL: URL
    let configurationRootURL: URL
    let dataRootURL: URL
    let generatorURL: URL
    let displayPath: String
    var remarkName: String? = nil

    var id: String { rootURL.standardizedFileURL.path }
    var originalName: String { rootURL.lastPathComponent }
    var name: String { remarkName ?? originalName }
    var workingDirectoryURL: URL { generatorURL.deletingLastPathComponent().standardizedFileURL }
}

struct CachedExportProject: Codable {
    let rootPath: String
    let configurationRootPath: String?
    let dataRootPath: String?
    let generatorPath: String
    let displayPath: String

    init(_ project: ExportProject) {
        rootPath = project.rootURL.path
        configurationRootPath = project.configurationRootURL.path
        dataRootPath = project.dataRootURL.path
        generatorPath = project.generatorURL.path
        displayPath = project.displayPath
    }

    /// A cached entry is usable only while its source entrypoint still exists.
    /// This gives startup cache speed without trying to export a moved project.
    func restoreIfValid() -> ExportProject? {
        let manager = FileManager.default
        let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true).standardizedFileURL
        let cachedGeneratorURL = URL(fileURLWithPath: generatorPath).standardizedFileURL
        let cachedLayout = ProjectConfigurationResolver.layout(for: cachedGeneratorURL)
        let configurationRoot = cachedLayout?.configurationRootURL ?? configurationRootPath.map {
            URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL
        } ?? cachedGeneratorURL.deletingLastPathComponent().standardizedFileURL
        // A cache written by 1.8.11 may still point to tapcoloroasis/gen.sh.
        // Re-resolve the preferred sibling entrypoint so a normal restart is
        // enough to pick gen_plus.sh; the user does not have to rescan first.
        let generatorURL = ProjectConfigurationResolver.preferredGeneratorURL(in: configurationRoot)
            ?? cachedGeneratorURL
        let discoveredLayout = ProjectConfigurationResolver.layout(for: generatorURL)
        let dataRoot = discoveredLayout?.dataRootURL ?? dataRootPath.map {
            URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL
        } ?? configurationRoot.appendingPathComponent("Datas", isDirectory: true)
        let lubanConfig = configurationRoot.appendingPathComponent("luban.conf", isDirectory: false)
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: rootURL.path),
              manager.fileExists(atPath: generatorURL.path),
              manager.fileExists(atPath: lubanConfig.path),
              manager.fileExists(atPath: dataRoot.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { return nil }
        return ExportProject(
            rootURL: rootURL,
            configurationRootURL: configurationRoot,
            dataRootURL: dataRoot,
            generatorURL: generatorURL,
            displayPath: displayPath
        )
    }
}

struct ProjectListCache: Codable {
    let scanRootPath: String
    let projects: [CachedExportProject]
}


struct ProjectTable: Identifiable, Hashable {
    let projectID: ExportProject.ID
    let projectDisplayPath: String
    let fileURL: URL
    let relativeDataPath: String
    let byteCount: Int64
    let modifiedAt: Date?

    var id: String { fileURL.standardizedFileURL.path }
    var name: String { fileURL.lastPathComponent }
    var fileType: String { fileURL.pathExtension.uppercased() }

    var sizeDescription: String {
        ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }

    var modifiedDescription: String {
        guard let modifiedAt else { return "未知" }
        return Self.modifiedDateFormatter.string(from: modifiedAt)
    }

    private static let modifiedDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}

struct CachedProjectTable: Codable {
    let projectID: String
    let projectDisplayPath: String
    let filePath: String
    let relativeDataPath: String

    init(_ table: ProjectTable) {
        projectID = table.projectID
        projectDisplayPath = table.projectDisplayPath
        filePath = table.fileURL.path
        relativeDataPath = table.relativeDataPath
    }

    func restoreIfValid(projectsByID: [String: ExportProject]) -> ProjectTable? {
        guard let project = projectsByID[projectID] else { return nil }
        let dataRoot = project.dataRootURL
        let expectedURL = dataRoot.appendingPathComponent(relativeDataPath).standardizedFileURL
        let storedURL = URL(fileURLWithPath: filePath).standardizedFileURL
        guard expectedURL == storedURL,
              FileManager.default.fileExists(atPath: storedURL.path)
        else { return nil }
        return ProjectTableScanner.makeTable(
            fileURL: storedURL,
            project: project,
            dataRoot: dataRoot,
            relativeDataPath: relativeDataPath
        )
    }
}

struct ProjectTableCatalogCache: Codable {
    let projectIDs: [String]
    let tables: [CachedProjectTable]
}

struct TableTransferError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum ProjectTableScanner {
    private static let supportedExtensions: Set<String> = ["xlsx", "xls", "xlsm", "csv"]

    static func scan(projects: [ExportProject]) throws -> [ProjectTable] {
        let manager = FileManager.default
        var tables: [ProjectTable] = []
        let propertyKeys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey]

        for project in projects {
            let dataRoot = project.dataRootURL
            guard manager.fileExists(atPath: dataRoot.path) else { continue }
            guard let enumerator = manager.enumerator(
                at: dataRoot,
                includingPropertiesForKeys: Array(propertyKeys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else {
                throw TableTransferError(message: "无法读取工程表格目录：\(dataRoot.path)")
            }

            for case let itemURL as URL in enumerator {
                let values = try? itemURL.resourceValues(forKeys: propertyKeys)
                if values?.isDirectory == true { continue }
                guard values?.isRegularFile == true,
                      supportedExtensions.contains(itemURL.pathExtension.lowercased())
                else { continue }
                let standardizedURL = itemURL.standardizedFileURL
                let relativePath = String(standardizedURL.path.dropFirst(dataRoot.path.count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                tables.append(makeTable(
                    fileURL: standardizedURL,
                    project: project,
                    dataRoot: dataRoot,
                    relativeDataPath: relativePath
                ))
            }
        }
        return sort(tables)
    }

    static func makeTable(
        fileURL: URL,
        project: ExportProject,
        dataRoot: URL,
        relativeDataPath: String? = nil
    ) -> ProjectTable {
        let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let byteCount = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let modifiedAt = attributes?[.modificationDate] as? Date
        let relativePath = relativeDataPath ?? String(fileURL.standardizedFileURL.path.dropFirst(dataRoot.path.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return ProjectTable(
            projectID: project.id,
            projectDisplayPath: project.displayPath,
            fileURL: fileURL.standardizedFileURL,
            relativeDataPath: relativePath,
            byteCount: byteCount,
            modifiedAt: modifiedAt
        )
    }

    static func sort(_ tables: [ProjectTable]) -> [ProjectTable] {
        tables.sorted {
            let projectComparison = $0.projectDisplayPath.localizedStandardCompare($1.projectDisplayPath)
            if projectComparison != .orderedSame { return projectComparison == .orderedAscending }
            return $0.relativeDataPath.localizedStandardCompare($1.relativeDataPath) == .orderedAscending
        }
    }
}

@MainActor
final class ProjectTableBrowserViewModel: ObservableObject {
    @Published private(set) var tables: [ProjectTable] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var noticeMessage: String?
    @Published private(set) var usingCachedCatalog = false
    @Published private(set) var isImportingContent = false
    @Published private(set) var pendingContentImportPlan: TableContentImportPlan?
    @Published var selectedProjectID: String?
    @Published var selectedTableID: ProjectTable.ID?
    @Published var contentDestinationTableID: ProjectTable.ID?
    @Published var searchText = ""

    private static let selectedTableProjectDefaultsKey = "lastTableProjectRoot"
    private static let tableCatalogCacheDefaultsKey = "projectTableCatalog"
    private var currentProjectIDs: [String] = []
    private var lastTableByProject = UserDefaults.standard.dictionary(forKey: "lastTableByProject") as? [String: String] ?? [:]

    init() {
        selectedProjectID = UserDefaults.standard.string(forKey: Self.selectedTableProjectDefaultsKey)
    }

    var filteredTables: [ProjectTable] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return tables.filter { table in
            let matchesProject = selectedProjectID == nil || table.projectID == selectedProjectID
            let matchesSearch = query.isEmpty
                || table.name.localizedCaseInsensitiveContains(query)
                || table.relativeDataPath.localizedCaseInsensitiveContains(query)
                || table.projectDisplayPath.localizedCaseInsensitiveContains(query)
            return matchesProject && matchesSearch
        }
        .sorted { left, right in
            let projectComparison = left.projectDisplayPath.localizedStandardCompare(right.projectDisplayPath)
            if projectComparison != .orderedSame { return projectComparison == .orderedAscending }
            return left.relativeDataPath.localizedStandardCompare(right.relativeDataPath) == .orderedAscending
        }
    }

    var selectedTable: ProjectTable? {
        guard let selectedTableID else { return nil }
        return tables.first { $0.id == selectedTableID }
    }

    func prepare(available projects: [ExportProject], preferredProjectID: String?) {
        let projectIDs = projects.map(\.id).sorted()
        guard projectIDs != currentProjectIDs else {
            normalizeSelections(projects: projects, preferredProjectID: preferredProjectID)
            return
        }
        currentProjectIDs = projectIDs
        normalizeSelections(projects: projects, preferredProjectID: preferredProjectID)

        let projectsByID = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0) })
        if let data = UserDefaults.standard.data(forKey: Self.tableCatalogCacheDefaultsKey),
           let cache = try? JSONDecoder().decode(ProjectTableCatalogCache.self, from: data),
           cache.projectIDs.sorted() == projectIDs {
            let cachedTables = ProjectTableScanner.sort(cache.tables.compactMap {
                $0.restoreIfValid(projectsByID: projectsByID)
            })
            if !cachedTables.isEmpty || cache.tables.isEmpty {
                tables = cachedTables
                usingCachedCatalog = true
                errorMessage = nil
                noticeMessage = "已载入上次表格目录；新增、删除或替换表后请点击“刷新表格”。"
                normalizeSelectedTable()
                return
            }
        }
        refresh(available: projects)
    }

    func refresh(available projects: [ExportProject]) {
        guard !isLoading, !isImportingContent else { return }
        currentProjectIDs = projects.map(\.id).sorted()
        isLoading = true
        usingCachedCatalog = false
        errorMessage = nil
        noticeMessage = nil
        let snapshot = projects
        let expectedProjectIDs = currentProjectIDs

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try ProjectTableScanner.scan(projects: snapshot) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentProjectIDs == expectedProjectIDs else { return }
                self.isLoading = false
                switch result {
                case .success(let tables):
                    self.tables = tables
                    self.saveCache(projects: snapshot)
                    self.normalizeSelectedTable()
                    self.noticeMessage = "已读取 \(tables.count) 张配置表。"
                case .failure(let error):
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func selectProject(_ id: String?, available projects: [ExportProject]) {
        if selectedProjectID == id { normalizeSelectedTable(); return }
        let previousPath = selectedTable?.relativeDataPath
        selectedProjectID = id
        if let id {
            UserDefaults.standard.set(id, forKey: Self.selectedTableProjectDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.selectedTableProjectDefaultsKey)
        }
        // A selected table always belongs to the previous project filter. Clear
        // it before deriving the new first visible row so detail/import targets
        // can never momentarily retain another project's file URL.
        selectedTableID = tables.first(where: { $0.projectID == id && $0.relativeDataPath == previousPath })?.id
            ?? id.flatMap { lastTableByProject[$0] }
        normalizeSelectedTable()
        normalizeContentDestination()
    }

    func selectTable(_ id: ProjectTable.ID?, available projects: [ExportProject]) {
        selectedTableID = id
        if let id, let project = selectedTable?.projectID {
            lastTableByProject[project] = id
            UserDefaults.standard.set(lastTableByProject, forKey: "lastTableByProject")
        }
        normalizeContentDestination()
    }

    func selectContentDestination(_ id: ProjectTable.ID?) {
        contentDestinationTableID = id
        normalizeContentDestination()
    }

    func openSelectedTable() {
        guard let table = selectedTable else { return }
        if !NSWorkspace.shared.open(table.fileURL) { errorMessage = "无法用默认应用打开该文件。" }
    }

    func contentImportTargets(for source: ProjectTable) -> [ProjectTable] {
        tables.filter {
            $0.id != source.id
                && $0.fileType.lowercased() == "xlsx"
        }
    }

    func beginContentImport() {
        guard let source = selectedTable else { return }
        guard source.fileType.lowercased() == "xlsx" else {
            errorMessage = "当前源表不是 .xlsx，暂不能在工具内导入 Sheet1 内容。"
            return
        }
        guard let destination = contentImportTargets(for: source).first(where: { $0.id == contentDestinationTableID }) else {
            errorMessage = "请先选择一个 .xlsx 目标表。"
            return
        }
        pendingContentImportPlan = TableContentImportPlan(source: source, destination: destination)
    }

    func cancelPendingContentImport() {
        pendingContentImportPlan = nil
    }

    func confirmPendingContentImport(available projects: [ExportProject]) {
        guard let plan = pendingContentImportPlan, !isImportingContent else { return }
        pendingContentImportPlan = nil
        isImportingContent = true
        errorMessage = nil
        noticeMessage = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                try WorkbookContentImporter.importSheet1Content(from: plan.source.fileURL, into: plan.destination.fileURL)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isImportingContent = false
                switch result {
                case .success:
                    self.refreshMetadata(for: plan.destination, available: projects)
                    self.noticeMessage = "已将 \(plan.source.projectDisplayPath) · \(plan.source.relativeDataPath) 的 Sheet1 内容导入 \(plan.destination.projectDisplayPath) · \(plan.destination.relativeDataPath)。"
                    self.saveCache(projects: projects)
                case .failure(let error):
                    self.errorMessage = "导入表内容失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func revealSelectedTable() {
        guard let table = selectedTable else { return }
        NSWorkspace.shared.activateFileViewerSelecting([table.fileURL])
    }

    private func normalizeSelections(projects: [ExportProject], preferredProjectID: String?) {
        let validProjectIDs = Set(projects.map(\.id))
        if let selectedProjectID, !validProjectIDs.contains(selectedProjectID) {
            self.selectedProjectID = nil
        }
        if selectedProjectID == nil,
           let preferredProjectID,
           validProjectIDs.contains(preferredProjectID) {
            selectedProjectID = preferredProjectID
        }
        normalizeSelectedTable()
        normalizeContentDestination()
    }

    private func normalizeSelectedTable() {
        let visibleIDs = Set(filteredTables.map(\.id))
        if let selectedTableID, visibleIDs.contains(selectedTableID) { return }
        selectedTableID = filteredTables.first?.id
    }

    private func normalizeContentDestination() {
        guard let source = selectedTable else {
            contentDestinationTableID = nil
            return
        }
        let targets = contentImportTargets(for: source)
        if !targets.contains(where: { $0.id == contentDestinationTableID }) {
            // Prefer the same relative table path in another project, which is
            // the common dual-branch workflow for same-name configuration files.
            contentDestinationTableID = targets.first(where: {
                $0.relativeDataPath == source.relativeDataPath && $0.projectID != source.projectID
            })?.id ?? targets.first?.id
        }
    }

    private func refreshMetadata(for table: ProjectTable, available projects: [ExportProject]) {
        guard let project = projects.first(where: { $0.id == table.projectID }) else { return }
        let dataRoot = project.dataRootURL
        let refreshed = ProjectTableScanner.makeTable(
            fileURL: table.fileURL,
            project: project,
            dataRoot: dataRoot,
            relativeDataPath: table.relativeDataPath
        )
        tables.removeAll { $0.id == refreshed.id }
        tables.append(refreshed)
        tables = ProjectTableScanner.sort(tables)
    }

    private func saveCache(projects: [ExportProject]) {
        let cache = ProjectTableCatalogCache(
            projectIDs: projects.map(\.id).sorted(),
            tables: tables.map(CachedProjectTable.init)
        )
        guard let data = try? JSONEncoder().encode(cache) else { return }
        UserDefaults.standard.set(data, forKey: Self.tableCatalogCacheDefaultsKey)
    }

}

enum ExportState: Equatable {
    case ready
    case scanning
    case exporting
    case succeeded(Date)
    case failed(String)

    var description: String {
        switch self {
        case .ready: return "准备就绪"
        case .scanning: return "正在扫描工程…"
        case .exporting: return "正在导表…"
        case .succeeded: return "导表完成"
        case .failed(let reason): return "导表失败：\(reason)"
        }
    }

    var color: Color {
        switch self {
        case .ready, .scanning: return .secondary
        case .exporting: return .orange
        case .succeeded: return .green
        case .failed: return .red
        }
    }
}

final class ProjectScanner: @unchecked Sendable {
    /// Projects are discovered from a Luban export entrypoint and its
    /// configuration, instead of assuming that a Unity root or repository name
    /// is the export directory. This supports both the traditional
    /// `Project/Config` layout and repositories such as TCR's
    /// `trunk/LubanConfig` layout. When a project has multiple Luban scripts,
    /// the script used by the project-specific workflow (`gen_plus.sh`, then
    /// `gen_for_command.sh`, then legacy `gen.sh`) wins deterministically.
    func scan(root: URL) throws -> [ExportProject] {
        var found: [String: ExportProject] = [:]
        let manager = FileManager.default
        let propertyKeys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey]
        let options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]

        guard manager.fileExists(atPath: root.path) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [
                NSFilePathErrorKey: root.path,
                NSLocalizedDescriptionKey: "找不到扫描目录：\(root.path)"
            ])
        }
        guard let enumerator = manager.enumerator(
            at: root,
            includingPropertiesForKeys: Array(propertyKeys),
            options: options
        ) else {
            throw CocoaError(.fileReadNoPermission, userInfo: [
                NSFilePathErrorKey: root.path,
                NSLocalizedDescriptionKey: "无法读取扫描目录：\(root.path)"
            ])
        }

        for case let itemURL as URL in enumerator {
            let values = try? itemURL.resourceValues(forKeys: propertyKeys)
            if values?.isDirectory == true {
                // Avoid generated/build caches; scan remains recursive for every
                // source folder, including project directories beyond level two.
                if ["Library", "Temp", "Logs", "obj", "node_modules", ".git", "Packages"].contains(itemURL.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values?.isRegularFile == true,
                  ProjectConfigurationResolver.isSupportedGeneratorName(itemURL.lastPathComponent),
                  let layout = ProjectConfigurationResolver.layout(for: itemURL)
            else { continue }

            // A repository root is the most stable project identity for Git
            // history and for nested layouts. Non-Git legacy projects fall back
            // to the directory immediately above the configuration directory.
            let projectRoot = ProjectConfigurationResolver.nearestRepositoryRoot(from: layout.configurationRootURL)
                ?? layout.configurationRootURL.deletingLastPathComponent().standardizedFileURL

            let standardizedRoot = root.standardizedFileURL
            let rootComponents = standardizedRoot.pathComponents
            let projectComponents = projectRoot.pathComponents
            let relative: String
            if projectComponents.count >= rootComponents.count,
               Array(projectComponents.prefix(rootComponents.count)) == rootComponents {
                relative = projectComponents.dropFirst(rootComponents.count).joined(separator: "/")
            } else {
                relative = projectRoot.path
            }
            let project = ExportProject(
                rootURL: projectRoot,
                configurationRootURL: layout.configurationRootURL,
                dataRootURL: layout.dataRootURL,
                generatorURL: itemURL.standardizedFileURL,
                displayPath: relative.isEmpty ? projectRoot.lastPathComponent : relative
            )
            if let existing = found[project.id] {
                if ProjectConfigurationResolver.shouldPreferGenerator(project.generatorURL,
                                                                       over: existing.generatorURL) {
                    found[project.id] = project
                }
            } else {
                found[project.id] = project
            }
        }

        return found.values.sorted {
            $0.displayPath.localizedStandardCompare($1.displayPath) == .orderedAscending
        }
    }
}

@MainActor
final class ExportViewModel: ObservableObject {
    @Published var showsProjectManagement = false
    @Published var followsOutput = true
    @Published private(set) var projects: [ExportProject] = []
    @Published var selectedID: ExportProject.ID? {
        didSet {
            // Keep the last valid selection without clearing it during a temporary
            // failed scan. The full standardized path prevents same-name projects
            // in different folders from being confused with each other.
            if let selectedID {
                defaults.set(selectedID, forKey: Self.selectedProjectDefaultsKey)
            }
        }
    }
    @Published private(set) var scanRoot: URL
    @Published private(set) var state: ExportState = .ready
    @Published private(set) var log = ""
    @Published private(set) var hasScanned = false
    @Published private(set) var usingCachedProjectList = false
    @Published private(set) var activeExportKind: TableExportKind = .game

    private let scanner = ProjectScanner()
    private var presentation: ProjectPresentationPreferences
    private let defaults: UserDefaults
    private static let selectedProjectDefaultsKey = "lastSelectedProjectRoot"
    private static let projectListCacheDefaultsKey = "projectListCache"
    private var activeProcess: Process?
    private var outputHandle: FileHandle?
    private var errorHandle: FileHandle?
    private var pendingLogChunks: [String] = []
    private var logFlushWork: DispatchWorkItem?
    private static let maxDisplayedLogCharacters = 1_500_000
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        presentation = ProjectPresentationPreferences.load(defaults: defaults)
        let defaultRoot = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Project", isDirectory: true)
        if let path = defaults.string(forKey: "scanRoot") {
            scanRoot = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            scanRoot = defaultRoot
        }
        selectedID = defaults.string(forKey: Self.selectedProjectDefaultsKey)
        restoreCachedProjectList()
    }

    var selectedProject: ExportProject? {
        projects.first { $0.id == selectedID }
    }

    var isExporting: Bool {
        if case .exporting = state { return true }
        return false
    }

    func start() {
        // A valid persisted list is displayed immediately. A full recursive scan
        // is now opt-in through “重新扫描”, or occurs only when no cache exists.
        if !hasScanned { scan() }
    }

    func scan() {
        guard !isExporting else { return }
        state = .scanning
        usingCachedProjectList = false
        let root = scanRoot
        let scanner = scanner
        appendLog("\n[\(timestamp())] 开始扫描：\(root.path)\n")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let projects = try scanner.scan(root: root)
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.projects = self.presentation.apply(to: projects)
                    self.hasScanned = true
                    self.saveProjectListCache(projects)
                    if !projects.contains(where: { $0.id == self.selectedID }) {
                        self.selectedID = self.projects.first?.id
                    }
                    self.state = .ready
                    self.appendLog("[\(self.timestamp())] 扫描完成，找到 \(projects.count) 个可导表工程。\n")
                    for project in projects {
                        self.appendLog("  • \(project.displayPath)\n")
                        self.appendLog("    配置目录：\(project.configurationRootURL.path)\n")
                        self.appendLog("    数据目录：\(project.dataRootURL.path)\n")
                    }
                    if projects.isEmpty {
                        self.appendLog("  未找到包含 gen.sh 和 luban.conf 的配置工程；请确认扫描目录。\n")
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.projects = []
                    self.selectedID = nil
                    self.hasScanned = true
                    self.state = .failed(error.localizedDescription)
                    self.appendLog("[\(self.timestamp())] 扫描失败：\(error.localizedDescription)\n")
                }
            }
        }
    }

    func chooseScanRoot() {
        guard !isExporting else { return }
        let panel = NSOpenPanel()
        panel.title = "选择包含工程的 Project 目录"
        panel.message = "工具会递归寻找 gen.sh，并根据同目录 luban.conf 的 dataDir 读取配置表"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = scanRoot
        panel.prompt = "使用此目录"
        if panel.runModal() == .OK, let url = panel.url {
            scanRoot = url.standardizedFileURL
            defaults.set(scanRoot.path, forKey: "scanRoot")
            appendLog("\n[\(timestamp())] 扫描目录已切换为：\(scanRoot.path)\n")
            scan()
        }
    }

    func exportSelectedProject() {
        guard let project = selectedProject else { return }
        export(project: project)
    }

    func export(project: ExportProject, kind: TableExportKind = .game) {
        guard !isExporting else { return }
        guard let layout = ProjectConfigurationResolver.exportLayout(in: project, kind: kind) else {
            state = .failed("框架导表入口不可用")
            log = "无法导出框架表：请检查 \(project.configurationRootURL.path) 中的 gen_framework.sh、luban_framework.conf 及框架数据目录。未执行普通导表脚本。\n"
            return
        }
        selectedID = project.id
        activeExportKind = kind
        log = ""
        state = .exporting
        appendLog("[\(timestamp())] 开始\(kind.displayName)\n")
        appendLog("工程：\(project.displayPath)\n")
        appendLog("工程目录：\(project.rootURL.path)\n")
        appendLog("配置文件：\(layout.lubanConfigURL.path)\n")
        appendLog("配置表目录：\(layout.dataRootURL.path)\n")
        appendLog("脚本：\(layout.generatorURL.path)\n\n")
        appendLog("执行目录：\(layout.configurationRootURL.path)\n\n")

        if let runtime = ProjectConfigurationResolver.lubanRuntimeInfo(for: layout.generatorURL) {
            appendLog("Luban 运行时：\(runtime.description)\n")
        }

        let process = ProjectConfigurationResolver.exportProcess(for: layout)
        if !ProjectConfigurationResolver.dotnetEnvironmentOverrides(for: layout.generatorURL).isEmpty {
            appendLog("运行时兼容：检测到旧版 Luban，已仅为本次导表启用 DOTNET_ROLL_FORWARD=Major；工程脚本未修改。\n\n")
        }

        let standardOutput = Pipe()
        let standardError = Pipe()
        process.standardOutput = standardOutput
        process.standardError = standardError
        activeProcess = process
        outputHandle = standardOutput.fileHandleForReading
        errorHandle = standardError.fileHandleForReading
        outputHandle?.readabilityHandler = { [weak self] handle in
            Self.forwardOutput(handle.availableData, to: self)
        }
        errorHandle?.readabilityHandler = { [weak self] handle in
            Self.forwardOutput(handle.availableData, to: self)
        }
        process.terminationHandler = { [weak self] completedProcess in
            let exitCode = completedProcess.terminationStatus
            DispatchQueue.main.async {
                self?.finishProcess(exitCode: exitCode, wasStopped: completedProcess.terminationReason == .uncaughtSignal)
            }
        }

        do {
            try process.run()
        } catch {
            closeOutputHandlers()
            activeProcess = nil
            state = .failed("无法启动导表脚本")
            appendLog("[\(timestamp())] 无法启动：\(error.localizedDescription)\n")
        }
    }

    func stopExport() {
        guard let activeProcess, activeProcess.isRunning else { return }
        appendLog("\n[\(timestamp())] 正在停止导表进程及其子进程…\n")
        Self.terminateProcessTree(rootPID: activeProcess.processIdentifier)
        activeProcess.terminate()
    }

    /// Walks the macOS process table via sysctl to find all descendants of `rootPID`
    /// and terminates them bottom-up so child `dotnet` / Luban processes are never orphaned.
    private static func terminateProcessTree(rootPID: pid_t) {
        guard rootPID > 1 else { return }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var byteSize: Int = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &byteSize, nil, 0) == 0, byteSize > 0 else { return }
        let count = byteSize / MemoryLayout<kinfo_proc>.stride + 16
        var processes = Array(repeating: kinfo_proc(), count: count)
        var actualSize = count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &processes, &actualSize, nil, 0) == 0 else { return }
        let actualCount = actualSize / MemoryLayout<kinfo_proc>.stride
        var childrenByParent: [pid_t: [pid_t]] = [:]
        for index in 0..<actualCount {
            let pid = processes[index].kp_proc.p_pid
            let ppid = processes[index].kp_eproc.e_ppid
            if pid > 0 && ppid > 0 {
                childrenByParent[ppid, default: []].append(pid)
            }
        }
        var descendants: [pid_t] = []
        var stack: [pid_t] = childrenByParent[rootPID] ?? []
        var visited: Set<pid_t> = [rootPID]
        while let current = stack.popLast() {
            guard visited.insert(current).inserted else { continue }
            descendants.append(current)
            if let children = childrenByParent[current] {
                stack.append(contentsOf: children)
            }
        }
        for pid in descendants.reversed() {
            _ = Darwin.kill(pid, SIGTERM)
        }
    }

    func clearLog() {
        guard !isExporting else { return }
        logFlushWork?.cancel()
        logFlushWork = nil
        pendingLogChunks.removeAll()
        log = ""
    }

    nonisolated private static func forwardOutput(_ data: Data, to model: ExportViewModel?) {
        guard !data.isEmpty else { return }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        Task { @MainActor in model?.enqueueLogChunk(text) }
    }

    private func finishProcess(exitCode: Int32, wasStopped: Bool) {
        // Drain tail bytes emitted immediately before process termination.
        if let outputHandle { enqueueLogChunk(String(decoding: outputHandle.availableData, as: UTF8.self)) }
        if let errorHandle { enqueueLogChunk(String(decoding: errorHandle.availableData, as: UTF8.self)) }
        flushPendingLog()
        closeOutputHandlers()
        activeProcess = nil
        if exitCode == 0 && !wasStopped {
            state = .succeeded(Date())
            appendLog("\n[\(timestamp())] ✓ \(activeExportKind.displayName)完成。\n")
        } else if wasStopped {
            state = .failed("已由用户停止")
            appendLog("\n[\(timestamp())] 导表已停止。\n")
        } else {
            state = .failed("退出代码 \(exitCode)")
            appendLog("\n[\(timestamp())] ✗ 导表失败（退出代码 \(exitCode)）。上方日志包含脚本输出和具体错误。\n")
            NSSound.beep()
        }
    }

    private func closeOutputHandlers() {
        outputHandle?.readabilityHandler = nil
        errorHandle?.readabilityHandler = nil
        outputHandle = nil
        errorHandle = nil
    }

    private func restoreCachedProjectList() {
        guard let data = defaults.data(forKey: Self.projectListCacheDefaultsKey),
              let cache = try? JSONDecoder().decode(ProjectListCache.self, from: data),
              cache.scanRootPath == scanRoot.standardizedFileURL.path
        else { return }

        let validProjects = presentation.apply(to: cache.projects.compactMap { $0.restoreIfValid() })
        guard !validProjects.isEmpty else { return }

        projects = validProjects
        hasScanned = true
        usingCachedProjectList = true
        if !validProjects.contains(where: { $0.id == selectedID }) {
            selectedID = validProjects.first?.id
        }
        appendLog("[\(timestamp())] 已载入上次扫描的 \(validProjects.count) 个工程；新增或移动工程后请点击“重新扫描”。\n")
    }

    private func saveProjectListCache(_ projects: [ExportProject]) {
        let cache = ProjectListCache(
            scanRootPath: scanRoot.standardizedFileURL.path,
            projects: projects.map(CachedExportProject.init)
        )
        guard let data = try? JSONEncoder().encode(cache) else { return }
        defaults.set(data, forKey: Self.projectListCacheDefaultsKey)
    }

    func updateProjectPresentation(_ orderedProjects: [ExportProject]) {
        guard Set(orderedProjects.map(\.id)) == Set(projects.map(\.id)),
              orderedProjects.count == projects.count else { return }
        presentation.update(from: orderedProjects)
        presentation.save(defaults: defaults)
        projects = presentation.apply(to: projects)
    }

    func moveProject(_ id: String, by offset: Int) {
        guard let index = projects.firstIndex(where: { $0.id == id }),
              projects.indices.contains(index + offset) else { return }
        var reordered = projects
        reordered.swapAt(index, index + offset)
        updateProjectPresentation(reordered)
    }

    private func enqueueLogChunk(_ text: String) {
        guard !text.isEmpty else { return }
        pendingLogChunks.append(text)
        guard logFlushWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.flushPendingLog() }
        logFlushWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    private func flushPendingLog() {
        logFlushWork?.cancel()
        logFlushWork = nil
        guard !pendingLogChunks.isEmpty else { return }
        let combined = pendingLogChunks.joined()
        pendingLogChunks.removeAll(keepingCapacity: true)
        appendLog(combined)
    }

    private func appendLog(_ text: String) {
        guard !text.isEmpty else { return }
        log += text
        if log.count > Self.maxDisplayedLogCharacters {
            let overflow = log.count - Self.maxDisplayedLogCharacters + 200_000
            if let cutIndex = log.index(log.startIndex, offsetBy: min(overflow, log.count), limitedBy: log.endIndex) {
                log = "…（前序日志已自动折叠以保持流畅，仅保留最新输出）…\n" + String(log[cutIndex...])
            }
        }
    }
    private func timestamp() -> String { dateFormatter.string(from: Date()) }
}

