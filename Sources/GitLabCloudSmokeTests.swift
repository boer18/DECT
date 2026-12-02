#if SMOKE_TEST
import Foundation

enum GitLabCloudSmokeTests {
    @MainActor static func run() throws {
        var outcome: Result<Void, Error>?
        Task {
            do { try await exercise(); outcome = .success(()) }
            catch { outcome = .failure(error) }
        }
        let deadline = Date().addingTimeInterval(20)
        while outcome == nil && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        guard let outcome else { throw WorkspaceError(message: "GitLab 模拟接口验证超时。") }
        try outcome.get()
        print("GitLab 回归通过：本地地址去重、按需翻页、轻量项目验证、配置表和 LFS 音频、批量导入到本地、分支对比、跨会话缓存和退出清理")
    }

    private static func exercise() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudFixtureProtocol.self]
        let client = GitLabReadSession(token: "smoke-token", configuration: configuration)
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("DECT-GitLabSmoke-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        let username = try await client.username()
        try require(username == "fixture", "登录返回用户名错误")
        try require(CompanyGitLab.repositoryPath(for: "git@gitlab.diandian.info:Group/Name.git") == "group/name" &&
                    CompanyGitLab.repositoryPath(for: "https://gitlab.funplus.io/group/Name.git") == "group/name" &&
                    CompanyGitLab.repositoryPath(for: "ssh://git@gitlab.diandian.info:22/Group/Sub/Name.git") == "group/sub/name" &&
                    CompanyGitLab.repositoryPath(for: "https://github.com/group/name.git") == nil,
                    "GitLab SSH、HTTPS、旧域名或同名其它服务器的归一化错误")
        await client.enableCache(for: username, directory: cacheRoot)
        let first = try await client.repositoryPage(1, search: "")
        try require(first.repositories.map(\.id) == [1, 2] && first.next == 2, "我的仓库没有按页加载")
        let next = try await client.repositoryPage(first.next ?? 2, search: "")
        try require(next.repositories.map(\.id) == [3] && next.next == nil, "下一页项目端点错误")
        let searched = try await client.repositoryPage(1, search: "game")
        try require(searched.repositories.map(\.id) == [1], "按名称搜索未使用 GitLab 查询")
        let repos = first.repositories + next.repositories
        let art = try await client.structure(repos[1], ref: "main")
        let incomplete = try await client.structure(repos[2], ref: "main")
        try require(art == nil && incomplete == nil, "美术资源仓库或无完整构建结构的仓库误判为项目")
        CloudFixtureProtocol.reset()
        guard let indexed = try await client.verifyProject(repos[0]) else {
            throw WorkspaceError(message: "完整工程未通过项目列表验证")
        }
        let validationRequests = CloudFixtureProtocol.requests
        try require(validationRequests.contains { $0.contains("per_page=30") } &&
                    !validationRequests.contains { $0.contains("Shared%20Tables") && $0.contains("page=2&") },
                    "项目验证读取了整个配置表目录")
        await client.saveCatalog(GitLabCatalogCache(projects: [indexed], nextPage: 2, refreshedAt: Date()))
        let branches = try await client.branches(repos[0])
        try require(branches.count == 2 && branches.last?.name == "release/audio", "含斜杠的分支名读取失败")
        let main = try await client.snapshot(repos[0], branch: branches[0])
        let release = try await client.snapshot(repos[0], branch: branches[1])
        try require(main.structure.unityPath == "trunk/Game" && main.structure.dataPath == "trunk/Shared Tables",
                    "嵌套 Unity 或 Luban 的相对 dataDir 解析错误")
        let audio = try await client.audio(main)
        try require(Set(audio.map(\.name)) == ["测试 音乐.wav", "tap.wav", "unavailable.wav"], "音频格式筛选或中文路径错误")
        guard let musicEntry = audio.first(where: { $0.name == "测试 音乐.wav" }) else { throw WorkspaceError(message: "缺少音乐样本") }
        let music = try await client.file(musicEntry, in: main)
        try require((try? AudioPreviewFile.duration(music)) == 0.1, "LFS 音频未按原文件下载")
        try await exerciseAudioImport(audio, client: client, snapshot: main, cachedMusic: music)
        let old = try await client.tableFiles(main)
        let new = try await client.tableFiles(release)
        let key = "子目录/配置 表.csv"
        let comparison = FolderComparer.compare(path: key, oldURL: old[key], newURL: new[key], alignKeys: false,
                                                cancellation: ComparisonCancellation())
        try require(comparison.status == .changed && comparison.differences.contains { $0.old == "before" && $0.new == "after" },
                    "云端分支数据对比错误")
        await client.close(removeCache: false)
        let reopened = GitLabReadSession(token: "smoke-token", configuration: configuration)
        await reopened.enableCache(for: username, directory: cacheRoot)
        CloudFixtureProtocol.reset()
        let catalog = await reopened.readCatalog()
        try require(catalog?.projects == [indexed] && catalog?.nextPage == 2 && CloudFixtureProtocol.requests.isEmpty,
                    "重开时没有直接恢复项目与分页缓存")
        let authorized = try await reopened.branch(repos[0], name: "main")
        let resumed = try await reopened.snapshot(repos[0], branch: authorized)
        let restoredTables = try await reopened.tables(resumed)
        let restoredAudio = try await reopened.audio(resumed)
        let restoredFile = try await reopened.file(musicEntry, in: resumed)
        try require(CloudFixtureProtocol.requests.count == 1 && restoredTables.count == 1 && restoredAudio == audio && restoredFile == music,
                    "同一提交打开时重复下载项目结构、表格目录或音频")
        await reopened.close()
        try require(!FileManager.default.fileExists(atPath: music.path), "退出后云端文件缓存没有清理")
        let rejected = GitLabReadSession(token: "expired", configuration: configuration)
        do {
            _ = try await rejected.username()
            throw WorkspaceError(message: "错误令牌通过认证")
        } catch let error as GitLabHTTPError {
            try require(error.status == 401, "没有识别过期令牌")
        }
        await rejected.close()
    }

    @MainActor private static func exerciseAudioImport(_ entries: [GitLabTreeEntry], client: GitLabReadSession,
                                                       snapshot: GitLabProjectSnapshot, cachedMusic: URL) async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("DECT-CloudAudioImport-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        let config = "Assets/BundleRes/Sounds"
        let script = "Assets/Scripts/CFrameWork/Runtime/Tools_UnityComp/SoundManager/AudioConfig.cs"
        for path in ["Assets/ArtRes/Audio/bgm", config] {
            try manager.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        let text = [
            "ProjectSettings/ProjectVersion.txt": "m_EditorVersion: 2022.3.62f2",
            "Assets/Scripts/CFrameWork/Runtime/Tools_Z/AppPathDefine.cs": "public static readonly string SoundConfigPath = \"\(config)\";",
            script: "class AudioConfig : ScriptableObject { public AudioClip clip; }",
            script + ".meta": "fileFormatVersion: 2\nguid: be41315fcebe84e838319617b1297e6c\n"
        ]
        for (path, contents) in text {
            let file = root.appendingPathComponent(path)
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: file)
        }
        let project = ExportProject(rootURL: root, configurationRootURL: root.appendingPathComponent("Config"),
                                    dataRootURL: root.appendingPathComponent("Config/Datas"),
                                    generatorURL: root.appendingPathComponent("Config/gen.sh"), displayPath: "Local")
        let model = AudioWorkspaceModel()
        var sourceEntries: [URL: GitLabTreeEntry] = [:]
        var clips: [(url: URL, kind: AudioKind)] = []
        for entry in entries {
            let url = await client.cacheURL(for: entry, in: snapshot).standardizedFileURL
            sourceEntries[url] = entry
            clips.append((url: url, kind: url == cachedMusic.standardizedFileURL ? .music : .effect))
        }
        let originals = sourceEntries
        let load: @Sendable (URL) async throws -> URL = { url in
            guard let entry = originals[url] else { throw WorkspaceError(message: "缺少源文件") }
            return try await client.file(entry, in: snapshot)
        }
        CloudFixtureProtocol.reset()
        model.queueCloudImport(clips, to: project, load: load)
        try await waitForAudioImport { !model.isResolvingImport }
        guard let target = model.importTarget else { throw WorkspaceError(message: "云端导入未能打开本地目标：\(model.failures)") }
        let requests = model.pendingImports
        try require(CloudFixtureProtocol.requests.isEmpty && requests.count == 3 &&
                    requests.first(where: { $0.source == cachedMusic.standardizedFileURL })?.directory.lastPathComponent == "bgm" &&
                    requests.first(where: { $0.source.lastPathComponent == "tap.wav" })?.directory == target.layout.sourceRoot,
                    "确认前提前下载，或音乐和音效目录分配错误")
        model.cancelImport()
        model.importFiles(requests, into: target)
        try await waitForAudioImport { !model.isWriting }
        let imported = try ProjectAudio.catalog(target.layout)
        let downloads = CloudFixtureProtocol.requests
        try require(imported.count == 2 && imported.allSatisfy { $0.status == .configured } &&
                    model.failures.count == 1 && model.failures[0].hasPrefix("unavailable.wav：") &&
                    model.feedback?.contains("1 项未导入") == true && downloads.count == 2 &&
                    downloads.allSatisfy { $0.contains("ref=commit-main") && $0.contains("lfs=true") },
                    "未复用缓存、下载没有绑定提交、局部失败影响了导入或 AudioConfig 缺失")
        guard let clip = imported.first(where: { $0.name == "测试 音乐" })?.clip else {
            throw WorkspaceError(message: "本地未找到导入的音乐")
        }
        let original = try Data(contentsOf: cachedMusic)
        try require(try Data(contentsOf: clip) == original, "导入改变了音频原文件")
        let duplicates = requests.filter { $0.source.lastPathComponent != "unavailable.wav" }
        model.importFiles(duplicates, into: target)
        try await waitForAudioImport { !model.isWriting }
        let afterRetry = try ProjectAudio.catalog(target.layout)
        try require(afterRetry.count == 2 && model.failures.count == 2 &&
                    model.failures.allSatisfy { $0.contains("已有同名音频") } && CloudFixtureProtocol.requests == downloads,
                    "重复导入覆盖了已有音频，或再次下载了已缓存的文件")
    }

    @MainActor private static func waitForAudioImport(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw WorkspaceError(message: "云端音频导入未在预期时间内完成。")
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw WorkspaceError(message: message) }
    }
}

private final class CloudFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var log: [String] = []
    static var requests: [String] { lock.withLock { log } }
    static func reset() { lock.withLock { log.removeAll() } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.withLock { Self.log.append(request.url?.absoluteString ?? "") }
        let result = fixture()
        let headers = ["Content-Type": result.contentType, "Content-Length": String(result.data.count)]
            .merging(result.headers) { _, extra in extra }
        let response = HTTPURLResponse(url: request.url!, statusCode: result.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private struct Reply {
        let data: Data
        var contentType = "application/json"
        var headers: [String: String] = [:]
        var status = 200
    }

    private func fixture() -> Reply {
        guard request.httpMethod == "GET", let url = request.url, url.host == CompanyGitLab.host,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return Reply(data: Data(), status: 500)
        }
        guard request.value(forHTTPHeaderField: "PRIVATE-TOKEN") == "smoke-token" else {
            return Reply(data: Data(), status: 401)
        }
        let path = components.percentEncodedPath.split(separator: "/").dropFirst(2).map { $0.removingPercentEncoding ?? "" }
        let parameters = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        if path == ["user"] { return json(["username": "fixture"]) }
        if path == ["projects"] {
            if parameters["search"] == "game", parameters["membership"] == nil { return json([repo(1, "game")]) }
            guard parameters["membership"] == "true", parameters["per_page"] == "16" else { return Reply(data: Data(), status: 500) }
            if parameters["page"] == "2" { return json([repo(3, "incomplete")]) }
            return json([repo(1, "game"), repo(2, "art")], headers: ["X-Next-Page": "2"])
        }
        guard path.count >= 4, let id = Int(path[1]) else { return Reply(data: Data(), status: 404) }
        if path[3] == "branches" {
            if path.count == 5 {
                if path[4] == "release/audio" { return json(["name": "release/audio", "commit": ["id": "commit-release"]]) }
                return json(["name": "main", "commit": ["id": "commit-main"]])
            }
            return json([["name": "main", "commit": ["id": "commit-main"]],
                         ["name": "release/audio", "commit": ["id": "commit-release"]]])
        }
        if path[3] == "tree" {
            let directory = parameters["path"] ?? ""
            if id == 2 { return json(directory.isEmpty ? [entry("Assets", directory: true)] : []) }
            if id == 3 { return json(directory.isEmpty ? [entry("Config", directory: true)] : []) }
            switch directory {
            case "": return json([entry("trunk", directory: true)])
            case "trunk": return json(["trunk/Game", "trunk/LubanConfig", "trunk/Shared Tables"].map { entry($0, directory: true) })
            case "trunk/Game":
                return json(["Assets", "Packages", "ProjectSettings"].map { entry("trunk/Game/" + $0, directory: true) })
            case "trunk/LubanConfig":
                return json([entry("trunk/LubanConfig/gen_plus.sh"), entry("trunk/LubanConfig/luban.conf")])
            case "trunk/Shared Tables":
                if parameters["page"] == "2" { return json([entry("trunk/Shared Tables/~$lock.xlsx")]) }
                return json([entry("trunk/Shared Tables/子目录/配置 表.csv")], headers: ["X-Next-Page": "2"])
            case "trunk/Game/Assets/Audio":
                return json(["bgm/测试 音乐.wav", "tap.wav", "unavailable.wav", "cover.png"].map { entry(directory + "/" + $0) })
            default: return Reply(data: Data(), status: 404)
            }
        }
        if path[3] == "files", path.count == 6, path[5] == "raw", parameters["lfs"] == "true" {
            switch path[4] {
            case "trunk/Game/ProjectSettings/ProjectVersion.txt": return text("m_EditorVersion: 2022.3.62f2")
            case "trunk/Game/Packages/manifest.json": return text("{\"dependencies\":{}}")
            case "trunk/LubanConfig/luban.conf": return text("{\"dataDir\":\"../Shared Tables\",}")
            case "trunk/Shared Tables/子目录/配置 表.csv":
                return text("id,value\n1,\(parameters["ref"] == "commit-release" ? "after" : "before")\n")
            case "trunk/Game/Assets/Audio/bgm/测试 音乐.wav", "trunk/Game/Assets/Audio/tap.wav":
                let header: [UInt8] = [82,73,70,70,100,6,0,0,87,65,86,69,102,109,116,32,
                                       16,0,0,0,1,0,1,0,64,31,0,0,128,62,0,0,2,0,16,0,100,97,116,97,64,6,0,0]
                return Reply(data: Data(header) + Data(repeating: 0, count: 1600), contentType: "audio/wav")
            default: break
            }
        }
        return Reply(data: Data(), status: 404)
    }

    private func repo(_ id: Int, _ name: String) -> [String: Any] {
        ["id": id, "name": name, "path_with_namespace": "team/" + name, "default_branch": "main"]
    }

    private func entry(_ path: String, directory: Bool = false) -> [String: String] {
        ["path": path, "type": directory ? "tree" : "blob", "mode": directory ? "040000" : "100644"]
    }

    private func json(_ value: Any, headers: [String: String] = [:]) -> Reply {
        Reply(data: (try? JSONSerialization.data(withJSONObject: value)) ?? Data(), headers: headers)
    }

    private func text(_ value: String) -> Reply { Reply(data: Data(value.utf8), contentType: "text/plain") }
}
#endif
