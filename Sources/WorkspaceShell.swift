import AppKit
import Combine
import Dispatch
import SwiftUI
import UniformTypeIdentifiers

enum WorkspaceMenuAction: Equatable {
    case chooseScanRoot
    case rescanProjects
    case manageProjects
    case translationSettings
    case updateNotes
    case checkForUpdates
}

@MainActor
final class WorkspaceMenuRouter: ObservableObject {
    @Published var pendingAction: WorkspaceMenuAction?
}

@MainActor
final class TableWorkspaceModel: ObservableObject {
    @Published var openIDs: [String] = []
    @Published private(set) var activeID: String?
    @Published private(set) var cachedPaneIDs: [String] = []
    private var previewID: String?
    private let paneCacheLimit = 5
    private let minimumPaneCacheBudgetBytes = 64 * 1_024 * 1_024
    private let maximumPaneCacheBudgetBytes = 256 * 1_024 * 1_024
    private var memoryPressureLevel = 0
    @Published var split = false
    @Published var favorites = Set(UserDefaults.standard.stringArray(forKey: "favoriteConfigTables") ?? [])
    @Published var onlyFavorites = false
    @Published var peerSearch = ""
    @Published var pickerProjectID: String?
    @Published var showsPeerPicker = false
    private var documents: [String: GridEditorModel] = [:]
    private var metadata: [String: ProjectTable] = [:]
    private var observers: [String: AnyCancellable] = [:]
    private var monitor: AnyCancellable?
    private var activeObserver: NSObjectProtocol?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    init() {
        monitor = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self, NSApp.isActive, !self.openIDs.isEmpty else { return }
            self.refreshVisibleDocuments()
        }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshVisibleDocuments() }
        }
        let pressureSource = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical], queue: .main)
        pressureSource.setEventHandler { [weak self, weak pressureSource] in
            guard let pressureSource else { return }
            let events = pressureSource.data
            let critical = events.contains(.critical)
            let warning = events.contains(.warning)
            Task { @MainActor [weak self] in
                self?.updateMemoryPressure(critical: critical, warning: warning)
            }
        }
        pressureSource.resume()
        memoryPressureSource = pressureSource
    }
    deinit {
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    }
    private func refreshVisibleDocuments() {
        let targets = split ? openIDs : (activeID.map { [$0] } ?? [])
        for id in targets { documents[id]?.refreshIfChanged() }
    }
    var hasPendingChanges: Bool { documents.values.contains { $0.hasPendingChanges } }
    var isBusy: Bool { documents.values.contains(where: \.isBusy) }
    func editor(_ id: String) -> GridEditorModel? { documents[id] }
    func table(_ id: String) -> ProjectTable? { metadata[id] }
    func preview(_ table: ProjectTable) {
        guard !split else { open(table); return }
        guard !openIDs.contains(table.id) else { activate(table.id); return }
        if let id = previewID, id != table.id, documents[id]?.hasPendingChanges == false {
            retainPane(id)
            openIDs.removeAll { $0 == id }
        }
        open(table)
        previewID = table.id
    }
    func open(_ table: ProjectTable) {
        let wasOpen = openIDs.contains(table.id)
        metadata[table.id] = table
        if documents[table.id] == nil {
            let editor = GridEditorModel(); documents[table.id] = editor
            // Only forward tab-chrome state changes (dirty indicator / busy state)
            // so cell selection and typing stay local to the active GridEditorView.
            observers[table.id] = Publishers.CombineLatest4(
                editor.$changes.map(\.isEmpty),
                editor.$insertions.map(\.isEmpty),
                editor.$sheetDrafts.map(\.isEmpty),
                editor.$isBusy
            )
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 && $0.2 == $1.2 && $0.3 == $1.3 }
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            editor.load(table.fileURL)
        } else if !wasOpen {
            documents[table.id]?.refreshIfChanged()
        }
        if !openIDs.contains(table.id) { openIDs.append(table.id) }
        activate(table.id)
    }
    func activate(_ id: String) {
        guard openIDs.contains(id), documents[id] != nil else { return }
        activeID = id
        retainPane(id)
    }
    private func retainPane(_ id: String) {
        if cachedPaneIDs.last != id {
            cachedPaneIDs.removeAll { $0 == id }
            cachedPaneIDs.append(id)
        }
        trimCachedPanes()
    }
    private var paneCacheBudgetBytes: Int {
        let memoryBased = Int(ProcessInfo.processInfo.physicalMemory / 64)
        let normalBudget = min(maximumPaneCacheBudgetBytes, max(minimumPaneCacheBudgetBytes, memoryBased))
        switch memoryPressureLevel {
        case 2: return normalBudget / 4
        case 1: return normalBudget / 2
        default: return normalBudget
        }
    }
    private var paneCacheCountLimit: Int {
        switch memoryPressureLevel {
        case 2: return 1
        case 1: return 2
        default: return paneCacheLimit
        }
    }
    private var cachedPaneMemoryBytes: Int {
        cachedPaneIDs.reduce(0) { total, id in
            total + (documents[id]?.snapshot?.estimatedPaneCacheBytes ?? 1_048_576)
        }
    }
    private func trimCachedPanes() {
        while cachedPaneIDs.count > paneCacheCountLimit || cachedPaneMemoryBytes > paneCacheBudgetBytes {
            guard let index = cachedPaneIDs.firstIndex(where: { $0 != activeID }) else { break }
            let expired = cachedPaneIDs.remove(at: index)
            discardCachedPane(expired)
        }
    }
    private func updateMemoryPressure(critical: Bool, warning: Bool) {
        memoryPressureLevel = critical ? 2 : warning ? 1 : 0
        trimCachedPanes()
    }
    private func discardCachedPane(_ id: String) {
        guard !openIDs.contains(id), activeID != id,
              documents[id]?.hasPendingChanges != true,
              documents[id]?.isBusy != true else { return }
        observers[id] = nil
        documents[id] = nil
        metadata[id] = nil
        if previewID == id { previewID = nil }
    }
    func openFile(_ file: URL, label: String) {
        open(ProjectTable(projectID: "", projectDisplayPath: label, fileURL: file,
                          relativeDataPath: file.lastPathComponent, byteCount: 0, modifiedAt: nil))
    }
    func close(_ id: String) {
        guard let editor = documents[id], !editor.isBusy else { return }
        if editor.hasPendingChanges {
            let alert = NSAlert()
            alert.messageText = "关闭前保存 \(metadata[id]?.name ?? "表格")？"
            let detail = editor.insertions.isEmpty
                ? "此表有 \(editor.changes.count) 个未保存修改。"
                : "此表有 \(editor.changes.count) 个单元格修改和 \(editor.insertions.count) 次行列调整未保存。"
            alert.informativeText = detail
            alert.addButton(withTitle: "保存并关闭"); alert.addButton(withTitle: "取消"); alert.addButton(withTitle: "不保存")
            let result = alert.runModal()
            if result == .alertFirstButtonReturn { editor.save { self.remove(id) }; return }
            if result != .alertThirdButtonReturn { return }
        }
        remove(id)
    }
    private func remove(_ id: String) {
        let index = openIDs.firstIndex(of: id) ?? 0
        openIDs.removeAll { $0 == id }
        cachedPaneIDs.removeAll { $0 == id }
        if previewID == id { previewID = nil }
        observers[id] = nil; documents[id] = nil; metadata[id] = nil
        if activeID == id {
            if openIDs.isEmpty { activeID = nil }
            else { activate(openIDs[min(index, openIDs.count - 1)]) }
        }
    }
    func toggleFavorite(_ id: String) {
        if favorites.contains(id) { favorites.remove(id) } else { favorites.insert(id) }
        UserDefaults.standard.set(Array(favorites), forKey: "favoriteConfigTables")
    }
    func saveProject(_ project: ExportProject, dataRoot: URL? = nil, completion: @escaping () -> Void) {
        let root = (dataRoot ?? project.rootURL).standardizedFileURL.path + "/"
        let editors = documents.values.filter { $0.snapshot?.fileURL.standardizedFileURL.path.hasPrefix(root) == true && $0.hasPendingChanges }
        func next(_ offset: Int) {
            guard offset < editors.count else { completion(); return }
            editors[offset].save { next(offset + 1) }
        }
        next(0)
    }
}

struct TableWorkspaceView: View {
    let projects: [ExportProject]
    let projectID: String?
    @ObservedObject var catalog: ProjectTableBrowserViewModel
    @ObservedObject var workspace: TableWorkspaceModel
    let exportAction: (ExportProject) -> Void
    var visibleTables: [ProjectTable] {
        catalog.filteredTables.filter { !workspace.onlyFavorites || workspace.favorites.contains($0.id) }
            .sorted { $0.relativeDataPath.localizedStandardCompare($1.relativeDataPath) == .orderedAscending }
    }
    var body: some View {
        GeometryReader { geometry in
            HSplitView {
                sidebar.frame(minWidth: 210, idealWidth: 240, maxWidth: 310, maxHeight: .infinity)
                VStack(spacing: 0) {
                    HStack {
                        Label("表格工作区", systemImage: "rectangle.split.3x1").font(.subheadline.weight(.medium))
                        Spacer()
                        Text("外部修改自动刷新").font(.caption).foregroundStyle(.secondary)
                        Button { workspace.showsPeerPicker = true } label: { Label("添加表格", systemImage: "plus") }
                        Toggle("多表并排", isOn: $workspace.split).toggleStyle(.switch).controlSize(.small)
                    }.padding(12)
                    Divider()
                    tabBar
                    Divider()
                    if workspace.openIDs.isEmpty {
                        ContentUnavailableView("选择配置表", systemImage: "tablecells", description: Text("单击在工具内编辑，双击用默认表格应用打开。"))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        GeometryReader { area in
                            if workspace.split {
                                ScrollView(.horizontal) {
                                    HStack(spacing: 1) {
                                        ForEach(workspace.openIDs, id: \.self) { id in
                                            pane(id).frame(width: max(390, (area.size.width - CGFloat(workspace.openIDs.count - 1)) / CGFloat(max(1, workspace.openIDs.count))), height: max(1, area.size.height - 14))
                                        }
                                    }.frame(height: max(1, area.size.height - 14)).background(Color(nsColor: .separatorColor))
                                }.frame(width: area.size.width, height: area.size.height).clipped()
                            } else if let id = workspace.activeID {
                                ZStack {
                                    ForEach(workspace.cachedPaneIDs, id: \.self) { cachedID in
                                        pane(cachedID)
                                            .frame(width: area.size.width, height: area.size.height)
                                            .opacity(cachedID == id ? 1 : 0)
                                            .allowsHitTesting(cachedID == id)
                                            .accessibilityHidden(cachedID != id)
                                            .zIndex(cachedID == id ? 1 : 0)
                                    }
                                }.frame(width: area.size.width, height: area.size.height)
                            }
                        }
                    }
                }.frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }.frame(width: geometry.size.width, height: geometry.size.height)
        }
        .task { prepare() }
        .onChange(of: projectID) { _, _ in prepare() }
        .onChange(of: catalog.tables.count) { _, _ in openInitial() }
        .popover(isPresented: $workspace.showsPeerPicker) {
            VStack(alignment: .leading, spacing: 12) {
                Text("添加到工作区").font(.headline)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        Button("全部") { workspace.pickerProjectID = nil }
                        ForEach(projects) { project in Button(project.name) { workspace.pickerProjectID = project.id } }
                    }.controlSize(.small)
                }
                Text(workspace.pickerProjectID.flatMap { id in projects.first { $0.id == id }?.name } ?? "全部项目").font(.caption).foregroundStyle(.secondary)
                TextField("搜索表名或路径", text: $workspace.peerSearch).textFieldStyle(.roundedBorder)
                List {
                    ForEach(catalog.tables.filter {
                        (workspace.pickerProjectID == nil || $0.projectID == workspace.pickerProjectID)
                        && (workspace.peerSearch.isEmpty || $0.relativeDataPath.localizedCaseInsensitiveContains(workspace.peerSearch))
                    }) { table in
                        Button {
                            workspace.open(table); workspace.showsPeerPicker = false
                        } label: {
                            VStack(alignment: .leading) {
                                Text(table.name); Text("\(table.projectDisplayPath) · \(table.relativeDataPath)").font(.caption).foregroundStyle(.secondary)
                            }
                        }.buttonStyle(.plain)
                    }
                }
                Button("从文件选择…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [UTType(filenameExtension: "xlsx") ?? .data]
                    panel.allowsMultipleSelection = true
                    if panel.runModal() == .OK { for url in panel.urls { workspace.openFile(url, label: url.deletingLastPathComponent().lastPathComponent) }; workspace.showsPeerPicker = false }
                }
            }.padding(16).frame(width: 450, height: 480)
        }
    }
    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text("配置表").font(.headline)
                Text("\(visibleTables.count)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { workspace.onlyFavorites.toggle() } label: { Image(systemName: workspace.onlyFavorites ? "star.fill" : "star") }.help("只看收藏")
                Button { catalog.refresh(available: projects) } label: { Image(systemName: "arrow.clockwise") }.disabled(catalog.isLoading)
            }.padding(12)
            TextField("搜索表名或路径", text: $catalog.searchText).textFieldStyle(.roundedBorder).padding(.horizontal, 10).padding(.bottom, 8)
            List(selection: Binding(get: { catalog.selectedTableID }, set: { id in
                catalog.selectTable(id, available: projects)
                if let table = catalog.selectedTable { workspace.preview(table) }
            })) {
                ForEach(visibleTables) { table in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(table.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                            if table.relativeDataPath != table.name { Text(table.relativeDataPath).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                        }
                        Spacer(minLength: 2)
                        if workspace.favorites.contains(table.id) { Image(systemName: "star.fill").font(.caption2).foregroundStyle(.orange) }
                    }.padding(.vertical, 5).contentShape(Rectangle()).tag(table.id)
                        .simultaneousGesture(TapGesture(count: 1).onEnded { workspace.preview(table) })
                        .simultaneousGesture(TapGesture(count: 2).onEnded { NSWorkspace.shared.open(table.fileURL) })
                        .contextMenu {
                            Button(workspace.favorites.contains(table.id) ? "取消收藏" : "收藏") { workspace.toggleFavorite(table.id) }
                            Button("在工具内打开") { workspace.open(table) }
                            Button("外部打开") { NSWorkspace.shared.open(table.fileURL) }
                            Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([table.fileURL]) }
                        }
                }
            }.listStyle(.plain).scrollContentBackground(.hidden).background(Color(nsColor: .textBackgroundColor)).frame(maxHeight: .infinity)
            Text("单击编辑 · 双击外部打开 · 右键收藏").font(.caption2).foregroundStyle(.secondary).padding(10)
        }.background(Color(nsColor: .textBackgroundColor))
    }
    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(workspace.openIDs, id: \.self) { id in
                    HStack(spacing: 6) {
                        Button { workspace.activate(id) } label: {
                            Text("\(workspace.table(id)?.projectDisplayPath ?? "") · \(workspace.table(id)?.name ?? "")\(workspace.editor(id)?.hasPendingChanges == true ? " ●" : "")")
                                .font(.caption).lineLimit(1)
                        }.buttonStyle(.plain)
                        Button { workspace.close(id) } label: { Image(systemName: "xmark").font(.caption2) }.buttonStyle(.plain).help("关闭此表")
                    }.padding(8).background(workspace.activeID == id ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                }
            }.padding(8)
        }.frame(height: workspace.openIDs.isEmpty ? 0 : 45)
    }
    @ViewBuilder private func pane(_ id: String) -> some View {
        if let editor = workspace.editor(id), let table = workspace.table(id) {
            GridEditorPane(model: editor, title: table.projectDisplayPath,
                exportAction: projects.first(where: { $0.id == table.projectID }).map { project in { exportAction(project) } },
                showsSelectionBorder: workspace.split && workspace.activeID == id)
                .id(id).frame(maxWidth: .infinity, maxHeight: .infinity)
                .onAppear { [weak workspace] in
                    editor.onActivate = { [weak workspace] in workspace?.activate(id) }
                }
        }
    }
    private func prepare() {
        catalog.prepare(available: projects, preferredProjectID: projectID)
        catalog.selectProject(projectID, available: projects)
        openInitial()
    }
    private func openInitial() {
        if workspace.openIDs.isEmpty, let table = catalog.selectedTable { workspace.preview(table) }
    }
}

// Route the main window's close button through the normal quit confirmation
// before closing anything, so cancelling keeps the workspace visible.
// SwiftUI may replace the window delegate and the standard close action after
// the view is attached, so both routes are repaired whenever the window comes
// back to the front and once more on the next run-loop turns.
final class WorkspaceCloseDelegateProxy: NSObject, NSWindowDelegate {
    weak var original: NSWindowDelegate?
    private let requestTermination: () -> Void
    private var isRequestingTermination = false

    init(original: NSWindowDelegate?, requestTermination: @escaping () -> Void) {
        self.original = original
        self.requestTermination = requestTermination
        super.init()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !isRequestingTermination else { return true }
        isRequestingTermination = true
        requestTermination()
        DispatchQueue.main.async { [weak self] in self?.isRequestingTermination = false }
        // NSApplication.terminate(_:) decides whether the application may
        // quit. The window must remain open if that decision is cancelled.
        return false
    }

    override func responds(to selector: Selector) -> Bool {
        if selector == #selector(NSWindowDelegate.windowShouldClose(_:)) { return true }
        return original?.responds(to: selector) == true || super.responds(to: selector)
    }

    override func forwardingTarget(for selector: Selector) -> Any? {
        if let original, original.responds(to: selector) { return original }
        return super.forwardingTarget(for: selector)
    }
}

struct WorkspaceCloseBehavior: NSViewRepresentable {
    final class View: NSView {
        private let onTerminate: () -> Void
        private var closeObserver: NSObjectProtocol?
        private var delegateProxy: WorkspaceCloseDelegateProxy?

        init(onTerminate: @escaping () -> Void = { NSApplication.shared.terminate(nil) }) {
            self.onTerminate = onTerminate
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        deinit {
            if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
            closeObserver = nil
            guard let window else { return }
            closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.installCloseRoute()
            }
            installCloseRoute()
            // The standard buttons can be created after the representable is
            // attached. Retry after SwiftUI/AppKit finish that window pass.
            DispatchQueue.main.async { [weak self] in self?.installCloseRoute() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.installCloseRoute()
            }
        }

        func installCloseRoute() {
            guard let window else { return }
            if let button = window.standardWindowButton(.closeButton) {
                button.target = NSApplication.shared
                button.action = #selector(NSApplication.terminate(_:))
            }
            if let current = window.delegate as? WorkspaceCloseDelegateProxy {
                delegateProxy = current
            } else {
                let proxy = WorkspaceCloseDelegateProxy(
                    original: window.delegate,
                    requestTermination: onTerminate
                )
                delegateProxy = proxy
                window.delegate = proxy
            }
        }

        // Used by the smoke test to exercise the default NSWindow close path
        // without terminating the test process.
        @discardableResult
        func simulateWindowShouldCloseForTesting() -> Bool {
            installCloseRoute()
            return delegateProxy?.windowShouldClose(window!) ?? true
        }
    }

    func makeNSView(context: Context) -> View { View() }
    func updateNSView(_ nsView: View, context: Context) { nsView.installCloseRoute() }
}

final class WorkspaceApplicationDelegate: NSObject, NSApplicationDelegate {
    static var hasUnsavedWork: (() -> Bool)?
    // The updater has already validated the new bundle and handed replacement
    // to the detached installer. At that point updater.busy must not be
    // interpreted as unsaved user work, otherwise the installer waits for an
    // application that is waiting for its own termination confirmation.
    static var isTerminatingForUpdate = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.isTerminatingForUpdate = false
        UpdateInstaller.acknowledgeLaunch()
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.isTerminatingForUpdate { return .terminateNow }
        guard Self.hasUnsavedWork?() == true else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "还有未保存的表格修改或正在执行的任务"
        alert.informativeText = "选择继续编辑可回到工作区保存。翻译草稿已保存在本机，可在下次打开时恢复。"
        alert.addButton(withTitle: "继续编辑"); alert.addButton(withTitle: "退出")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
}

struct WorkspaceRootView: View {
    @EnvironmentObject private var menuRouter: WorkspaceMenuRouter
    @StateObject private var updater = AppUpdater()
    @StateObject private var exporter = ExportViewModel()
    @StateObject private var language = LanguageBrowserViewModel()
    @StateObject private var catalog = ProjectTableBrowserViewModel()
    @StateObject private var workspace = TableWorkspaceModel()
    @StateObject private var comparison = FolderComparisonModel()
    @StateObject private var audio = AudioWorkspaceModel()
    @StateObject private var schedule = ActivityScheduleViewModel()
    @StateObject private var cloud = GitLabCloudModel()
    @State private var audioDropTargeted = false
    @State private var projectCapabilities = ProjectCapabilities()
    @AppStorage("workspaceSection") private var section = "tables"
    private let exportButtonHeight: CGFloat = 30
    private struct LocalInventory: Equatable {
        let projects: [URL]
        let ready: Bool
    }
    private struct ProjectCapabilities: Equatable {
        var projectID: String? = nil
        var scheduleAvailable = false
        var frameworkAvailable = false
        var hasFrameworkTables = false
    }
    private struct CapabilityProbeKey: Equatable {
        let projectID: String?
        let hasScanned: Bool
        let isExporting: Bool
    }

    private var scheduleAvailable: Bool {
        cloud.selectedProject == nil && projectCapabilities.scheduleAvailable
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Label("表格工具", systemImage: "square.grid.3x3.fill").font(.headline).foregroundStyle(.tint)
                WorkspaceSectionPicker(selection: $section, cloudSelected: cloud.selectedProject != nil, scheduleAvailable: scheduleAvailable)
                    .frame(width: scheduleAvailable ? 554 : 465, height: 24)
                Spacer()
                Menu {
                    Button("选择 Project 目录…") { exporter.chooseScanRoot() }
                    Button("重新扫描工程") { exporter.scan() }
                    Button("管理项目…") { exporter.showsProjectManagement = true }.disabled(exporter.projects.isEmpty)
                    if cloud.user == nil {
                        Button("登录公司 GitLab…") { cloud.showsLogin = true }
                    } else {
                        Button("刷新云端项目") { cloud.refresh() }
                        Button("退出 GitLab 登录") { Task { await cloud.signOut() } }
                    }
                    Button("翻译 API 设置…") { language.showsTranslationSettings = true }.disabled(cloud.selectedProject != nil)
                    Divider()
                    Text("版本 \(AppUpdater.currentVersion)")
                    Button("版本与更新说明…") { updater.showsPanel = true; Task { await updater.check() } }
                    Button("检查更新…") { Task { await updater.check() } }
                } label: { Label("工具设置", systemImage: "gearshape").labelStyle(.iconOnly) }
                    .menuIndicator(.hidden).fixedSize().help("工具设置").disabled(projectActionsDisabled)
                HStack(spacing: 8) {
                    Button { exportCurrent() } label: {
                        Label(exporter.isExporting ? "正在导表…" : "导表", systemImage: "play.fill")
                    }.buttonStyle(.borderedProminent).disabled(cloud.selectedProject != nil || exporter.selectedProject == nil || exporter.isExporting || language.isBusy || workspace.isBusy || schedule.isWriting)
                        .controlSize(.regular).frame(height: exportButtonHeight)
                        .keyboardShortcut(.return, modifiers: .command)
                    let frameworkAvailable = projectCapabilities.frameworkAvailable
                    if cloud.selectedProject != nil || projectCapabilities.hasFrameworkTables {
                        Button { if let project = exporter.selectedProject { runExport(project, kind: .framework) } } label: {
                            Label(exporter.isExporting && exporter.activeExportKind == .framework ? "正在导出框架表…" : "导出框架表", systemImage: "square.stack.3d.up")
                        }
                        .buttonStyle(.bordered).controlSize(.regular)
                        .frame(height: exportButtonHeight)
                        .disabled(cloud.selectedProject != nil || exporter.isExporting || language.isBusy || workspace.isBusy || !frameworkAvailable)
                        .help(cloud.selectedProject != nil ? "GitLab 项目只读" : (frameworkAvailable
                            ? "使用当前项目的 gen_framework.sh 导出框架 Excel 配置表"
                            : "发现框架表，但缺少有效的 gen_framework.sh、luban_framework.conf 或框架数据目录"))
                    }
                }
            }.frame(height: 32).padding(.horizontal, 18).padding(.vertical, 12)
            WorkspaceProjectSplit(local: localProjectBar, cloud: cloudProjectBar)
                .padding(.horizontal, 18).padding(.bottom, 10)
            Divider()
            Group {
                if cloud.selectedProject != nil {
                    GitLabCloudWorkspace(cloud: cloud, section: section, localProjects: exporter.projects, localSelection: exporter.selectedID)
                } else {
                    localWorkspace
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            HStack {
                if let project = cloud.selectedProject {
                    Label(project.pathWithNamespace, systemImage: "cloud").lineLimit(1)
                    Spacer()
                    Text("GitLab · 只读").foregroundStyle(.secondary)
                } else {
                    Circle().fill(exporter.state.color).frame(width: 6, height: 6)
                    Text(exporter.state.description)
                    if exporter.isExporting { Button("查看日志") { section = "export" }.buttonStyle(.link) }
                    Spacer()
                    Text(exporter.selectedProject?.displayPath ?? "请选择工程").foregroundStyle(.secondary)
                    Text("·  ⌘↩ 导表").foregroundStyle(.tertiary)
                }
            }.font(.caption).padding(.horizontal, 18).padding(.vertical, 8)
        }
        .frame(minWidth: 1120, minHeight: 700)
        .overlay {
            if cloud.selectedProject == nil, section == "audio", audioDropTargeted, audio.canQueueImport {
                Rectangle().strokeBorder(Color.accentColor, lineWidth: 2).allowsHitTesting(false)
            }
        }
        .onDrop(of: cloud.selectedProject == nil && section == "audio" && audio.canQueueImport ? [UTType.fileURL] : [],
                isTargeted: $audioDropTargeted, perform: acceptAudioDrop)
        .background(WorkspaceCloseBehavior())
        .sheet(isPresented: $updater.showsPanel,
               onDismiss: { updater.updatePanelDidDismiss() }) {
            AppUpdatePanel(updater: updater).interactiveDismissDisabled(updater.busy)
        }
        .sheet(isPresented: $exporter.showsProjectManagement) { ProjectManagementPanel(exporter: exporter) }
        .sheet(isPresented: $updater.showsReleaseNotes,
               onDismiss: { updater.dismissReleaseNotes() }) {
            AppReleaseNotesPanel(updater: updater)
        }
        .sheet(isPresented: $language.showsTranslationSettings) {
            TranslationSettingsView(onSaved: { })
        }
        .sheet(isPresented: $cloud.showsLogin) { GitLabSignInSheet(model: cloud) }
        .sheet(isPresented: $cloud.showsProjectSearch) { GitLabProjectSearchSheet(model: cloud) }
        .onChange(of: menuRouter.pendingAction) { _, action in
            handleMenuAction(action)
        }
        .task {
            exporter.start()
            updater.mayRestart = { !workspace.hasPendingChanges && !workspace.isBusy && !exporter.isExporting && !language.isBusy && language.pendingChangeCount == 0 && !comparison.isRunning && !audio.isWriting && !schedule.hasPendingChanges && !schedule.isWriting }
            updater.start()
            WorkspaceApplicationDelegate.hasUnsavedWork = { workspace.hasPendingChanges || workspace.isBusy || exporter.isExporting || language.isBusy || language.pendingChangeCount > 0 || comparison.isRunning || audio.isWriting || schedule.hasPendingChanges || schedule.isWriting || updater.busy }
            await cloud.restore()
        }
        .onChange(of: scheduleAvailable) { _, available in
            if !available && section == "schedule" { section = "tables" }
        }
        .task(id: CapabilityProbeKey(projectID: exporter.selectedProject?.id, hasScanned: exporter.hasScanned, isExporting: exporter.isExporting)) {
            guard let project = exporter.selectedProject else {
                projectCapabilities = ProjectCapabilities()
                return
            }
            let probed = await Task.detached(priority: .utility) {
                ProjectCapabilities(
                    projectID: project.id,
                    scheduleAvailable: ActivityScheduleResolver.resolve(project) != nil,
                    frameworkAvailable: ProjectConfigurationResolver.frameworkLayout(in: project) != nil,
                    hasFrameworkTables: ProjectConfigurationResolver.hasFrameworkTables(in: project)
                )
            }.value
            guard exporter.selectedProject?.id == project.id else { return }
            projectCapabilities = probed
        }
        .task(id: LocalInventory(projects: exporter.projects.map(\.rootURL), ready: exporter.hasScanned)) {
            await cloud.setLocalProjects(exporter.projects, ready: exporter.hasScanned)
        }
    }

    private var projectActionsDisabled: Bool { exporter.isExporting || language.isBusy || audio.isWriting || schedule.isWriting }

    private var localProjectBar: some View {
        let selection = cloud.selectedProject == nil ? exporter.selectedProject?.id : nil
        let repeatedNames = Dictionary(grouping: exporter.projects, by: \.name).filter { $0.value.count > 1 }
        return HStack(spacing: 7) {
            Text("本地项目").font(.caption).foregroundStyle(.secondary).fixedSize()
            if exporter.projects.isEmpty {
                Text("暂无本地项目").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                WorkspaceProjectTabs(selection: selection) {
                    ForEach(exporter.projects) { project in
                        let selected = project.id == selection
                        Button { selectLocalProject(project) } label: {
                            WorkspaceProjectTab(name: project.name, selected: selected) {
                                Circle().fill(selected ? Color.accentColor : Color.secondary.opacity(0.4)).frame(width: 6, height: 6)
                            }
                        }.buttonStyle(.plain).help("\(project.originalName)\n\(project.rootURL.path)")
                            .contextMenu {
                                Button("设置备注名 / 管理项目…") { exporter.showsProjectManagement = true }
                                Divider()
                                Button("向前移动") { exporter.moveProject(project.id, by: -1) }
                                    .disabled(exporter.projects.first?.id == project.id)
                                Button("向后移动") { exporter.moveProject(project.id, by: 1) }
                                    .disabled(exporter.projects.last?.id == project.id)
                            }.id(project.id)
                    }
                }.disabled(projectActionsDisabled)
            }
            Menu {
                ForEach(exporter.projects) { project in
                    let name = repeatedNames[project.name] == nil ? project.name : "\(project.name) · \(project.displayPath)"
                    projectMenuButton(name, selected: project.id == selection) { selectLocalProject(project) }
                }
            } label: { Label("切换本地项目", systemImage: "list.bullet").labelStyle(.iconOnly) }
                .menuIndicator(.hidden).fixedSize().help("查看全部本地项目")
                .disabled(exporter.projects.isEmpty || projectActionsDisabled)
            Button { exporter.showsProjectManagement = true } label: { Label("管理项目", systemImage: "slider.horizontal.3").labelStyle(.iconOnly) }
                .help("管理项目顺序与备注名").disabled(exporter.projects.isEmpty || projectActionsDisabled)
            if cloud.selectedProject == nil, let project = exporter.selectedProject {
                Button { NSWorkspace.shared.activateFileViewerSelecting([project.rootURL]) } label: {
                    Label("打开当前项目", systemImage: "folder").labelStyle(.iconOnly)
                }.help("打开当前项目")
            }
        }
    }

    private var cloudProjectBar: some View {
        HStack(spacing: 7) {
            Label("云端项目", systemImage: "cloud").font(.caption).foregroundStyle(.secondary).fixedSize()
            if cloud.user == nil {
                Spacer()
                if cloud.signingIn { ProgressView().controlSize(.small) }
                Button("登录 GitLab…") { cloud.showsLogin = true }
                    .disabled(cloud.signingIn)
            } else {
                if cloud.projects.isEmpty {
                    Text(cloud.scanStatus ?? "暂无云端项目")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(cloud.scanStatus ?? "")
                } else {
                    WorkspaceProjectTabs(selection: cloud.selectedProject?.id) {
                        ForEach(cloud.projects) { project in
                            let selected = cloud.selectedProject?.id == project.id
                            Button { selectCloudProject(project) } label: {
                                WorkspaceProjectTab(name: project.name, selected: selected) {
                                    Image(systemName: selected ? "cloud.fill" : "cloud")
                                }
                            }.buttonStyle(.plain).help(project.pathWithNamespace).id(project.id)
                        }
                    }.disabled(projectActionsDisabled)
                }
                if cloud.scanning { ProgressView().controlSize(.small).help(cloud.scanStatus ?? "") }
                Menu {
                    ForEach(cloud.projects) { project in
                        projectMenuButton(project.pathWithNamespace, selected: cloud.selectedProject?.id == project.id) {
                            selectCloudProject(project)
                        }.disabled(projectActionsDisabled)
                    }
                    if cloud.nextPage != nil {
                        if !cloud.projects.isEmpty { Divider() }
                        Button("加载更多项目") { cloud.loadMore() }.disabled(cloud.scanning)
                    }
                } label: { Label("切换云端项目", systemImage: "list.bullet").labelStyle(.iconOnly) }
                    .menuIndicator(.hidden).fixedSize().help("查看已加载的云端项目和更多项目")
                    .disabled(cloud.projects.isEmpty && cloud.nextPage == nil)
                Button { cloud.showsProjectSearch = true } label: {
                    Label("搜索云端项目", systemImage: "magnifyingglass").labelStyle(.iconOnly)
                }.help(cloud.search.isEmpty ? "按名称搜索云端项目" : "当前搜索 · \(cloud.search)")
                Menu {
                    if let user = cloud.user { Text(user) }
                    if let status = cloud.scanStatus { Text(status) }
                    Divider()
                    Button("刷新项目") { cloud.refresh() }
                    if !cloud.search.isEmpty { Button("返回我的仓库") { cloud.refresh(search: "") } }
                    if cloud.nextPage != nil { Button("加载更多项目") { cloud.loadMore() }.disabled(cloud.scanning) }
                    Button("更换访问令牌…") { cloud.showsLogin = true }
                    Button("退出登录") { Task { await cloud.signOut() } }
                } label: { Label("GitLab 账户", systemImage: "person.crop.circle").labelStyle(.iconOnly) }
                    .menuIndicator(.hidden).fixedSize().help("GitLab 账户")
            }
        }
    }

    private func selectLocalProject(_ project: ExportProject) {
        cloud.deselect()
        exporter.selectedID = project.id
    }

    private func selectCloudProject(_ project: GitLabRepository) {
        if !WorkspaceSectionPicker.cloudSections.contains(section) { section = "tables" }
        if cloud.selectedProject?.id != project.id { cloud.select(project) }
    }

    private func projectMenuButton(_ name: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected { Label(name, systemImage: "checkmark") }
            else { Text(name) }
        }
    }

    @ViewBuilder private var localWorkspace: some View {
                switch section {
                case "tables":
                    TableWorkspaceView(projects: exporter.projects, projectID: exporter.selectedID, catalog: catalog, workspace: workspace, exportAction: runExport)
                case "compare":
                    FolderComparisonView(model: comparison, project: exporter.selectedProject, openFiles: { old, new in
                        if let old { workspace.openFile(old, label: "历史版本") }
                        if let new { workspace.openFile(new, label: "当前版本") }
                        section = "tables"
                    })
                case "language":
                    LanguageBrowserView(projects: exporter.projects, preferredProjectID: exporter.selectedID,
                        exportAction: { runExport($0, kind: $1) }, model: language)
                case "audio":
                    AudioWorkspaceView(project: exporter.selectedProject, projects: exporter.projects, model: audio)
                case "schedule":
                    ActivityScheduleWorkspaceView(project: exporter.selectedProject, model: schedule) { url, label in
                        workspace.openFile(url, label: label)
                        section = "tables"
                    }
                default: ExportLogWorkspace(model: exporter, project: exporter.selectedProject) { url, row in
                    workspace.openFile(url, label: exporter.selectedProject?.name ?? url.deletingLastPathComponent().lastPathComponent)
                    section = "tables"
                    if let row, row > 0 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                            if let id = workspace.activeID, let editor = workspace.editor(id) {
                                editor.jumpTo(GridAddress(row: row - 1, column: 0))
                            }
                        }
                    }
                }
                }
    }

    private func acceptAudioDrop(_ providers: [NSItemProvider]) -> Bool {
        let fileType = UTType.fileURL.identifier
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier(fileType) }
        guard cloud.selectedProject == nil, section == "audio", audio.canQueueImport, !files.isEmpty, let project = exporter.selectedProject else { return false }
        Task { @MainActor in
            var urls: [URL] = []
            for provider in files {
                let url: URL? = await withCheckedContinuation { continuation in
                    provider.loadItem(forTypeIdentifier: fileType, options: nil) { item, _ in
                        let url = (item as? URL) ?? (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
                        continuation.resume(returning: url)
                    }
                }
                if let url { urls.append(url) }
            }
            guard cloud.selectedProject == nil, section == "audio", exporter.selectedID == project.id else { return }
            audio.queueImport(urls, for: project)
        }
        return true
    }

    private func handleMenuAction(_ action: WorkspaceMenuAction?) {
        guard let action else { return }
        menuRouter.pendingAction = nil
        switch action {
        case .chooseScanRoot:
            if !audio.isWriting { exporter.chooseScanRoot() }
        case .rescanProjects:
            if !audio.isWriting { exporter.scan() }
        case .manageProjects:
            if !exporter.projects.isEmpty { exporter.showsProjectManagement = true }
        case .translationSettings:
            if cloud.selectedProject == nil { language.showsTranslationSettings = true }
        case .updateNotes:
            updater.showsPanel = true
            Task { await updater.check() }
        case .checkForUpdates:
            Task { await updater.check() }
        }
    }
    private func exportCurrent() {
        if let project = exporter.selectedProject { runExport(project) }
    }
    private func runExport(_ project: ExportProject) {
        runExport(project, kind: .game)
    }
    private func runExport(_ project: ExportProject, kind: TableExportKind) {
        guard cloud.selectedProject == nil, !exporter.isExporting, !workspace.isBusy, !language.isBusy, !schedule.isWriting else { return }
        let framework = kind == .framework ? ProjectConfigurationResolver.frameworkLayout(in: project) : nil
        guard kind != .framework || framework != nil else { return }
        let afterSchedule = {
            let finish = { workspace.saveProject(project, dataRoot: framework?.dataRootURL) {
                exporter.export(project: project, kind: kind); section = "export"
            } }
            if language.selectedProjectID == project.id && language.selectedWorkbookKind.exportKind == kind && language.pendingChangeCount > 0 {
                language.savePendingChanges(afterSave: finish)
            }
            else { finish() }
        }
        if kind == .game && schedule.loadedProjectID == project.id && schedule.hasPendingChanges {
            schedule.save(afterSave: afterSchedule)
        } else {
            afterSchedule()
        }
    }
}

struct WorkspaceProjectSplitLayout {
    static let preferenceKey = "workspaceProjectSplitFraction"
    static let defaultFraction = 0.5
    static let handleWidth: CGFloat = 20

    let paneSpace: CGFloat

    init(width: CGFloat) { paneSpace = max(0, width - Self.handleWidth) }

    func localWidth(for fraction: Double, offset: CGFloat = 0) -> CGFloat {
        let start = boundedWidth(paneSpace * (fraction.isFinite ? fraction : Self.defaultFraction))
        return boundedWidth(start + offset)
    }

    func fraction(forLocalWidth width: CGFloat) -> Double {
        guard paneSpace > 0 else { return Self.defaultFraction }
        return Double(boundedWidth(width) / paneSpace)
    }

    private func boundedWidth(_ width: CGFloat) -> CGFloat {
        let minimum = min(240, paneSpace * 0.4)
        return min(max(width, minimum), paneSpace - minimum)
    }
}

private struct WorkspaceProjectSplit<Local: View, Cloud: View>: View {
    let local: Local
    let cloud: Cloud
    @AppStorage(WorkspaceProjectSplitLayout.preferenceKey) private var fraction = WorkspaceProjectSplitLayout.defaultFraction
    @GestureState private var dragOffset: CGFloat?
    @State private var hovering = false

    var body: some View {
        GeometryReader { geometry in
            let layout = WorkspaceProjectSplitLayout(width: geometry.size.width)
            let start = layout.localWidth(for: fraction)
            let localWidth = layout.localWidth(for: fraction, offset: dragOffset ?? 0)
            HStack(spacing: 0) {
                local.frame(width: localWidth, alignment: .leading).clipped()
                handle(layout, start: start)
                cloud.frame(width: layout.paneSpace - localWidth, alignment: .leading).clipped()
            }.frame(maxHeight: .infinity)
        }.frame(height: 44)
    }

    private func handle(_ layout: WorkspaceProjectSplitLayout, start: CGFloat) -> some View {
        let active = hovering || dragOffset != nil
        return Capsule()
            .fill(active ? Color.accentColor : Color.secondary.opacity(0.42))
            .frame(width: 3, height: 25)
            .frame(width: WorkspaceProjectSplitLayout.handleWidth, height: 38)
            .background(active ? Color.accentColor.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .updating($dragOffset) { value, offset, _ in offset = value.translation.width }
                .onEnded { value in fraction = layout.fraction(forLocalWidth: start + value.translation.width) })
            .onTapGesture(count: 2) { fraction = WorkspaceProjectSplitLayout.defaultFraction }
            .onHover { isOver in
                hovering = isOver
                (isOver ? NSCursor.resizeLeftRight : NSCursor.arrow).set()
            }
            .onDisappear { if hovering { NSCursor.arrow.set() } }
            .help("拖动调整两栏宽度，双击恢复等宽")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("本地项目与云端项目分隔条")
            .accessibilityValue("本地项目占 \(Int((layout.fraction(forLocalWidth: start) * 100).rounded()))%")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: fraction = layout.fraction(forLocalWidth: start + 32)
                case .decrement: fraction = layout.fraction(forLocalWidth: start - 32)
                @unknown default: break
                }
            }
    }
}

private struct WorkspaceProjectTabs<ID: Hashable, Tabs: View>: View {
    let selection: ID?
    @ViewBuilder let tabs: () -> Tabs

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: 3, content: tabs)
            }
            .scrollIndicators(.visible, axes: .horizontal)
            .onChange(of: selection, initial: true) { _, selected in
                if let selected { proxy.scrollTo(selected) }
            }
        }
    }
}

private struct WorkspaceProjectTab<Icon: View>: View {
    let name: String
    let selected: Bool
    @ViewBuilder let icon: () -> Icon

    var body: some View {
        HStack(spacing: 5) {
            icon()
            Text(name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 155)
        }.font(.system(size: 12, weight: selected ? .semibold : .regular))
            .padding(.horizontal, 9).frame(height: 34)
            .background(selected ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
    }
}

private struct WorkspaceSectionPicker: NSViewRepresentable {
    @Binding var selection: String
    let cloudSelected: Bool
    let scheduleAvailable: Bool

    static let baseSections = ["tables", "compare", "language", "audio", "export"]
    static let scheduleSections = ["tables", "schedule", "compare", "language", "audio", "export"]
    static let baseLabels = ["配置表", "表格对比", "多语言", "音频", "导表日志"]
    static let scheduleLabels = ["配置表", "活动排期", "表格对比", "多语言", "音频", "导表日志"]
    static let cloudSections: Set<String> = ["tables", "compare", "audio"]

    private var activeSections: [String] { scheduleAvailable ? Self.scheduleSections : Self.baseSections }
    private var activeLabels: [String] { scheduleAvailable ? Self.scheduleLabels : Self.baseLabels }

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection, sections: activeSections) }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: activeLabels,
                                         trackingMode: .selectOne, target: context.coordinator,
                                         action: #selector(Coordinator.selectSegment(_:)))
        for index in activeSections.indices { control.setWidth(89, forSegment: index) }
        control.setAccessibilityLabel("工作区")
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        let sections = activeSections
        let labels = activeLabels
        context.coordinator.selection = $selection
        context.coordinator.sections = sections
        if control.segmentCount != sections.count {
            control.segmentCount = sections.count
            for (index, label) in labels.enumerated() {
                control.setLabel(label, forSegment: index)
                control.setWidth(89, forSegment: index)
            }
        }
        for (index, section) in sections.enumerated() {
            control.setEnabled(!cloudSelected || Self.cloudSections.contains(section), forSegment: index)
        }
        control.selectedSegment = sections.firstIndex(of: selection) ?? 0
    }

    final class Coordinator: NSObject {
        var selection: Binding<String>
        var sections: [String]
        init(selection: Binding<String>, sections: [String]) {
            self.selection = selection
            self.sections = sections
        }

        @objc func selectSegment(_ sender: NSSegmentedControl) {
            guard sections.indices.contains(sender.selectedSegment),
                  sender.isEnabled(forSegment: sender.selectedSegment) else { return }
            selection.wrappedValue = sections[sender.selectedSegment]
        }
    }
}

struct ExportLogErrorTarget: Identifiable, Hashable {
    let id: String
    let fileName: String
    let fileURL: URL
    let row: Int?
    let label: String
}

struct ExportLogWorkspace: View {
    @ObservedObject var model: ExportViewModel
    var project: ExportProject? = nil
    var onOpenTable: ((URL, Int?) -> Void)? = nil

    private static let xlsxErrorRegex = try! NSRegularExpression(
        pattern: #"([A-Za-z0-9_\-\u4e00-\u9fff]+\.xlsx)(?:[^\n]{0,60}?(?:row|line|行)\s*[:=#]?\s*([0-9]+))?"#,
        options: [.caseInsensitive]
    )

    private var detectedErrorTargets: [ExportLogErrorTarget] {
        guard let project, !model.log.isEmpty, onOpenTable != nil else { return [] }
        let errorLines = model.log.split(whereSeparator: \.isNewline).filter { line in
            let lower = line.lowercased()
            return lower.contains(".xlsx") && (lower.contains("error") || lower.contains("exception") || lower.contains("fail") || line.contains("错误") || line.contains("失败"))
        }
        guard !errorLines.isEmpty else { return [] }
        var seen = Set<String>()
        var targets: [ExportLogErrorTarget] = []
        let dataRoot = project.dataRootURL
        for line in errorLines {
            let text = String(line)
            let ns = text as NSString
            let matches = Self.xlsxErrorRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches {
                let fileName = ns.substring(with: match.range(at: 1))
                let row: Int? = match.range(at: 2).location != NSNotFound ? Int(ns.substring(with: match.range(at: 2))) : nil
                let key = "\(fileName.lowercased())#\(row ?? 0)"
                guard seen.insert(key).inserted else { continue }
                if let url = locateWorkbook(named: fileName, under: dataRoot) {
                    let label = row.map { "\(fileName) 第 \($0) 行" } ?? fileName
                    targets.append(ExportLogErrorTarget(id: key, fileName: fileName, fileURL: url, row: row, label: label))
                    if targets.count >= 8 { return targets }
                }
            }
        }
        return targets
    }

    private func locateWorkbook(named fileName: String, under root: URL) -> URL? {
        let direct = root.appendingPathComponent(fileName)
        if FileManager.default.fileExists(atPath: direct.path) { return direct }
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return nil }
        for case let url as URL in enumerator {
            if url.lastPathComponent.caseInsensitiveCompare(fileName) == .orderedSame { return url }
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("导表日志").font(.headline)
                Spacer()
                Toggle("跟随最新输出", isOn: $model.followsOutput).toggleStyle(.checkbox)
                Button("复制日志") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(model.log, forType: .string) }.disabled(model.log.isEmpty)
                Button("清空") { model.clearLog() }.disabled(model.isExporting || model.log.isEmpty)
                if model.isExporting { Button("停止导表", role: .destructive) { model.stopExport() } }
            }.padding(16)
            let targets = detectedErrorTargets
            if !targets.isEmpty, let onOpenTable {
                Divider()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Label("报错表直达", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.red)
                        ForEach(targets) { target in
                            Button {
                                onOpenTable(target.fileURL, target.row)
                            } label: {
                                Label(target.label, systemImage: "arrow.right.doc.on.clipboard")
                                    .font(.caption)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(.red)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .background(Color.red.opacity(0.06))
            }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    Text(model.log.isEmpty ? "点击右上角“导表”开始。脚本输出和报错会显示在这里。" : model.log)
                        .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .topLeading).padding(16)
                    Color.clear.frame(height: 1).id("tail")
                }.onChange(of: model.log) { _, _ in if model.followsOutput { proxy.scrollTo("tail", anchor: .bottom) } }
            }.background(Color(nsColor: .textBackgroundColor))
        }
    }
}
