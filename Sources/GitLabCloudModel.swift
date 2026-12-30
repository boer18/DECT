import Combine
import Foundation

@MainActor
final class GitLabCloudModel: ObservableObject {
    @Published private(set) var user: String?
    @Published private(set) var projects: [GitLabRepository] = []
    @Published private(set) var selectedProject: GitLabRepository?
    @Published private(set) var branches: [GitLabBranch] = []
    @Published private(set) var snapshot: GitLabProjectSnapshot?
    @Published private(set) var branchName = ""
    @Published private(set) var signingIn = false
    @Published private(set) var scanning = false
    @Published private(set) var loadingProject = false
    @Published private(set) var scanStatus: String?
    @Published private(set) var projectError: String?
    @Published private(set) var nextPage: Int?
    @Published private(set) var search = ""
    @Published private(set) var loadingBranches = false
    @Published private(set) var branchesLoaded = false
    @Published var loginError: String?
    @Published var showsLogin = false
    @Published var showsProjectSearch = false

    private(set) var client: GitLabReadSession?
    private var restored = false
    private var scanTask: Task<Void, Never>?
    private var selectionTask: Task<Void, Never>?
    private var branchTask: Task<Void, Never>?
    private var selectionID = UUID()
    private var scanID = UUID()
    private var localPaths = Set<String>()
    private var localInventoryReady = false
    private var inventoryID = UUID()
    private var catalog: [GitLabProjectSnapshot] = []
    private var opened: [Int: [String: GitLabProjectSnapshot]] = [:]
    private var knownBranches: [Int: [GitLabBranch]] = [:]
    private var catalogStarted = false

    func restore() async {
        guard !restored else { return }
        restored = true
        do {
            // Read Keychain off the main actor so a pending macOS SecurityAgent prompt
            // after an ad-hoc rebuild never blocks window creation or cold-start dect:// opens.
            let token = try await Task.detached(priority: .utility) {
                try CompanyGitLab.savedToken()
            }.value
            if let token { _ = await signIn(token, remember: false, restoring: true) }
        } catch { loginError = error.localizedDescription }
    }

    func setLocalProjects(_ projects: [ExportProject], ready: Bool) async {
        let id = UUID()
        inventoryID = id
        let roots = Set(projects.map(\.rootURL))
        let paths = await Task.detached(priority: .utility) {
            Set(roots.flatMap { GitHistoryProvider.configuredRemoteURLs(at: $0) }
                .compactMap { CompanyGitLab.repositoryPath(for: $0) })
        }.value
        guard inventoryID == id else { return }
        localPaths = paths
        localInventoryReady = ready
        updateVisibleProjects()
        if ready, user != nil, !catalogStarted, !scanning { refresh() }
    }

    @discardableResult
    func signIn(_ rawToken: String, remember: Bool, restoring: Bool = false) async -> Bool {
        guard !signingIn else { return false }
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !token.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            loginError = "请输入 GitLab 访问令牌。"
            return false
        }
        signingIn = true
        loginError = nil
        defer { signingIn = false }
        let candidate = GitLabReadSession(token: token)
        do {
            let username = try await candidate.username()
            if !restoring { try await candidate.checkProjectAccess() }
            if remember { try CompanyGitLab.remember(token) }
            else if !restoring { try CompanyGitLab.forget() }
            if remember || restoring { await candidate.enableCache(for: username) }
            scanTask?.cancel()
            deselect()
            if let client { await client.close(removeCache: user != username || !(remember || restoring)) }
            catalog = []
            opened = [:]
            knownBranches = [:]
            catalogStarted = false
            nextPage = nil
            search = ""
            client = candidate
            user = username
            showsLogin = false
            if let previous = await candidate.readCatalog() {
                catalog = previous.projects
                nextPage = previous.nextPage
                catalogStarted = true
                updateVisibleProjects()
                scanStatus = "已恢复云端项目列表 · \(previous.refreshedAt.formatted(date: .abbreviated, time: .shortened))"
            } else {
                updateVisibleProjects()
                if localInventoryReady { refresh() }
                else { scanStatus = "等待本地项目识别完成…" }
            }
            return true
        } catch {
            await candidate.close()
            loginError = error.localizedDescription
            return false
        }
    }

    func signOut() async {
        do { try CompanyGitLab.forget() }
        catch { loginError = error.localizedDescription; showsLogin = true; return }
        scanTask?.cancel()
        scanTask = nil
        deselect()
        let old = client
        client = nil
        user = nil
        projects = []
        catalog = []
        opened = [:]
        knownBranches = [:]
        catalogStarted = false
        nextPage = nil
        search = ""
        scanning = false
        scanStatus = nil
        loginError = nil
        if let old { await old.close() }
    }

    func refresh(search query: String? = nil) {
        search = (query ?? search).trimmingCharacters(in: .whitespacesAndNewlines)
        if !localInventoryReady { scanStatus = "等待本地项目识别完成…"; return }
        scan(page: 1, replacing: true)
    }

    func loadMore() {
        guard !scanning, let nextPage else { return }
        scan(page: nextPage, replacing: false)
    }

    private func scan(page: Int, replacing: Bool) {
        guard let client, localInventoryReady else { return }
        scanTask?.cancel()
        scanID = UUID()
        let id = scanID
        let query = search
        let excluded = localPaths
        let known = replacing ? Set<Int>() : Set(catalog.map(\.project.id))
        catalogStarted = true
        scanning = true
        scanStatus = query.isEmpty ? "正在读取我的 GitLab 仓库…" : "正在搜索 GitLab 仓库…"
        scanTask = Task {
            do {
                let listing = try await client.repositoryPage(page, search: query)
                try Task.checkCancellation()
                let repositories = listing.repositories.filter {
                    !known.contains($0.id) && !Self.isLocal($0, paths: excluded)
                }
                var remaining = repositories.makeIterator()
                var found: [GitLabProjectSnapshot] = []
                var checked = 0
                var failed = 0
                scanStatus = "正在检查本页项目 · 0/\(repositories.count)"
                try await withThrowingTaskGroup(of: (GitLabProjectSnapshot?, Bool).self) { group in
                    func enqueue(_ repository: GitLabRepository) {
                        group.addTask {
                            do {
                                return (try await client.verifyProject(repository, namedSearch: !query.isEmpty), false)
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch let error as GitLabHTTPError {
                                if error.status == 401 { throw error }
                                return (nil, error.status != 403 && error.status != 404)
                            } catch {
                                return (nil, true)
                            }
                        }
                    }
                    for _ in 0..<4 { if let repository = remaining.next() { enqueue(repository) } }
                    while let (snapshot, failedRequest) = try await group.next() {
                        try Task.checkCancellation()
                        guard scanID == id else { throw CancellationError() }
                        checked += 1
                        if failedRequest { failed += 1 }
                        if let snapshot, !Self.isLocal(snapshot.project, paths: localPaths) {
                            found.append(snapshot)
                            opened[snapshot.project.id, default: [:]][snapshot.branch.name] = snapshot
                            if !projects.contains(where: { $0.id == snapshot.project.id }) {
                                projects.append(snapshot.project)
                            }
                        }
                        scanStatus = "正在检查本页项目 · \(checked)/\(repositories.count)"
                        if let repository = remaining.next() { enqueue(repository) }
                    }
                }
                guard scanID == id, !Task.isCancelled else { return }
                let order = Dictionary(listing.repositories.enumerated().map { ($0.element.id, $0.offset) },
                                       uniquingKeysWith: { first, _ in first })
                let verified = found.sorted { order[$0.project.id, default: 0] < order[$1.project.id, default: 0] }
                if replacing { catalog = verified }
                else { catalog.append(contentsOf: verified) }
                nextPage = listing.next
                updateVisibleProjects()
                let skipped = listing.repositories.count - repositories.count
                scanStatus = "已找到 \(projects.count) 个云端项目" +
                    (skipped == 0 ? "" : " · 本页跳过 \(skipped) 个已知仓库") +
                    (failed == 0 ? "" : " · \(failed) 个仓库未完成检查")
                if query.isEmpty {
                    await client.saveCatalog(GitLabCatalogCache(projects: catalog, nextPage: nextPage, refreshedAt: Date()))
                }
            } catch is CancellationError {
                return
            } catch {
                guard scanID == id, !Task.isCancelled else { return }
                scanStatus = error.localizedDescription
                if (error as? GitLabHTTPError)?.status == 401 { loginError = error.localizedDescription }
            }
            if scanID == id, !Task.isCancelled { scanning = false }
        }
    }

    private nonisolated static func isLocal(_ project: GitLabRepository, paths: Set<String>) -> Bool {
        CompanyGitLab.normalizedRepositoryPath(project.pathWithNamespace).map(paths.contains) == true
    }

    private func updateVisibleProjects() {
        var seen = Set<Int>()
        projects = catalog.map(\.project).filter { !Self.isLocal($0, paths: localPaths) && seen.insert($0.id).inserted }
        if let selectedProject, Self.isLocal(selectedProject, paths: localPaths) { deselect() }
    }

    func select(_ project: GitLabRepository) {
        guard !Self.isLocal(project, paths: localPaths), let defaultBranch = project.defaultBranch else { return }
        deselect()
        selectedProject = project
        branches = knownBranches[project.id] ?? []
        branchesLoaded = knownBranches[project.id] != nil
        loadSnapshot(project, branch: defaultBranch)
    }

    func reloadSelection() {
        if let selectedProject { loadSnapshot(selectedProject, branch: branchName, force: true) }
    }

    func selectBranch(_ branchName: String) {
        guard let project = selectedProject, branchName != self.branchName else { return }
        loadSnapshot(project, branch: branchName)
    }

    func loadBranches() {
        guard let client, let project = selectedProject, !loadingBranches, !branchesLoaded else { return }
        loadingBranches = true
        branchTask = Task {
            do {
                let available = try await client.branches(project)
                guard selectedProject?.id == project.id, !Task.isCancelled else { return }
                knownBranches[project.id] = available
                branches = available
                branchesLoaded = true
            } catch {
                guard selectedProject?.id == project.id, !Task.isCancelled else { return }
                scanStatus = error.localizedDescription
            }
            loadingBranches = false
        }
    }

    private func loadSnapshot(_ project: GitLabRepository, branch name: String, force: Bool = false) {
        guard let client, !name.isEmpty else { return }
        selectionTask?.cancel()
        selectionID = UUID()
        let selection = selectionID
        branchName = name
        projectError = nil
        if !force, let ready = opened[project.id]?[name] {
            show(ready)
            return
        }
        snapshot = nil
        loadingProject = true
        selectionTask = Task {
            do {
                let branch = try await client.branch(project, name: name)
                let loaded = try await client.snapshot(project, branch: branch)
                guard selectionID == selection else { return }
                opened[project.id, default: [:]][name] = loaded
                show(loaded)
            } catch {
                guard selectionID == selection else { return }
                projectError = error.localizedDescription
            }
            if selectionID == selection { loadingProject = false }
        }
    }

    private func show(_ value: GitLabProjectSnapshot) {
        snapshot = value
        if let index = branches.firstIndex(where: { $0.name == value.branch.name }) { branches[index] = value.branch }
        else { branches.append(value.branch) }
        loadingProject = false
    }

    func deselect() {
        selectionTask?.cancel()
        selectionTask = nil
        branchTask?.cancel()
        branchTask = nil
        selectionID = UUID()
        selectedProject = nil
        branches = []
        branchName = ""
        snapshot = nil
        loadingProject = false
        loadingBranches = false
        branchesLoaded = false
        projectError = nil
    }
}
