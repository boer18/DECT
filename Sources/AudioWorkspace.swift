import AppKit
import AVFoundation
import Combine
import SwiftUI
import UniformTypeIdentifiers

enum AudioImportSource: Sendable {
    case currentProject
    case otherProject(ProjectAudioLayout)
    case cloud(kinds: [URL: AudioKind], load: @Sendable (URL) async throws -> URL)

    var updatesCurrentProject: Bool {
        if case .currentProject = self { return true }
        return false
    }

    func kind(for file: URL) -> AudioKind {
        switch self {
        case .currentProject: return .of(file)
        case .otherProject(let layout): return .of(file, inside: layout)
        case .cloud(let kinds, _): return kinds[file] ?? .of(file)
        }
    }
}

struct AudioImportTarget: Identifiable {
    let project: ExportProject
    let layout: ProjectAudioLayout
    var source: AudioImportSource = .currentProject
    var unavailableCount = 0
    var conflicts: [URL: ProjectAudioImportConflict] = [:]

    var id: ExportProject.ID { project.id }
}

@MainActor
final class AudioWorkspaceModel: ObservableObject {
    @Published private(set) var layout: ProjectAudioLayout?
    @Published private(set) var rows: [ProjectAudioRow] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isWriting = false
    @Published private(set) var loadError: String?
    @Published var feedback: String?
    @Published var failures: [String] = []
    @Published private(set) var current: ProjectAudioRow?
    @Published private(set) var isPreparing = false
    @Published private(set) var isPlaying = false
    @Published private(set) var duration = 0.0
    @Published private(set) var position = 0.0
    @Published var volume: Double = 0.8 { didSet { player?.volume = Float(volume) } }
    @Published var loopsPlayback = true { didSet { player?.numberOfLoops = loopsPlayback ? -1 : 0 } }
    @Published var pendingImports: [ProjectAudioImport] = []
    @Published var importTarget: AudioImportTarget?
    @Published private(set) var isResolvingImport = false

    private var player: AVAudioPlayer?
    private var playbackTimer: Timer?
    private var loadID = UUID()
    private var playbackID = UUID()
    private var importResolutionID = UUID()
    var previewLoader: (@Sendable (URL) async throws -> URL)?

    deinit {
        playbackTimer?.invalidate()
    }

    var unconfiguredRows: [ProjectAudioRow] { rows.filter { $0.status == .unconfigured && $0.clip != nil } }

    var canQueueImport: Bool { layout != nil && canQueueProjectImport }
    var canQueueProjectImport: Bool { !isLoading && !isWriting && !isResolvingImport && importTarget == nil }

    func load(_ project: ExportProject?, reset: Bool = false) {
        guard !isWriting else { return }
        let id = UUID()
        loadID = id
        if reset {
            stop()
            feedback = nil
            failures = []
            cancelImport()
            layout = nil
            rows = []
        }
        isLoading = project != nil
        loadError = nil
        guard let project else { return }
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    let layout = try ProjectAudio.resolve(project)
                    return (layout, try ProjectAudio.catalog(layout))
                }
            }.value
            guard loadID == id else { return }
            isLoading = false
            switch result {
            case .success(let (newLayout, newRows)):
                layout = newLayout
                rows = newRows
            case .failure(let error):
                layout = nil
                rows = []
                loadError = error.localizedDescription
            }
        }
    }

    func chooseFiles() -> [URL] {
        let panel = NSOpenPanel()
        panel.title = "选择要导入的音频"
        panel.prompt = "添加到导入列表"
        panel.allowedContentTypes = ProjectAudio.extensions.sorted().compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        return panel.runModal() == .OK ? panel.urls : []
    }

    func queueImport(_ urls: [URL], for project: ExportProject) {
        guard canQueueImport, let layout else { return }
        resolveImport(urls, to: project, source: .currentProject, currentLayout: layout)
    }

    func queueProjectImport(_ selectedRows: [ProjectAudioRow], to project: ExportProject) {
        guard canQueueImport, let sourceLayout = layout else { return }
        let clips = selectedRows.compactMap(\.playableClip)
        resolveImport(clips, to: project, source: .otherProject(sourceLayout),
                      unavailableCount: selectedRows.count - clips.count)
    }

    func queueCloudImport(_ clips: [(url: URL, kind: AudioKind)], to project: ExportProject,
                          load: @escaping @Sendable (URL) async throws -> URL) {
        let kinds = Dictionary(clips.map { ($0.url.standardizedFileURL, $0.kind) }, uniquingKeysWith: { first, _ in first })
        resolveImport(clips.map(\.url), to: project, source: .cloud(kinds: kinds, load: load))
    }

    private func resolveImport(_ clips: [URL], to project: ExportProject,
                               source: AudioImportSource, unavailableCount: Int = 0, currentLayout: ProjectAudioLayout? = nil) {
        guard canQueueProjectImport else { return }
        var seen = Set<URL>()
        let files = clips.filter(\.isFileURL).map(\.standardizedFileURL).filter { seen.insert($0).inserted }
        guard !files.isEmpty else { return }
        let id = UUID()
        importResolutionID = id
        isResolvingImport = true
        feedback = source.updatesCurrentProject ? "正在检查同名音频…" : "正在读取 \(project.name) 的音频目录…"
        failures = []
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    let layout = try currentLayout ?? ProjectAudio.resolve(project)
                    let conflicts = source.updatesCurrentProject ? try ProjectAudio.importConflicts(for: files, in: layout) : [:]
                    return (layout, conflicts)
                }
            }.value
            guard importResolutionID == id else { return }
            isResolvingImport = false
            switch result {
            case .success(let (targetLayout, conflicts)):
                if case .otherProject(let sourceLayout) = source, targetLayout.unityRoot.path == sourceLayout.unityRoot.path {
                    feedback = "\(project.name) 与当前项目使用同一个 Unity 工程"
                    return
                }
                feedback = nil
                pendingImports = files.map {
                    ProjectAudioImport(source: $0, directory: targetLayout.defaultDestination(for: source.kind(for: $0)))
                }
                importTarget = AudioImportTarget(project: project, layout: targetLayout, source: source,
                                                 unavailableCount: unavailableCount, conflicts: conflicts)
            case .failure(let error):
                feedback = "无法导入到 \(project.name)"
                failures = [error.localizedDescription]
            }
        }
    }

    func cancelImport() {
        if isResolvingImport { feedback = nil }
        importResolutionID = UUID()
        isResolvingImport = false
        pendingImports = []
        importTarget = nil
    }

    func importFiles(_ requests: [ProjectAudioImport], into target: AudioImportTarget, skippedCount: Int = 0) {
        guard !isLoading, !isWriting, !requests.isEmpty else { return }
        isWriting = true
        let layout = target.layout
        let source = target.source
        let suffix = source.updatesCurrentProject ? "" : "到 \(target.project.name)"
        let replacing = requests.contains { $0.replacement != nil }
        if replacing, let playingClip = current?.clip, requests.contains(where: { $0.replacement?.clip == playingClip }) { stop() }
        if replacing { feedback = "正在处理 \(requests.count) 个音频…" }
        else if case .cloud = source { feedback = "正在下载并导入 \(requests.count) 个音频\(suffix)…" }
        else { feedback = "正在导入 \(requests.count) 个音频\(suffix)…" }
        failures = []
        Task {
            let (added, replaced, errors) = await Task.detached(priority: .userInitiated) {
                var localRequests = requests
                var downloadErrors: [String] = []
                if case .cloud(_, let load) = source {
                    localRequests = []
                    for request in requests {
                        do {
                            let file = try await load(request.source)
                            localRequests.append(ProjectAudioImport(source: file, directory: request.directory))
                        } catch {
                            downloadErrors.append("\(request.source.lastPathComponent)：\(error.localizedDescription)")
                        }
                    }
                }
                guard !localRequests.isEmpty else { return (0, 0, downloadErrors) }
                do {
                    let results = try ProjectAudio.importClips(localRequests, into: layout)
                    let errors = results.compactMap { item in
                        item.error.map { "\(item.request.source.lastPathComponent)：\($0)" }
                    }
                    let replaced = results.count { $0.error == nil && $0.request.replacement != nil }
                    return (results.count - errors.count - replaced, replaced, downloadErrors + errors)
                } catch {
                    return (0, 0, downloadErrors + ["读取项目音频失败：\(error.localizedDescription)"])
                }
            }.value
            var summary: [String] = []
            if added > 0 { summary.append("已导入 \(added) 个音频\(suffix)并生成配置") }
            if replaced > 0 { summary.append("已替换 \(replaced) 个音频") }
            let failed = requests.count - added - replaced
            if failed > 0 {
                if replacing { summary.append("\(failed) 项处理失败") }
                else if added > 0 { summary.append("\(failed) 项未导入") }
                else { summary.append("音频导入失败\(source.updatesCurrentProject ? "" : " · \(target.project.name)")") }
            }
            if skippedCount > 0 { summary.append("已跳过 \(skippedCount) 项同名文件") }
            feedback = summary.joined(separator: " · ")
            failures = errors
            isWriting = false
            if source.updatesCurrentProject { load(target.project) }
        }
    }

    func generate(for row: ProjectAudioRow, project: ExportProject) {
        guard !isLoading, !isWriting, let layout, let clip = row.clip else { return }
        isWriting = true
        failures = []
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try ProjectAudio.generateConfig(for: clip, in: layout) }
            }.value
            switch result {
            case .success: feedback = "已生成 \(row.name).asset"
            case .failure(let error):
                feedback = "生成配置失败"
                failures = [error.localizedDescription]
            }
            isWriting = false
            load(project)
        }
    }

    func generateAllMissingConfigs(for project: ExportProject) {
        let targets = unconfiguredRows
        guard !isLoading, !isWriting, let layout, !targets.isEmpty else { return }
        isWriting = true
        failures = []
        feedback = "正在批量生成 \(targets.count) 个 AudioConfig…"
        Task {
            let (succeeded, errors) = await Task.detached(priority: .userInitiated) { () -> (Int, [String]) in
                var ok = 0
                var errs: [String] = []
                for row in targets {
                    guard let clip = row.clip else { continue }
                    do {
                        try ProjectAudio.generateConfig(for: clip, in: layout)
                        ok += 1
                    } catch {
                        errs.append("\(row.name)：\(error.localizedDescription)")
                    }
                }
                return (ok, errs)
            }.value
            feedback = errors.isEmpty
                ? "已批量生成 \(succeeded) 个 AudioConfig"
                : "已生成 \(succeeded) 个 AudioConfig · \(errors.count) 项失败"
            failures = errors
            isWriting = false
            load(project)
        }
    }

    func toggle(_ row: ProjectAudioRow) {
        guard let clip = row.playableClip else { return }
        if current?.id == row.id {
            if isPreparing { stop() }
            else if let player {
                if isPlaying { player.pause(); position = player.currentTime; isPlaying = false; stopPlaybackTimer() }
                else { start(player) }
            }
            return
        }
        stop()
        let id = playbackID
        current = row
        isPreparing = true
        let loader = previewLoader
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<(URL, Data?), Error> in
                do {
                    let source = try await loader?(clip) ?? clip
                    return .success((source, try AudioPreviewFile.prepare(source)))
                } catch { return .failure(error) }
            }.value
            guard playbackID == id else { return }
            isPreparing = false
            do {
                let (source, data) = try result.get()
                let player = try AudioPreviewFile.player(for: source, preparedData: data)
                self.player = player
                player.volume = Float(volume)
                player.numberOfLoops = loopsPlayback ? -1 : 0
                duration = player.duration
                start(player)
            } catch {
                stop()
                feedback = "无法试听 \(row.name)"
                failures = [error.localizedDescription]
            }
        }
    }

    func previewNeighbor(in rows: [ProjectAudioRow], forward: Bool) -> Int? {
        guard isPlaying || isPreparing, let current else { return nil }
        let currentIndex = rows.firstIndex { $0.id == current.id }
        let canPlay: (Int) -> Bool = { rows[$0].playableClip != nil }
        let next = forward
            ? rows.indices.dropFirst(currentIndex.map { $0 + 1 } ?? 0).first(where: canPlay)
            : rows.indices.prefix(currentIndex ?? rows.count).last(where: canPlay)
        guard let next else { return nil }
        toggle(rows[next])
        return next
    }

    private func start(_ player: AVAudioPlayer) {
        if position >= duration { seek(0) }
        isPlaying = player.play()
        if isPlaying {
            startPlaybackTimer()
        } else {
            stopPlaybackTimer()
            feedback = "无法开始播放，请检查系统音频输出。"
            failures = []
        }
    }

    private func startPlaybackTimer() {
        stopPlaybackTimer()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updatePlaybackPosition() }
        }
        RunLoop.main.add(timer, forMode: .common)
        playbackTimer = timer
    }

    private func stopPlaybackTimer() {
        playbackTimer?.invalidate()
        playbackTimer = nil
    }

    func stop() {
        stopPlaybackTimer()
        playbackID = UUID()
        player?.stop()
        player = nil
        current = nil
        isPreparing = false
        isPlaying = false
        position = 0
        duration = 0
    }

    func seek(_ time: Double) {
        player?.currentTime = time
        position = time
    }

    func updatePlaybackPosition() {
        guard isPlaying, let player else { stopPlaybackTimer(); return }
        if player.isPlaying { position = player.currentTime }
        else { position = duration; isPlaying = false; stopPlaybackTimer() }
    }
}

struct AudioWorkspaceView: View {
    let project: ExportProject?
    let projects: [ExportProject]
    @ObservedObject var model: AudioWorkspaceModel
    @State private var search = ""
    @State private var filter = AudioFilter.all
    @State private var kind: AudioKind?
    @State private var selection = Set<URL>()
    @State private var showsFailures = false

    private enum AudioFilter: String, CaseIterable, Identifiable {
        case all = "全部"
        case configured = "已配置"
        case needsReview = "待处理"
        var id: Self { self }
    }

    private var filteredRows: [ProjectAudioRow] {
        model.rows.filter { row in
            if let kind, audioKind(row) != kind { return false }
            switch filter {
            case .all: break
            case .configured: guard row.status == .configured else { return false }
            case .needsReview: guard row.status != .configured else { return false }
            }
            let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return true }
            return row.name.localizedStandardContains(query) || row.key.localizedStandardContains(query)
                || row.clip?.path.localizedStandardContains(query) == true
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider().opacity(0.5)
            Group {
                if project == nil {
                    ContentUnavailableView("选择项目", systemImage: "waveform", description: Text("从顶部切换到要试听或导入音频的项目。"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.isLoading && model.layout == nil {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.regular)
                        Text("正在读取项目音频…")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                } else if let error = model.loadError {
                    ContentUnavailableView("音频工作区不可用", systemImage: "exclamationmark.triangle", description: Text(error))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let layout = model.layout {
                    audioTable(layout)
                        .dectSoftScrollEdges(.vertical)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                floatingTransport
            }
        }
        .dectContentSurface(cornerRadius: 12)
        .task(id: project?.id) {
            selection = []
            filter = .all
            kind = nil
            search = ""
            showsFailures = false
            model.load(project, reset: true)
        }
        .onDisappear { model.stop(); model.cancelImport() }
        .sheet(item: $model.importTarget, onDismiss: model.cancelImport) { target in
            AudioImportSheet(target: target, requests: $model.pendingImports, cancel: model.cancelImport, submit: { requests, skippedCount in
                model.cancelImport()
                if target.source.updatesCurrentProject {
                    filter = .all
                    kind = nil
                    search = ""
                }
                model.importFiles(requests, into: target, skippedCount: skippedCount)
            })
        }
        .sheet(isPresented: $showsFailures) {
            AudioOperationDetails(feedback: model.feedback, failures: model.failures) { showsFailures = false }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.accentColor.opacity(0.14))
                    Image(systemName: "waveform")
                        .font(.system(size: 13, weight: .semibold))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.tint)
                }
                .frame(width: 28, height: 28)
                Text("音频库").font(.system(size: 14, weight: .semibold))
            }
            if model.layout != nil {
                GlassStatusPill(text: "\(filteredRows.count) / \(model.rows.count) 项")
            }
            Picker("音频类型", selection: $kind) {
                Text("全部").tag(nil as AudioKind?)
                ForEach(AudioKind.allCases) { Text($0.rawValue).tag(Optional($0)) }
            }.pickerStyle(.segmented).labelsHidden().frame(width: 220).disabled(model.layout == nil)
            Spacer(minLength: 8)
            GlassSearchField(placeholder: "搜索音频名或路径", text: $search)
                .frame(width: 220)
                .disabled(model.layout == nil)
            Picker("配置状态", selection: $filter) {
                ForEach(AudioFilter.allCases) { Text($0.rawValue).tag($0) }
            }.labelsHidden().frame(width: 96).disabled(model.layout == nil)

            DECTGlassContainer(spacing: 6) {
                HStack(spacing: 6) {
                    Button { model.load(project) } label: { Label("刷新", systemImage: "arrow.clockwise").labelStyle(.iconOnly) }
                        .dectGlassButton(prominent: false)
                        .controlSize(.small)
                        .disabled(project == nil || model.isLoading || model.isWriting).help("刷新音频列表")
                    if let project, !model.unconfiguredRows.isEmpty {
                        Button {
                            model.generateAllMissingConfigs(for: project)
                        } label: {
                            Label("补全配置 (\(model.unconfiguredRows.count))", systemImage: "wand.and.stars")
                        }
                        .dectGlassButton(prominent: false, tint: .orange)
                        .controlSize(.small)
                        .disabled(model.isLoading || model.isWriting)
                        .help("为当前工程所有缺失 AudioConfig 的音频批量生成 .asset 与 .meta")
                    }
                    Button {
                        if let project { model.queueImport(model.chooseFiles(), for: project) }
                    } label: { Label("导入音频…", systemImage: "square.and.arrow.down") }
                        .dectGlassButton(prominent: true)
                        .controlSize(.small)
                        .disabled(!model.canQueueImport)
                        .help("也可把音频拖到音频工作区任意位置")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.primary.opacity(0.022))
    }

    private func audioTable(_ layout: ProjectAudioLayout) -> some View {
        let rows = filteredRows
        return Table(rows, selection: $selection) {
            TableColumn("试听") { row in
                if row.playableClip != nil { playButton(row) }
            }.width(50)
            TableColumn("音频名称") { row in
                Text(row.name).fontWeight(model.current?.id == row.id ? .semibold : .regular)
                    .help(row.key)
            }.width(min: 175, ideal: 270)
            TableColumn("格式") { row in
                Text(row.clip?.pathExtension.uppercased() ?? "—").foregroundStyle(.secondary)
            }.width(54)
            TableColumn("类型") { row in
                Text(audioKind(row).rawValue).foregroundStyle(.secondary)
            }.width(48)
            TableColumn("源文件路径") { row in
                let path = row.clip.map(layout.relativePath) ?? "—"
                Text(path).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(path)
            }.width(min: 230, ideal: 380)
            TableColumn("AudioConfig") { row in
                Text(row.status.rawValue).foregroundStyle(row.status == .configured ? Color.secondary : Color.orange)
                    .help(row.config.map(layout.relativePath) ?? row.status.rawValue)
            }.width(min: 110, ideal: 120)
            TableColumn("操作") { row in
                if let project, row.status == .unconfigured {
                    Button("生成配置") { model.generate(for: row, project: project) }.buttonStyle(.link)
                        .disabled(model.isLoading || model.isWriting)
                } else if let url = row.clip ?? row.config {
                    Button { reveal(url) } label: { Image(systemName: "folder") }.buttonStyle(.borderless).help("在 Finder 中显示")
                }
            }.width(76)
        }
        .contextMenu(forSelectionType: URL.self) { selected in
            let selectedRows = rows.filter { selected.contains($0.id) }
            let otherProjects = projects.filter { $0.id != project?.id }
            if !selectedRows.isEmpty {
                Menu("导入音频到其他项目") {
                    ForEach(otherProjects) { target in
                        Button(target.name) { model.queueProjectImport(selectedRows, to: target) }
                            .help(target.rootURL.path)
                    }
                }.disabled(!model.canQueueImport || otherProjects.isEmpty ||
                            !selectedRows.contains { $0.playableClip != nil })
            }
            if let row = selectedRow(selected, in: rows) {
                if let clip = row.clip { Button("显示源音频") { reveal(clip) } }
                if let config = row.config { Button("显示 AudioConfig") { reveal(config) } }
                Button("复制音频名") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.key, forType: .string)
                }
            }
        } primaryAction: { selected in
            if let row = selectedRow(selected, in: rows) { model.toggle(row) }
        }
        .background(AudioPreviewArrowKeys { forward in
            guard let index = model.previewNeighbor(in: rows, forward: forward) else { return nil }
            selection = [rows[index].id]
            return index
        })
        .overlay {
            if rows.isEmpty {
                ContentUnavailableView(search.isEmpty && filter == .all && kind == nil ? "还没有音频" : "没有匹配的音频",
                                       systemImage: "waveform").allowsHitTesting(false)
            }
        }
    }

    private func audioKind(_ row: ProjectAudioRow) -> AudioKind {
        AudioKind.of(row.clip ?? row.id, inside: model.layout)
    }

    private func selectedRow(_ selected: Set<URL>, in rows: [ProjectAudioRow]) -> ProjectAudioRow? {
        guard selected.count == 1, let id = selected.first else { return nil }
        return rows.first { $0.id == id }
    }

    private func playButton(_ row: ProjectAudioRow, withLabel: Bool = false) -> some View {
        let active = model.current?.id == row.id
        let preparing = active && model.isPreparing
        let playing = active && model.isPlaying
        let label = preparing ? "取消试听" : (playing ? "暂停" : "试听")
        return Button { model.toggle(row) } label: {
            Label(label, systemImage: preparing ? "xmark.circle" : (playing ? "pause.circle.fill" : "play.circle"))
                .labelStyle(.iconOnly).font(.system(size: withLabel ? 22 : 17))
                .foregroundStyle(active ? Color.accentColor : Color.primary)
                .frame(width: 28, height: 24)
        }.buttonStyle(.borderless).help(label).accessibilityLabel("\(label) \(row.name)")
    }

    // Apple Music-style Floating Liquid Glass Transport Capsule
    private var floatingTransport: some View {
        HStack(spacing: 12) {
            if let row = model.current {
                playButton(row, withLabel: true)
                Button { model.stop() } label: {
                    Image(systemName: "stop.fill").font(.system(size: 11.5))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("停止试听")
            }
            Button {
                model.loopsPlayback.toggle()
            } label: {
                Image(systemName: "repeat.1")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(model.loopsPlayback ? Color.accentColor : Color.secondary)
                    .frame(width: 26, height: 26)
                    .background(model.loopsPlayback ? Color.accentColor.opacity(0.16) : Color.clear, in: Circle())
            }
            .buttonStyle(.plain)
            .help(model.loopsPlayback ? "循环播放已开启" : "循环播放已关闭")

            if let row = model.current {
                Text(row.name)
                    .font(.system(size: 13.5, weight: .semibold))
                    .lineLimit(1)
                    .frame(maxWidth: 220, alignment: .leading)
                if model.isPreparing {
                    ProgressView().controlSize(.small)
                    Text("正在读取音频…").foregroundStyle(.secondary)
                    Spacer()
                } else {
                    Text(time(model.position)).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                    Slider(value: Binding(get: { model.position }, set: model.seek), in: 0...max(0.01, model.duration))
                        .accessibilityLabel("试听进度")
                        .controlSize(.small)
                        .frame(minWidth: 100)
                    Text(time(model.duration)).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                    Divider().frame(height: 16).opacity(0.45)
                    Image(systemName: "speaker.wave.2")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Slider(value: $model.volume, in: 0...1)
                        .accessibilityLabel("试听音量")
                        .controlSize(.small)
                        .frame(width: 82)
                }
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 16))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                    Text("双击或点击任意一行开始试听 · 支持 ↑↓ 键快速切换")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            if let feedback = model.feedback {
                Divider().frame(height: 16).opacity(0.45)
                Text(feedback).font(.system(size: 12.5)).lineLimit(1).foregroundStyle(.secondary).help(feedback)
                if !model.failures.isEmpty {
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

    private func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }

    private func time(_ seconds: Double) -> String {
        let value = Int(seconds)
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}

struct AudioPreviewArrowKeys: NSViewRepresentable {
    let advance: (Bool) -> Int?

    func makeNSView(context: Context) -> KeyView { KeyView() }
    func updateNSView(_ view: KeyView, context: Context) { view.advance = advance }
    static func dismantleNSView(_ view: KeyView, coordinator: ()) { view.removeMonitor() }

    final class KeyView: NSView {
        var advance: ((Bool) -> Int?)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeMonitor()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }

        func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard let window, event.window === window, window.attachedSheet == nil,
                  event.keyCode == 125 || event.keyCode == 126,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  !(window.firstResponder is NSText), !(window.firstResponder is NSTextField),
                  !(window.firstResponder is NSSlider), !(window.firstResponder is NSPopUpButton),
                  let index = advance?(event.keyCode == 125) else { return event }
            if let content = window.contentView, let table = visibleTable(in: content), index < table.numberOfRows {
                table.scrollRowToVisible(index)
            }
            return nil
        }

        private func visibleTable(in view: NSView) -> NSTableView? {
            guard !view.isHiddenOrHasHiddenAncestor else { return nil }
            if let table = view as? NSTableView { return table }
            for child in view.subviews {
                if let table = visibleTable(in: child) { return table }
            }
            return nil
        }
    }
}

struct AudioOperationDetails: View {
    let feedback: String?
    let failures: [String]
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassSheetHeader(
                title: feedback ?? "操作详情",
                subtitle: "共 \(failures.count) 条异常明细",
                symbol: "exclamationmark.triangle.fill",
                tint: .orange
            )
            ScrollView {
                Text(failures.joined(separator: "\n"))
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .dectSoftScrollEdges(.vertical)
            .dectGroupedCard(cornerRadius: 10, padding: 12)
            HStack {
                Spacer()
                Button("关闭", action: close)
                    .dectGlassButton(prominent: true)
                    .keyboardShortcut(.cancelAction)
            }
        }.padding(22).frame(width: 540, height: 300)
    }
}

struct AudioImportSheet: View {
    let target: AudioImportTarget
    @Binding var requests: [ProjectAudioImport]
    let cancel: () -> Void
    let submit: ([ProjectAudioImport], Int) -> Void
    @State private var replacements: [URL: URL] = [:]
    @State private var confirmation: Submission?
    private var layout: ProjectAudioLayout { target.layout }

    private struct Submission: Identifiable {
        let id = UUID()
        let requests: [ProjectAudioImport]
        let skippedCount: Int

        var replacements: [ProjectAudioImport] { requests.filter { $0.replacement != nil } }
    }

    private var readyRequests: [ProjectAudioImport] {
        requests.compactMap { request in
            guard let conflict = target.conflicts[request.source] else { return request }
            guard case .replaceable(let replacement) = conflict, replacements[replacement.clip] == request.source else { return nil }
            var approved = request
            approved.replacement = replacement
            return approved
        }
    }

    var body: some View {
        let ready = readyRequests
        let hasReplacements = ready.contains { $0.replacement != nil }
        VStack(alignment: .leading, spacing: 14) {
            GlassSheetHeader(
                title: "导入到 \(target.project.name)",
                subtitle: "AudioConfig：\(layout.relativePath(layout.configDirectory))",
                symbol: "waveform.badge.plus",
                trailing: AnyView(
                    Menu("统一设置目录") {
                        ForEach(layout.destinations, id: \.self) { directory in
                            Button(directoryName(directory)) {
                                for index in requests.indices where target.conflicts[requests[index].source] == nil {
                                    requests[index].directory = directory
                                }
                            }
                        }
                    }
                    .disabled(layout.destinations.count < 2 || !requests.contains { target.conflicts[$0.source] == nil })
                )
            )
            .help(target.project.rootURL.path)
            HStack(spacing: 8) {
                GlassStatusPill(text: "\(requests.count) 个文件", symbol: "doc.on.doc", color: .accentColor)
                if target.unavailableCount > 0 {
                    GlassStatusPill(text: "另有 \(target.unavailableCount) 项不可用", color: .orange)
                }
                Spacer()
            }
            List {
                ForEach(requests) { request in
                    HStack {
                        sourceLabel(request)
                        Spacer(minLength: 12)
                        if let conflict = target.conflicts[request.source] {
                            conflictControls(conflict, for: request)
                        } else if ProjectAudio.extensions.contains(request.source.pathExtension.lowercased()) {
                            Text(target.source.kind(for: request.source).rawValue)
                                .font(.caption).foregroundStyle(.secondary)
                            Picker("目标目录", selection: Binding(get: {
                                requests.first { $0.source == request.source }?.directory ?? request.directory
                            }, set: { directory in
                                guard let index = requests.firstIndex(where: { $0.source == request.source }) else { return }
                                requests[index].directory = directory
                            })) {
                                ForEach(layout.destinations, id: \.self) { Text(directoryName($0)).tag($0) }
                            }.labelsHidden().frame(width: 200)
                        } else {
                            Text("格式不支持").foregroundStyle(.orange)
                        }
                        Button {
                            requests.removeAll { $0.source == request.source }
                        } label: { Image(systemName: "xmark.circle").foregroundStyle(.secondary) }
                            .buttonStyle(.borderless).help("移除此文件")
                    }
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .dectSoftScrollEdges(.vertical)
            HStack {
                Text(target.conflicts.isEmpty ? "同名资源会保留，导入结果会列出原因。" : "同名文件默认跳过。替换会保留原路径和 Unity 配置。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("取消", action: cancel)
                    .dectGlassButton(prominent: false)
                    .keyboardShortcut(.cancelAction)
                Button(hasReplacements ? "检查替换…" : "导入并生成配置") {
                    let skipped = requests.count - ready.count
                    if hasReplacements { confirmation = Submission(requests: ready, skippedCount: skipped) }
                    else { submit(ready, skipped) }
                }
                .dectGlassButton(prominent: true)
                .keyboardShortcut(.defaultAction)
                .disabled(!ready.contains { ProjectAudio.extensions.contains($0.source.pathExtension.lowercased()) })
            }
        }.padding(22).frame(width: 720, height: 380)
            .sheet(item: $confirmation) { proposal in
                replacementConfirmation(proposal)
            }
    }

    private func sourceLabel(_ request: ProjectAudioImport) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(request.source.lastPathComponent).lineLimit(1).truncationMode(.middle).help(request.source.path)
            if case .replaceable(let replacement) = target.conflicts[request.source] {
                let path = layout.relativePath(replacement.clip)
                Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(path)
            }
        }
    }

    @ViewBuilder private func conflictControls(_ conflict: ProjectAudioImportConflict, for request: ProjectAudioImport) -> some View {
        switch conflict {
        case .replaceable(let replacement):
            Picker("同名音频处理", selection: Binding(get: {
                replacements[replacement.clip] == request.source
            }, set: { replace in
                if replace { replacements[replacement.clip] = request.source }
                else if replacements[replacement.clip] == request.source { replacements.removeValue(forKey: replacement.clip) }
            })) {
                Text("跳过").tag(false)
                Text("替换").tag(true)
            }.pickerStyle(.segmented).labelsHidden().frame(width: 126)
        case .blocked(let reason):
            Text(reason).font(.caption).foregroundStyle(.orange).help(reason)
        }
    }

    private func replacementConfirmation(_ proposal: Submission) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            GlassSheetHeader(
                title: "确认替换 \(proposal.replacements.count) 个音频",
                subtitle: "目标项目：\(target.project.name) · 替换会覆盖原音频，保留 Unity .meta 和 AudioConfig",
                symbol: "exclamationmark.triangle.fill",
                tint: .red
            )
            .help(target.project.rootURL.path)
            List(proposal.replacements) { request in
                if let replacement = request.replacement {
                    Text(layout.relativePath(replacement.clip)).textSelection(.enabled)
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .dectSoftScrollEdges(.vertical)
            HStack {
                let additions = proposal.requests.count - proposal.replacements.count
                if additions > 0 { GlassStatusPill(text: "同时导入 \(additions) 个其他文件") }
                Spacer()
                Button("返回") { confirmation = nil }
                    .dectGlassButton(prominent: false)
                    .keyboardShortcut(.cancelAction)
                Button("确认替换", role: .destructive) {
                    confirmation = nil
                    submit(proposal.requests, proposal.skippedCount)
                }
                .dectGlassButton(prominent: true, tint: .red)
            }
        }.padding(22).frame(width: 580, height: 320)
    }

    private func directoryName(_ url: URL) -> String {
        url.pathComponents.dropFirst(layout.sourceRoot.pathComponents.count - 1).joined(separator: "/")
    }
}
