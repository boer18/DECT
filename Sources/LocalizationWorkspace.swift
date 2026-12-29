import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
final class LanguageBrowserViewModel: ObservableObject {
    @Published private(set) var workbook: LocalizationWorkbook?
    @Published private(set) var isLoading = false
    @Published private(set) var isSaving = false
    @Published private(set) var isTranslating = false
    @Published private(set) var isCheckingConsistency = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var actionMessage: String?
    @Published private(set) var consistencyIssues: [TranslationConsistencyIssue] = []
    @Published private(set) var consistencyCheckedEntryCount = 0
    @Published var selectedProjectID: String?
    @Published private(set) var selectedWorkbookKind: LanguageWorkbookKind = .main
    @Published private(set) var availableWorkbookKinds: [LanguageWorkbookKind] = [.main]
    @Published var selectedEntryID: LocalizationEntry.ID?
    @Published var searchText = ""
    @Published var showsTranslationSettings = false
    @Published var showsConsistencyResults = false
    @Published var entryFilter: TranslationEntryFilter = .all
    @Published private(set) var operationProgress = 0.0
    @Published private(set) var failedTranslationRowIndices: Set<Int> = []
    private var operationTask: Task<Void, Never>?
    private var draftPersistWork: DispatchWorkItem?
    private var loadedFingerprint: Data?
    private var conflictingDrafts: Set<String> = []
    private var workbookURLs: [LanguageWorkbookKind: URL] = [:]
    private var preferredWorkbookKinds: [String: LanguageWorkbookKind] = [:]
    private let defaults: UserDefaults

    private static let selectedLanguageProjectDefaultsKey = "lastLanguageProjectRoot"
    private var drafts: [Int: [String: String]] = [:]
    private var draftOriginals: [Int: [String: String]] = [:]
    @Published private var draftRevision = 0

    private struct FilterCacheKey: Equatable {
        let fileURL: URL?
        let revision: Int
        let query: String
        let filter: TranslationEntryFilter
    }
    private struct StatsCacheKey: Equatable {
        let fileURL: URL?
        let revision: Int
    }
    private var filterCacheKey: FilterCacheKey?
    private var cachedFiltered: [LocalizationEntry] = []
    private var statsCacheKey: StatsCacheKey?
    private var cachedPendingCount = 0
    private var cachedMissingCount = 0
    private var cachedConsistencyCount = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        TranslationSettingsStore.migrateIfNeeded(defaults: defaults)
        selectedProjectID = defaults.string(forKey: Self.selectedLanguageProjectDefaultsKey)
    }

    var isBusy: Bool { isLoading || isSaving || isTranslating || isCheckingConsistency }

    private func refreshStatsIfNeeded() {
        let key = StatsCacheKey(fileURL: workbook?.fileURL, revision: draftRevision)
        guard statsCacheKey != key else { return }
        statsCacheKey = key
        cachedPendingCount = pendingUpdates().count
        cachedMissingCount = translationWorkItems().reduce(0) { $0 + $1.targetLanguages.count }
        cachedConsistencyCount = consistencyRequests().count
    }

    var pendingChangeCount: Int {
        refreshStatsIfNeeded()
        return cachedPendingCount
    }

    var missingTranslationCellCount: Int {
        refreshStatsIfNeeded()
        return cachedMissingCount
    }

    var consistencyEligibleEntryCount: Int {
        refreshStatsIfNeeded()
        return cachedConsistencyCount
    }

    var filteredEntries: [LocalizationEntry] {
        guard let workbook else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = FilterCacheKey(fileURL: workbook.fileURL, revision: draftRevision, query: query, filter: entryFilter)
        if filterCacheKey == key { return cachedFiltered }
        let result = workbook.entries.filter { entry in
            let matches = query.isEmpty || entry.key.localizedCaseInsensitiveContains(query)
                || translations(for: entry).values.contains { $0.localizedCaseInsensitiveContains(query) }
            let filter = entryFilter == .all || (entryFilter == .edited && drafts[entry.rowIndex] != nil)
                || (entryFilter == .missing && workbook.languageColumns.contains { translation(for: entry, languageCode: $0.code).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            return matches && filter
        }
        filterCacheKey = key
        cachedFiltered = result
        return result
    }

    var selectedEntry: LocalizationEntry? {
        guard let selectedEntryID else { return nil }
        return workbook?.entries.first { $0.id == selectedEntryID }
    }

    func ensureProject(available projects: [ExportProject], preferredProjectID: String?, reloadCurrent: Bool = false) {
        guard !projects.isEmpty else {
            guard persistDrafts() else { return }
            workbook = nil
            selectedEntryID = nil
            workbookURLs = [:]
            availableWorkbookKinds = [.main]
            selectedWorkbookKind = .main
            return
        }
        let preferredID = preferredProjectID ?? selectedProjectID
            ?? defaults.string(forKey: Self.selectedLanguageProjectDefaultsKey)
        let project = projects.first { $0.id == preferredID } ?? projects.first
        if let project, project.id != selectedProjectID || workbook == nil || reloadCurrent {
            select(project: project)
        }
    }

    func select(project: ExportProject) {
        guard !isBusy, persistDrafts() else { return }
        if let selectedProjectID { preferredWorkbookKinds[selectedProjectID] = selectedWorkbookKind }
        let preferredKind = project.id == selectedProjectID ? selectedWorkbookKind : preferredWorkbookKinds[project.id] ?? .main
        selectedProjectID = project.id
        defaults.set(project.id, forKey: Self.selectedLanguageProjectDefaultsKey)
        discoverWorkbooks(in: project, preferredKind: preferredKind)
        load(project: project)
    }

    func selectWorkbook(_ kind: LanguageWorkbookKind, in project: ExportProject) {
        guard project.id == selectedProjectID, !isBusy, kind != selectedWorkbookKind,
              availableWorkbookKinds.contains(kind), persistDrafts() else { return }
        selectedWorkbookKind = kind
        preferredWorkbookKinds[project.id] = kind
        searchText = ""
        entryFilter = .all
        load(project: project)
    }

    private func discoverWorkbooks(in project: ExportProject, preferredKind: LanguageWorkbookKind) {
        workbookURLs = Dictionary(uniqueKeysWithValues: LanguageWorkbookKind.allCases.compactMap { kind in
            ProjectConfigurationResolver.languageWorkbookURL(in: project, kind: kind).map { (kind, $0) }
        })
        let foundKinds = LanguageWorkbookKind.allCases.filter { workbookURLs[$0] != nil }
        availableWorkbookKinds = foundKinds.isEmpty ? [.main] : foundKinds
        selectedWorkbookKind = availableWorkbookKinds.contains(preferredKind) ? preferredKind : availableWorkbookKinds[0]
    }

    func reload(available projects: [ExportProject]) {
        guard !isBusy, persistDrafts() else { return }
        guard let project = projects.first(where: { $0.id == selectedProjectID }) else { return }
        discoverWorkbooks(in: project, preferredKind: selectedWorkbookKind)
        load(project: project)
    }

    func translation(for entry: LocalizationEntry, languageCode: String) -> String {
        drafts[entry.rowIndex]?[languageCode] ?? entry.translations[languageCode] ?? ""
    }

    func translationBinding(for entry: LocalizationEntry, languageCode: String) -> Binding<String> {
        Binding(
            get: { [weak self] in self?.translation(for: entry, languageCode: languageCode) ?? "" },
            set: { [weak self] value in self?.setTranslation(value, for: entry, languageCode: languageCode) }
        )
    }

    func savePendingChanges(afterSave: (() -> Void)? = nil) {
        guard !isBusy else { return }
        guard conflictingDrafts.isEmpty else {
            errorMessage = "有 \(conflictingDrafts.count) 个草稿单元格的原表内容已变化。请在“已修改”中逐格核对并编辑后保存。"
            return
        }
        guard let workbook else {
            errorMessage = "还没有可写入的语言表。"
            return
        }
        let updates = pendingUpdates()
        guard !updates.isEmpty else {
            actionMessage = "没有需要写入的修改。"
            afterSave?()
            return
        }
        let fileURL = workbook.fileURL
        let expectedFingerprint = loadedFingerprint
        isSaving = true
        errorMessage = nil
        actionMessage = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result {
                if let expectedFingerprint, try GridWorkbookIO.fingerprint(fileURL) != expectedFingerprint {
                    throw LanguageWorkbookReaderError(message: "原语言表已被其他操作修改。草稿已保留，请重新读取并核对后保存。")
                }
                return try LanguageWorkbookWriter.write(fileURL: fileURL, updates: updates)
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isSaving = false
                guard self.workbook?.fileURL == fileURL else { return }
                switch result {
                case .success(let updatedWorkbook):
                    self.workbook = updatedWorkbook
                    self.drafts.removeAll()
                    self.draftOriginals.removeAll()
                    self.loadedFingerprint = try? GridWorkbookIO.fingerprint(fileURL)
                    self.persistDrafts()
                    self.draftRevision &+= 1
                    self.actionMessage = "已直接写入 \(updates.count) 个翻译单元格。"
                    afterSave?()
                case .failure(let error):
                    self.errorMessage = "写入语言表失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func translateAllMissing(
        onlyRowIndices: Set<Int>? = nil,
        thenExportProject: ExportProject? = nil,
        exportAction: ((ExportProject) -> Void)? = nil
    ) {
        guard let workbook, !isBusy else { return }
        let allWorkItems = translationWorkItems()
        let workItems = onlyRowIndices.map { filter in allWorkItems.filter { filter.contains($0.entry.rowIndex) } } ?? allWorkItems
        let missingCount = workItems.reduce(0) { $0 + $1.targetLanguages.count }
        guard !workItems.isEmpty else {
            actionMessage = onlyRowIndices == nil ? "所有可翻译语言都已有内容。" : "当前范围内没有需要翻译的空白语言。"
            return
        }
        let configuration = TranslationSettingsStore.load(defaults: defaults)
        guard configuration.hasAPIKey else {
            errorMessage = "请先在“翻译 API 设置”中填写本工具的 API Key。"
            showsTranslationSettings = true
            return
        }

        isTranslating = true
        errorMessage = nil
        failedTranslationRowIndices.removeAll()
        actionMessage = "准备并发翻译 \(workItems.count) 条词条中的 \(missingCount) 个空白语言…"
        operationProgress = 0
        operationTask = Task { @MainActor [weak self] in
            var translatedCount = 0
            var completedItems = 0
            var failures: [(rowIndex: Int, key: String, reason: String)] = []
            let total = workItems.count
            let maxConcurrency = min(4, total)

            await withTaskGroup(of: (TranslationWorkItem, Result<[String: String], Error>).self) { group in
                var iterator = workItems.makeIterator()
                func enqueueNext() {
                    guard !Task.isCancelled, let item = iterator.next() else { return }
                    group.addTask {
                        do {
                            let results = try await TranslationClient.translate(
                                key: item.entry.key,
                                sourceText: item.sourceText,
                                sourceLanguage: item.sourceLanguage,
                                targetLanguages: item.targetLanguages,
                                configuration: configuration
                            )
                            return (item, .success(results))
                        } catch {
                            return (item, .failure(error))
                        }
                    }
                }
                for _ in 0..<maxConcurrency { enqueueNext() }

                for await (item, result) in group {
                    guard let self, self.workbook?.fileURL == workbook.fileURL else {
                        group.cancelAll()
                        return
                    }
                    completedItems += 1
                    switch result {
                    case .success(let results):
                        for (code, value) in results {
                            self.setTranslation(value, for: item.entry, languageCode: code, debounced: true)
                        }
                        translatedCount += results.count
                        self.actionMessage = "并发翻译中 \(completedItems)/\(total)：\(item.entry.key)"
                    case .failure(let error):
                        let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
                        if !cancelled {
                            failures.append((item.entry.rowIndex, item.entry.key, error.localizedDescription))
                            self.failedTranslationRowIndices.insert(item.entry.rowIndex)
                        }
                    }
                    self.operationProgress = Double(completedItems) / Double(total)
                    if !Task.isCancelled { enqueueNext() }
                }
            }

            guard let self, self.workbook?.fileURL == workbook.fileURL else { return }
            self.isTranslating = false
            self.persistDrafts()
            if Task.isCancelled {
                self.errorMessage = nil
                self.actionMessage = "翻译已停止，已完成 \(translatedCount) 格并保留为草稿。再次翻译会继续处理缺失项。"
                return
            }
            if failures.isEmpty {
                self.actionMessage = "已并发生成 \(translatedCount) 个缺失翻译，正在直接写入语言表…"
                self.savePendingChanges {
                    if let thenExportProject { exportAction?(thenExportProject) }
                }
            } else {
                let firstError = failures.first?.reason ?? "请求失败"
                self.actionMessage = translatedCount > 0
                    ? "已生成 \(translatedCount) 个翻译（保留为草稿），另有 \(failures.count) 条词条失败，可点击“重试失败项”。"
                    : "有 \(failures.count) 条词条翻译失败，可点击“重试失败项”。"
                self.errorMessage = "部分翻译失败（\(failures.count) 条）：\(firstError)"
            }
        }
    }

    func translateFilteredMissing() {
        let rows = Set(filteredEntries.map(\.rowIndex))
        translateAllMissing(onlyRowIndices: rows)
    }

    func retryFailedTranslations() {
        guard !failedTranslationRowIndices.isEmpty else { return }
        let rows = failedTranslationRowIndices
        translateAllMissing(onlyRowIndices: rows)
    }

    func focusEntry(rowIndex: Int) {
        guard let entry = workbook?.entries.first(where: { $0.rowIndex == rowIndex }) else { return }
        if !filteredEntries.contains(where: { $0.id == entry.id }) {
            entryFilter = .all
            searchText = ""
        }
        selectedEntryID = entry.id
    }

    func applyConsistencySuggestion(_ issue: TranslationConsistencyIssue) {
        guard let suggestion = issue.suggestion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !suggestion.isEmpty,
              let entry = workbook?.entries.first(where: { $0.rowIndex == issue.rowIndex }) else { return }
        setTranslation(suggestion, for: entry, languageCode: issue.targetLanguage)
        consistencyIssues.removeAll { $0.id == issue.id }
        actionMessage = "已采纳建议译文：\(issue.key) [\(issue.targetLanguageName)]（待保存）"
        focusEntry(rowIndex: issue.rowIndex)
    }

    func checkTranslationConsistency() {
        guard let workbook, !isBusy else { return }
        let requests = consistencyRequests()
        guard !requests.isEmpty else {
            actionMessage = "没有可用简中或英文原文且含已有译文的词条，无法进行一致性检查。"
            return
        }
        let configuration = TranslationSettingsStore.load(defaults: defaults)
        guard configuration.hasAPIKey else {
            errorMessage = "请先在“翻译 API 设置”中填写本工具的 API Key。"
            showsTranslationSettings = true
            return
        }

        let batches = stride(from: 0, to: requests.count, by: 12).map {
            Array(requests[$0..<min($0 + 12, requests.count)])
        }
        let requestsByRow = Dictionary(uniqueKeysWithValues: requests.map { ($0.rowIndex, $0) })
        let languageNames = Dictionary(uniqueKeysWithValues: workbook.languageColumns.map { ($0.code, $0.displayName) })
        isCheckingConsistency = true
        consistencyIssues.removeAll()
        consistencyCheckedEntryCount = 0
        showsConsistencyResults = false
        errorMessage = nil
        actionMessage = "准备检查 \(requests.count) 条词条的翻译一致性…"

        operationProgress = 0
        operationTask = Task { @MainActor [weak self] in
            var allFindings: [TranslationConsistencyFinding] = []
            do {
                for (offset, batch) in batches.enumerated() {
                    try Task.checkCancellation()
                    guard let self, self.workbook?.fileURL == workbook.fileURL else { return }
                    self.actionMessage = "正在检查第 \(min(offset * 12 + 1, requests.count))–\(min((offset + 1) * 12, requests.count))/\(requests.count) 条词条…"
                    allFindings += try await TranslationClient.checkConsistency(
                        requests: batch,
                        configuration: configuration
                    )
                    self.operationProgress = Double(offset + 1) / Double(batches.count)
                }
                guard let self else { return }
                var seen = Set<String>()
                var issues: [TranslationConsistencyIssue] = []
                for finding in allFindings {
                    guard let request = requestsByRow[finding.rowIndex],
                          let languageCode = request.translations.keys.first(where: {
                              $0.caseInsensitiveCompare(finding.languageCode) == .orderedSame
                          }),
                          let currentTranslation = request.translations[languageCode],
                          let languageName = languageNames[languageCode],
                          languageCode != request.sourceLanguage
                    else { continue }
                    let identifier = "\(finding.rowIndex)-\(languageCode)"
                    guard seen.insert(identifier).inserted else { continue }
                    issues.append(TranslationConsistencyIssue(
                        rowIndex: finding.rowIndex,
                        key: request.key,
                        sourceLanguage: request.sourceLanguage,
                        sourceText: request.sourceText,
                        targetLanguage: languageCode,
                        targetLanguageName: languageName,
                        currentTranslation: currentTranslation,
                        reason: finding.reason,
                        suggestion: finding.suggestion?.trimmingCharacters(in: .whitespacesAndNewlines)
                    ))
                }
                self.isCheckingConsistency = false
                self.consistencyCheckedEntryCount = requests.count
                self.consistencyIssues = issues.sorted {
                    $0.rowIndex == $1.rowIndex
                        ? $0.targetLanguage.localizedStandardCompare($1.targetLanguage) == .orderedAscending
                        : $0.rowIndex < $1.rowIndex
                }
                self.actionMessage = issues.isEmpty
                    ? "已检查 \(requests.count) 条词条，AI 未发现明确的翻译偏差。"
                    : "已检查 \(requests.count) 条词条，发现 \(issues.count) 个需要确认的翻译。"
                self.showsConsistencyResults = true
            } catch {
                guard let self else { return }
                self.isCheckingConsistency = false
                let stopped = error is CancellationError || (error as? URLError)?.code == .cancelled
                self.errorMessage = stopped ? nil : "翻译一致性检查失败：\(error.localizedDescription)"
                if stopped { self.actionMessage = "一致性检查已停止。" }
            }
        }
    }

    private func translationWorkItems() -> [TranslationWorkItem] {
        guard let workbook else { return [] }
        return workbook.entries.compactMap { entry in
            guard let source = translationSource(for: entry) else { return nil }
            let targets = workbook.languageColumns.map(\.code).filter { languageCode in
                languageCode != source.language
                    && translation(for: entry, languageCode: languageCode)
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            guard !targets.isEmpty else { return nil }
            return TranslationWorkItem(
                entry: entry,
                sourceLanguage: source.language,
                sourceText: source.text,
                targetLanguages: targets
            )
        }
    }

    private func consistencyRequests() -> [TranslationConsistencyRequest] {
        guard let workbook else { return [] }
        return workbook.entries.compactMap { entry in
            guard let source = translationSource(for: entry) else { return nil }
            let translations = Dictionary(uniqueKeysWithValues: workbook.languageColumns.compactMap { language -> (String, String)? in
                guard language.code != source.language else { return nil }
                let value = translation(for: entry, languageCode: language.code)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty ? nil : (language.code, value)
            })
            guard !translations.isEmpty else { return nil }
            return TranslationConsistencyRequest(
                rowIndex: entry.rowIndex,
                key: entry.key,
                sourceLanguage: source.language,
                sourceText: source.text,
                translations: translations
            )
        }
    }

    private func translationSource(for entry: LocalizationEntry) -> (language: String, text: String)? {
        let chinese = translation(for: entry, languageCode: "zh-CN").trimmingCharacters(in: .whitespacesAndNewlines)
        if !chinese.isEmpty { return ("zh-CN", chinese) }
        let english = translation(for: entry, languageCode: "en").trimmingCharacters(in: .whitespacesAndNewlines)
        if !english.isEmpty { return ("en", english) }
        return nil
    }

    private func setTranslation(_ value: String, for entry: LocalizationEntry, languageCode: String, debounced: Bool = true) {
        var originals = draftOriginals[entry.rowIndex] ?? entry.translations
        if conflictingDrafts.contains("\(entry.key)/\(languageCode)") { originals[languageCode] = entry.translations[languageCode] }
        draftOriginals[entry.rowIndex] = originals
        conflictingDrafts.remove("\(entry.key)/\(languageCode)")
        var values = drafts[entry.rowIndex] ?? entry.translations
        values[languageCode] = value
        if values == entry.translations {
            drafts.removeValue(forKey: entry.rowIndex)
            draftOriginals.removeValue(forKey: entry.rowIndex)
        } else {
            drafts[entry.rowIndex] = values
        }
        draftRevision &+= 1
        if debounced {
            scheduleDraftPersistence()
        } else {
            persistDrafts()
        }
    }

    private func scheduleDraftPersistence() {
        draftPersistWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.persistDrafts()
        }
        draftPersistWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func translations(for entry: LocalizationEntry) -> [String: String] {
        drafts[entry.rowIndex] ?? entry.translations
    }

    private func pendingUpdates() -> [LocalizationCellUpdate] {
        guard let workbook else { return [] }
        var updates: [LocalizationCellUpdate] = []
        for entry in workbook.entries {
            guard let draft = drafts[entry.rowIndex] else { continue }
            for language in workbook.languageColumns {
                let original = entry.translations[language.code] ?? ""
                let revised = draft[language.code] ?? ""
                guard original != revised else { continue }
                updates.append(LocalizationCellUpdate(
                    rowIndex: entry.rowIndex,
                    columnIndex: language.columnIndex,
                    languageCode: language.code,
                    value: revised
                ))
            }
        }
        return updates
    }

    private func load(project: ExportProject) {
        let projectID = project.id
        let kind = selectedWorkbookKind
        let languageFile = workbookURLs[kind]
        isLoading = true
        errorMessage = nil
        actionMessage = nil
        workbook = nil
        loadedFingerprint = nil
        selectedEntryID = nil
        drafts.removeAll()
        draftOriginals.removeAll()
        conflictingDrafts.removeAll()
        consistencyIssues = []; consistencyCheckedEntryCount = 0
        showsConsistencyResults = false
        operationProgress = 0
        draftRevision &+= 1

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: Result<LocalizationWorkbook, Error>
            if let languageFile {
                result = Result { try LanguageWorkbookReader.read(fileURL: languageFile) }
            } else {
                result = .failure(LanguageWorkbookReaderError(
                    message: "在配置表目录中找不到 \(kind.fileName)：\(project.dataRootURL.path)"
                ))
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.selectedProjectID == projectID, self.selectedWorkbookKind == kind else { return }
                self.isLoading = false
                switch result {
                case .success(let workbook):
                    self.workbook = workbook
                    self.loadedFingerprint = try? GridWorkbookIO.fingerprint(workbook.fileURL)
                    self.restoreDrafts()
                    self.normalizeEntrySelection()
                case .failure(let error):
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func stopOperation() { operationTask?.cancel() }

    func normalizeEntrySelection() {
        if !filteredEntries.contains(where: { $0.id == selectedEntryID }) { selectedEntryID = filteredEntries.first?.id }
    }

    @discardableResult
    private func persistDrafts() -> Bool {
        draftPersistWork?.cancel()
        draftPersistWork = nil
        guard let workbook else { return true }
        let saved = workbook.entries.compactMap { entry -> SavedTranslationDraft? in
            guard let values = drafts[entry.rowIndex] else { return nil }
            return SavedTranslationDraft(key: entry.key, originals: draftOriginals[entry.rowIndex] ?? entry.translations, translations: values)
        }
        do {
            try TranslationDraftStore.save(saved, for: workbook.fileURL)
            return true
        } catch {
            errorMessage = "草稿暂时无法保存到本机：\(error.localizedDescription)"
            return false
        }
    }

    private func restoreDrafts() {
        guard let workbook else { return }
        let saved = TranslationDraftStore.load(for: workbook.fileURL)
        for draft in saved {
            guard let entry = workbook.entries.first(where: { $0.key == draft.key }) else { continue }
            var values = entry.translations
            for (code, value) in draft.translations where draft.originals[code] != value {
                if entry.translations[code] != draft.originals[code] && entry.translations[code] != value {
                    conflictingDrafts.insert("\(entry.key)/\(code)")
                }
                values[code] = value
            }
            if values != entry.translations { drafts[entry.rowIndex] = values; draftOriginals[entry.rowIndex] = draft.originals }
        }
        if !drafts.isEmpty {
            actionMessage = "已恢复 \(pendingChangeCount) 个未保存翻译。"
            if !conflictingDrafts.isEmpty { errorMessage = "其中 \(conflictingDrafts.count) 格的原文已变化，请在“已修改”中核对并编辑后保存。" }
        }
        draftRevision &+= 1
    }
}

@MainActor
final class TranslationSettingsViewModel: ObservableObject {
    @Published var endpoint: String
    @Published var modelName: String
    @Published var apiKeyInput = ""
    @Published private(set) var keyStatus: String
    @Published private(set) var isTesting = false
    @Published private(set) var message: String?
    @Published private(set) var errorMessage: String?

    init() {
        let configuration = TranslationSettingsStore.load()
        endpoint = configuration.endpoint
        modelName = configuration.model
        keyStatus = configuration.hasAPIKey
            ? "API Key 已配置（来源：\(configuration.keySourceDescription)）"
            : "尚未配置 API Key"
    }

    func save() throws {
        try TranslationSettingsStore.save(apiKeyInput: apiKeyInput, endpoint: endpoint, model: modelName)
        apiKeyInput = ""
        let configuration = TranslationSettingsStore.load()
        keyStatus = configuration.hasAPIKey
            ? "API Key 已配置（来源：\(configuration.keySourceDescription)）"
            : "尚未配置 API Key"
        message = "设置已保存。"
        errorMessage = nil
    }

    @discardableResult
    func saveForUI() -> Bool {
        do {
            try save()
            return true
        } catch {
            message = nil
            errorMessage = error.localizedDescription
            return false
        }
    }

    func resetToDefault() {
        endpoint = TranslationAPIConfiguration.defaultEndpoint
        modelName = TranslationAPIConfiguration.defaultModel
        message = nil
        errorMessage = nil
    }

    func testConnection() {
        do {
            try save()
            let configuration = TranslationSettingsStore.load()
            isTesting = true
            message = nil
            Task { @MainActor [weak self] in
                do {
                    try await TranslationClient.test(configuration: configuration)
                    self?.isTesting = false
                    self?.message = "连接成功（模型：\(configuration.model)）。"
                } catch {
                    self?.isTesting = false
                    self?.errorMessage = "连接失败：\(error.localizedDescription)"
                }
            }
        } catch {
            errorMessage = error.localizedDescription
            message = nil
        }
    }
}

struct TranslationSettingsView: View {
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = TranslationSettingsViewModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GlassSheetHeader(
                title: "翻译设置",
                subtitle: "本工具使用独立的 API Key，URL、Model 和 Key 均保存在本机设置中，不与外部工具共享。",
                symbol: "character.bubble.fill"
            )

            Form {
                TextField("API URL", text: $model.endpoint)
                SecureField("本工具 API Key（留空则保留已有 Key）", text: $model.apiKeyInput)
                TextField("Model", text: $model.modelName)
            }
            .formStyle(.grouped)

            HStack(spacing: 8) {
                Image(systemName: model.keyStatus.hasPrefix("API Key 已") ? "key.fill" : "key.slash")
                    .foregroundStyle(model.keyStatus.hasPrefix("API Key 已") ? .green : .secondary)
                Text(model.keyStatus).font(.callout)
                Spacer()
            }
            .dectGroupedCard(cornerRadius: 10, padding: 10)

            if let message = model.message {
                Label(message, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            }
            if let errorMessage = model.errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
            }

            HStack(spacing: 8) {
                Button("关闭") { dismiss() }
                    .dectGlassButton(prominent: false)
                    .keyboardShortcut(.cancelAction)
                Button("恢复默认 (gemini-helium)") { model.resetToDefault() }
                    .dectGlassButton(prominent: false)
                    .disabled(model.isTesting)
                Spacer()
                Button(model.isTesting ? "检测中…" : "检测连接") { model.testConnection() }
                    .dectGlassButton(prominent: false)
                    .disabled(model.isTesting)
                Button("保存") {
                    if model.saveForUI() {
                        onSaved()
                        dismiss()
                    }
                }
                .dectGlassButton(prominent: true)
                .keyboardShortcut(.defaultAction)
                .disabled(model.isTesting)
            }
        }
        .padding(24)
        .frame(width: 590)
    }

}


struct LanguageBrowserView: View {
    let projects: [ExportProject]
    let preferredProjectID: String?
    let exportAction: (ExportProject, TableExportKind) -> Void
    @ObservedObject var model: LanguageBrowserViewModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().opacity(0.5)
            HStack(spacing: 0) {
                entryList
                Divider().opacity(0.5)
                entryDetail
            }
        }
        .dectContentSurface(cornerRadius: 12)
        .task { model.ensureProject(available: projects, preferredProjectID: preferredProjectID, reloadCurrent: true) }
        .onChange(of: projects) { _, newProjects in
            model.ensureProject(available: newProjects, preferredProjectID: preferredProjectID)
        }
        .onChange(of: preferredProjectID) { _, newProjectID in
            model.ensureProject(available: projects, preferredProjectID: newProjectID)
        }
        .onChange(of: model.entryFilter) { _, _ in model.normalizeEntrySelection() }
        .onChange(of: model.searchText) { _, _ in model.normalizeEntrySelection() }
        .sheet(isPresented: $model.showsConsistencyResults) {
            TranslationConsistencyResultsView(
                checkedEntryCount: model.consistencyCheckedEntryCount,
                issues: model.consistencyIssues,
                onJump: { issue in
                    model.showsConsistencyResults = false
                    model.focusEntry(rowIndex: issue.rowIndex)
                },
                onApply: { issue in
                    model.applyConsistencySuggestion(issue)
                }
            )
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.accentColor.opacity(0.14))
                    Image(systemName: "character.book.closed.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.tint)
                }
                .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text("多语言").font(.system(size: 15.5, weight: .semibold))
                    Text("翻译、手工修改会直接写入工程的 \(model.selectedWorkbookKind.fileName)")
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .help(model.workbook?.fileURL.path ?? model.selectedWorkbookKind.fileName)
                }
                if model.availableWorkbookKinds.contains(.framework) {
                    Picker("语言表", selection: Binding(
                        get: { model.selectedWorkbookKind },
                        set: { kind in
                            if let project = selectedLanguageProject { model.selectWorkbook(kind, in: project) }
                        }
                    )) {
                        ForEach(model.availableWorkbookKinds) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 240)
                    .disabled(model.isBusy)
                }
                Spacer()
                DECTGlassContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        Button { model.showsTranslationSettings = true } label: {
                            Label("翻译设置", systemImage: "gearshape")
                        }
                        .dectGlassButton(prominent: false)
                        .controlSize(.small)
                        Button { model.reload(available: projects) } label: {
                            Label("重新读取", systemImage: "arrow.clockwise")
                        }
                        .dectGlassButton(prominent: false)
                        .controlSize(.small)
                        .disabled(projects.isEmpty || model.isBusy)
                    }
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                DECTGlassContainer(spacing: 7) {
                    HStack(spacing: 7) {
                        Button {
                            model.translateAllMissing()
                        } label: {
                            Label(
                                model.isTranslating ? "正在翻译…" : "翻译全部缺失（\(model.missingTranslationCellCount)）",
                                systemImage: "character.bubble"
                            )
                        }
                        .dectGlassButton(prominent: true)
                        .disabled(model.isBusy || model.missingTranslationCellCount == 0)

                        if !model.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.entryFilter != .all {
                            Button {
                                model.translateFilteredMissing()
                            } label: {
                                Label("仅翻当前筛选（\(model.filteredEntries.count)）", systemImage: "line.3.horizontal.decrease.circle")
                            }
                            .dectGlassButton(prominent: false)
                            .disabled(model.isBusy || model.filteredEntries.isEmpty)
                        }

                        if !model.failedTranslationRowIndices.isEmpty {
                            Button {
                                model.retryFailedTranslations()
                            } label: {
                                Label("重试失败项（\(model.failedTranslationRowIndices.count)）", systemImage: "arrow.clockwise.circle")
                            }
                            .dectGlassButton(prominent: false, tint: .orange)
                            .disabled(model.isBusy)
                        }

                        Button {
                            guard let project = selectedLanguageProject else { return }
                            let kind = model.selectedWorkbookKind.exportKind
                            model.translateAllMissing(thenExportProject: project, exportAction: { exportAction($0, kind) })
                        } label: {
                            Label("翻译缺失并导表", systemImage: "play.fill")
                        }
                        .dectGlassButton(prominent: false)
                        .disabled(model.isBusy || model.missingTranslationCellCount == 0 || !canExportSelectedWorkbook)
                        .help(selectedExportHelp)

                        Divider().frame(height: 18).opacity(0.45)

                        Button("保存全部（\(model.pendingChangeCount)）") {
                            model.savePendingChanges()
                        }
                        .dectGlassButton(prominent: model.pendingChangeCount > 0, tint: model.pendingChangeCount > 0 ? .orange : nil)
                        .disabled(model.isBusy || model.pendingChangeCount == 0)
                        .help("保存当前选中语言表的全部修改")

                        Button("保存并导表") {
                            guard let project = selectedLanguageProject else { return }
                            let kind = model.selectedWorkbookKind.exportKind
                            model.savePendingChanges { exportAction(project, kind) }
                        }
                        .dectGlassButton(prominent: false)
                        .disabled(model.isBusy || !canExportSelectedWorkbook)
                        .help(selectedExportHelp)

                        Divider().frame(height: 18).opacity(0.45)

                        Button {
                            model.checkTranslationConsistency()
                        } label: {
                            Label(
                                model.isCheckingConsistency ? "正在检查…" : "检查翻译一致性",
                                systemImage: "checkmark.text.page"
                            )
                        }
                        .dectGlassButton(prominent: false)
                        .disabled(model.isBusy || model.consistencyEligibleEntryCount == 0)

                        if model.consistencyCheckedEntryCount > 0 {
                            Button("查看结果（\(model.consistencyIssues.count)）") {
                                model.showsConsistencyResults = true
                            }
                            .dectGlassButton(prominent: false, tint: model.consistencyIssues.isEmpty ? .green : .orange)
                            .disabled(model.isBusy)
                        }
                    }
                    .font(.system(size: 12.5, weight: .medium))
                    .padding(.vertical, 5)
                    .padding(.horizontal, 2)
                }
            }
            .dectSoftScrollEdges(.horizontal)

            if let actionMessage = model.actionMessage {
                Label(actionMessage, systemImage: model.isCheckingConsistency || model.isTranslating || model.isSaving ? "clock" : "checkmark.circle.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(model.isCheckingConsistency || model.isTranslating || model.isSaving ? Color.secondary : Color.green)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if model.isTranslating || model.isCheckingConsistency {
                HStack(spacing: 8) {
                    ProgressView(value: model.operationProgress).frame(maxWidth: .infinity)
                    GlassStatusPill(text: "\(Int(model.operationProgress * 100))%", color: .accentColor)
                    Button("停止") { model.stopOperation() }
                        .dectGlassButton(prominent: false, tint: .red)
                        .controlSize(.small)
                }
            }
            if let errorMessage = model.errorMessage, !model.isLoading {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color.primary.opacity(0.022))
    }

    private var selectedLanguageProject: ExportProject? {
        guard let projectID = model.selectedProjectID else { return nil }
        return projects.first { $0.id == projectID }
    }

    private var canExportSelectedWorkbook: Bool {
        guard let project = selectedLanguageProject else { return false }
        return model.selectedWorkbookKind == .main || ProjectConfigurationResolver.frameworkLayout(in: project) != nil
    }

    private var selectedExportHelp: String {
        if model.selectedWorkbookKind == .main { return "保存后执行当前项目的普通导表脚本" }
        return canExportSelectedWorkbook ? "保存后执行当前项目的 gen_framework.sh"
            : "框架导表需要有效的 gen_framework.sh、luban_framework.conf 和框架数据目录"
    }

    private var entryList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("词条").font(.system(size: 14, weight: .semibold))
                Spacer()
                GlassStatusPill(text: "\(model.filteredEntries.count)")
            }
            .padding([.horizontal, .top], 12)
            .padding(.bottom, 8)

            Picker("筛选词条", selection: $model.entryFilter) {
                ForEach(TranslationEntryFilter.allCases, id: \.self) { filter in Text(filter.rawValue).tag(filter) }
            }.pickerStyle(.segmented).padding(.horizontal, 12).padding(.bottom, 8)
            GlassSearchField(placeholder: "搜索 key 或译文", text: $model.searchText)
                .padding(.horizontal, 12).padding(.bottom, 8)
            Divider().opacity(0.45)
            List(selection: $model.selectedEntryID) {
                ForEach(model.filteredEntries) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.key).font(.system(size: 13.5, weight: .medium))
                        Text(previewText(for: entry))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
                    .tag(entry.id)
                }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .dectSoftScrollEdges(.vertical)
            .overlay {
                if model.isLoading {
                    VStack(spacing: 10) {
                        ProgressView().controlSize(.regular)
                        Text("正在读取语言表…")
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                } else if let errorMessage = model.errorMessage, model.workbook == nil {
                    ContentUnavailableView(
                        "无法读取语言表",
                        systemImage: "exclamationmark.triangle",
                        description: Text(errorMessage)
                    )
                    .padding()
                } else if model.workbook != nil && model.filteredEntries.isEmpty {
                    ContentUnavailableView("未找到匹配词条", systemImage: "magnifyingglass")
                } else if projects.isEmpty {
                    ContentUnavailableView("还没有工程", systemImage: "folder.badge.questionmark")
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .frame(minWidth: 290, idealWidth: 330, maxWidth: 390, maxHeight: .infinity)
    }

    private var entryDetail: some View {
        Group {
            if let workbook = model.workbook, let entry = model.selectedEntry {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Text(entry.key)
                                    .font(.system(size: 18, weight: .semibold))
                                    .textSelection(.enabled)
                                Spacer()
                                GlassStatusPill(text: "第 \(entry.rowIndex) 行 · \(workbook.sheetName)", color: .accentColor)
                            }
                            Text(workbook.fileURL.path)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        .dectGroupedCard(cornerRadius: 12, padding: 14)

                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(workbook.languageColumns) { language in
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(language.displayName).font(.system(size: 13.5, weight: .semibold))
                                        Spacer()
                                        Text(language.code)
                                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 7).padding(.vertical, 2)
                                            .background(.quaternary.opacity(0.65), in: Capsule())
                                    }
                                    TextEditor(text: model.translationBinding(for: entry, languageCode: language.code))
                                        .font(.system(size: 14))
                                        .frame(minHeight: 56)
                                        .padding(4)
                                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                        .overlay {
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                                        }
                                        .disabled(model.isBusy)
                                }
                                .dectGroupedCard(cornerRadius: 11, padding: 12)
                            }
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .dectSoftScrollEdges(.vertical)
            } else if !model.isLoading && model.errorMessage == nil {
                ContentUnavailableView(
                    "选择一个词条",
                    systemImage: "text.book.closed",
                    description: Text("这里会显示 key 及所有语言内容。")
                )
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func previewText(for entry: LocalizationEntry) -> String {
        let localized = model.translation(for: entry, languageCode: "zh-CN").isEmpty
            ? model.translation(for: entry, languageCode: "en")
            : model.translation(for: entry, languageCode: "zh-CN")
        return localized.isEmpty ? "（空翻译）" : localized
    }

}

struct TranslationConsistencyResultsView: View {
    let checkedEntryCount: Int
    let issues: [TranslationConsistencyIssue]
    var onJump: ((TranslationConsistencyIssue) -> Void)? = nil
    var onApply: ((TranslationConsistencyIssue) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            GlassSheetHeader(
                title: "翻译一致性检查",
                subtitle: issues.isEmpty
                    ? "已检查 \(checkedEntryCount) 条词条，AI 未发现明确的翻译偏差。"
                    : "已检查 \(checkedEntryCount) 条词条，以下 \(issues.count) 项建议人工确认。",
                symbol: issues.isEmpty ? "checkmark.seal.fill" : "exclamationmark.bubble.fill",
                tint: issues.isEmpty ? .green : .orange,
                trailing: AnyView(
                    Button("关闭") { dismiss() }
                        .dectGlassButton(prominent: false)
                        .keyboardShortcut(.cancelAction)
                )
            )

            if issues.isEmpty {
                ContentUnavailableView(
                    "未发现明确问题",
                    systemImage: "checkmark.seal",
                    description: Text("此结果是 AI 对语义、占位符和富文本标签的检查，不会自动修改语言表。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(issues) { issue in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(alignment: .center, spacing: 8) {
                                    Text(issue.key).font(.headline)
                                    GlassStatusPill(text: "第 \(issue.rowIndex) 行 · \(issue.targetLanguageName)")
                                    Spacer()
                                    if let onJump {
                                        Button("定位词条") { onJump(issue) }
                                            .controlSize(.small)
                                            .dectGlassButton(prominent: false)
                                    }
                                    if let onApply, let suggestion = issue.suggestion, !suggestion.isEmpty {
                                        Button("一键采纳建议") { onApply(issue) }
                                            .controlSize(.small)
                                            .dectGlassButton(prominent: true)
                                    }
                                }
                                labeledText("原文（\(issue.sourceLanguage)）", issue.sourceText)
                                labeledText("当前译文（\(issue.targetLanguage)）", issue.currentTranslation)
                                labeledText("AI 判断", issue.reason)
                                if let suggestion = issue.suggestion, !suggestion.isEmpty {
                                    labeledText("建议译文", suggestion)
                                }
                            }
                            .dectGroupedCard(cornerRadius: 11, padding: 14)
                            .textSelection(.enabled)
                        }
                    }
                }
                .dectSoftScrollEdges(.vertical)
            }
        }
        .padding(24)
        .frame(minWidth: 760, minHeight: 540)
    }

    private func labeledText(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(value).font(.subheadline)
        }
    }
}

