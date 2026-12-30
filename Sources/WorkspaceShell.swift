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
        let std = file.standardizedFileURL
        open(ProjectTable(projectID: "", projectDisplayPath: label, fileURL: std,
                          relativeDataPath: std.lastPathComponent, byteCount: 0, modifiedAt: nil))
    }
    @discardableResult
    func openResolvedTable(_ table: ProjectTable) -> GridEditorModel? {
        if openIDs.contains(table.id), let existing = documents[table.id] {
            activate(table.id)
            return existing
        }
        // Replace an untouched cold-start initial preview tab (e.g. __beans__.xlsx)
        // when externally opened via `dect://`, while preserving pinned tabs on warm start.
        if !split, openIDs.count == 1, let preview = previewID,
           openIDs[0] == preview, preview != table.id,
           documents[preview]?.hasPendingChanges == false {
            retainPane(preview)
            openIDs.removeAll { $0 == preview }
            previewID = nil
        }
        open(table)
        return documents[table.id]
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
        DECTCardSplitView(
            storageKey: "tablesWorkspaceSidebarWidth",
            defaultWidth: 256,
            minWidth: 224,
            maxWidth: 320,
            gap: 8
        ) {
            sidebar
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .dectSidebarSurface(cornerRadius: 12)
        } detail: {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    tabBar
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.tertiary)
                        Text("自动刷新")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 4)
                    .background(Color.primary.opacity(0.045), in: Capsule())
                    .help("外部工具修改配置表后自动刷新")
                    Button { workspace.showsPeerPicker = true } label: {
                        Label("添加表格", systemImage: "plus")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .dectGlassButton(prominent: false)
                    .controlSize(.small)
                    Toggle("多表并排", isOn: $workspace.split)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .font(.system(size: 12.5))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                Divider().opacity(0.45)
                if workspace.openIDs.isEmpty {
                    ContentUnavailableView("选择配置表", systemImage: "tablecells", description: Text("单击在工具内编辑，双击用默认表格应用打开。"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    GeometryReader { area in
                        if workspace.split {
                            ScrollView(.horizontal) {
                                HStack(spacing: 8) {
                                    ForEach(workspace.openIDs, id: \.self) { id in
                                        pane(id)
                                            .frame(width: max(400, (area.size.width - CGFloat(max(0, workspace.openIDs.count - 1)) * 8) / CGFloat(max(1, workspace.openIDs.count))), height: max(1, area.size.height - 12))
                                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                                            )
                                    }
                                }
                                .padding(.horizontal, 4)
                                .frame(height: max(1, area.size.height - 12))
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
            }
            .dectContentSurface(cornerRadius: 12)
            .frame(minWidth: 440, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .task { prepare() }
        .onChange(of: projectID) { _, _ in prepare() }
        .onChange(of: catalog.tables.count) { _, _ in openInitial() }
        .popover(isPresented: $workspace.showsPeerPicker) {
            VStack(alignment: .leading, spacing: 12) {
                GlassSheetHeader(title: "添加表格到工作区", subtitle: workspace.pickerProjectID.flatMap { id in projects.first { $0.id == id }?.name } ?? "全部项目", symbol: "plus.rectangle.on.rectangle")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        Button("全部") { workspace.pickerProjectID = nil }
                            .dectGlassButton(prominent: workspace.pickerProjectID == nil)
                        ForEach(projects) { project in
                            Button(project.name) { workspace.pickerProjectID = project.id }
                                .dectGlassButton(prominent: workspace.pickerProjectID == project.id)
                        }
                    }.controlSize(.small)
                }
                GlassSearchField(placeholder: "搜索表名或路径", text: $workspace.peerSearch)
                List {
                    ForEach(catalog.tables.filter {
                        (workspace.pickerProjectID == nil || $0.projectID == workspace.pickerProjectID)
                        && (workspace.peerSearch.isEmpty || $0.relativeDataPath.localizedCaseInsensitiveContains(workspace.peerSearch))
                    }) { table in
                        Button {
                            workspace.open(table); workspace.showsPeerPicker = false
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(table.name).font(.system(size: 13.5, weight: .medium))
                                Text("\(table.projectDisplayPath) · \(table.relativeDataPath)").font(.system(size: 12)).foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 2)
                        }.buttonStyle(.plain)
                    }
                }
                .listStyle(.inset)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                HStack {
                    Spacer()
                    Button {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [UTType(filenameExtension: "xlsx") ?? .data]
                        panel.allowsMultipleSelection = true
                        if panel.runModal() == .OK { for url in panel.urls { workspace.openFile(url, label: url.deletingLastPathComponent().lastPathComponent) }; workspace.showsPeerPicker = false }
                    } label: {
                        Label("从本机文件选择…", systemImage: "folder")
                    }
                    .dectGlassButton(prominent: false)
                    .controlSize(.small)
                }
            }.padding(16).frame(width: 460, height: 500)
        }
    }
    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("配置表")
                    .font(.system(size: 14, weight: .semibold))
                GlassStatusPill(text: "\(visibleTables.count)")
                Spacer()
                Button { workspace.onlyFavorites.toggle() } label: {
                    Image(systemName: workspace.onlyFavorites ? "star.fill" : "star")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(workspace.onlyFavorites ? Color.orange : Color.secondary)
                        .frame(width: 24, height: 24)
                        .background(workspace.onlyFavorites ? Color.orange.opacity(0.14) : Color.clear, in: Circle())
                }
                .buttonStyle(.plain)
                .help("只看收藏")
                Button { catalog.refresh(available: projects) } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .disabled(catalog.isLoading)
                .help("刷新配置表列表")
            }
            .padding(.horizontal, 12).padding(.top, 12).padding(.bottom, 8)
            GlassSearchField(placeholder: "搜索表名或路径", text: $catalog.searchText)
                .padding(.horizontal, 10).padding(.bottom, 8)
            List(selection: Binding(get: { catalog.selectedTableID }, set: { id in
                catalog.selectTable(id, available: projects)
                if let table = catalog.selectedTable { workspace.preview(table) }
            })) {
                ForEach(visibleTables) { table in
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(table.name).font(.system(size: 13.5, weight: .medium)).lineLimit(1)
                            if table.relativeDataPath != table.name {
                                Text(table.relativeDataPath).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 2)
                        if workspace.favorites.contains(table.id) {
                            Image(systemName: "star.fill").font(.system(size: 11.5)).foregroundStyle(.orange)
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                    .tag(table.id)
                    .simultaneousGesture(TapGesture(count: 1).onEnded { workspace.preview(table) })
                    .simultaneousGesture(TapGesture(count: 2).onEnded { NSWorkspace.shared.open(table.fileURL) })
                    .contextMenu {
                        Button(workspace.favorites.contains(table.id) ? "取消收藏" : "收藏") { workspace.toggleFavorite(table.id) }
                        Button("在工具内打开") { workspace.open(table) }
                        Button("外部打开") { NSWorkspace.shared.open(table.fileURL) }
                        Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([table.fileURL]) }
                    }
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .dectSoftScrollEdges(.vertical)
            .frame(maxHeight: .infinity)
            HStack {
                Text("单击编辑 · 双击外部打开 · 右键收藏")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 7)
        }
    }
    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(workspace.openIDs, id: \.self) { id in
                    let isActive = workspace.activeID == id
                    let isDirty = workspace.editor(id)?.hasPendingChanges == true
                    HStack(spacing: 6) {
                        Button { workspace.activate(id) } label: {
                            HStack(spacing: 5) {
                                if isDirty {
                                    Circle().fill(Color.orange).frame(width: 6, height: 6)
                                }
                                Text(workspace.table(id)?.name ?? "")
                                    .font(.system(size: 13, weight: isActive ? .semibold : .regular))
                                    .lineLimit(1)
                                if workspace.split, let proj = workspace.table(id)?.projectDisplayPath {
                                    Text(proj).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                        }.buttonStyle(.plain)
                        Button { workspace.close(id) } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 16, height: 16)
                                .background(Color.primary.opacity(0.06), in: Circle())
                        }.buttonStyle(.plain).help("关闭此表")
                    }
                    .padding(.leading, 11).padding(.trailing, 7).padding(.vertical, 5)
                    .background {
                        if isActive {
                            Capsule()
                                .fill(Color.accentColor.opacity(0.14))
                                .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.32), lineWidth: 0.75))
                        } else {
                            Capsule()
                                .fill(Color.primary.opacity(0.045))
                                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.6))
                        }
                    }
                }
            }
            .padding(.vertical, 1)
        }
        .frame(height: workspace.openIDs.isEmpty ? 0 : 30)
    }
    @ViewBuilder private func pane(_ id: String) -> some View {
        if let editor = workspace.editor(id), let table = workspace.table(id) {
            GridEditorPane(model: editor, title: table.projectDisplayPath,
                exportAction: projects.first(where: { $0.id == table.projectID }).map { project in { exportAction(project) } },
                showsSelectionBorder: workspace.split && workspace.activeID == id,
                showsDocumentTitle: workspace.split)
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
        guard ExternalOpenRouter.shared.pendingRequests.isEmpty else { return }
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
        MainActor.assumeIsolated {
            if !ExternalOpenRouter.shared.pendingRequests.isEmpty || ExternalOpenRouter.shared.errorBannerMessage != nil {
                ExternalOpenRouter.shared.scheduleWindowActivationForColdStart()
            }
        }
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            ExternalOpenRouter.shared.enqueue(urls: urls)
            ExternalOpenRouter.shared.scheduleWindowActivationForColdStart()
        }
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
    @ObservedObject private var externalOpen = ExternalOpenRouter.shared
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
    @AppStorage(DECTGlassTintMode.storageKey) private var glassTintMode = DECTGlassTintMode.standard.rawValue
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
            // Slim translucent Local / Cloud Project Ribbon directly beneath unified Liquid Glass toolbar
            WorkspaceProjectSplit(local: localProjectBar, cloud: cloudProjectBar)
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .padding(.bottom, 8)

            // Main Floating Workspace Stage
            Group {
                if cloud.selectedProject != nil {
                    GitLabCloudWorkspace(cloud: cloud, section: section, localProjects: exporter.projects, localSelection: exporter.selectedID)
                } else {
                    localWorkspace
                }
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .overlay(alignment: .top) {
                if let errorMsg = externalOpen.errorBannerMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(errorMsg)
                            .font(.system(size: 12.5, weight: .medium))
                            .lineLimit(2)
                        Button {
                            externalOpen.errorBannerMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.orange.opacity(0.45), lineWidth: 1))
                    .shadow(color: .black.opacity(0.14), radius: 10, y: 4)
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }

            // Sleek macOS Translucent Footer Status Strip
            HStack(spacing: 8) {
                if let project = cloud.selectedProject {
                    Image(systemName: "cloud.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Text(project.pathWithNamespace)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                    Spacer()
                    GlassStatusPill(text: "GitLab · 只读", symbol: "lock.fill", color: .secondary)
                } else {
                    Circle()
                        .fill(exporter.state.color)
                        .frame(width: 7.5, height: 7.5)
                        .shadow(color: exporter.state.color.opacity(0.45), radius: 3)
                    Text(exporter.state.description)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                    if exporter.isExporting {
                        Button("查看日志") {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { section = "export" }
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 12.5, weight: .medium))
                    }
                    Spacer()
                    if let path = exporter.selectedProject?.displayPath {
                        Text(path)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("请选择工程")
                            .font(.system(size: 12.5))
                            .foregroundStyle(.tertiary)
                    }
                    Text("⌘↩ 导表")
                        .font(.system(size: 11.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 30)
        }
        .background {
            MacOSVibrantBackdrop(material: .underWindowBackground, blendingMode: .behindWindow)
                .ignoresSafeArea()
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                HStack(spacing: 7) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.accentColor.opacity(0.16))
                        Image(systemName: "square.grid.3x3.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(.tint)
                    }
                    .frame(width: 24, height: 24)
                    Text("表格工具")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.primary)
                        .fixedSize()
                }
                .padding(.horizontal, 4)
            }
            .dectToolbarNoSharedBackground()

            ToolbarItem(placement: .principal) {
                LiquidGlassSectionSwitcher(
                    selection: $section,
                    cloudSelected: cloud.selectedProject != nil,
                    scheduleAvailable: scheduleAvailable
                )
            }
            .dectToolbarNoSharedBackground()

            ToolbarItemGroup(placement: .primaryAction) {
                let frameworkAvailable = projectCapabilities.frameworkAvailable
                if cloud.selectedProject != nil || projectCapabilities.hasFrameworkTables {
                    Button {
                        if let project = exporter.selectedProject { runExport(project, kind: .framework) }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "square.stack.3d.up")
                                .font(.system(size: 12, weight: .semibold))
                            Text(exporter.isExporting && exporter.activeExportKind == .framework ? "框架导出中…" : "导出框架表")
                                .font(.system(size: 12.5, weight: .medium))
                                .fixedSize()
                        }
                        .padding(.horizontal, 4)
                    }
                    .dectGlassButton(prominent: false)
                    .disabled(cloud.selectedProject != nil || exporter.isExporting || language.isBusy || workspace.isBusy || !frameworkAvailable)
                    .help(cloud.selectedProject != nil ? "GitLab 项目只读" : (frameworkAvailable
                        ? "使用当前项目的 gen_framework.sh 导出框架 Excel 配置表"
                        : "发现框架表，但缺少有效的 gen_framework.sh、luban_framework.conf 或框架数据目录"))
                }

                Button { exportCurrent() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 11, weight: .bold))
                        Text(exporter.isExporting ? "导表中…" : "导表")
                            .font(.system(size: 13, weight: .semibold))
                            .fixedSize()
                    }
                    .padding(.horizontal, 6)
                }
                .dectGlassButton(prominent: true, tint: .accentColor)
                .disabled(cloud.selectedProject != nil || exporter.selectedProject == nil || exporter.isExporting || language.isBusy || workspace.isBusy || schedule.isWriting)
                .keyboardShortcut(.return, modifiers: .command)

                Menu {
                    Button("选择 Project 目录…") { exporter.chooseScanRoot() }
                    Button("重新扫描工程") { exporter.scan() }
                    Button("管理项目…") { exporter.showsProjectManagement = true }.disabled(exporter.projects.isEmpty)
                    Divider()
                    Picker("液态玻璃质感", selection: $glassTintMode) {
                        ForEach(DECTGlassTintMode.allCases) { mode in
                            Text(mode.label).tag(mode.rawValue)
                        }
                    }
                    if cloud.user == nil {
                        Button("登录公司 GitLab…") { cloud.showsLogin = true }
                    } else {
                        Button("刷新云端项目") { cloud.refresh() }
                        Button("退出 GitLab 登录") { Task { await cloud.signOut() } }
                    }
                    Button("翻译 API 设置…") { language.showsTranslationSettings = true }.disabled(cloud.selectedProject != nil)
                    Divider()
                    Text("版本 \(AppUpdater.currentVersion) · Build \(AppUpdater.currentBuild)")
                    Button("版本与更新说明…") { updater.showsPanel = true; Task { await updater.check() } }
                    Button("检查更新…") { Task { await updater.check() } }
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13, weight: .medium))
                }
                .menuIndicator(.hidden)
                .help("工具设置")
                .disabled(projectActionsDisabled)
            }
        }
        .frame(minWidth: 1140, minHeight: 720)
        .overlay {
            if cloud.selectedProject == nil, section == "audio", audioDropTargeted, audio.canQueueImport {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2.5)
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: cloud.selectedProject == nil && section == "audio" && audio.canQueueImport ? [UTType.fileURL] : [],
                isTargeted: $audioDropTargeted, perform: acceptAudioDrop)
        .background(WorkspaceCloseBehavior())
        .background(MacOSWindowGlassConfigurator())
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
            processPendingExternalRequests()
            await cloud.restore()
        }
        .onChange(of: externalOpen.pendingRequests) { _, _ in
            processPendingExternalRequests()
        }
        .onChange(of: exporter.hasScanned) { _, ready in
            if ready { processPendingExternalRequests() }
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
            Text("本地项目").font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary).fixedSize()
            if exporter.projects.isEmpty {
                Text("暂无本地项目").font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(1)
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
            Label("云端项目", systemImage: "cloud").font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary).fixedSize()
            if cloud.user == nil {
                Spacer()
                if cloud.signingIn { ProgressView().controlSize(.small) }
                Button("登录 GitLab…") { cloud.showsLogin = true }
                    .font(.system(size: 12.5))
                    .disabled(cloud.signingIn)
            } else {
                if cloud.projects.isEmpty {
                    Text(cloud.scanStatus ?? "暂无云端项目")
                        .font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(1)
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
        if !LiquidGlassSectionSwitcher.cloudSections.contains(section) { section = "tables" }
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

    private func processPendingExternalRequests() {
        guard exporter.hasScanned, !externalOpen.pendingRequests.isEmpty else { return }
        while let request = externalOpen.consumeNext() {
            handleExternalOpenRequest(request)
        }
    }

    private func resolveProject(for request: ExternalOpenRequest) -> ExportProject? {
        if let projURL = request.projectURL {
            let projPath = projURL.standardizedFileURL.path
            if let exact = exporter.projects.first(where: { $0.rootURL.standardizedFileURL.path == projPath }) {
                return exact
            }
            if let nested = exporter.projects
                .filter({ projPath.hasPrefix($0.rootURL.standardizedFileURL.path + "/") })
                .max(by: { $0.rootURL.path.count < $1.rootURL.path.count }) {
                return nested
            }
        }
        let filePath = request.fileURL.standardizedFileURL.path
        return exporter.projects
            .filter { filePath.hasPrefix($0.rootURL.standardizedFileURL.path + "/") }
            .max(by: { $0.rootURL.path.count < $1.rootURL.path.count })
    }

    private func handleExternalOpenRequest(_ request: ExternalOpenRequest) {
        cloud.deselect()
        section = "tables"

        let matchedProject = resolveProject(for: request)
        if let matchedProject, exporter.selectedID != matchedProject.id {
            exporter.selectedID = matchedProject.id
        }

        let stdFile = request.fileURL.standardizedFileURL
        let table: ProjectTable
        if let indexed = catalog.tables.first(where: { $0.id == stdFile.path }) {
            table = indexed
        } else {
            let relativePath: String = {
                if let matchedProject {
                    let dataPrefix = matchedProject.dataRootURL.standardizedFileURL.path + "/"
                    if stdFile.path.hasPrefix(dataPrefix) {
                        return String(stdFile.path.dropFirst(dataPrefix.count))
                    }
                    let rootPrefix = matchedProject.rootURL.standardizedFileURL.path + "/"
                    if stdFile.path.hasPrefix(rootPrefix) {
                        return String(stdFile.path.dropFirst(rootPrefix.count))
                    }
                }
                return stdFile.lastPathComponent
            }()
            let label = matchedProject?.name ?? stdFile.deletingLastPathComponent().lastPathComponent
            table = ProjectTable(
                projectID: matchedProject?.id ?? "",
                projectDisplayPath: label,
                fileURL: stdFile,
                relativeDataPath: relativePath,
                byteCount: 0,
                modifiedAt: nil
            )
        }

        if let editor = workspace.openResolvedTable(table) {
            catalog.selectTable(table.id, available: exporter.projects)
            if request.target.hasNavigationIntent {
                editor.applyExternalTarget(request.target)
            }
        }
        ExternalOpenRouter.shared.bringMainWindowToFront()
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
        }.frame(height: 40)
            .padding(.horizontal, 8)
            .dectGlassRect(.clear, cornerRadius: 11)
    }

    private func handle(_ layout: WorkspaceProjectSplitLayout, start: CGFloat) -> some View {
        let active = hovering || dragOffset != nil
        return Capsule()
            .fill(active ? Color.accentColor : Color.primary.opacity(0.18))
            .frame(width: 3, height: 20)
            .frame(width: WorkspaceProjectSplitLayout.handleWidth, height: 30)
            .background(active ? Color.accentColor.opacity(0.12) : .clear, in: Capsule())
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
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 5) {
            icon()
            Text(name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 165)
        }
        .font(.system(size: 13, weight: selected ? .semibold : .regular))
        .foregroundStyle(selected ? Color.accentColor : Color.primary.opacity(hovering ? 1 : 0.85))
        .padding(.horizontal, 11).frame(height: 29)
        .background {
            if selected {
                Capsule()
                    .fill(Color.accentColor.opacity(0.15))
                    .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.30), lineWidth: 0.75))
            } else if hovering {
                Capsule().fill(Color.primary.opacity(0.06))
            }
        }
        .contentShape(Capsule())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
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
            HStack(spacing: 10) {
                Label("导表日志", systemImage: "terminal")
                    .font(.system(size: 14.5, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                Spacer()
                Toggle("跟随最新输出", isOn: $model.followsOutput)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12.5))
                Button("复制日志") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(model.log, forType: .string) }
                    .dectGlassButton(prominent: false)
                    .controlSize(.small)
                    .disabled(model.log.isEmpty)
                Button("清空") { model.clearLog() }
                    .dectGlassButton(prominent: false)
                    .controlSize(.small)
                    .disabled(model.isExporting || model.log.isEmpty)
                if model.isExporting {
                    Button("停止导表", role: .destructive) { model.stopExport() }
                        .dectGlassButton(prominent: true, tint: .red)
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .background(Color.primary.opacity(0.022))
            let targets = detectedErrorTargets
            if !targets.isEmpty, let onOpenTable {
                Divider().opacity(0.5)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        GlassStatusPill(text: "报错表直达", symbol: "exclamationmark.triangle.fill", color: .red)
                        ForEach(targets) { target in
                            Button {
                                onOpenTable(target.fileURL, target.row)
                            } label: {
                                Label(target.label, systemImage: "arrow.right.doc.on.clipboard")
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                            .dectGlassButton(prominent: false, tint: .red)
                            .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .background(Color.red.opacity(0.06))
            }
            Divider().opacity(0.45)
            ScrollViewReader { proxy in
                ScrollView {
                    Text(model.log.isEmpty ? "点击右上角“导表”开始。脚本输出和报错会显示在这里。" : model.log)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(model.log.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(16)
                    Color.clear.frame(height: 1).id("tail")
                }
                .dectSoftScrollEdges(.vertical)
                .onChange(of: model.log) { _, _ in if model.followsOutput { proxy.scrollTo("tail", anchor: .bottom) } }
            }
        }
        .dectContentSurface(cornerRadius: 12)
    }
}
