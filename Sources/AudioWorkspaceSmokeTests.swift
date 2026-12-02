#if SMOKE_TEST
import Foundation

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
