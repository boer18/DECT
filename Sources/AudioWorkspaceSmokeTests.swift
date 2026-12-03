#if SMOKE_TEST
import Foundation

@MainActor
enum AudioWorkspaceSmokeTests {
    static func run(projectPaths: [String]) throws {
        let manager = FileManager.default
        let testRoot = manager.temporaryDirectory.appendingPathComponent("DECT-AudioSmoke-\(UUID().uuidString)")
        let root = testRoot.appendingPathComponent("Game")
        let unity = root.appendingPathComponent("Nested/Unity")
        defer { try? manager.removeItem(at: testRoot) }
        let config = "Assets/BundleRes/Sounds"
        let script = "Assets/Scripts/CFrameWork/Runtime/Tools_UnityComp/SoundManager/AudioConfig.cs"
        let sources = unity.appendingPathComponent("Assets/ArtRes/Audio")
        let bgm = sources.appendingPathComponent("bgm")
        for directory in [bgm, unity.appendingPathComponent(config), root.appendingPathComponent("Config/Datas")] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try write("m_EditorVersion: 2022.3.62f2", at: unity.appendingPathComponent("ProjectSettings/ProjectVersion.txt"))
        try write("public static readonly string SoundConfigPath = \"\(config)\";",
                  at: unity.appendingPathComponent("Assets/Scripts/CFrameWork/Runtime/Tools_Z/AppPathDefine.cs"))
        let scriptGUID = "be41315fcebe84e838319617b1297e6c"
        try write("class AudioConfig : ScriptableObject { public AudioClip clip; }", at: unity.appendingPathComponent(script))
        try write("fileFormatVersion: 2\nguid: \(scriptGUID)\n", at: unity.appendingPathComponent(script + ".meta"))
        let configuration = root.appendingPathComponent("Config")
        let project = ExportProject(rootURL: root, configurationRootURL: configuration,
                                    dataRootURL: configuration.appendingPathComponent("Datas"),
                                    generatorURL: configuration.appendingPathComponent("gen.sh"), displayPath: "Game")
        let layout = try ProjectAudio.resolve(project)
        let targetRoot = testRoot.appendingPathComponent("OtherGame")
        try manager.copyItem(at: root, to: targetRoot)
        let targetProject = ExportProject(rootURL: targetRoot, configurationRootURL: targetRoot.appendingPathComponent("Config"),
                                         dataRootURL: targetRoot.appendingPathComponent("Config/Datas"),
                                         generatorURL: targetRoot.appendingPathComponent("Config/gen.sh"), displayPath: "OtherGame")
        try require(layout.relativePath(layout.configDirectory) == config && layout.destinations.last?.lastPathComponent == "bgm",
                    "嵌套工程未按实际 SoundConfigPath 识别")

        let source = testRoot.appendingPathComponent("BGM_测试音.wav")
        let wav = wave()
        try wav.write(to: source)
        let destination = layout.defaultDestination(for: source)
        try require(destination.path == bgm.resolvingSymlinksInPath().path, "BGM 默认目录错误")
        try require(layout.defaultDestination(for: testRoot.appendingPathComponent("soundtrack.ogg")) == destination &&
                    layout.defaultDestination(for: testRoot.appendingPathComponent("tap.wav")) == layout.sourceRoot,
                    "OGG 音乐与 WAV 音效默认目录未区分")
        let request = ProjectAudioImport(source: source, directory: destination)
        try ProjectAudio.importClip(request, into: layout, existingNames: [])
        let rows = try ProjectAudio.catalog(layout)
        try require(rows.count == 1 && rows.first?.status == .configured && rows.first?.key == "BGM_测试音",
                    "生成的 AudioConfig 未通过 GUID 关联到音频")
        guard let row = rows.first, let clip = row.clip, let asset = row.config else {
            throw WorkspaceError(message: "缺少导入产物")
        }
        let output = try Data(contentsOf: clip)
        try require(output == wav && manager.fileExists(atPath: asset.appendingPathExtension("meta").path),
                    "源文件拷贝或 AudioConfig Meta 缺失")
        let original = try Data(contentsOf: asset)
        try require(String(decoding: original, as: UTF8.self).contains(scriptGUID), "配置引用了错误的脚本")
        do {
            try ProjectAudio.importClip(request, into: layout, existingNames: [])
            throw WorkspaceError(message: "同名资源被覆盖")
        } catch let error as WorkspaceError {
            try require(error.message.contains("已存在"), error.message)
        }
        let unchanged = try Data(contentsOf: asset)
        try require(unchanged == original, "同名导入改变了旧配置")
        try replaceAudio(source: source, clip: clip, asset: asset, in: project, layout: layout, original: wav)
        let broken = testRoot.appendingPathComponent("broken.wav")
        try write("invalid wave", at: broken)
        let before = try ProjectAudio.catalog(layout).count
        do {
            try ProjectAudio.importClip(ProjectAudioImport(source: broken, directory: sources), into: layout, existingNames: [])
            throw WorkspaceError(message: "损坏的音频被导入")
        } catch {
            let after = try ProjectAudio.catalog(layout).count
            try require(before == after && !manager.fileExists(atPath: sources.appendingPathComponent("broken.wav.meta").path),
                        "失败的导入留下了文件")
        }

        let orphan = sources.appendingPathComponent("SFX_legacy.wav")
        try wav.write(to: orphan)
        try write("fileFormatVersion: 2\nguid: 23456789abcdefab23456789abcdefab\n", at: orphan.appendingPathExtension("meta"))
        let beforeGenerate = try ProjectAudio.catalog(layout)
        try require(beforeGenerate.contains { $0.key == "SFX_legacy" && $0.status == .unconfigured }, "已有源音频未识别为待补配置")
        try ProjectAudio.generateConfig(for: orphan, in: layout)
        let afterGenerate = try ProjectAudio.catalog(layout)
        try require(afterGenerate.contains { $0.key == "SFX_legacy" && $0.status == .configured }, "补配置后没有关联已有音频")
        print("音频导入回归通过：嵌套项目、BGM 目录、原始字节、GUID 配对、重名保护、失败无残留、补生成配置")
        let bgmOnlyByLocation = bgm.appendingPathComponent("quiet.wav")
        try wav.write(to: bgmOnlyByLocation)
        let workspace = AudioWorkspaceModel()
        workspace.load(project, reset: true)
        try wait("音频工作区读取超时") { !workspace.isLoading && workspace.rows.count == 3 }
        let selected = workspace.rows.filter { $0.name == "quiet" || $0.name == "SFX_legacy" }
        workspace.queueProjectImport(selected, to: targetProject)
        try wait("跨项目导入清单未打开") { workspace.importTarget != nil }
        if let target = workspace.importTarget {
            let requests = workspace.pendingImports
            try require(requests.count == 2 &&
                        requests.first(where: { $0.source.lastPathComponent == "quiet.wav" })?.directory.lastPathComponent == "bgm",
                        "跨项目批量导入未沿用源项目音乐分类")
            workspace.cancelImport()
            workspace.importFiles(requests, into: target)
            try wait("跨项目音频写入超时") { !workspace.isWriting }
            let imported = try ProjectAudio.catalog(target.layout)
            try require(imported.count == 2 && imported.allSatisfy { $0.status == .configured } &&
                        workspace.layout?.unityRoot == layout.unityRoot &&
                        workspace.rows.count == 3 && workspace.failures.isEmpty, "跨项目写入、配置和当前项目保留验证失败")
        }
        try preview(workspace, selected)
        print("音频工作区回归通过：跨项目批量复制、生成配置、上下切换试听、跳过缺失音频、循环开关")

        for path in projectPaths {
            let projects = try ProjectScanner().scan(root: URL(fileURLWithPath: path, isDirectory: true))
            try require(!projects.isEmpty, "未找到工程：\(path)")
            for project in projects {
                let layout = try ProjectAudio.resolve(project)
                let rows = try ProjectAudio.catalog(layout)
                for ext in ["wav", "ogg"] {
                    guard let clip = rows.compactMap(\.clip).first(where: { $0.pathExtension.lowercased() == ext }) else {
                        throw WorkspaceError(message: "\(project.name) 缺少 \(ext) 验证样本")
                    }
                    let time = try AudioPreviewFile.duration(clip)
                    let player = try AudioPreviewFile.player(for: clip, preparedData: AudioPreviewFile.prepare(clip))
                    try require(time > 0 && abs(time - player.duration) < 0.05, "\(clip.lastPathComponent) 试听长度不符")
                }
                let configured = rows.filter { $0.status == .configured }.count
                print("\(project.name) · \(rows.count) 个音频条目 · \(configured) 个已配置 · WAV/OGG 可解码")
            }
        }
    }

    private static func replaceAudio(source: URL, clip: URL, asset: URL, in project: ExportProject,
                                     layout: ProjectAudioLayout, original: Data) throws {
        let manager = FileManager.default
        let workspace = AudioWorkspaceModel()
        var newAudio = original
        newAudio[newAudio.count - 1] = 1
        try newAudio.write(to: source)
        let configAndMetadata = [clip.appendingPathExtension("meta"), asset, asset.appendingPathExtension("meta")]
        let fingerprints = try configAndMetadata.map { try Data(contentsOf: $0) }
        workspace.load(project, reset: true)
        try wait("替换前未读取项目音频") { !workspace.isLoading }
        workspace.queueImport([source], for: project)
        try wait("同名音频清单未加载") { !workspace.isResolvingImport }
        guard let target = workspace.importTarget, var request = workspace.pendingImports.first,
              case .replaceable(let replacement) = target.conflicts[request.source] else {
            throw WorkspaceError(message: "导入清单未识别可替换的旧音频")
        }
        try require(request.replacement == nil && replacement.clip.path == clip.path && Data(contentsOf: clip) == original,
                    "同名文件未默认保留，或匹配到其他路径")
        workspace.cancelImport()
        request.replacement = replacement
        workspace.importFiles([request], into: target)
        try wait("替换未完成") { !workspace.isWriting && !workspace.isLoading }
        try require(workspace.feedback?.contains("已替换 1 个音频") == true && workspace.failures.isEmpty &&
                    Data(contentsOf: clip) == newAudio && configAndMetadata.map { try Data(contentsOf: $0) } == fingerprints,
                    "未替换音频原件，或改写了 Unity Meta 和 AudioConfig")

        let stale = try ProjectAudio.importClips([request], into: layout)
        try require(stale.first?.error?.contains("已变化") == true && Data(contentsOf: clip) == newAudio,
                    "旧确认可重放并再次修改目标")
        let current = try ProjectAudio.importConflicts(for: [source], in: layout)
        guard case .replaceable(let stillPresent) = current[source] else { throw WorkspaceError(message: "无法重新读取目标音频") }
        request.replacement = stillPresent
        try Data("invalid audio".utf8).write(to: source)
        let invalid = try ProjectAudio.importClips([request], into: layout)
        try require(invalid.first?.error != nil && Data(contentsOf: clip) == newAudio &&
                    !manager.contentsOfDirectory(atPath: clip.deletingLastPathComponent().path).contains { $0.hasPrefix(".dect-audio-") },
                    "无效输入损坏了旧音频或留下暂存文件")

        let alternate = source.deletingPathExtension().appendingPathExtension("ogg")
        let mismatched = try ProjectAudio.importConflicts(for: [alternate], in: layout)
        guard case .blocked = mismatched[alternate] else { throw WorkspaceError(message: "跨格式同名文件可误触发替换") }
        let duplicate = layout.sourceRoot.appendingPathComponent(clip.lastPathComponent)
        try original.write(to: duplicate)
        defer { try? manager.removeItem(at: duplicate) }
        let ambiguous = try ProjectAudio.importConflicts(for: [source], in: layout)
        guard case .blocked = ambiguous[source] else { throw WorkspaceError(message: "多个同名文件时仍可替换") }
        print("音频替换回归通过：同名默认保留、按原路径替换、原 Unity Meta 和 AudioConfig 保留、过期确认防重放、损坏文件保护、格式及重名歧义检查")
    }

    private static func preview(_ workspace: AudioWorkspaceModel, _ rows: [ProjectAudioRow]) throws {
        try require(rows.count == 2 && workspace.loopsPlayback, "未默认开启循环")
        let unavailable = ProjectAudioRow(id: URL(fileURLWithPath: "/missing.asset"), name: "missing",
                                          clip: nil, config: nil, status: .missingClip)
        let ordered = [rows[0], unavailable, rows[1]]
        workspace.toggle(ordered[0])
        defer { workspace.stop() }
        try wait("无法播放试音") { workspace.isPlaying }
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        workspace.updatePlaybackPosition()
        try require(workspace.isPlaying, "短音频未循环")
        try require(workspace.previewNeighbor(in: ordered, forward: true) == 2 && workspace.current?.id == ordered[2].id,
                    "下一条未跳过缺失音频")
        try require(workspace.previewNeighbor(in: ordered, forward: false) == 0 && workspace.current?.id == ordered[0].id,
                    "上一条未切换试听")
        try wait("切换后未自动播放") { workspace.isPlaying }
        workspace.loopsPlayback = false
        try wait("关闭循环后未结束播放") {
            workspace.updatePlaybackPosition()
            return !workspace.isPlaying
        }
        try require(workspace.previewNeighbor(in: ordered, forward: true) == nil, "停止播放后仍处理试听切换")
    }

    private static func wait(_ message: String, until condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
        try require(condition(), message)
    }

    private static func write(_ string: String, at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(string.utf8).write(to: url)
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw WorkspaceError(message: message) }
    }

    private static func wave() -> Data {
        // PCM mono, 8000 Hz, 100 ms.
        let header: [UInt8] = [
            82, 73, 70, 70, 100, 6, 0, 0, 87, 65, 86, 69, 102, 109, 116, 32,
            16, 0, 0, 0, 1, 0, 1, 0, 64, 31, 0, 0, 128, 62, 0, 0,
            2, 0, 16, 0, 100, 97, 116, 97, 64, 6, 0, 0
        ]
        return Data(header) + Data(repeating: 0, count: 1600)
    }
}
#endif
