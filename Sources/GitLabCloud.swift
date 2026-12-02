import CryptoKit
import Foundation
import Security

enum CompanyGitLab {
    static let host = "gitlab.diandian.info"
    private static let remoteHosts: Set<String> = [host, "gitlab.funplus.io"]
    static let tokenURL = URL(string: "https://gitlab.diandian.info/-/user_settings/personal_access_tokens?name=DECT&scopes=read_api")!
    static let keychainService = "io.centurygames.one-click-table-export.gitlab"

    static func repositoryPath(for remote: String) -> String? {
        let value = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        let server: String
        let path: String
        if value.contains("://"), let url = URLComponents(string: value), let host = url.host {
            server = host
            path = url.path
        } else {
            let pieces = value.split(separator: ":", maxSplits: 1)
            guard pieces.count == 2, let host = pieces[0].split(separator: "@").last else { return nil }
            server = String(host)
            path = String(pieces[1])
        }
        guard remoteHosts.contains(server.lowercased()) else { return nil }
        return normalizedRepositoryPath(path)
    }

    static func normalizedRepositoryPath(_ path: String) -> String? {
        var clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        if clean.hasSuffix(".git") { clean.removeLast(4) }
        let parts = clean.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return clean
    }

    private static var keychainQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: keychainService, kSecAttrAccount as String: host]
    }

    static func savedToken() throws -> String? {
        var query = keychainQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw keychainError(status) }
        return String(data: data, encoding: .utf8)
    }

    static func remember(_ token: String) throws {
        let value: [String: Any] = [kSecValueData as String: Data(token.utf8)]
        let query = keychainQuery
        let updated = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if updated == errSecSuccess { return }
        guard updated == errSecItemNotFound else { throw keychainError(updated) }
        let created = SecItemAdd(query.merging(value) { _, new in new } as CFDictionary, nil)
        guard created == errSecSuccess else { throw keychainError(created) }
    }

    static func forget() throws {
        let status = SecItemDelete(keychainQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw keychainError(status) }
    }

    private static func keychainError(_ status: OSStatus) -> WorkspaceError {
        WorkspaceError(message: "无法访问 macOS 钥匙串（\(status)）。")
    }
}

struct GitLabRepository: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let pathWithNamespace: String
    let defaultBranch: String?

    enum CodingKeys: String, CodingKey {
        case id, name
        case pathWithNamespace = "path_with_namespace"
        case defaultBranch = "default_branch"
    }
}

struct GitLabBranch: Codable, Identifiable, Hashable, Sendable {
    struct Commit: Codable, Hashable, Sendable { let id: String }
    let name: String
    let commit: Commit
    var id: String { name }
}

struct GitLabTreeEntry: Codable, Hashable, Sendable {
    let path: String
    let type: String
    let mode: String?
    var name: String { path.split(separator: "/").last.map(String.init) ?? path }
    var parent: String { path.split(separator: "/").dropLast().joined(separator: "/") }
    var directory: Bool { type == "tree" }
    var regularFile: Bool { type == "blob" && (mode == nil || mode == "100644" || mode == "100755") }
    var ext: String { (name as NSString).pathExtension.lowercased() }
}

struct GitLabProjectStructure: Codable, Hashable, Sendable {
    let unityPath: String
    let dataPath: String
}

struct GitLabProjectSnapshot: Codable, Hashable, Sendable {
    let project: GitLabRepository
    let branch: GitLabBranch
    let structure: GitLabProjectStructure
    var id: String { "\(project.id)/\(branch.commit.id)" }
}

struct GitLabRepositoryPage: Sendable {
    let repositories: [GitLabRepository]
    let next: Int?
}

struct GitLabCatalogCache: Codable, Sendable {
    let projects: [GitLabProjectSnapshot]
    let nextPage: Int?
    let refreshedAt: Date
}

struct GitLabHTTPError: LocalizedError {
    let status: Int
    var errorDescription: String? {
        switch status {
        case 401: return "GitLab 令牌已失效或有误，请重新登录。"
        case 403: return "GitLab 拒绝访问，请检查仓库权限和令牌的 read_api 权限。"
        case 404: return "GitLab 文件不存在或当前账号没有读取权限。"
        case 429: return "GitLab 请求过于频繁，请稍后刷新。"
        default: return "GitLab 返回 HTTP \(status)。"
        }
    }
}

struct GitLabProjectCheckDeferred: LocalizedError {
    var errorDescription: String? { "此仓库需要进一步检查，可按仓库名称搜索。" }
}

private final class GitLabRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // API requests stay on the configured origin. File storage redirects can
        // use GitLab's signed HTTPS link without carrying any API credentials.
        guard let url = request.url, url.scheme == "https", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { completionHandler(nil); return }
        if url.host == CompanyGitLab.host {
            completionHandler(request)
        } else if task.originalRequest?.url?.path.hasSuffix("/raw") == true {
            var redirected = request
            for header in ["PRIVATE-TOKEN", "Authorization", "Cookie", "Referer"] {
                redirected.setValue(nil, forHTTPHeaderField: header)
            }
            completionHandler(redirected)
        } else {
            completionHandler(nil)
        }
    }
}

actor GitLabReadSession {
    static let tableExtensions: Set<String> = ["xlsx", "xlsm", "xls", "csv", "tsv", "ods"]
    private let token: String
    private let session: URLSession
    private let temporaryCache: URL
    private var cache: URL
    private var structures: [String: GitLabProjectStructure] = [:]
    private var active = true
    private struct User: Decodable { let username: String }

    init(token: String, configuration: URLSessionConfiguration = .ephemeral) {
        self.token = token
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 45
        session = URLSession(configuration: configuration, delegate: GitLabRedirectPolicy(), delegateQueue: nil)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("DECT-GitLab-\(UUID().uuidString)", isDirectory: true)
        temporaryCache = temporary
        cache = temporary
    }

    func close(removeCache: Bool = true) {
        active = false
        session.invalidateAndCancel()
        if removeCache || cache == temporaryCache { try? FileManager.default.removeItem(at: cache) }
    }

    func enableCache(for username: String, directory: URL? = nil) {
        guard let caches = directory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        cache = caches.appendingPathComponent("DECT/GitLab-v2", isDirectory: true)
            .appendingPathComponent(Self.digest(CompanyGitLab.host + "/" + username), isDirectory: true)
    }

    func readCatalog() -> GitLabCatalogCache? {
        guard let index: GitLabCatalogCache = cachedValue("catalog") else { return nil }
        for snapshot in index.projects { structures[snapshot.id] = snapshot.structure }
        return index
    }

    func saveCatalog(_ value: GitLabCatalogCache) {
        if active, cache != temporaryCache { saveValue(value, key: "catalog") }
    }

    func username() async throws -> String {
        let value: User = try await json(["user"])
        return value.username
    }

    func repositoryPage(_ page: Int, search: String) async throws -> GitLabRepositoryPage {
        var query = ["order_by": "last_activity_at", "sort": "desc"]
        if search.isEmpty { query["membership"] = "true" }
        else { query["search"] = search }
        let (repositories, next): ([GitLabRepository], Int?) = try await listPage(["projects"], query: query, page: page, size: 16)
        return GitLabRepositoryPage(repositories: repositories.filter { $0.defaultBranch?.isEmpty == false }, next: next)
    }

    func checkProjectAccess() async throws {
        _ = try await response(["projects"], query: ["per_page": "1"])
    }

    func branches(_ repository: GitLabRepository) async throws -> [GitLabBranch] {
        try await pages(["projects", String(repository.id), "repository", "branches"])
    }

    func branch(_ repository: GitLabRepository, name: String) async throws -> GitLabBranch {
        try await json(["projects", String(repository.id), "repository", "branches", name])
    }

    func tree(_ repository: GitLabRepository, ref: String, path: String = "", recursive: Bool = false) async throws -> [GitLabTreeEntry] {
        var query = ["ref": ref]
        if !path.isEmpty { query["path"] = path }
        if recursive { query["recursive"] = "true" }
        return try await pages(["projects", String(repository.id), "repository", "tree"], query: query)
    }

    /// Inspect directory entries before downloading any workbook or media. A
    /// Unity marker and an export script alone are insufficient for this list.
    func structure(_ repository: GitLabRepository, ref: String, folderBudget: Int? = nil) async throws -> GitLabProjectStructure? {
        let ignored: Set<String> = ["library", "temp", "logs", "obj", "node_modules", "usersettings", "packages", "projectsettings",
                                    "assets", "artres", "bundleres", "build", "builds", "output", "outputs", "documentation", "docs"]
        var folders = [""]
        var offset = 0
        var unityPath: String?
        var configPath: String?
        var inspectedFolders = Set<String>()
        while offset < folders.count {
            try Task.checkCancellation()
            let path = folders[offset]
            offset += 1
            guard inspectedFolders.insert(path).inserted else { continue }
            if let folderBudget, inspectedFolders.count > folderBudget { throw GitLabProjectCheckDeferred() }
            let entries = try await tree(repository, ref: ref, path: path)
            let names = Set(entries.filter(\.directory).map(\.name))
            if unityPath == nil, names.isSuperset(of: ["Assets", "Packages", "ProjectSettings"]),
               let version = try await optionalText(repository, path: Self.join(path, "ProjectSettings/ProjectVersion.txt"), ref: ref),
               version.contains("m_EditorVersion:"),
               let manifest = try await optionalText(repository, path: Self.join(path, "Packages/manifest.json"), ref: ref),
               (try? JSONSerialization.jsonObject(with: Data(manifest.utf8))) is [String: Any] {
                unityPath = path
            }
            let regular = entries.filter(\.regularFile)
            if configPath == nil, regular.contains(where: { $0.name == "luban.conf" }),
               regular.contains(where: { ProjectConfigurationResolver.isSupportedGeneratorName($0.name) }),
               let contents = try await optionalText(repository, path: Self.join(path, "luban.conf"), ref: ref),
               let dataDirectory = ProjectConfigurationResolver.dataDirectory(in: contents),
               let base = Self.relativeDirectory(dataDirectory, from: path),
               try await hasTable(repository, ref: ref, in: base, pageBudget: folderBudget == nil ? nil : 2) {
                configPath = base
            }
            if let unityPath, let configPath {
                return GitLabProjectStructure(unityPath: unityPath, dataPath: configPath)
            }
            // Most projects keep both roots at the top or under a wrapper
            // such as trunk. Prioritize recognizable roots over asset trees.
            let directories = entries.filter { $0.directory && !ignored.contains($0.name.lowercased()) && !$0.name.hasPrefix(".") &&
                $0.path != configPath }
            let projectName = repository.pathWithNamespace.split(separator: "/").last?.lowercased() ?? ""
            let likely = directories.filter {
                let name = $0.name.lowercased()
                return name.contains("config") || name.contains("luban") || name.contains("unity") ||
                    ["trunk", "client", "game", "source", "src"].contains(name) ||
                    (!projectName.isEmpty && name.hasPrefix(projectName))
            }
            let priority = Set(likely.map(\.path))
            folders.insert(contentsOf: likely.map(\.path), at: offset)
            folders.append(contentsOf: directories.filter { !priority.contains($0.path) }.map(\.path))
        }
        return nil
    }

    func snapshot(_ repository: GitLabRepository, branch: GitLabBranch) async throws -> GitLabProjectSnapshot {
        let key = "\(repository.id)/\(branch.commit.id)"
        if let stored: GitLabProjectStructure = structures[key] ?? cachedValue("structure/" + key) {
            return GitLabProjectSnapshot(project: repository, branch: branch, structure: stored)
        }
        guard let structure = try await structure(repository, ref: branch.commit.id) else {
            throw WorkspaceError(message: "这个分支缺少完整的 Unity 工程或可用的配置表目录。")
        }
        structures[key] = structure
        saveValue(structure, key: "structure/" + key)
        return GitLabProjectSnapshot(project: repository, branch: branch, structure: structure)
    }

    func verifyProject(_ repository: GitLabRepository, namedSearch: Bool = false) async throws -> GitLabProjectSnapshot? {
        guard let name = repository.defaultBranch else { return nil }
        let current = try await branch(repository, name: name)
        let key = "\(repository.id)/\(current.commit.id)"
        let lookup = "qualification/" + key
        let rejected: Bool? = cachedValue(lookup)
        if rejected == false { return nil }
        let stored: GitLabProjectStructure? = structures[key] ?? cachedValue("structure/" + key)
        let matched = if let stored { stored } else {
            try await structure(repository, ref: current.commit.id, folderBudget: namedSearch ? nil : 12)
        }
        guard let matched else { saveValue(false, key: lookup); return nil }
        structures[key] = matched
        saveValue(matched, key: "structure/" + key)
        return GitLabProjectSnapshot(project: repository, branch: current, structure: matched)
    }

    func tables(_ snapshot: GitLabProjectSnapshot) async throws -> [GitLabTreeEntry] {
        let key = "tables/" + snapshot.id
        if let cached: [GitLabTreeEntry] = cachedValue(key) { return cached }
        let base = snapshot.structure.dataPath
        let entries = try await tree(snapshot.project, ref: snapshot.branch.commit.id, path: base, recursive: true)
            .filter { Self.isTable($0) && (base.isEmpty || $0.path.hasPrefix(base + "/")) }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        saveValue(entries, key: key)
        return entries
    }

    func audio(_ snapshot: GitLabProjectSnapshot, directory: String? = nil) async throws -> [GitLabTreeEntry] {
        let assets = Self.join(snapshot.structure.unityPath, "Assets")
        let paths: [String]
        if let directory {
            guard let path = Self.relativeDirectory(directory, from: snapshot.structure.unityPath),
                  path.hasPrefix(assets + "/") else {
                throw WorkspaceError(message: "请输入 Assets 下的音频目录，例如 Assets/ArtRes/Audio。")
            }
            paths = [path]
        } else {
            paths = ["Audio", "ArtRes/Audio", "Resources/Audio", "BundleRes/Audio", "Sounds", "Music"].map { Self.join(assets, $0) }
        }
        let key = "audio/" + snapshot.id + "/" + (directory ?? "default")
        if let cached: [GitLabTreeEntry] = cachedValue(key) { return cached }
        let entries = try await withThrowingTaskGroup(of: [GitLabTreeEntry].self) { group in
            for path in paths {
                group.addTask { try await self.treeIfPresent(snapshot.project, ref: snapshot.branch.commit.id, path: path, recursive: true) }
            }
            var seen = Set<String>()
            var collected: [GitLabTreeEntry] = []
            for try await batch in group {
                collected.append(contentsOf: batch.filter { seen.insert($0.path).inserted })
            }
            return collected
        }
            .filter { $0.regularFile && ProjectAudio.extensions.contains($0.ext) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        saveValue(entries, key: key)
        return entries
    }

    func cacheURL(for entry: GitLabTreeEntry, in snapshot: GitLabProjectSnapshot) -> URL {
        // Hash the full key so Git case-sensitive paths also stay distinct on
        // case-insensitive Macs. Only the last component is used as a filename.
        return cache.appendingPathComponent(Self.digest("\(snapshot.id)/\(entry.path)"), isDirectory: true).appendingPathComponent(entry.name)
    }

    func file(_ entry: GitLabTreeEntry, in snapshot: GitLabProjectSnapshot) async throws -> URL {
        guard active else { throw CancellationError() }
        guard entry.regularFile, Self.validPath(entry.path) else {
            throw WorkspaceError(message: "GitLab 返回了无效的文件路径。")
        }
        let destination = cacheURL(for: entry, in: snapshot)
        if FileManager.default.fileExists(atPath: destination.path) { return destination }
        let request = request(rawPath(snapshot.project, entry.path), query: ["ref": snapshot.branch.commit.id, "lfs": "true"])
        let (temporary, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let http = try responseInfo(response)
        guard http.mimeType != "text/html" else {
            throw WorkspaceError(message: "GitLab 返回了网页而不是文件，请检查登录和文件权限。")
        }
        try Task.checkCancellation()
        guard active else { throw CancellationError() }
        let prefix = try FileHandle(forReadingFrom: temporary)
        defer { try? prefix.close() }
        let header = try prefix.read(upToCount: 46) ?? Data()
        guard !String(decoding: header, as: UTF8.self).hasPrefix("version https://git-lfs.github.com/spec/v1") else {
            throw WorkspaceError(message: "GitLab 只返回了 LFS 指针，请检查该项目的 LFS 文件和读取权限。")
        }
        let manager = FileManager.default
        try manager.createDirectory(at: cache, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !manager.fileExists(atPath: destination.path) { try manager.moveItem(at: temporary, to: destination) }
        return destination
    }

    func tableFiles(_ snapshot: GitLabProjectSnapshot) async throws -> [String: URL] {
        let tables = try await self.tables(snapshot)
        var files: [String: URL] = [:]
        try await withThrowingTaskGroup(of: (String, URL).self) { group in
            var remaining = tables.makeIterator()
            func enqueue(_ entry: GitLabTreeEntry) {
                group.addTask {
                    let key = Self.relativePath(entry.path, from: snapshot.structure.dataPath)
                    do { return (key, try await self.file(entry, in: snapshot)) }
                    catch is CancellationError { throw CancellationError() }
                    catch { throw WorkspaceError(message: "\(key)：\(error.localizedDescription)") }
                }
            }
            for _ in 0..<6 { if let entry = remaining.next() { enqueue(entry) } }
            while let (key, url) = try await group.next() {
                files[key] = url
                if let entry = remaining.next() { enqueue(entry) }
            }
        }
        return files
    }

    private func rawPath(_ project: GitLabRepository, _ path: String) -> [String] {
        ["projects", String(project.id), "repository", "files", path, "raw"]
    }

    private func optionalText(_ project: GitLabRepository, path: String, ref: String) async throws -> String? {
        do {
            let (data, _) = try await response(rawPath(project, path), query: ["ref": ref, "lfs": "true"])
            return String(data: data, encoding: .utf8)
        } catch let error as GitLabHTTPError where error.status == 404 { return nil }
    }

    private func treeIfPresent(_ project: GitLabRepository, ref: String, path: String, recursive: Bool) async throws -> [GitLabTreeEntry] {
        do { return try await tree(project, ref: ref, path: path, recursive: recursive) }
        catch let error as GitLabHTTPError where error.status == 404 { return [] }
    }

    private func hasTable(_ project: GitLabRepository, ref: String, in folder: String, pageBudget: Int?) async throws -> Bool {
        var query = ["ref": ref, "recursive": "true"]
        if !folder.isEmpty { query["path"] = folder }
        let endpoint = ["projects", String(project.id), "repository", "tree"]
        var page: Int? = 1
        var pagesRead = 0
        while let current = page {
            if let pageBudget, pagesRead >= pageBudget { throw GitLabProjectCheckDeferred() }
            pagesRead += 1
            do {
                let (entries, next): ([GitLabTreeEntry], Int?) = try await listPage(endpoint, query: query, page: current, size: 30)
                if entries.contains(where: { Self.isTable($0) && (folder.isEmpty || $0.path.hasPrefix(folder + "/")) }) { return true }
                page = next
            } catch let error as GitLabHTTPError where error.status == 404 { return false }
        }
        return false
    }

    private func json<T: Decodable>(_ path: [String]) async throws -> T {
        let (data, _) = try await response(path)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func pages<T: Decodable>(_ path: [String], query: [String: String] = [:]) async throws -> [T] {
        var result: [T] = []
        var page: Int? = 1
        while let current = page {
            let (values, next): ([T], Int?) = try await listPage(path, query: query, page: current, size: 100)
            result.append(contentsOf: values)
            page = next
        }
        return result
    }

    private func listPage<T: Decodable>(_ path: [String], query: [String: String], page: Int, size: Int) async throws -> ([T], Int?) {
        var parameters = query
        parameters["page"] = String(page)
        parameters["per_page"] = String(size)
        let (data, headers) = try await response(path, query: parameters)
        let values = try JSONDecoder().decode([T].self, from: data)
        if let next = headers.value(forHTTPHeaderField: "X-Next-Page") {
            return (values, Int(next).flatMap { $0 > page ? $0 : nil })
        }
        return (values, values.count == size ? page + 1 : nil)
    }

    private func cachedValue<T: Decodable>(_ key: String) -> T? {
        let file = cache.appendingPathComponent(Self.digest(key) + ".json")
        guard active, let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func saveValue<T: Encodable>(_ value: T, key: String) {
        guard active, let data = try? JSONEncoder().encode(value) else { return }
        try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? data.write(to: cache.appendingPathComponent(Self.digest(key) + ".json"), options: .atomic)
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func response(_ path: [String], query: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        let request = request(path, query: query)
        for retry in 0...2 {
            try Task.checkCancellation()
            guard active else { throw CancellationError() }
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, http.statusCode == 429, retry < 2 {
                let seconds = Int(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? (retry + 1)
                guard seconds <= 30 else { throw GitLabHTTPError(status: 429) }
                try await Task.sleep(for: .seconds(max(1, seconds)))
                continue
            }
            return (data, try responseInfo(response))
        }
        throw GitLabHTTPError(status: 429)
    }

    private func responseInfo(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw WorkspaceError(message: "无法读取 GitLab 响应。") }
        guard (200..<300).contains(http.statusCode) else { throw GitLabHTTPError(status: http.statusCode) }
        return http
    }

    private func request(_ path: [String], query: [String: String]) -> URLRequest {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        var address = URLComponents()
        address.scheme = "https"
        address.host = CompanyGitLab.host
        address.percentEncodedPath = "/api/v4/" + path.map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }.joined(separator: "/")
        address.queryItems = query.isEmpty ? nil : query.sorted(by: { $0.key < $1.key }).map { URLQueryItem(name: $0.key, value: $0.value) }
        var request = URLRequest(url: address.url!)
        request.setValue(token, forHTTPHeaderField: "PRIVATE-TOKEN")
        return request
    }

    private static func isTable(_ entry: GitLabTreeEntry) -> Bool {
        entry.regularFile && !entry.name.hasPrefix("~$") && !entry.name.hasPrefix(".") && tableExtensions.contains(entry.ext)
    }

    private static func join(_ lhs: String, _ rhs: String) -> String { lhs.isEmpty ? rhs : lhs + "/" + rhs }

    static func relativePath(_ full: String, from base: String) -> String {
        base.isEmpty ? full : String(full.dropFirst(base.count + 1))
    }

    private static func validPath(_ path: String) -> Bool {
        !path.isEmpty && path.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\u{0000}") }
    }

    static func relativeDirectory(_ path: String, from base: String) -> String? {
        guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\u{0000}") else { return nil }
        var components = base.split(separator: "/")
        for component in path.split(separator: "/") {
            switch component {
            case ".": continue
            case "..": guard !components.isEmpty else { return nil }; components.removeLast()
            default: components.append(component)
            }
        }
        return components.joined(separator: "/")
    }
}
