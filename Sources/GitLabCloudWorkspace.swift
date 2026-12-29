import AppKit
import Combine
import SwiftUI

struct GitLabSignInSheet: View {
    @ObservedObject var model: GitLabCloudModel
    @State private var token = ""
    @State private var remember = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassSheetHeader(
                title: "登录公司 GitLab",
                subtitle: CompanyGitLab.host,
                symbol: "cloud.fill"
            )
            VStack(alignment: .leading, spacing: 10) {
                Text("在浏览器完成登录和两步验证，再创建仅勾选 read_api 的个人访问令牌。把生成的令牌粘贴到这里。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Link("在 GitLab 创建访问令牌 →", destination: CompanyGitLab.tokenURL)
                    .font(.callout.weight(.medium))
                SecureField("GitLab 访问令牌", text: $token).textFieldStyle(.roundedBorder)
                Toggle("记住登录（存入 macOS 钥匙串）", isOn: $remember)
            }
            .dectGroupedCard(cornerRadius: 11, padding: 14)
            if let error = model.loginError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            HStack {
                if model.signingIn { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { model.showsLogin = false }
                    .dectGlassButton(prominent: false)
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.signingIn)
                Button("连接 GitLab") {
                    Task { if await model.signIn(token, remember: remember) { token = "" } }
                }
                .dectGlassButton(prominent: true)
                .keyboardShortcut(.defaultAction)
                .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.signingIn)
            }
        }.padding(24).frame(width: 500).interactiveDismissDisabled(model.signingIn)
    }
}

struct GitLabProjectSearchSheet: View {
    @ObservedObject var model: GitLabCloudModel
    @State private var query = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassSheetHeader(
                title: "搜索云端项目",
                subtitle: "按仓库或项目名称搜索 GitLab 中有权限的仓库",
                symbol: "magnifyingglass"
            )
            GlassSearchField(placeholder: "仓库名称", text: $query, onSubmit: submit)
            HStack {
                Button("返回我的仓库") { model.showsProjectSearch = false; model.refresh(search: "") }
                    .dectGlassButton(prominent: false)
                Spacer()
                Button("取消") { model.showsProjectSearch = false }
                    .dectGlassButton(prominent: false)
                    .keyboardShortcut(.cancelAction)
                Button("搜索", action: submit)
                    .dectGlassButton(prominent: true)
                    .keyboardShortcut(.defaultAction)
                    .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(22).frame(width: 440)
            .onAppear { query = model.search }
    }

    private func submit() {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        model.showsProjectSearch = false
        model.refresh(search: query)
    }
}

struct GitLabCloudWorkspace: View {
    @ObservedObject var cloud: GitLabCloudModel
    let section: String
    let localProjects: [ExportProject]
    let localSelection: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if let project = cloud.selectedProject {
                    HStack(spacing: 8) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.accentColor.opacity(0.14))
                            Image(systemName: "cloud.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(.tint)
                        }
                        .frame(width: 26, height: 26)
                        Text(project.pathWithNamespace)
                            .font(.system(size: 13.5, weight: .semibold))
                            .lineLimit(1)
                    }
                }
                GlassStatusPill(text: "只读", symbol: "lock.fill")
                Spacer()
                if !cloud.branches.isEmpty {
                    Picker("分支", selection: Binding(get: { cloud.branchName }, set: cloud.selectBranch)) {
                        ForEach(cloud.branches) { Text($0.name).tag($0.name) }
                    }.frame(maxWidth: 230)
                }
                if !cloud.branchesLoaded {
                    Button(cloud.loadingBranches ? "正在读取分支…" : "读取其他分支") { cloud.loadBranches() }
                        .dectGlassButton(prominent: false)
                        .controlSize(.small)
                        .disabled(cloud.loadingProject || cloud.loadingBranches)
                }
                if let snapshot = cloud.snapshot {
                    GlassStatusPill(text: String(snapshot.branch.commit.id.prefix(8)), symbol: "number")
                }
                Button { cloud.reloadSelection() } label: { Label("刷新分支", systemImage: "arrow.clockwise").labelStyle(.iconOnly) }
                    .dectGlassButton(prominent: false)
                    .controlSize(.small)
                    .disabled(cloud.loadingProject).help("读取当前分支的最新版本")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(.bar)
            Divider().opacity(0.5)
            if cloud.loadingProject {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.regular)
                    Text("正在读取云端项目…").font(.system(size: 13.5, weight: .medium)).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else if let error = cloud.projectError {
                ContentUnavailableView("无法读取项目", systemImage: "exclamationmark.triangle", description: Text(error))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let snapshot = cloud.snapshot, let client = cloud.client {
                switch section {
                case "audio": CloudAudioView(client: client, snapshot: snapshot, localProjects: localProjects).id(snapshot.id)
                case "compare":
                    CloudComparisonWorkspace(client: client, snapshot: snapshot, branches: cloud.branches,
                                             localProjects: localProjects, localSelection: localSelection).id(snapshot.id)
                default: CloudWorkbookWorkspace(client: client, snapshot: snapshot).id(snapshot.id)
                }
            }
        }
        .dectContentSurface(cornerRadius: 12)
    }
}

private struct CloudWorkbookWorkspace: View {
    let client: GitLabReadSession
    let snapshot: GitLabProjectSnapshot
    @State private var query = ""
    @State private var selectedPath: String?
    @State private var tables: [GitLabTreeEntry] = []
    @State private var loading = true
    @State private var problem: String?

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 0) {
                GlassSearchField(placeholder: "搜索配置表", text: $query)
                    .padding(10)
                Divider().opacity(0.45)
                List(selection: $selectedPath) {
                    ForEach(tables.filter { query.isEmpty || $0.path.localizedStandardContains(query) }, id: \.path) {
                        Text(GitLabReadSession.relativePath($0.path, from: snapshot.structure.dataPath))
                            .font(.system(size: 13))
                            .lineLimit(2)
                            .padding(.horizontal, 4)
                            .tag($0.path)
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .dectSoftScrollEdges(.vertical)
            }
            .background(Color(nsColor: .textBackgroundColor))
            .frame(minWidth: 220, idealWidth: 285, maxWidth: 375)
            if let entry = tables.first(where: { $0.path == selectedPath }) {
                CloudWorkbookPane(client: client, snapshot: snapshot, entry: entry).id(entry.path)
            } else if let problem {
                ContentUnavailableView("无法读取云端表格目录", systemImage: "tablecells", description: Text(problem))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if loading {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.regular)
                    Text("正在读取配置表目录…").font(.system(size: 13.5, weight: .medium)).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                ContentUnavailableView("选择一张云端配置表", systemImage: "tablecells")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }.task {
            do {
                let loaded = try await client.tables(snapshot)
                guard !Task.isCancelled else { return }
                tables = loaded
                if selectedPath == nil { selectedPath = loaded.first?.path }
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
            loading = false
        }
    }
}

private struct CloudWorkbookPane: View {
    let client: GitLabReadSession
    let snapshot: GitLabProjectSnapshot
    let entry: GitLabTreeEntry
    @State private var sheets: [ComparedSheet] = []
    @State private var selected = ""
    @State private var query = ""
    @State private var problem: String?
    @State private var zoom: CGFloat = 1
    @State private var widths: [Int: CGFloat] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(entry.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Spacer()
                if !sheets.isEmpty {
                    Picker("工作表", selection: $selected) {
                        ForEach(sheets, id: \.name) { Text($0.name).tag($0.name) }
                    }.frame(maxWidth: 180)
                    GlassSearchField(placeholder: "在表格中查找", text: $query).frame(width: 180)
                }
                Button("保存") {}
                    .dectGlassButton(prominent: false)
                    .controlSize(.small)
                    .disabled(true).help("GitLab 配置表只读")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.bar)
            Divider().opacity(0.5)
            if let sheet = sheets.first(where: { $0.name == selected }) {
                let file = ComparedFile(relativePath: entry.path, oldURL: nil, newURL: nil, status: .same,
                                        differences: [], note: "", oldSheets: [], newSheets: [sheet])
                ComparisonTableCanvas(identity: entry.path + "/" + sheet.name,
                                      projection: ComparisonTableProjection(file: file, sheetName: sheet.name),
                                      query: query, zoom: zoom, columnWidths: widths, activeAddress: nil,
                                      onZoom: { zoom = $0 }, onColumnResize: { widths[$0] = $1 })
            } else if let problem {
                ContentUnavailableView("无法预览此表", systemImage: "tablecells.badge.ellipsis", description: Text(problem))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.regular)
                    Text("正在读取工作表…").font(.system(size: 13.5, weight: .medium)).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            do {
                let file = try await client.file(entry, in: snapshot)
                let loaded = try await Task.detached(priority: .userInitiated) {
                    try FolderComparer.readSheets(file, cancellation: ComparisonCancellation())
                }.value
                try Task.checkCancellation()
                guard let first = loaded.first else { throw WorkspaceError(message: "工作簿没有可读取的工作表。") }
                sheets = loaded
                selected = first.name
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
    }
}

private struct CloudAudioView: View {
    struct Item: Identifiable {
        let entry: GitLabTreeEntry
        let row: ProjectAudioRow
        var id: URL { row.id }
        var kind: AudioKind {
            entry.parent.split(separator: "/").contains(where: { $0.lowercased() == "bgm" }) ? .music : AudioKind.of(row.id)
        }
    }

    let client: GitLabReadSession
    let snapshot: GitLabProjectSnapshot
    let localProjects: [ExportProject]
    @StateObject private var player = AudioWorkspaceModel()
    @State private var items: [Item] = []
    @State private var selection = Set<URL>()
    @State private var query = ""
    @State private var kind: AudioKind?
    @State private var loading = true
    @State private var problem: String?
    @State private var additionalDirectory = ""
    @State private var showsDirectories = false
    @State private var loadingDirectory = false
    @State private var directoryProblem: String?
    @State private var showsFailures = false

    private var visible: [Item] {
        items.filter { (query.isEmpty || $0.entry.path.localizedStandardContains(query)) && (kind == nil || $0.kind == kind) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Label("音频库", systemImage: "waveform").font(.system(size: 14, weight: .semibold))
                GlassStatusPill(text: "\(visible.count) / \(items.count) 项")
                Picker("音频类型", selection: $kind) {
                    Text("全部").tag(nil as AudioKind?)
                    ForEach(AudioKind.allCases) { Text($0.rawValue).tag(Optional($0)) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 220)
                Spacer()
                GlassSearchField(placeholder: "搜索音频名或路径", text: $query).frame(width: 210)
                Button("读取其他目录…") { directoryProblem = nil; showsDirectories = true }
                    .dectGlassButton(prominent: false)
                    .controlSize(.small)
                    .disabled(loading)
                importMenu(for: visible.filter { selection.contains($0.id) })
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.bar)
            Divider().opacity(0.5)
            Group {
                if loading {
                    ProgressView("正在读取云端音频目录…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let problem {
                    ContentUnavailableView("无法读取音频目录", systemImage: "waveform.badge.exclamationmark", description: Text(problem))
                } else if visible.isEmpty {
                    ContentUnavailableView(items.isEmpty ? "此项目没有音频" : "没有匹配的音频", systemImage: "waveform")
                } else {
                    audioList
                        .dectSoftScrollEdges(.vertical)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                controls
            }
        }
        .task { await load() }
        .sheet(item: $player.importTarget, onDismiss: player.cancelImport) { target in
            AudioImportSheet(target: target, requests: $player.pendingImports, cancel: player.cancelImport, submit: { requests, skippedCount in
                player.cancelImport()
                player.importFiles(requests, into: target, skippedCount: skippedCount)
            })
        }
        .sheet(isPresented: $showsFailures) {
            AudioOperationDetails(feedback: player.feedback, failures: player.failures) { showsFailures = false }
        }
        .sheet(isPresented: $showsDirectories) {
            VStack(alignment: .leading, spacing: 14) {
                GlassSheetHeader(
                    title: "读取其他音频目录",
                    subtitle: "请输入 Unity 工程内的相对路径，例如 Assets/DLC/Audio",
                    symbol: "folder.badge.plus"
                )
                TextField("Assets/…", text: $additionalDirectory).textFieldStyle(.roundedBorder)
                if let directoryProblem {
                    Label(directoryProblem, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button("关闭") { showsDirectories = false }
                        .dectGlassButton(prominent: false)
                        .keyboardShortcut(.cancelAction)
                        .disabled(loadingDirectory)
                    Button(loadingDirectory ? "正在读取…" : "读取目录") {
                        Task { await addDirectory() }
                    }
                    .dectGlassButton(prominent: true)
                    .keyboardShortcut(.defaultAction)
                    .disabled(loadingDirectory || additionalDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }.padding(22).frame(width: 480).interactiveDismissDisabled(loadingDirectory)
        }
        .onDisappear { player.stop(); player.cancelImport() }
    }

    private var audioList: some View {
        let rows = visible
        return Table(rows, selection: $selection) {
            TableColumn("试听") { item in play(item.row) }.width(55)
            TableColumn("音频名称") { item in Text(item.row.name) }.width(min: 180, ideal: 255)
            TableColumn("格式") { item in Text(item.entry.ext.uppercased()) }.width(52)
            TableColumn("类型") { item in Text(item.kind.rawValue) }.width(50)
            TableColumn("仓库路径") { item in Text(item.entry.path).lineLimit(1).truncationMode(.middle).help(item.entry.path) }
                .width(min: 260, ideal: 470)
        }
        .contextMenu(forSelectionType: URL.self) { ids in
            let selected = rows.filter { ids.contains($0.id) }
            if !selected.isEmpty { importMenu(for: selected) }
            if selected.count == 1, let item = selected.first {
                Button("复制音频名") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(item.row.name, forType: .string)
                }
            }
        } primaryAction: { ids in
            if ids.count == 1, let item = rows.first(where: { ids.contains($0.id) }) { player.toggle(item.row) }
        }
        .background(AudioPreviewArrowKeys { forward in
            guard let index = player.previewNeighbor(in: rows.map(\.row), forward: forward) else { return nil }
            selection = [rows[index].id]
            return index
        })
    }

    private func importMenu(for selected: [Item]) -> some View {
        Menu("导入到本地项目") {
            ForEach(localProjects) { target in
                Button(target.name) {
                    let originals = Dictionary(uniqueKeysWithValues: selected.map { ($0.id.standardizedFileURL, $0.entry) })
                    player.queueCloudImport(selected.map { (url: $0.id, kind: $0.kind) }, to: target) { [client, snapshot, originals] url in
                        guard let entry = originals[url] else { throw WorkspaceError(message: "找不到云端音频。") }
                        return try await client.file(entry, in: snapshot)
                    }
                }.help(target.rootURL.path)
            }
        }.disabled(selected.isEmpty || localProjects.isEmpty || !player.canQueueProjectImport)
    }

    private func play(_ row: ProjectAudioRow) -> some View {
        let active = player.current?.id == row.id
        let playing = active && player.isPlaying
        let loading = active && player.isPreparing
        let label = loading ? "取消试听" : (playing ? "暂停" : "试听")
        return Button { player.toggle(row) } label: {
            Label(label, systemImage: loading ? "xmark.circle" : (playing ? "pause.circle.fill" : "play.circle")).labelStyle(.iconOnly)
                .font(.system(size: 17)).foregroundStyle(active ? Color.accentColor : Color.primary)
        }.buttonStyle(.borderless).help(label).accessibilityLabel("\(label) \(row.name)")
    }

    private var controls: some View {
        HStack(spacing: 12) {
            if let row = player.current {
                play(row)
                Button { player.stop() } label: { Image(systemName: "stop.fill").font(.system(size: 11.5)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("停止试听")
            }
            Button {
                player.loopsPlayback.toggle()
            } label: {
                Image(systemName: "repeat.1")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(player.loopsPlayback ? Color.accentColor : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(player.loopsPlayback ? Color.accentColor.opacity(0.16) : Color.clear, in: Circle())
            }
            .buttonStyle(.plain)
            if let row = player.current {
                Text(row.name).font(.system(size: 13.5, weight: .semibold)).lineLimit(1).frame(maxWidth: 210, alignment: .leading)
                if player.isPreparing { ProgressView().controlSize(.small); Text("正在下载并读取音频…").foregroundStyle(.secondary) }
                else {
                    Text(time(player.position)).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                    Slider(value: Binding(get: { player.position }, set: player.seek), in: 0...max(0.01, player.duration))
                        .accessibilityLabel("试听进度")
                        .controlSize(.small)
                    Text(time(player.duration)).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                    Image(systemName: "speaker.wave.2").font(.system(size: 12)).foregroundStyle(.secondary)
                    Slider(value: $player.volume, in: 0...1).accessibilityLabel("试听音量").controlSize(.small).frame(width: 80)
                }
            } else {
                Text("选择一行开始试听云端音频").font(.system(size: 13)).foregroundStyle(.secondary)
            }
            Spacer()
            if player.isResolvingImport || player.isWriting { ProgressView().controlSize(.small) }
            if let feedback = player.feedback {
                Text(feedback).lineLimit(1).foregroundStyle(.secondary).help(feedback)
                if !player.failures.isEmpty {
                    Button("查看详情") { showsFailures = true }
                        .dectGlassButton(prominent: false, tint: .orange)
                        .controlSize(.small)
                }
            }
        }
        .font(.system(size: 12.5))
        .padding(.horizontal, 16)
        .frame(height: 46)
        .dectGlass(.regular, in: Capsule())
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func time(_ seconds: Double) -> String {
        let value = Int(seconds)
        return String(format: "%d:%02d", value / 60, value % 60)
    }

    private func load() async {
        do {
            try await addEntries(client.audio(snapshot))
        } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        loading = false
    }

    private func addDirectory() async {
        loadingDirectory = true
        directoryProblem = nil
        defer { loadingDirectory = false }
        do {
            let path = additionalDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            let found = try await client.audio(snapshot, directory: path)
            guard !found.isEmpty else { throw WorkspaceError(message: "该目录没有找到可播放的文件。") }
            try await addEntries(found)
            showsDirectories = false
        } catch { if !Task.isCancelled { directoryProblem = error.localizedDescription } }
    }

    private func addEntries(_ entries: [GitLabTreeEntry]) async throws {
        var loaded = items
        var originals = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.entry) })
        for entry in entries {
            let url = await client.cacheURL(for: entry, in: snapshot)
            guard originals[url] == nil else { continue }
            let name = (entry.name as NSString).deletingPathExtension
            originals[url] = entry
            loaded.append(Item(entry: entry, row: ProjectAudioRow(id: url, name: name, clip: url, config: nil, status: .configured)))
        }
        try Task.checkCancellation()
        player.previewLoader = { [originals, client, snapshot] url in
            guard let entry = originals[url] else { throw WorkspaceError(message: "找不到云端音频。") }
            return try await client.file(entry, in: snapshot)
        }
        items = loaded.sorted { $0.row.name.localizedStandardCompare($1.row.name) == .orderedAscending }
    }
}

private struct CloudComparisonWorkspace: View {
    private enum Baseline: String, CaseIterable, Identifiable {
        case local = "本地项目"
        case cloud = "另一云端分支"
        var id: Self { self }
    }

    let client: GitLabReadSession
    let snapshot: GitLabProjectSnapshot
    let branches: [GitLabBranch]
    let localProjects: [ExportProject]
    let localSelection: String?
    @StateObject private var model = FolderComparisonModel()
    @State private var baseline = Baseline.local
    @State private var projectID = ""
    @State private var branchName = ""
    @State private var preparation: Task<Void, Never>?

    var body: some View {
        FolderComparisonView(model: model, project: nil, openFiles: nil,
                             cloud: CloudComparisonControls(header: AnyView(header), preparing: preparation != nil,
                                                            canRun: canRun, run: compare, cancel: cancel))
            .onAppear {
                projectID = localSelection ?? localProjects.first?.id ?? ""
                branchName = otherBranches.first?.id ?? ""
                if localProjects.isEmpty { baseline = .cloud }
                model.status = "选择对比基准，云端表格会在开始对比时下载。"
            }
            .onChange(of: otherBranches.map(\.name)) { _, names in
                if !names.contains(branchName) { branchName = names.first ?? "" }
            }
            .onDisappear { cancel(); if model.isRunning { model.stop() } }
    }

    private var otherBranches: [GitLabBranch] { branches.filter { $0.id != snapshot.branch.id } }
    private var canRun: Bool {
        baseline == .local ? localProjects.contains { $0.id == projectID } : otherBranches.contains { $0.id == branchName }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Picker("对比基准", selection: $baseline) {
                ForEach(Baseline.allCases) { Text($0.rawValue).tag($0) }
            }.frame(maxWidth: 210)
            if baseline == .local {
                Picker("本地项目", selection: $projectID) {
                    if localProjects.isEmpty { Text("暂无本地项目").tag("") }
                    ForEach(localProjects) { Text($0.name).tag($0.id) }
                }.labelsHidden().frame(maxWidth: 210)
            } else {
                Picker("云端分支", selection: $branchName) {
                    if otherBranches.isEmpty { Text("没有可对比的分支").tag("") }
                    ForEach(otherBranches) { Text($0.name).tag($0.id) }
                }.labelsHidden().frame(maxWidth: 240)
            }
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            Label("云端 \(snapshot.branch.name)", systemImage: "cloud").lineLimit(1)
            Spacer()
        }.disabled(preparation != nil || model.isRunning)
    }

    private func compare() {
        guard preparation == nil, !model.isRunning, canRun else { return }
        let local = baseline == .local ? localProjects.first { $0.id == projectID } : nil
        let remote = baseline == .cloud ? otherBranches.first { $0.id == branchName } : nil
        model.status = "正在下载对比所需的云端配置表…"
        preparation = Task {
            do {
                async let current = client.tableFiles(snapshot)
                let previous: FolderComparisonModel.ComparisonInput
                if let local { previous = .folder(local.dataRootURL) }
                else if let remote {
                    let base = try await client.snapshot(snapshot.project, branch: remote)
                    previous = .files(try await client.tableFiles(base))
                } else { throw WorkspaceError(message: "请选择有效的对比基准。") }
                let files = try await current
                try Task.checkCancellation()
                model.runCloud(old: previous, new: .files(files))
            } catch {
                model.status = Task.isCancelled ? "已停止下载配置表。" : error.localizedDescription
            }
            preparation = nil
        }
    }

    private func cancel() { preparation?.cancel() }
}
