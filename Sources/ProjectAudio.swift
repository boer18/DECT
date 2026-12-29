import AVFoundation
import Darwin
import Foundation
#if canImport(CVorbisPreview)
import CVorbisPreview
#endif

struct ProjectAudioLayout: Sendable {
    let unityRoot: URL
    let sourceRoot: URL
    let configDirectory: URL
    let scriptGUID: String
    let destinations: [URL]

    func relativePath(_ url: URL) -> String {
        url.standardizedFileURL.pathComponents.dropFirst(unityRoot.pathComponents.count).joined(separator: "/")
    }

    func defaultDestination(for source: URL, sourceLayout: ProjectAudioLayout? = nil) -> URL {
        defaultDestination(for: AudioKind.of(source, inside: sourceLayout))
    }

    func defaultDestination(for kind: AudioKind) -> URL {
        if kind == .music {
            return destinations.first { $0.deletingLastPathComponent().path == sourceRoot.path &&
                $0.lastPathComponent.caseInsensitiveCompare("bgm") == .orderedSame } ?? sourceRoot
        }
        return sourceRoot
    }
}

enum AudioKind: String, CaseIterable, Identifiable, Sendable {
    case music = "音乐"
    case effect = "音效"
    case other = "其他"

    var id: Self { self }

    static func of(_ clip: URL, inside layout: ProjectAudioLayout? = nil) -> Self {
        let nameParts = clip.deletingPathExtension().lastPathComponent.lowercased().split { $0 == "_" || $0 == "-" }
        let musicNames = ["bgm", "music", "mus"]
        let folders = layout.map { $0.relativePath(clip.deletingLastPathComponent()).lowercased().split(separator: "/") } ?? []
        if folders.contains("bgm") || clip.pathExtension.lowercased() == "ogg" ||
            nameParts.first.map({ musicNames.contains(String($0)) }) == true { return .music }
        if clip.pathExtension.lowercased() == "wav" || nameParts.first == "sfx" { return .effect }
        return .other
    }
}

enum AudioConfigStatus: String, Sendable {
    case configured = "已配置"
    case unconfigured = "缺少配置"
    case missingMeta = "缺少源文件 Meta"
    case conflict = "配置同名"
    case missingClip = "缺少源文件"
    case notDownloaded = "音频未下载"
}

struct ProjectAudioRow: Identifiable, Sendable {
    let id: URL
    let name: String
    let clip: URL?
    let config: URL?
    let status: AudioConfigStatus

    var key: String { (config ?? clip)?.deletingPathExtension().lastPathComponent ?? name }
    var playableClip: URL? { status == .notDownloaded ? nil : clip }
}

struct ProjectAudioImport: Identifiable, Sendable {
    let source: URL
    var directory: URL
    var replacement: ProjectAudioReplacement? = nil

    var id: URL { source }
}

struct ProjectAudioReplacement: Sendable {
    let clip: URL
    fileprivate let version: AudioFileVersion
}

enum ProjectAudioImportConflict: Sendable {
    case replaceable(ProjectAudioReplacement)
    case blocked(String)
}

fileprivate struct AudioFileVersion: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modified: TimeSpec
    let changed: TimeSpec
    let permissions: mode_t

    struct TimeSpec: Equatable, Sendable {
        let seconds: Int
        let nanoseconds: Int

        init(_ value: timespec) { seconds = value.tv_sec; nanoseconds = value.tv_nsec }
    }

    init?(file: URL) {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = TimeSpec(info.st_mtimespec)
        changed = TimeSpec(info.st_ctimespec)
        permissions = info.st_mode & 0o777
    }
}

struct ProjectAudioImportResult: Sendable {
    let request: ProjectAudioImport
    let error: String?
}

enum ProjectAudio {
    static let extensions: Set<String> = ["wav", "ogg", "mp3", "aif", "aiff"]
    private static let manager = FileManager.default
    private static let sourcePath = "Assets/ArtRes/Audio"
    private static let frameworkPath = "Assets/Scripts/CFrameWork/"
    private static let guidRegex = try! NSRegularExpression(pattern: #"(?m)^guid:[ \t]*([a-fA-F0-9]{32})[ \t]*\r?$"#)
    private static let clipRegex = try! NSRegularExpression(pattern: #"(?m)^  clip: \{fileID: 8300000, guid: ([a-fA-F0-9]{32}), type: 3\}"#)
    private static let scriptRegex = try! NSRegularExpression(pattern: #"(?m)^  m_Script: \{fileID: 11500000, guid: ([a-fA-F0-9]{32}), type: 3\}"#)
    private static let soundConfigPathRegex = try! NSRegularExpression(pattern: #"\bSoundConfigPath\s*=\s*"([^"]+)""#)

    static func resolve(_ project: ExportProject) throws -> ProjectAudioLayout {
        let repository = project.rootURL.resolvingSymlinksInPath().standardizedFileURL
        var ancestor = project.configurationRootURL.resolvingSymlinksInPath().standardizedFileURL
        while contains(ancestor, in: repository) {
            if isUnityRoot(ancestor) { return try layout(in: ancestor) }
            if ancestor.path == repository.path { break }
            ancestor.deleteLastPathComponent()
        }
        var roots: [URL] = []
        let skipped = ["Assets", "Library", "Temp", "Logs", "obj", "Packages", "UserSettings", "node_modules", "Build", "Builds"]
        let children = manager.enumerator(at: repository, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                          options: [.skipsHiddenFiles, .skipsPackageDescendants])
        if let children {
            for case let url as URL in children {
                guard (try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])).map({
                    $0.isDirectory == true && $0.isSymbolicLink != true
                }) == true else { continue }
                if isUnityRoot(url) {
                    roots.append(url)
                    children.skipDescendants()
                } else if skipped.contains(url.lastPathComponent) {
                    children.skipDescendants()
                }
            }
        }
        let layouts = roots.compactMap { try? layout(in: $0) }
        if layouts.count == 1 { return layouts[0] }
        if roots.count == 1, let root = roots.first { return try layout(in: root) }
        throw WorkspaceError(message: layouts.isEmpty
                             ? "在此项目中找不到支持的 Unity 音频目录。"
                             : "此仓库中有多个支持的 Unity 工程，无法确定音频导入目标。")
    }

    private static func layout(in location: URL) throws -> ProjectAudioLayout {
        let root = location.standardizedFileURL
        let source = root.appendingPathComponent(sourcePath, isDirectory: true)
        let paths = root.appendingPathComponent(frameworkPath + "Runtime/Tools_Z/AppPathDefine.cs")
        let script = root.appendingPathComponent(frameworkPath + "Runtime/Tools_UnityComp/SoundManager/AudioConfig.cs")
        guard let definition = read(paths),
              let configPath = capture(soundConfigPathRegex, in: definition),
              configPath.hasPrefix("Assets/"),
              let code = read(script), code.contains("class AudioConfig : ScriptableObject"), code.contains("public AudioClip clip;"),
              let scriptGUID = guid(for: script),
              isDirectory(source) else {
            throw WorkspaceError(message: "找不到该项目的音频源目录、SoundConfigPath 或 AudioConfig 脚本。")
        }
        let config = root.appendingPathComponent(configPath, isDirectory: true).standardizedFileURL
        let assets = root.appendingPathComponent("Assets", isDirectory: true)
        guard contains(config, in: assets), config.path != assets.path,
              isDirectory(config), isLocal(config, in: root), isLocal(source, in: root) else {
            throw WorkspaceError(message: "AudioConfig 或音频源目录不可用，请检查项目路径。")
        }
        let subdirectories = try files(in: source, directories: true).filter { isLocal($0, in: root) }
        return ProjectAudioLayout(unityRoot: root, sourceRoot: source, configDirectory: config, scriptGUID: scriptGUID,
                                  destinations: [source] + subdirectories.sorted { ordered($0.path, $1.path) })
    }

    static func catalog(_ layout: ProjectAudioLayout) throws -> [ProjectAudioRow] {
        let clips = try audioClips(in: layout)
        let configs = try FileManager.default.contentsOfDirectory(at: layout.configDirectory, includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles])
            .filter { $0.pathExtension.lowercased() == "asset" }.sorted { ordered($0.path, $1.path) }
        let configNames = Set(configs.map { nameKey($0.deletingPathExtension().lastPathComponent) })
        var links: [String: [URL]] = [:]
        var audioConfigs: [URL] = []
        for config in configs {
            guard let contents = read(config),
                  capture(scriptRegex, in: contents)?.lowercased() == layout.scriptGUID else { continue }
            audioConfigs.append(config)
            if let clipGUID = capture(clipRegex, in: contents)?.lowercased() {
                links[clipGUID, default: []].append(config)
            }
        }
        var usedConfigs: Set<URL> = []
        let rows = clips.map { clip -> ProjectAudioRow in
            let name = clip.deletingPathExtension().lastPathComponent
            let clipGUID = guid(for: clip)
            let matching = clipGUID.flatMap { links[$0] } ?? []
            let config = matching.first(where: { $0.deletingPathExtension().lastPathComponent == name }) ?? matching.first
            usedConfigs.formUnion(matching)
            let status: AudioConfigStatus
            if isLFSPointer(clip) { status = .notDownloaded }
            else if config != nil { status = .configured }
            else if configNames.contains(nameKey(name)) { status = .conflict }
            else { status = clipGUID == nil ? .missingMeta : .unconfigured }
            return ProjectAudioRow(id: clip, name: name, clip: clip, config: config, status: status)
        } + audioConfigs.filter { !usedConfigs.contains($0) }.map {
            ProjectAudioRow(id: $0, name: $0.deletingPathExtension().lastPathComponent, clip: nil, config: $0, status: .missingClip)
        }
        return rows.sorted {
            $0.name == $1.name ? ordered($0.id.path, $1.id.path) : ordered($0.name, $1.name)
        }
    }

    static func importConflicts(for sources: [URL], in layout: ProjectAudioLayout) throws -> [URL: ProjectAudioImportConflict] {
        let groups = try Dictionary(grouping: audioClips(in: layout), by: clipNameKey)
        var conflicts: [URL: ProjectAudioImportConflict] = [:]
        for source in sources where extensions.contains(source.pathExtension.lowercased()) {
            guard let sameName = groups[clipNameKey(source)] else { continue }
            let matching = sameName.filter { $0.pathExtension.lowercased() == source.pathExtension.lowercased() }
            guard let clip = matching.first else {
                conflicts[source] = .blocked("项目中已有其他格式的同名音频")
                continue
            }
            guard matching.count == 1 else {
                conflicts[source] = .blocked("项目中有多个同名同格式音频，无法确定替换目标")
                continue
            }
            guard source.resolvingSymlinksInPath().path != clip.path else {
                conflicts[source] = .blocked("拖入的是项目中的原文件")
                continue
            }
            guard isLocal(clip, in: layout.unityRoot), let version = AudioFileVersion(file: clip) else {
                conflicts[source] = .blocked("原音频已移动或不可用，请重新导入")
                continue
            }
            conflicts[source] = .replaceable(ProjectAudioReplacement(clip: clip, version: version))
        }
        return conflicts
    }

    static func importClips(_ requests: [ProjectAudioImport], into layout: ProjectAudioLayout) throws -> [ProjectAudioImportResult] {
        try ProjectWriteLock.withLock(for: layout.unityRoot) {
            let existing = try audioClips(in: layout)
            var names = Set(existing.map(clipNameKey))
            return requests.map { request in
                do {
                    if let replacement = request.replacement {
                        try replaceClip(request.source, with: replacement, in: layout)
                    } else {
                        try importClip(request, into: layout, existingNames: names)
                        names.insert(clipNameKey(request.source))
                    }
                    return ProjectAudioImportResult(request: request, error: nil)
                } catch {
                    return ProjectAudioImportResult(request: request, error: error.localizedDescription)
                }
            }
        }
    }

    private static func replaceClip(_ source: URL, with replacement: ProjectAudioReplacement,
                                    in layout: ProjectAudioLayout) throws {
        let clip = replacement.clip
        let ext = clip.pathExtension.lowercased()
        let assets = layout.unityRoot.appendingPathComponent("Assets", isDirectory: true)
        let resolvedSource = source.resolvingSymlinksInPath().standardizedFileURL
        guard extensions.contains(ext), source.pathExtension.lowercased() == ext,
              clipNameKey(source) == clipNameKey(clip), resolvedSource.path != clip.path else {
            throw WorkspaceError(message: "替换需要另一份同名、同格式的音频文件。")
        }
        guard isLocal(clip, in: assets), AudioFileVersion(file: clip) == replacement.version else {
            throw WorkspaceError(message: "原音频在确认后已变化，请重新导入。")
        }
        let temporary = clip.deletingLastPathComponent().appendingPathComponent(".dect-audio-\(newGUID()).\(ext)")
        defer { try? manager.removeItem(at: temporary) }
        guard AudioFileVersion(file: resolvedSource) != nil else { throw WorkspaceError(message: "找不到可读取的新音频文件。") }
        try manager.copyItem(at: resolvedSource, to: temporary)
        guard AudioFileVersion(file: temporary) != nil, try AudioPreviewFile.duration(temporary) > 0 else {
            throw WorkspaceError(message: "无法读取新音频内容。")
        }
        try manager.setAttributes([.posixPermissions: replacement.version.permissions], ofItemAtPath: temporary.path)
        guard isLocal(clip, in: assets), AudioFileVersion(file: clip) == replacement.version else {
            throw WorkspaceError(message: "原音频在确认后已变化，请重新导入。")
        }
        // Staging beside the original lets rename publish the validated audio atomically.
        guard Darwin.rename(temporary.path, clip.path) == 0 else {
            throw WorkspaceError(message: "无法替换原音频：\(String(cString: strerror(errno)))")
        }
    }

    static func importClip(_ request: ProjectAudioImport, into layout: ProjectAudioLayout, existingNames: Set<String>) throws {
        let source = request.source
        let target = request.directory
        let name = source.deletingPathExtension().lastPathComponent
        let ext = source.pathExtension.lowercased()
        guard extensions.contains(ext) else { throw WorkspaceError(message: "此音频格式不受支持。") }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !name.hasPrefix("."), !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw WorkspaceError(message: "音频文件名含有隐藏前缀或控制字符。")
        }
        guard contains(target, in: layout.sourceRoot), isLocal(target, in: layout.unityRoot), isDirectory(target),
              isLocal(layout.configDirectory, in: layout.unityRoot), isDirectory(layout.configDirectory) else {
            throw WorkspaceError(message: "目标目录已移动或不可用，请刷新后重试。")
        }
        let clip = target.appendingPathComponent(name + "." + ext)
        let config = layout.configDirectory.appendingPathComponent(name + ".asset")
        guard !existingNames.contains(nameKey(name)) else {
            throw WorkspaceError(message: "项目中已有同名音频，请为新文件改名。")
        }
        try requireVacant([clip, meta(clip), config, meta(config)])
        guard try AudioPreviewFile.duration(source) > 0 else { throw WorkspaceError(message: "无法读取音频内容。") }
        let clipGUID = newGUID()
        try publish([
            (meta(clip), .text(clipMetadata(clipGUID))),
            (clip, .file(source)),
            (meta(config), .text(configMetadata(newGUID()))),
            (config, .text(configAsset(name: name, clipGUID: clipGUID, scriptGUID: layout.scriptGUID)))
        ])
    }

    static func generateConfig(for clip: URL, in layout: ProjectAudioLayout) throws {
        let assets = layout.unityRoot.appendingPathComponent("Assets", isDirectory: true)
        guard contains(clip, in: assets), isLocal(clip, in: layout.unityRoot),
              isLocal(layout.configDirectory, in: layout.unityRoot), isDirectory(layout.configDirectory),
              extensions.contains(clip.pathExtension.lowercased()), manager.fileExists(atPath: clip.path),
              let clipGUID = guid(for: clip) else {
            throw WorkspaceError(message: "源音频或相应的 Unity Meta 文件不可用。")
        }
        let name = clip.deletingPathExtension().lastPathComponent
        let config = layout.configDirectory.appendingPathComponent(name + ".asset")
        try ProjectWriteLock.withLock(for: layout.unityRoot) {
            try requireVacant([config, meta(config)])
            try publish([
                (meta(config), .text(configMetadata(newGUID()))),
                (config, .text(configAsset(name: name, clipGUID: clipGUID, scriptGUID: layout.scriptGUID)))
            ])
        }
    }

    static func nameKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func clipNameKey(_ clip: URL) -> String { nameKey(clip.deletingPathExtension().lastPathComponent) }

    private static func audioClips(in layout: ProjectAudioLayout) throws -> [URL] {
        let assets = layout.unityRoot.appendingPathComponent("Assets", isDirectory: true)
        return try files(in: assets).filter { extensions.contains($0.pathExtension.lowercased()) }
    }

    private static func requireVacant(_ urls: [URL]) throws {
        for (folder, targets) in Dictionary(grouping: urls, by: { $0.deletingLastPathComponent() }) {
            let names = Set(try manager.contentsOfDirectory(atPath: folder.path).map(nameKey))
            if let occupied = targets.first(where: { names.contains(nameKey($0.lastPathComponent)) }) {
                throw WorkspaceError(message: "已存在 \(occupied.lastPathComponent)，请为新文件改名。")
            }
        }
    }

    private enum Output {
        case text(String), file(URL)
    }

    private static func publish(_ files: [(URL, Output)]) throws {
        var staged: [(destination: URL, temporary: URL)] = []
        var installed: [(destination: URL, temporary: URL)] = []
        defer { staged.forEach { try? manager.removeItem(at: $0.temporary) } }
        do {
            for (destination, output) in files {
                let temporary = destination.deletingLastPathComponent().appendingPathComponent(".dect-audio-" + newGUID())
                staged.append((destination, temporary))
                switch output {
                case .text(let text): try Data(text.utf8).write(to: temporary, options: .withoutOverwriting)
                case .file(let source): try manager.copyItem(at: source, to: temporary)
                }
            }
            for item in staged {
                // Linking publishes a fully written file and fails if another
                // process already created this destination.
                try manager.linkItem(at: item.temporary, to: item.destination)
                installed.append(item)
            }
        } catch {
            for item in installed.reversed() {
                let key: Set<URLResourceKey> = [.fileResourceIdentifierKey]
                if let original = (try? item.temporary.resourceValues(forKeys: key))?.fileResourceIdentifier,
                   let current = (try? item.destination.resourceValues(forKeys: key))?.fileResourceIdentifier,
                   original.isEqual(current) { try? manager.removeItem(at: item.destination) }
            }
            throw error
        }
    }

    private static func files(in root: URL, directories: Bool = false) throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        var readError: Error?
        guard let children = manager.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                                 options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, error in
            readError = error
            return false
        }) else { throw WorkspaceError(message: "无法读取 \(root.path)") }
        var result: [URL] = []
        for case let child as URL in children {
            let values = try child.resourceValues(forKeys: keys)
            if values.isSymbolicLink == true {
                children.skipDescendants()
            } else if directories ? values.isDirectory == true : values.isRegularFile == true {
                result.append(child.standardizedFileURL)
            }
        }
        if let readError { throw readError }
        return result
    }

    private static func isUnityRoot(_ url: URL) -> Bool {
        isDirectory(url.appendingPathComponent("Assets", isDirectory: true)) &&
            manager.isReadableFile(atPath: url.appendingPathComponent("ProjectSettings/ProjectVersion.txt").path)
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return manager.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static func contains(_ url: URL, in parent: URL) -> Bool {
        url.standardizedFileURL.pathComponents.starts(with: parent.standardizedFileURL.pathComponents)
    }

    private static func isLocal(_ url: URL, in root: URL) -> Bool {
        url.resolvingSymlinksInPath().path == url.standardizedFileURL.path && contains(url, in: root)
    }

    private static func ordered(_ a: String, _ b: String) -> Bool { a.localizedStandardCompare(b) == .orderedAscending }
    private static func meta(_ url: URL) -> URL { url.appendingPathExtension("meta") }
    private static func guid(for url: URL) -> String? { read(meta(url)).flatMap { capture(guidRegex, in: $0)?.lowercased() } }
    private static func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
    private static func newGUID() -> String { UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() }

    private static func capture(_ regex: NSRegularExpression, in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        guard let result = regex.firstMatch(in: text, range: range),
              let capture = Range(result.range(at: 1), in: text) else { return nil }
        return String(text[capture])
    }

    private static func isLFSPointer(_ url: URL) -> Bool {
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size < 512,
              let content = read(url) else { return false }
        return content.hasPrefix("version https://git-lfs.github.com/spec/v1")
    }

    private static func clipMetadata(_ guid: String) -> String {
        """
        fileFormatVersion: 2
        guid: \(guid)
        AudioImporter:
          externalObjects: {}
          serializedVersion: 7
          defaultSettings:
            serializedVersion: 2
            loadType: 0
            sampleRateSetting: 0
            sampleRateOverride: 44100
            compressionFormat: 1
            quality: 0.5
            conversionMode: 0
            preloadAudioData: 0
          platformSettingOverrides: {}
          forceToMono: 1
          normalize: 0
          loadInBackground: 0
          ambisonic: 0
          3D: 1
          userData:
          assetBundleName:
          assetBundleVariant:

        """
    }

    private static func configMetadata(_ guid: String) -> String {
        """
        fileFormatVersion: 2
        guid: \(guid)
        NativeFormatImporter:
          externalObjects: {}
          mainObjectFileID: 11400000
          userData:
          assetBundleName:
          assetBundleVariant:

        """
    }

    private static func configAsset(name: String, clipGUID: String, scriptGUID: String) -> String {
        // JSON string escaping is compatible with a double-quoted YAML scalar.
        let quotedName = (try? JSONEncoder().encode(name)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
        return """
        %YAML 1.1
        %TAG !u! tag:unity3d.com,2011:
        --- !u!114 &11400000
        MonoBehaviour:
          m_ObjectHideFlags: 0
          m_CorrespondingSourceObject: {fileID: 0}
          m_PrefabInstance: {fileID: 0}
          m_PrefabAsset: {fileID: 0}
          m_GameObject: {fileID: 0}
          m_Enabled: 1
          m_EditorHideFlags: 0
          m_Script: {fileID: 11500000, guid: \(scriptGUID), type: 3}
          m_Name: \(quotedName)
          m_EditorClassIdentifier:
          clip: {fileID: 8300000, guid: \(clipGUID), type: 3}
          volume: 1
          cache: 1
          isRandomBGM: 0
          bgmRandomPoints: []

        """
    }
}

enum AudioPreviewFile {
    static func duration(_ url: URL) throws -> TimeInterval {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw unreadable }
        if url.pathExtension.lowercased() == "ogg" {
            let duration = url.path.withCString(dect_vorbis_duration)
            guard duration.isFinite, duration > 0 else { throw unreadable }
            return duration
        }
        let file = try AVAudioFile(forReading: url)
        guard file.length > 0, file.fileFormat.sampleRate > 0 else { throw unreadable }
        return Double(file.length) / file.fileFormat.sampleRate
    }

    static func prepare(_ url: URL) throws -> Data? {
        guard url.pathExtension.lowercased() == "ogg" else { return nil }
        var rate: Int32 = 0, channels: Int32 = 0, frames: Int32 = 0
        let buffer = url.path.withCString { dect_vorbis_decode($0, &rate, &channels, &frames) }
        guard let buffer, rate > 0, rate <= 384_000, channels > 0, channels <= 8, frames > 0 else {
            free(buffer)
            throw unreadable
        }
        defer { free(buffer) }
        let sampleBytes64 = Int64(frames) * Int64(channels) * 2
        let byteRate64 = Int64(rate) * Int64(channels) * 2
        guard sampleBytes64 > 0, sampleBytes64 <= Int64(UInt32.max - 36), byteRate64 <= Int64(UInt32.max) else {
            throw unreadable
        }
        let sampleBytes = UInt32(sampleBytes64)
        var data = Data(capacity: 44 + Int(sampleBytes))
        func append<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8); append(UInt32(36) + sampleBytes)
        data.append(contentsOf: "WAVEfmt ".utf8); append(UInt32(16))
        append(UInt16(1)); append(UInt16(channels)); append(UInt32(rate))
        append(UInt32(byteRate64)); append(UInt16(channels * 2)); append(UInt16(16))
        data.append(contentsOf: "data".utf8); append(sampleBytes)
        data.append(UnsafeRawPointer(buffer).assumingMemoryBound(to: UInt8.self), count: Int(sampleBytes))
        return data
    }

    static func player(for url: URL, preparedData: Data?) throws -> AVAudioPlayer {
        if let preparedData { return try AVAudioPlayer(data: preparedData, fileTypeHint: AVFileType.wav.rawValue) }
        return try AVAudioPlayer(contentsOf: url)
    }

    private static var unreadable: WorkspaceError { WorkspaceError(message: "无法读取音频。请检查文件是否完整；OGG 试听支持 Vorbis 编码。") }
}
