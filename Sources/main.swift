import AppKit
import Foundation
import SwiftUI

struct ContentView: View {
    var body: some View {
        WorkspaceRootView()
    }
}

#if !SMOKE_TEST
@main
struct DECTEntryPoint {
    @MainActor static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "--mcp" {
            Foundation.exit(DECTMCPServer.run(Array(arguments.dropFirst())))
        }
        OneClickTableExportApp.main()
    }
}

struct OneClickTableExportApp: App {
    @NSApplicationDelegateAdaptor(WorkspaceApplicationDelegate.self) var appDelegate
    @StateObject private var menuRouter = WorkspaceMenuRouter()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        let openWorkspace = openWindow
        let _ = ExternalOpenRouter.shared.registerOpenWorkspace {
            openWorkspace(id: "workspace")
        }
        Window("表格工具", id: "workspace") {
            ContentView()
                .environmentObject(menuRouter)
                .onOpenURL { url in
                    ExternalOpenRouter.shared.enqueue(urls: [url])
                    ExternalOpenRouter.shared.bringMainWindowToFront()
                }
        }
            .handlesExternalEvents(matching: ["open", "dect", "*"])
            .windowStyle(.hiddenTitleBar)
            .windowToolbarStyle(.unified(showsTitle: false))
            .windowResizability(.contentMinSize)
            .defaultSize(width: 1440, height: 880)
            .commands {
                CommandMenu("表格工具") {
                    Button("选择 Project 目录…") {
                        menuRouter.pendingAction = .chooseScanRoot
                    }
                    Button("重新扫描工程") {
                        menuRouter.pendingAction = .rescanProjects
                    }
                    Button("管理项目…") {
                        menuRouter.pendingAction = .manageProjects
                    }
                    Divider()
                    Button("翻译 API 设置…") {
                        menuRouter.pendingAction = .translationSettings
                    }
                    Divider()
                    Button("版本与更新说明…") {
                        menuRouter.pendingAction = .updateNotes
                    }
                    Button("检查更新…") {
                        menuRouter.pendingAction = .checkForUpdates
                    }
                }
                CommandGroup(after: .help) {
                    Button("表格工具帮助") {
                        openWindow(id: "help")
                    }
                    .keyboardShortcut("?", modifiers: [.command, .shift])
                }
            }
        Window("表格工具帮助", id: "help") {
            AppHelpView()
        }
            .windowToolbarStyle(.unified)
            .windowResizability(.contentMinSize)
            .defaultSize(width: 980, height: 680)
        Settings {
            TranslationSettingsView(onSaved: { })
        }
    }
}
#else
@main
struct LanguageReaderSmokeTest {
    @MainActor static func main() {
        let paths = Array(CommandLine.arguments.dropFirst())
        if paths.first == "--gitlab-cloud-smoke" {
            do { try GitLabCloudSmokeTests.run() }
            catch { fputs("GitLab 回归失败：\(error.localizedDescription)\n", stderr); Foundation.exit(1) }
            return
        }
        if paths.first == "--clipboard-smoke" {
            do { try WorkspaceSmokeTests.clipboard() }
            catch { fputs("粘贴回归失败：\(error.localizedDescription)\n", stderr); Foundation.exit(1) }
            return
        }
        if paths.first == "--audio-smoke" {
            do { try AudioWorkspaceSmokeTests.run(projectPaths: Array(paths.dropFirst())) }
            catch { fputs("音频回归失败：\(error.localizedDescription)\n", stderr); Foundation.exit(1) }
            return
        }
        if paths.first == "--schedule-smoke" {
            do { try ActivityScheduleSmokeTests.run(projectPaths: Array(paths.dropFirst())) }
            catch { fputs("活动排期回归失败：\(error.localizedDescription)\n", stderr); Foundation.exit(1) }
            return
        }
        if paths.first == "--optimization-smoke" {
            do { try OptimizationSmokeTests.run() }
            catch { fputs("优化回归失败：\(error.localizedDescription)\n", stderr); Foundation.exit(1) }
            return
        }
        if paths.first == "--render-schedule-png", paths.count == 3 {
            do {
                let projectURL = URL(fileURLWithPath: paths[1], isDirectory: true)
                let dataURL = projectURL.appendingPathComponent("Config/Datas", isDirectory: true)
                guard let layout = ActivityScheduleResolver.resolve(projectRootURL: projectURL, dataRootURL: dataURL) else {
                    throw WorkspaceError(message: "未识别到活动排期表")
                }
                let doc = try ActivityScheduleIO.load(layout: layout, variant: .main)
                let orig = Dictionary(uniqueKeysWithValues: doc.items.map { ($0.id, $0) })
                let start = ScheduleDay.today.addingDays(-30)
                let end = start.addingDays(179)
                let proj = ActivityScheduleIO.project(
                    items: doc.items, originalByID: orig,
                    windowStart: start, windowEnd: end,
                    showWeekly: false, showPermanent: true, hideRetired: true, hideOutsideWindow: true,
                    shieldedKeys: [], customLaneOrder: [], searchText: ""
                )
                guard let png = ActivityScheduleExporter.renderPNG(
                    projection: proj, itemsByID: orig,
                    projectTitle: projectURL.lastPathComponent,
                    dayWidth: 24, showIssueNumber: false, chunkedPoster: true
                ) else {
                    throw WorkspaceError(message: "PNG 渲染失败")
                }
                try png.write(to: URL(fileURLWithPath: paths[2]))
                print("Rendered PNG: \(paths[2]) (\(png.count) bytes)")
            } catch {
                fputs("PNG 导出测试失败：\(error.localizedDescription)\n", stderr)
                Foundation.exit(1)
            }
            return
        }
        if paths.first == "--project-presentation-smoke" {
            do { try ProjectPresentationSmokeTests.run() }
            catch { fputs("项目显示设置回归失败：\(error.localizedDescription)\n", stderr); Foundation.exit(1) }
            return
        }
        if paths.first == "--close-smoke" {
            let app = NSApplication.shared
            let delegate = WorkspaceApplicationDelegate()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            var terminationRequests = 0
            let closeView = WorkspaceCloseBehavior.View { terminationRequests += 1 }
            window.contentView = closeView
            window.makeKeyAndOrderFront(nil)
            closeView.installCloseRoute()
            let button = window.standardWindowButton(.closeButton)!
            precondition(button.target === app && button.action == #selector(NSApplication.terminate(_:)))
            precondition(closeView.simulateWindowShouldCloseForTesting() == false && terminationRequests == 1)
            precondition(delegate.applicationShouldTerminateAfterLastWindowClosed(app))
            WorkspaceApplicationDelegate.hasUnsavedWork = { false }
            precondition(delegate.applicationShouldTerminate(app) == .terminateNow)
            WorkspaceApplicationDelegate.hasUnsavedWork = { true }
            for (response, expected) in [(NSApplication.ModalResponse.alertFirstButtonReturn, NSApplication.TerminateReply.terminateCancel),
                                         (.alertSecondButtonReturn, .terminateNow)] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { app.stopModal(withCode: response) }
                precondition(delegate.applicationShouldTerminate(app) == expected)
            }
            WorkspaceApplicationDelegate.isTerminatingForUpdate = true
            precondition(delegate.applicationShouldTerminate(app) == .terminateNow)
            WorkspaceApplicationDelegate.isTerminatingForUpdate = false
            precondition(window.contentView != nil)
            WorkspaceApplicationDelegate.hasUnsavedWork = nil
            print("关闭按钮退出路由、最后窗口退出策略、无修改退出、取消/确认退出提示、更新交接退出保护通过")
            return
        }
        if paths.first == "--updater-smoke" {
            do { try UpdaterSmokeTests.run() }
            catch { fputs("更新回归失败：\(error.localizedDescription)\n", stderr); Foundation.exit(1) }
            precondition(AppUpdater.isNewer("v1.6.0", than: "1.5.0"))
            precondition(AppUpdater.isNewer("v1.10.0", than: "1.9.0"))
            precondition(!AppUpdater.isNewer("v1.6.0", than: "1.6.0"))
            precondition(!AppUpdater.isNewer("v1.5.0", than: "1.6.0"))
            precondition(!AppUpdater.isNewer("v1.7.0-beta", than: "1.6.0"))
            print("更新版本比较：升级、相同版本、降级、多位版本号与预发布过滤通过")
            return
        }
        if paths.first == "--translation-settings-smoke" {
            do { try WorkspaceSmokeTests.translationSettings() }
            catch { fputs("翻译设置回归失败：\(error.localizedDescription)\n", stderr); Foundation.exit(1) }
            return
        }
        if paths.first == "--comparison-smoke", paths.count == 2 {
            do { try WorkspaceSmokeTests.compareAndTabs(paths[1]) }
            catch { fputs("对比回归失败：\(error.localizedDescription)\n", stderr); Foundation.exit(1) }
            return
        }
        if paths.first == "--git-history-smoke", paths.count == 2 {
            do { try WorkspaceSmokeTests.gitHistory(paths[1]) }
            catch { fputs("Git 历史回归失败：\(error.localizedDescription)\n", stderr); Foundation.exit(1) }
            return
        }
        if paths.first == "--project-scan-smoke", paths.count == 2 {
            do { try WorkspaceSmokeTests.projectDiscovery(paths[1]) }
            catch { fputs("项目扫描回归失败：\(error.localizedDescription)\n", stderr); Foundation.exit(1) }
            return
        }
        if paths.first == "--workspace-smoke" {
            do { try WorkspaceSmokeTests.run(Array(paths.dropFirst())) }
            catch { fputs("工作区回归失败：\(error.localizedDescription)\n", stderr); Foundation.exit(1) }
            return
        }
        if paths.first == "--cell-editing-smoke" {
            do { try CellEditingSmokeTests.run() }
            catch { fputs("单元格展开编辑回归失败：\(error.localizedDescription)\n", stderr); Foundation.exit(1) }
            return
        }
        if paths.first == "--language-workbook-smoke" {
            do { try LanguageWorkbookSmokeTests.run(Array(paths.dropFirst())) }
            catch { fputs("框架多语言回归失败：\(error.localizedDescription)\n", stderr); Foundation.exit(1) }
            return
        }
        if paths.first == "--framework-export-smoke" {
            do { try FrameworkExportSmokeTests.run(Array(paths.dropFirst())) }
            catch { fputs("框架导表回归失败：\(error.localizedDescription)\n", stderr); Foundation.exit(1) }
            return
        }
        if paths.first == "--grid-geometry-smoke" {
            do { try WorkspaceSmokeTests.gridGeometry() }
            catch { fputs("表格几何回归失败：\(error.localizedDescription)\n", stderr); Foundation.exit(1) }
            return
        }
        guard !paths.isEmpty else {
            fputs("请提供至少一个 TbLanguage.xlsx 路径。\n", stderr)
            Foundation.exit(64)
        }
        if paths.first == "--catalog" {
            do {
                let scanner = ProjectScanner()
                var discovered: [String: ExportProject] = [:]
                for rootPath in paths.dropFirst() {
                    let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true).standardizedFileURL
                    for project in try scanner.scan(root: rootURL) {
                        discovered[project.id] = project
                    }
                }
                let projects = discovered.values.sorted {
                    $0.displayPath.localizedStandardCompare($1.displayPath) == .orderedAscending
                }
                let tables = try ProjectTableScanner.scan(projects: projects)
                print("配置表：\(tables.count)")
                for table in tables where table.name == "TbLanguage.xlsx" {
                    print("  \(table.projectDisplayPath) · \(table.relativeDataPath)")
                }
            } catch {
                fputs("配置表扫描失败：\(error.localizedDescription)\n", stderr)
                Foundation.exit(1)
            }
            return
        }
        if paths.first == "--write-smoke", paths.count == 2 {
            let manager = FileManager.default
            let sourceURL = URL(fileURLWithPath: paths[1])
            let temporaryRoot = manager.temporaryDirectory
                .appendingPathComponent("OneClickTableExport-write-smoke-\(UUID().uuidString)", isDirectory: true)
            defer { try? manager.removeItem(at: temporaryRoot) }
            do {
                try manager.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
                let temporaryWorkbook = temporaryRoot.appendingPathComponent("TbLanguage.xlsx")
                let originalData = try Data(contentsOf: sourceURL)
                try manager.copyItem(at: sourceURL, to: temporaryWorkbook)
                let workbook = try LanguageWorkbookReader.read(fileURL: temporaryWorkbook)
                guard let entry = workbook.entries.first,
                      let japanese = workbook.languageColumns.first(where: { $0.code == "ja" }) else {
                    throw LanguageWorkbookReaderError(message: "测试语言表缺少词条或日文列。")
                }
                let requested = "Smoke <&> \u{0001}{0}"
                let expected = "Smoke <&> {0}"
                let updatedWorkbook = try LanguageWorkbookWriter.write(
                    fileURL: temporaryWorkbook,
                    updates: [.init(rowIndex: entry.rowIndex, columnIndex: japanese.columnIndex, languageCode: japanese.code, value: requested)]
                )
                guard updatedWorkbook.entries.first(where: { $0.rowIndex == entry.rowIndex })?.translations[japanese.code] == expected,
                      try Data(contentsOf: sourceURL) == originalData
                else {
                    throw LanguageWorkbookReaderError(message: "语言表直写验证失败。")
                }
                print("语言表直写：通过（特殊字符保留、无效 XML 控制字符已剔除、源表未改）")
            } catch {
                fputs("语言表直写验证失败：\(error.localizedDescription)\n", stderr)
                Foundation.exit(1)
            }
            return
        }
        if paths.first == "--batch-write-smoke", paths.count == 2 {
            let manager = FileManager.default
            let sourceURL = URL(fileURLWithPath: paths[1])
            let temporaryRoot = manager.temporaryDirectory
                .appendingPathComponent("OneClickTableExport-batch-write-smoke-\(UUID().uuidString)", isDirectory: true)
            defer { try? manager.removeItem(at: temporaryRoot) }
            do {
                try manager.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
                let temporaryWorkbook = temporaryRoot.appendingPathComponent("TbLanguage.xlsx")
                let originalData = try Data(contentsOf: sourceURL)
                try manager.copyItem(at: sourceURL, to: temporaryWorkbook)
                let workbook = try LanguageWorkbookReader.read(fileURL: temporaryWorkbook)
                guard let japanese = workbook.languageColumns.first(where: { $0.code == "ja" }) else {
                    throw LanguageWorkbookReaderError(message: "测试语言表缺少日文列。")
                }
                let sourceEntries = Array(workbook.entries.prefix(120))
                guard !sourceEntries.isEmpty else {
                    throw LanguageWorkbookReaderError(message: "测试语言表没有可写入的词条。")
                }
                let updates = sourceEntries.map { entry in
                    LocalizationCellUpdate(
                        rowIndex: entry.rowIndex,
                        columnIndex: japanese.columnIndex,
                        languageCode: japanese.code,
                        value: "Batch \(entry.rowIndex) <&> \u{0001}{0}"
                    )
                }
                let updatedWorkbook = try LanguageWorkbookWriter.write(fileURL: temporaryWorkbook, updates: updates)
                let allValidated = sourceEntries.allSatisfy { entry in
                    updatedWorkbook.entries.first(where: { $0.rowIndex == entry.rowIndex })?.translations[japanese.code]
                        == "Batch \(entry.rowIndex) <&> {0}"
                }
                guard allValidated, try Data(contentsOf: sourceURL) == originalData else {
                    throw LanguageWorkbookReaderError(message: "批量语言表直写验证失败。")
                }
                print("语言表批量直写：通过（120 个单元格、无效 XML 控制字符已剔除、源表未改）")
            } catch {
                fputs("语言表批量直写验证失败：\(error.localizedDescription)\n", stderr)
                Foundation.exit(1)
            }
            return
        }
        if paths.first == "--wide-batch-write-smoke", paths.count == 2 {
            let manager = FileManager.default
            let sourceURL = URL(fileURLWithPath: paths[1])
            let temporaryRoot = manager.temporaryDirectory
                .appendingPathComponent("OneClickTableExport-wide-batch-write-smoke-\(UUID().uuidString)", isDirectory: true)
            defer { try? manager.removeItem(at: temporaryRoot) }
            do {
                try manager.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
                let temporaryWorkbook = temporaryRoot.appendingPathComponent("TbLanguage.xlsx")
                let originalData = try Data(contentsOf: sourceURL)
                try manager.copyItem(at: sourceURL, to: temporaryWorkbook)
                let workbook = try LanguageWorkbookReader.read(fileURL: temporaryWorkbook)
                let sourceEntries = Array(workbook.entries.prefix(80))
                guard !sourceEntries.isEmpty, !workbook.languageColumns.isEmpty else {
                    throw LanguageWorkbookReaderError(message: "测试语言表缺少可写入的词条或语言列。")
                }

                let requestedValue: (LocalizationEntry, LocalizationLanguageColumn) -> String = { entry, language in
                    "Wide \(entry.rowIndex)/\(language.code) <&> \\\"' {0} {1} <color=#12ABEF>glass</color>\\nLine\\tTab\u{0001} 😀"
                }
                let updates = sourceEntries.flatMap { entry in
                    workbook.languageColumns.map { language in
                        LocalizationCellUpdate(
                            rowIndex: entry.rowIndex,
                            columnIndex: language.columnIndex,
                            languageCode: language.code,
                            value: requestedValue(entry, language)
                        )
                    }
                }
                let updatedWorkbook = try LanguageWorkbookWriter.write(fileURL: temporaryWorkbook, updates: updates)
                let allValidated = updates.allSatisfy { update in
                    updatedWorkbook.entries.first(where: { $0.rowIndex == update.rowIndex })?
                        .translations[update.languageCode]
                        == update.value.replacingOccurrences(of: "\u{0001}", with: "")
                }
                guard allValidated, try Data(contentsOf: sourceURL) == originalData else {
                    throw LanguageWorkbookReaderError(message: "跨语言批量语言表直写验证失败。")
                }
                print("语言表跨语言批量直写：通过（\(updates.count) 个单元格、特殊字符和空单元格均已校验、源表未改）")
            } catch {
                fputs("语言表跨语言批量直写验证失败：\(error.localizedDescription)\\n", stderr)
                Foundation.exit(1)
            }
            return
        }
        if paths.first == "--missing-translation-write-smoke", paths.count == 2 || paths.count == 3 {
            let manager = FileManager.default
            let sourceURL = URL(fileURLWithPath: paths[1])
            let temporaryRoot = manager.temporaryDirectory
                .appendingPathComponent("OneClickTableExport-missing-translation-write-smoke-\(UUID().uuidString)", isDirectory: true)
            defer { try? manager.removeItem(at: temporaryRoot) }
            do {
                try manager.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
                let temporaryWorkbook = temporaryRoot.appendingPathComponent("TbLanguage.xlsx")
                let originalData = try Data(contentsOf: sourceURL)
                try manager.copyItem(at: sourceURL, to: temporaryWorkbook)
                let workbook = try LanguageWorkbookReader.read(fileURL: temporaryWorkbook)

                // Mirror “翻译全部缺失”: prefer Chinese source text, then
                // English, and only write its currently blank target cells.
                let updates = workbook.entries.flatMap { entry -> [LocalizationCellUpdate] in
                    let chinese = entry.translations["zh-CN"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let english = entry.translations["en"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let sourceLanguage = !chinese.isEmpty ? "zh-CN" : (!english.isEmpty ? "en" : nil)
                    guard let sourceLanguage else { return [] }
                    return workbook.languageColumns.compactMap { language in
                        guard language.code != sourceLanguage,
                              (entry.translations[language.code] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        else { return nil }
                        return LocalizationCellUpdate(
                            rowIndex: entry.rowIndex,
                            columnIndex: language.columnIndex,
                            languageCode: language.code,
                            value: "Missing \(entry.rowIndex)/\(language.code) <&> \\\"' {0} <color=#12ABEF>glass</color>\\nLine\\tTab\u{0001} 😀"
                        )
                    }
                }
                guard !updates.isEmpty else {
                    print("缺失翻译写入模拟：跳过（当前语言表没有可翻译的空白单元格，源表未改）")
                    return
                }

                let requestedLimit = paths.count == 3 ? Int(paths[2]) : nil
                guard requestedLimit.map({ $0 > 0 }) ?? true else {
                    throw LanguageWorkbookReaderError(message: "测试单元格数量必须是正整数。")
                }
                let selectedUpdates = requestedLimit.map { Array(updates.prefix($0)) } ?? updates
                guard !selectedUpdates.isEmpty else {
                    throw LanguageWorkbookReaderError(message: "测试单元格数量超出当前语言表的可翻译范围。")
                }

                let lastUpdate = selectedUpdates[selectedUpdates.count - 1]
                print("缺失翻译写入模拟：测试至第 \(selectedUpdates.count) 项（Sheet1 第 \(lastUpdate.rowIndex) 行、\(lastUpdate.languageCode)）")
                let updatedWorkbook = try LanguageWorkbookWriter.write(fileURL: temporaryWorkbook, updates: selectedUpdates)
                let allValidated = selectedUpdates.allSatisfy { update in
                    updatedWorkbook.entries.first(where: { $0.rowIndex == update.rowIndex })?
                        .translations[update.languageCode]
                        == update.value.replacingOccurrences(of: "\u{0001}", with: "")
                }
                guard allValidated, try Data(contentsOf: sourceURL) == originalData else {
                    throw LanguageWorkbookReaderError(message: "缺失翻译写入模拟验证失败。")
                }
                print("缺失翻译写入模拟：通过（\(selectedUpdates.count)/\(updates.count) 个当前空白目标单元格、源表未改）")
            } catch {
                fputs("缺失翻译写入模拟失败：\(error.localizedDescription)\\n", stderr)
                Foundation.exit(1)
            }
            return
        }
        if paths.first == "--content-import-smoke", paths.count == 3 {
            let manager = FileManager.default
            let sourceURL = URL(fileURLWithPath: paths[1])
            let targetURL = URL(fileURLWithPath: paths[2])
            let temporaryRoot = manager.temporaryDirectory
                .appendingPathComponent("OneClickTableExport-content-smoke-\(UUID().uuidString)", isDirectory: true)
            defer { try? manager.removeItem(at: temporaryRoot) }
            do {
                try manager.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
                let temporarySource = temporaryRoot.appendingPathComponent("source.xlsx")
                let temporaryTarget = temporaryRoot.appendingPathComponent("target.xlsx")
                let originalSourceData = try Data(contentsOf: sourceURL)
                try manager.copyItem(at: sourceURL, to: temporarySource)
                try manager.copyItem(at: targetURL, to: temporaryTarget)
                let sourceWorkbook = try LanguageWorkbookReader.read(fileURL: temporarySource)
                try WorkbookContentImporter.importSheet1Content(from: temporarySource, into: temporaryTarget)
                let targetWorkbook = try LanguageWorkbookReader.read(fileURL: temporaryTarget)
                guard try Data(contentsOf: temporarySource) == originalSourceData,
                      sourceWorkbook.entries.count == targetWorkbook.entries.count,
                      sourceWorkbook.entries.first?.key == targetWorkbook.entries.first?.key
                else {
                    throw LanguageWorkbookReaderError(message: "Sheet1 内容导入校验失败。")
                }
                print("Sheet1 内容导入：通过（源表未改，目标内容已替换）")
            } catch {
                fputs("Sheet1 内容导入验证失败：\(error.localizedDescription)\n", stderr)
                Foundation.exit(1)
            }
            return
        }
        for path in paths {
            do {
                let workbook = try LanguageWorkbookReader.read(fileURL: URL(fileURLWithPath: path))
                let languageNames = workbook.languageColumns.map(\.displayName).joined(separator: ", ")
                let exampleKey = workbook.entries.first?.key ?? "（无词条）"
                print("\(path)\n  词条：\(workbook.entries.count)\n  语言：\(workbook.languageColumns.count) [\(languageNames)]\n  首个 key：\(exampleKey)")
            } catch {
                fputs("\(path)：\(error.localizedDescription)\n", stderr)
                Foundation.exit(1)
            }
        }
    }
}
#endif
