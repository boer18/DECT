import Foundation

/// Local MCP stdio transport. Each request is handled serially so a client
/// sees the results of its previous writes before starting another operation.
final class DECTMCPServer {
    fileprivate typealias Object = [String: Any]
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    private let root: URL
    private let audioInboxes: [URL]
    private let readOnly: Bool
    private var projects: [ExportProject]?

    private init(root: URL, audioInboxes: [URL], readOnly: Bool) {
        self.root = root
        self.audioInboxes = audioInboxes
        self.readOnly = readOnly
    }

    static func run(_ arguments: [String]) -> Int32 {
        if arguments == ["--help"] {
            print("DECT --mcp --project-root /absolute/Project [--audio-inbox /absolute/Incoming] [--read-only]")
            return 0
        }
        do {
            var root: URL?
            var audioInboxes: [URL] = []
            var readOnly = false
            var options = arguments.makeIterator()
            while let option = options.next() {
                switch option {
                case "--project-root": root = try directory(options.next(), option: option)
                case "--audio-inbox": audioInboxes.append(try directory(options.next(), option: option))
                case "--read-only": readOnly = true
                default: throw WorkspaceError(message: "未知的 MCP 选项 \(option)。")
                }
            }
            guard let root else { throw WorkspaceError(message: "请用 --project-root 指定项目目录。") }
            let server = DECTMCPServer(root: root, audioInboxes: [root] + audioInboxes, readOnly: readOnly)
            while let line = readLine() {
                if let reply = server.reply(to: line) {
                    var data = try JSONSerialization.data(withJSONObject: reply, options: [.sortedKeys, .withoutEscapingSlashes])
                    data.append(10)
                    try FileHandle.standardOutput.write(contentsOf: data)
                }
            }
            return 0
        } catch {
            fputs("DECT MCP: \(error.localizedDescription)\n", stderr)
            return 64
        }
    }

    private static func directory(_ path: String?, option: String) throws -> URL {
        let url = path.map { URL(fileURLWithPath: $0, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL }
        if let path, path.hasPrefix("/"), let url,
           (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { return url }
        throw WorkspaceError(message: "\(option) 需要一个可访问的绝对目录。")
    }

    private func reply(to line: String) -> Object? {
        guard let data = line.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else {
            return error(-32700, "Parse error", id: NSNull())
        }
        guard let request = parsed as? Object, request["jsonrpc"] as? String == "2.0",
              let method = request["method"] as? String else {
            return error(-32600, "Invalid request", id: NSNull())
        }
        guard let id = request["id"] else { return nil }
        let parameters = request["params"] as? Object ?? [:]
        let allowed = Self.tools.filter { !readOnly || $0.readOnly }
        let result: Object
        switch method {
        case "initialize":
            let requested = parameters["protocolVersion"] as? String ?? ""
            result = [
                "protocolVersion": Self.versions.contains(requested) ? requested : Self.versions[0],
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "dect", "title": "DECT 表格工具",
                               "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"],
                "instructions": "先调用 list_projects 获取 project_id。工作簿路径相对于数据目录，音频路径相对于 Unity 工程。表格写入前请读取工作表获取 revision。"
            ]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": allowed.map(\.definition)]
        case "tools/call":
            guard let name = parameters["name"] as? String, allowed.contains(where: { $0.name == name }) else {
                return error(-32602, "Unknown or unavailable tool", id: id)
            }
            if let arguments = parameters["arguments"], !(arguments is Object) {
                return error(-32602, "Tool arguments must be an object", id: id)
            }
            do {
                let response = try call(name, parameters["arguments"] as? Object ?? [:])
                result = try toolResult(response)
            } catch {
                result = ["isError": true, "content": [["type": "text", "text": error.localizedDescription]]]
            }
        default:
            return error(-32601, "Method not found", id: id)
        }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private func error(_ code: Int, _ message: String, id: Any) -> Object {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    private struct Response {
        let value: Object
        var media: Object? = nil
        var failed = false
    }

    private func toolResult(_ response: Response) throws -> Object {
        let encoded = try JSONSerialization.data(withJSONObject: response.value, options: [.sortedKeys, .withoutEscapingSlashes])
        var content: [Object] = [["type": "text", "text": String(decoding: encoded, as: UTF8.self)]]
        if let media = response.media { content.append(media) }
        return ["content": content, "structuredContent": response.value, "isError": response.failed]
    }

    private func call(_ name: String, _ arguments: Object) throws -> Response {
        if name == "list_projects" {
            return Response(value: ["projects": try projectList(refresh: arguments["refresh"] as? Bool == true).map {
                ["project_id": $0.id, "name": $0.name, "display_path": $0.displayPath]
            }])
        }
        let project = try project(for: arguments)
        switch name {
        case "list_workbooks": return try listWorkbooks(project, arguments)
        case "read_worksheet": return try readWorksheet(project, arguments)
        case "write_worksheet": return try writeWorksheet(project, arguments)
        case "export_tables": return try exportTables(project, arguments)
        default:
            let layout = try ProjectAudio.resolve(project)
            guard within(layout.unityRoot, project.rootURL) else { throw outsideRoot }
            switch name {
            case "list_audio": return try listAudio(layout, arguments)
            case "read_audio": return try readAudio(layout, arguments)
            case "import_audio": return try importAudio(layout, arguments)
            case "generate_audio_config": return try generateAudioConfig(layout, arguments)
            default: throw WorkspaceError(message: "未知操作。")
            }
        }
    }

    private func projectList(refresh: Bool = false) throws -> [ExportProject] {
        if let projects, !refresh { return projects }
        let projects = try ProjectScanner().scan(root: root).filter { within($0.rootURL, root) }
        self.projects = projects
        return projects
    }

    private func project(for arguments: Object) throws -> ExportProject {
        let id = try string("project_id", in: arguments)
        guard let project = try projectList().first(where: { $0.id == id }) else {
            throw WorkspaceError(message: "找不到 project_id，请先调用 list_projects。")
        }
        return project
    }

    private func exportKind(_ arguments: Object) throws -> TableExportKind {
        if arguments["table_kind"] == nil { return .game }
        guard let value = arguments["table_kind"] as? String, let kind = TableExportKind(rawValue: value) else {
            throw WorkspaceError(message: "table_kind 需要是 game 或 framework。")
        }
        return kind
    }

    private func tableLayout(_ project: ExportProject, _ arguments: Object) throws -> LubanProjectLayout {
        let kind = try exportKind(arguments)
        guard let layout = ProjectConfigurationResolver.exportLayout(in: project, kind: kind) else {
            throw WorkspaceError(message: "项目缺少可用的框架表入口。")
        }
        guard within(layout.dataRootURL, root), within(layout.generatorURL, project.rootURL),
              within(layout.configurationRootURL, project.rootURL) else { throw outsideRoot }
        return layout
    }

    private func listWorkbooks(_ project: ExportProject, _ arguments: Object) throws -> Response {
        let layout = try tableLayout(project, arguments)
        let target = ExportProject(rootURL: project.rootURL, configurationRootURL: layout.configurationRootURL,
                                   dataRootURL: layout.dataRootURL, generatorURL: layout.generatorURL, displayPath: project.displayPath)
        let query = arguments["query"] as? String ?? ""
        let tables = try ProjectTableScanner.scan(projects: [target]).filter {
            !$0.name.hasPrefix("~$") && within($0.fileURL, layout.dataRootURL) &&
                (query.isEmpty || $0.relativeDataPath.localizedStandardContains(query))
        }
        return Response(value: try page(tables, arguments, key: "workbooks") { table in
            ["workbook_path": table.relativeDataPath, "format": table.fileType, "bytes": table.byteCount,
             "editable": table.fileType == "XLSX"]
        })
    }

    private func snapshot(_ project: ExportProject, _ arguments: Object) throws -> GridSnapshot {
        let layout = try tableLayout(project, arguments)
        let relative = try string("workbook_path", in: arguments)
        let file = try resolve(relative, in: layout.dataRootURL)
        let first = try GridWorkbookIO.read(file)
        guard let name = arguments["sheet"] as? String, !name.isEmpty, name != first.sheet.name else { return first }
        guard let sheet = first.sheets.first(where: { $0.name == name }) else {
            throw WorkspaceError(message: "找不到工作表 \(name)，可用名称：\(first.sheets.map(\.name).joined(separator: "、"))。")
        }
        return try GridWorkbookIO.read(file, sheetPath: sheet.archivePath)
    }

    private func readWorksheet(_ project: ExportProject, _ arguments: Object) throws -> Response {
        let snapshot = try snapshot(project, arguments)
        let range = (arguments["range"] as? String ?? "A1:L30").split(separator: ":", omittingEmptySubsequences: false)
        let first = try address(range.first.map(String.init) ?? "")
        let last = try address(range.last.map(String.init) ?? "")
        guard range.count <= 2, last.row >= first.row, last.column >= first.column,
              (last.row - first.row + 1) * (last.column - first.column + 1) <= 2_000 else {
            throw WorkspaceError(message: "请提供最多 2,000 个单元格的有效范围，例如 A1:D50。")
        }
        var formulas: [String: String] = [:]
        let values = (first.row...last.row).map { row in
            (first.column...last.column).map { column -> String in
                let address = GridAddress(row: row, column: column)
                guard let cell = snapshot.cells[address] else { return "" }
                if cell.formula, let formula = cell.formulaText { formulas[address.reference] = "=" + formula }
                return cell.text
            }
        }
        return Response(value: ["sheet": snapshot.sheet.name, "sheets": snapshot.sheets.map(\.name),
                                "range": first.reference + ":" + last.reference, "rows": values, "formulas": formulas,
                                "used_rows": snapshot.rowCount, "used_columns": snapshot.columnCount,
                                "revision": snapshot.fingerprint.base64EncodedString()])
    }

    private func writeWorksheet(_ project: ExportProject, _ arguments: Object) throws -> Response {
        let snapshot = try snapshot(project, arguments)
        let revision = try string("expected_revision", in: arguments)
        guard revision == snapshot.fingerprint.base64EncodedString() else {
            throw WorkspaceError(message: "工作簿已更新，请重新读取后再写入。")
        }
        guard let cells = arguments["cells"] as? [Object], !cells.isEmpty, cells.count <= 2_000 else {
            throw WorkspaceError(message: "每次写入需要提供 1 至 2,000 个单元格。")
        }
        var changes: [GridAddress: String] = [:]
        var formulas: Set<GridAddress> = []
        for cell in cells {
            let address = try address(try string("address", in: cell))
            guard let value = cell["value"] as? String, changes[address] == nil else {
                throw WorkspaceError(message: "请为 \(address.reference) 提供一个文本值，并检查重复坐标。")
            }
            if cell["formula"] as? Bool == true {
                guard GridWorkbookIO.formulaBody(value) != nil else {
                    throw WorkspaceError(message: "\(address.reference) 的公式必须以 = 开头。")
                }
                formulas.insert(address)
            }
            changes[address] = value
        }
        let result = try GridWorkbookIO.save(snapshot, changes: changes, formulaAddresses: formulas)
        return Response(value: ["sheet": result.sheet.name, "updated_cells": changes.count,
                                "revision": result.fingerprint.base64EncodedString()])
    }

    private func exportTables(_ project: ExportProject, _ arguments: Object) throws -> Response {
        let layout = try tableLayout(project, arguments)
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("DECT-export-\(UUID().uuidString).log")
        try Data().write(to: output, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: output) }
        let writer = try FileHandle(forWritingTo: output)
        defer { try? writer.close() }
        let process = ProjectConfigurationResolver.exportProcess(for: layout)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = writer
        process.standardError = writer
        try process.run()
        process.waitUntilExit()
        let reader = try FileHandle(forReadingFrom: output)
        defer { try? reader.close() }
        let size = try reader.seekToEnd()
        try reader.seek(toOffset: size > 32_768 ? size - 32_768 : 0)
        let log = String(decoding: try reader.read(upToCount: 32_768) ?? Data(), as: UTF8.self)
        return Response(value: ["exit_code": Int(process.terminationStatus), "log": log, "truncated": size > 32_768],
                        failed: process.terminationStatus != 0)
    }

    private func listAudio(_ layout: ProjectAudioLayout, _ arguments: Object) throws -> Response {
        let query = arguments["query"] as? String ?? ""
        let kind = arguments["kind"] as? String
        let rows = try ProjectAudio.catalog(layout).filter { row in
            let matchesQuery = query.isEmpty || row.name.localizedStandardContains(query) ||
                row.clip?.path.localizedStandardContains(query) == true
            return matchesQuery && (kind == nil || kind == audioKind(row, layout).rawValue)
        }
        var result = try page(rows, arguments, key: "audio") { audioInfo($0, layout) }
        result["destinations"] = layout.destinations.map(layout.relativePath)
        result["config_directory"] = layout.relativePath(layout.configDirectory)
        return Response(value: result)
    }

    private func readAudio(_ layout: ProjectAudioLayout, _ arguments: Object) throws -> Response {
        let row = try audioRow(layout, arguments)
        guard let clip = row.clip else { throw WorkspaceError(message: "找不到源音频。") }
        var info = audioInfo(row, layout)
        info["duration_seconds"] = try AudioPreviewFile.duration(clip)
        guard arguments["include_audio"] as? Bool == true else { return Response(value: info) }
        let input = try FileHandle(forReadingFrom: clip)
        defer { try? input.close() }
        let limit = 2 * 1024 * 1024
        let bytes = try input.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit else {
            info["audio_omitted"] = "音频超过 2 MiB，返回元数据和本机文件路径。"
            return Response(value: info)
        }
        let formats = ["wav": "audio/wav", "mp3": "audio/mpeg", "ogg": "audio/ogg", "aif": "audio/aiff", "aiff": "audio/aiff"]
        return Response(value: info, media: ["type": "audio", "data": bytes.base64EncodedString(),
                                             "mimeType": formats[clip.pathExtension.lowercased()] ?? "application/octet-stream"])
    }

    private func importAudio(_ layout: ProjectAudioLayout, _ arguments: Object) throws -> Response {
        guard let items = arguments["items"] as? [Object], !items.isEmpty, items.count <= 100 else {
            throw WorkspaceError(message: "请提供 1 至 100 个待导入音频。")
        }
        let requests = try items.map { item in
            let path = try string("source_path", in: item)
            guard path.hasPrefix("/") else { throw WorkspaceError(message: "source_path 需要是本机绝对路径。") }
            let source = URL(fileURLWithPath: path).standardizedFileURL
            guard audioInboxes.contains(where: { within(source, $0) }) else {
                throw WorkspaceError(message: "源文件须位于项目根目录或配置的 --audio-inbox 目录内。")
            }
            let destination: URL
            if let relative = item["destination"] as? String {
                guard let selected = layout.destinations.first(where: { layout.relativePath($0) == relative }) else {
                    throw WorkspaceError(message: "目标目录不可用，请用 list_audio 查看 destinations。")
                }
                destination = selected
            } else {
                destination = layout.defaultDestination(for: source)
            }
            return ProjectAudioImport(source: source, directory: destination)
        }
        let results = try ProjectAudio.importClips(requests, into: layout)
        let count = results.filter { $0.error == nil }.count
        let entries: [Object] = results.map { result in
            var entry: Object = ["source_path": result.request.source.path, "imported": result.error == nil,
                                 "destination": layout.relativePath(result.request.directory)]
            entry["error"] = result.error
            return entry
        }
        return Response(value: ["imported_count": count, "results": entries], failed: count == 0)
    }

    private func generateAudioConfig(_ layout: ProjectAudioLayout, _ arguments: Object) throws -> Response {
        let row = try audioRow(layout, arguments)
        if row.status == .configured { return Response(value: audioInfo(row, layout)) }
        guard row.status == .unconfigured, let clip = row.clip else {
            throw WorkspaceError(message: "当前音频无法生成配置：\(row.status.rawValue)。")
        }
        try ProjectAudio.generateConfig(for: clip, in: layout)
        let updated = try audioRow(layout, arguments)
        return Response(value: audioInfo(updated, layout))
    }

    private func audioRow(_ layout: ProjectAudioLayout, _ arguments: Object) throws -> ProjectAudioRow {
        let relative = try string("audio_path", in: arguments)
        let clip = try resolve(relative, in: layout.unityRoot)
        guard let row = try ProjectAudio.catalog(layout).first(where: { $0.clip?.path == clip.path }) else {
            throw WorkspaceError(message: "找不到该音频，请先调用 list_audio。")
        }
        return row
    }

    private func audioKind(_ row: ProjectAudioRow, _ layout: ProjectAudioLayout) -> AudioKind {
        AudioKind.of(row.clip ?? row.id, inside: layout)
    }

    private func audioInfo(_ row: ProjectAudioRow, _ layout: ProjectAudioLayout) -> Object {
        var info: Object = ["name": row.name, "key": row.key, "kind": audioKind(row, layout).rawValue, "status": row.status.rawValue]
        if let clip = row.clip {
            info["audio_path"] = layout.relativePath(clip)
            info["local_path"] = clip.path
            info["format"] = clip.pathExtension.lowercased()
        }
        if let config = row.config { info["config_path"] = layout.relativePath(config) }
        return info
    }

    private func page<T>(_ values: [T], _ arguments: Object, key: String, map: (T) -> Object) throws -> Object {
        let offset = arguments["offset"] as? Int ?? 0
        let limit = arguments["limit"] as? Int ?? 100
        guard offset >= 0, (1...500).contains(limit) else { throw WorkspaceError(message: "offset 须大于等于 0，limit 须在 1 至 500 之间。") }
        let start = min(offset, values.count)
        let end = min(start + limit, values.count)
        var result: Object = [key: values[start..<end].map(map), "total": values.count]
        if end < values.count { result["next_offset"] = end }
        return result
    }

    private func address(_ value: String) throws -> GridAddress {
        let normalized = value.uppercased()
        guard normalized.range(of: #"^[A-Z]{1,3}[1-9][0-9]{0,6}$"#, options: .regularExpression) != nil,
              let result = GridAddress(normalized), result.row < 1_048_576, result.column < 16_384 else {
            throw WorkspaceError(message: "无效的 Excel 单元格地址 \(value)。")
        }
        return result
    }

    private func string(_ key: String, in object: Object) throws -> String {
        guard let value = object[key] as? String, !value.isEmpty else {
            throw WorkspaceError(message: "缺少参数 \(key)。")
        }
        return value
    }

    private func resolve(_ relative: String, in directory: URL) throws -> URL {
        guard !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else { throw outsideRoot }
        let url = directory.appendingPathComponent(relative).standardizedFileURL
        guard within(url, directory), within(url, root),
              url.path == url.resolvingSymlinksInPath().standardizedFileURL.path,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw WorkspaceError(message: "文件不可用或在设定范围以外。")
        }
        return url
    }

    private func within(_ url: URL, _ directory: URL) -> Bool {
        url.resolvingSymlinksInPath().standardizedFileURL.pathComponents.starts(
            with: directory.resolvingSymlinksInPath().standardizedFileURL.pathComponents)
    }

    private var outsideRoot: WorkspaceError { WorkspaceError(message: "该路径超出本地 MCP 所配置的项目范围。") }
}

private extension DECTMCPServer {
    struct Tool {
        let name: String
        let description: String
        let properties: Object
        let required: [String]
        let readOnly: Bool
        let destructive: Bool

        var definition: Object {
            ["name": name, "description": description,
             "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false],
             "annotations": ["readOnlyHint": readOnly, "destructiveHint": destructive, "openWorldHint": false]]
        }
    }

    static func field(_ type: String, _ description: String, values: [String]? = nil) -> Object {
        var schema: Object = ["type": type, "description": description]
        schema["enum"] = values
        return schema
    }

    static func recordArray(_ description: String, properties: Object, required: [String], maximum: Int) -> Object {
        ["type": "array", "description": description, "minItems": 1, "maxItems": maximum,
         "items": ["type": "object", "properties": properties, "required": required, "additionalProperties": false]]
    }

    static let tools: [Tool] = {
        let page: Object = ["query": field("string", "按名称或路径筛选"),
                            "offset": field("integer", "从 0 开始的偏移量，后续页使用 next_offset"),
                            "limit": field("integer", "每页 1 至 500 条，默认 100")]
        let table: Object = ["table_kind": field("string", "默认 game。framework 使用项目的框架表入口", values: ["game", "framework"])]
        let workbook = table.merging([
            "workbook_path": field("string", "list_workbooks 返回的数据目录相对路径，只支持 .xlsx"),
            "sheet": field("string", "工作表名称，默认第一张")
        ]) { _, new in new }
        let audioPath: Object = ["audio_path": field("string", "list_audio 返回的 Unity 工程相对路径")]

        func tool(_ name: String, _ description: String, _ fields: Object = [:], required: [String] = [],
                  project: Bool = true, readOnly: Bool = true, destructive: Bool = false) -> Tool {
            var properties = fields
            if project { properties["project_id"] = field("string", "使用 list_projects 返回的项目 ID") }
            return Tool(name: name, description: description, properties: properties,
                        required: project ? ["project_id"] + required : required, readOnly: readOnly, destructive: destructive)
        }

        return [
            tool("list_projects", "列出 DECT 项目及调用其他工具所需的 ID。",
                 ["refresh": field("boolean", "重新扫描项目目录")], project: false),
            tool("list_workbooks", "列出项目的配置表路径、类型和大小。", table.merging(page) { _, new in new }),
            tool("read_worksheet", "读取指定工作表区域，返回二维单元格、公式和工作簿 revision。",
                 workbook.merging(["range": field("string", "Excel 坐标或矩形，例如 B2:D60。默认 A1:L30，最多 2,000 格。")]) { _, new in new },
                 required: ["workbook_path"]),
            tool("write_worksheet", "保存指定的 .xlsx 单元格。使用最新 read_worksheet 返回的 revision 拒绝过时编辑。",
                 workbook.merging([
                    "expected_revision": field("string", "来自 read_worksheet 的 revision"),
                    "cells": recordArray("要写入的单元格。空字符串清空单元格。",
                                         properties: ["address": field("string", "Excel 坐标，例如 B2"),
                                                      "value": field("string", "单元格文本或以 = 开头的公式"),
                                                      "formula": field("boolean", "明确按公式写入")],
                                         required: ["address", "value"], maximum: 2_000)
                 ]) { _, new in new }, required: ["workbook_path", "expected_revision", "cells"], readOnly: false, destructive: true),
            tool("export_tables", "运行项目已有的 Luban 导表入口，更新生成文件，并返回退出状态和日志。",
                 table, readOnly: false, destructive: true),
            tool("list_audio", "列出项目音频、分类、AudioConfig 状态和可用导入目录。",
                 page.merging(["kind": field("string", "按音频类型筛选", values: AudioKind.allCases.map(\.rawValue))]) { _, new in new }),
            tool("read_audio", "读取音频时长、分类和本机路径，可同时返回最多 2 MiB 的音频内容。",
                 audioPath.merging(["include_audio": field("boolean", "为 true 时附带音频内容")]) { _, new in new }, required: ["audio_path"]),
            tool("import_audio", "批量复制本地音频到指定工程并生成 Unity Meta 和 AudioConfig。遇到同名资源会保留原件。",
                 ["items": recordArray("要导入的音频文件", properties: [
                     "source_path": field("string", "指定项目根目录或已配置 audio-inbox 内的本机绝对路径"),
                     "destination": field("string", "可选。使用 list_audio 返回的 destinations，省略时按音频类型选默认目录")
                 ], required: ["source_path"], maximum: 100)], required: ["items"], readOnly: false),
            tool("generate_audio_config", "为已有 Unity Meta 的项目音频生成缺失的 AudioConfig。",
                 audioPath, required: ["audio_path"], readOnly: false)
        ]
    }()
}
