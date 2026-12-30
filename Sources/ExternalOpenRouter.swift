import AppKit
import Foundation

struct ExternalTableTarget: Equatable, Sendable {
    let sheetName: String?
    let key: String?
    let row: Int? // 1-based
    let col: Int? // 1-based
    var sheetResolved: Bool = false
    var searchedAllSheets: Bool = false

    var hasNavigationIntent: Bool {
        sheetName != nil || key != nil || row != nil
    }
}

struct ExternalOpenRequest: Identifiable, Equatable, Sendable {
    let id: UUID
    let rawURL: URL
    let fileURL: URL
    let projectURL: URL?
    let target: ExternalTableTarget

    init(id: UUID = UUID(), rawURL: URL, fileURL: URL, projectURL: URL?, target: ExternalTableTarget) {
        self.id = id
        self.rawURL = rawURL
        self.fileURL = fileURL
        self.projectURL = projectURL
        self.target = target
    }
}

enum ExternalOpenParseResult: Equatable, Sendable {
    case request(ExternalOpenRequest)
    case invalid(message: String)
    case ignored
}

enum ExternalOpenParser {
    /// Parses `dect://open?file=...&key=...&sheet=...&row=...&col=...&project=...`
    /// as well as direct local `.xlsx` file URLs (`file:///...`).
    static func parse(_ url: URL) -> ExternalOpenParseResult {
        let scheme = (url.scheme ?? "").lowercased()
        if scheme == "file" {
            return parseFilePath(url.path, rawURL: url, projectRaw: nil, sheetRaw: nil, keyRaw: nil, rowRaw: nil, colRaw: nil)
        }
        guard scheme == "dect" else { return .ignored }

        let host = (url.host ?? "").lowercased()
        let pathTrimmed = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        guard host == "open" || (host.isEmpty && pathTrimmed == "open") else {
            return .invalid(message: "不支持的 dect:// 动作（仅支持 dect://open）：\(url.absoluteString)")
        }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return .invalid(message: "无法解析外部链接：\(url.absoluteString)")
        }
        var params: [String: String] = [:]
        for item in components.queryItems ?? [] {
            params[item.name.lowercased()] = item.value ?? ""
        }

        guard let rawFile = params["file"], !rawFile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .invalid(message: "外部链接缺少 file 参数，无法定位表格文件。")
        }

        return parseFilePath(
            rawFile,
            rawURL: url,
            projectRaw: params["project"],
            sheetRaw: params["sheet"],
            keyRaw: params["key"],
            rowRaw: params["row"],
            colRaw: params["col"]
        )
    }

    private static func containsParentTraversal(_ rawPath: String) -> Bool {
        rawPath.split(separator: "/", omittingEmptySubsequences: true).contains("..")
    }

    private static func parseFilePath(
        _ rawFile: String,
        rawURL: URL,
        projectRaw: String?,
        sheetRaw: String?,
        keyRaw: String?,
        rowRaw: String?,
        colRaw: String?
    ) -> ExternalOpenParseResult {
        let trimmedFile = rawFile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedFile.hasPrefix("/") else {
            return .invalid(message: "外部打开仅支持绝对文件路径：\(trimmedFile)")
        }
        guard !containsParentTraversal(trimmedFile) else {
            return .invalid(message: "出于安全限制，已拒绝包含上级目录遍历 (..) 的路径：\(trimmedFile)")
        }

        let fileURL = URL(fileURLWithPath: trimmedFile).standardizedFileURL
        guard fileURL.pathExtension.lowercased() == "xlsx" else {
            return .invalid(message: "外部打开仅支持 .xlsx 表格文件：\(fileURL.lastPathComponent)")
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue else {
            return .invalid(message: "找不到要打开的表格文件：\(fileURL.path)")
        }

        var validatedProject: URL?
        if let rawProj = projectRaw?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawProj.isEmpty, rawProj.hasPrefix("/"), !containsParentTraversal(rawProj) {
            let projURL = URL(fileURLWithPath: rawProj, isDirectory: true).standardizedFileURL
            var projIsDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: projURL.path, isDirectory: &projIsDir), projIsDir.boolValue {
                validatedProject = projURL
            }
        }

        let sheet = sheetRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = keyRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
        let parsedRow = rowRaw.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { $0 >= 1 ? $0 : nil }
        let parsedCol = colRaw.flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { $0 >= 1 ? $0 : nil }

        let target = ExternalTableTarget(
            sheetName: (sheet?.isEmpty == false) ? sheet : nil,
            key: (key?.isEmpty == false) ? key : nil,
            row: parsedRow,
            col: parsedCol
        )

        return .request(ExternalOpenRequest(
            rawURL: rawURL,
            fileURL: fileURL,
            projectURL: validatedProject,
            target: target
        ))
    }
}

@MainActor
final class ExternalOpenRouter: ObservableObject {
    static let shared = ExternalOpenRouter()

    @Published private(set) var pendingRequests: [ExternalOpenRequest] = []
    @Published var errorBannerMessage: String?

    private var recentHandled: [(urlString: String, timestamp: CFAbsoluteTime)] = []
    private var bannerDismissWork: DispatchWorkItem?
    private var openWorkspaceWindow: (() -> Void)?

    private init() {}

    func registerOpenWorkspace(_ action: @escaping () -> Void) {
        openWorkspaceWindow = action
    }

    func enqueue(urls: [URL]) {
        let now = CFAbsoluteTimeGetCurrent()
        recentHandled.removeAll { now - $0.timestamp > 0.5 }

        for url in urls {
            let key = url.absoluteString
            if recentHandled.contains(where: { $0.urlString == key && now - $0.timestamp < 0.35 }) {
                continue
            }
            recentHandled.append((key, now))

            switch ExternalOpenParser.parse(url) {
            case .request(let req):
                errorBannerMessage = nil
                pendingRequests.append(req)
            case .invalid(let msg):
                presentError(msg)
            case .ignored:
                break
            }
        }
    }

    func consumeNext() -> ExternalOpenRequest? {
        guard !pendingRequests.isEmpty else { return nil }
        return pendingRequests.removeFirst()
    }

    func presentError(_ message: String) {
        bannerDismissWork?.cancel()
        errorBannerMessage = message
        let work = DispatchWorkItem { [weak self] in
            if self?.errorBannerMessage == message {
                self?.errorBannerMessage = nil
            }
        }
        bannerDismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: work)
    }

    func bringMainWindowToFront() {
        NSApp.unhide(nil)
        NSApp.activate()
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        let candidate = NSApp.windows.first(where: { $0.canBecomeMain && $0.title == "表格工具" })
            ?? NSApp.windows.first(where: { $0.canBecomeMain })
        if let targetWindow = candidate {
            if targetWindow.isMiniaturized {
                targetWindow.deminiaturize(nil)
            }
            targetWindow.makeKeyAndOrderFront(nil)
            targetWindow.orderFrontRegardless()
        } else {
            // Cold-start `dect://` launches can skip initial SwiftUI Window creation when
            // NSApplicationDelegate handles `application(_:open:)`; explicitly open `"workspace"`.
            if let openWorkspaceWindow {
                openWorkspaceWindow()
            } else if let item = NSApp.windowsMenu?.items.first(where: { $0.title == "表格工具" }),
                      let action = item.action {
                NSApp.sendAction(action, to: item.target, from: item)
            }
        }
    }

    func scheduleWindowActivationForColdStart() {
        bringMainWindowToFront()
        for delay in [0.12, 0.35, 0.75] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.bringMainWindowToFront()
            }
        }
    }
}
