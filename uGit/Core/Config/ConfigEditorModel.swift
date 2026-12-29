import Foundation
import Observation
import GitKit

/// 本地 git config 编辑器（`<公共 git 目录>/config`，linked worktree 也改主仓库那份）。
///
/// 右侧文本直接改草稿；左侧表单（user.name / user.email / remote）的修改去抖 350ms 后交给 git 改写草稿
/// （`GitClient.editConfig`），两边始终是同一份文本，不再有「应用到草稿」这一步。草稿变化 300ms 后用 git
/// 解析一遍：语法错误立刻在编辑器里显示（能解析出行号就标出那一行），表单也按解析结果刷新——表单自己的
/// 修改还没写进草稿、或者这次的草稿就是表单写出来的，就不回刷，免得吞掉正在输入的字。
/// 保存走 `RepositoryModel.saveConfig`（先把表单写进草稿 → 临时文件 → 校验 → 比对磁盘 → 原子覆盖），失败不动原文件。
@Observable
final class ConfigEditorModel {
    enum Validation: Equatable {
        case pending
        case valid([GitConfigEntry])
        case invalid(String)
    }

    struct Remote: Equatable, Identifiable {
        var name: String
        var url: String
        var id: String { name }
    }

    /// 表单修改写进草稿前的去抖。
    static let formDebounce: Duration = .milliseconds(350)

    private(set) var fileURL: URL?
    /// 打开时（或上次保存后）磁盘上的内容，保存时用来判断有没有被外部改过。
    private(set) var original = Data()
    var text = "" {
        didSet { if text != oldValue { scheduleValidation() } }
    }
    private(set) var hasLoaded = false
    private(set) var loadError: String?
    private(set) var validation: Validation = .pending
    /// 磁盘上的文件在打开后被别的程序改过（保存被拒后置位，界面给「重新载入」）。
    private(set) var externallyModified = false

    /// 左侧表单的当前值。改它走 `updateForm(_:)`。
    private(set) var form = ConfigFormValues()
    /// 表单写进草稿失败的原因（草稿有语法错误、远端名不合法等）。
    private(set) var formError: String?
    /// 表单有还没写进草稿的修改（去抖中或 git 正在改写）。
    private(set) var hasPendingFormEdits = false
    /// 不在这个仓库里设置时实际生效的值（系统级 + 用户级，`git config --get`）：表单占位里显示。
    private(set) var inherited: [String: String] = [:]

    @ObservationIgnored private var validationTask: Task<Void, Never>?
    @ObservationIgnored private var client: GitClient?
    @ObservationIgnored private var formDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var formApplyTask: Task<Void, Never>?
    /// 表单最近一次写出的草稿：草稿还是它时，解析结果不回刷表单（表单可能已经又改了）。
    @ObservationIgnored private var formWrittenText: String?
    /// 重新载入 / 撤销修改时递增：之前在跑的表单写入作废。
    @ObservationIgnored private var formGeneration = 0
    @ObservationIgnored private var formWritesInFlight = 0
    /// 表单的修改因为草稿有语法错误没写进去：草稿修好后自动补写。
    @ObservationIgnored private var formBlocked = false

    var originalText: String { String(decoding: original, as: UTF8.self) }
    var isDirty: Bool { hasLoaded && text != originalText }
    /// 有没有没保存的东西：草稿和磁盘不同，或表单的修改还没写进草稿。
    var hasUnsavedChanges: Bool { isDirty || hasPendingFormEdits }

    /// 最近一次解析成功的项（草稿有语法错误时保留上一次的，表单不闪空）。
    private(set) var entries: [GitConfigEntry] = []

    func value(_ key: String) -> String? {
        ConfigFormValues.value(key, in: entries)
    }

    var remotes: [Remote] { ConfigFormValues.remotes(in: entries) }

    /// 校验失败时 git 报的出错行（从 1 数）。
    var errorLine: Int? {
        guard case .invalid(let message) = validation else { return nil }
        return ConfigValidationMessage.line(in: message, lineCount: ConfigSyntax.lineStarts(in: text as NSString).count)
    }

    // MARK: - 读

    /// 读磁盘上的配置。草稿有未保存的修改时不覆盖（除非 `force`）。每次都重读生效的全局值。
    func load(layout: GitRepositoryLayout?, client: GitClient, force: Bool = false) {
        self.client = client
        refreshInherited(client: client)
        guard let layout else {
            loadError = String(localized: "尚未读取到仓库的 git 目录，请稍后重试。")
            return
        }
        if hasUnsavedChanges && !force { return }
        let url = GitClient.localConfigURL(for: layout)
        do {
            let data = try client.readConfigFile(url)
            discardFormEdits()
            fileURL = url
            original = data
            text = String(decoding: data, as: UTF8.self)
            loadError = nil
            externallyModified = false
            hasLoaded = true
            scheduleValidation(delay: .zero)
        } catch {
            loadError = GitErrorPresentation.message(for: error)
            hasLoaded = true
        }
    }

    /// 保存成功后：草稿就是新的磁盘内容。
    func didSave(_ text: String) {
        original = Data(text.utf8)
        // 仓库级 `user.*` 可能改了：提交框的提交者头像据此重读。
        NotificationCenter.default.post(name: .gitIdentityDidChange, object: nil)
        externallyModified = false
    }

    func markExternallyModified() {
        externallyModified = true
    }

    /// 撤销修改：草稿回到磁盘上的内容，表单没写进草稿的修改一并丢掉。
    func revert() {
        discardFormEdits()
        text = originalText
        scheduleValidation(delay: .zero)
    }

    private func refreshInherited(client: GitClient) {
        Task { [weak self] in
            let values = await Self.readInherited(client: client)
            self?.inherited = values
        }
    }

    @concurrent
    private static func readInherited(client: GitClient) async -> [String: String] {
        var values: [String: String] = [:]
        for key in ["user.name", "user.email"] {
            if let value = try? await client.configValue(key, scope: nil, in: nil), !value.isEmpty { values[key] = value }
        }
        return values
    }

    // MARK: - 校验

    private func scheduleValidation(delay: Duration = .milliseconds(300)) {
        guard let client, let directory = fileURL?.deletingLastPathComponent() else { return }
        validationTask?.cancel()
        let draft = text
        validation = .pending
        validationTask = Task { [weak self] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            let result: Validation
            do {
                result = .valid(try await Self.parse(draft, client: client, directory: directory))
            } catch let error as GitConfigSaveError {
                if case .invalid(let message) = error { result = .invalid(message) } else { return }
            } catch {
                result = .invalid(GitErrorPresentation.message(for: error))
            }
            guard let self, !Task.isCancelled, self.text == draft else { return }
            self.validation = result
            if case .valid(let entries) = result { self.didParse(entries) }
        }
    }

    /// 草稿解析成功：表单没有自己的修改、草稿也不是表单刚写出来的，就按草稿刷新表单。
    private func didParse(_ entries: [GitConfigEntry]) {
        self.entries = entries
        if formBlocked {
            // 草稿修好了：把之前被语法错误挡住的表单修改写进去。
            formBlocked = false
            formError = nil
            startFormWrite()
            return
        }
        guard !hasPendingFormEdits, text != formWrittenText else { return }
        let refreshed = ConfigFormValues(entries: entries, reusing: form)
        if refreshed != form { form = refreshed }
        formError = nil
    }

    /// 等当前草稿校验完（保存前、测试用）。等的过程中草稿又变了就接着等新的那次。
    func waitForValidation() async {
        while let task = validationTask {
            await task.value
            if validationTask == task { break }
        }
    }

    @concurrent
    private static func parse(_ text: String, client: GitClient, directory: URL) async throws -> [GitConfigEntry] {
        try await client.parseConfig(text, near: directory)
    }

    // MARK: - 表单

    /// 改表单（界面绑定走这里）。改动去抖后由 git 写进草稿。
    func updateForm(_ change: (inout ConfigFormValues) -> Void) {
        var next = form
        change(&next)
        guard next != form else { return }
        form = next
        formError = nil
        hasPendingFormEdits = true
        formDebounceTask?.cancel()
        formDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: Self.formDebounce)
            guard !Task.isCancelled, let self else { return }
            self.formDebounceTask = nil
            self.startFormWrite()
        }
    }

    /// 立刻把表单还没写进草稿的修改写进去，并等草稿重新解析完（保存前、测试用）。
    func flushForm() async {
        if formDebounceTask != nil {
            formDebounceTask?.cancel()
            formDebounceTask = nil
            startFormWrite()
        }
        while let task = formApplyTask {
            await task.value
            if formApplyTask == task { break }
        }
        await waitForValidation()
    }

    /// 排一次写入（前一次还在跑就排在它后面，git 不会同时改同一份草稿）。
    private func startFormWrite() {
        let previous = formApplyTask
        let generation = formGeneration
        formWritesInFlight += 1
        hasPendingFormEdits = true
        formApplyTask = Task { [weak self] in
            await previous?.value
            await self?.writeForm(generation: generation)
            guard let self, generation == self.formGeneration else { return }
            self.formWritesInFlight -= 1
            self.hasPendingFormEdits = self.formDebounceTask != nil || self.formWritesInFlight > 0 || self.formBlocked
        }
    }

    private func writeForm(generation: Int) async {
        await waitForValidation()
        guard generation == formGeneration, let client, let directory = fileURL?.deletingLastPathComponent() else { return }
        let snapshot = form
        let entries: [GitConfigEntry]
        switch validation {
        case .valid(let parsed): entries = parsed
        case .invalid(let message):
            formBlocked = true
            formError = String(localized: "配置文本有语法错误，表单的修改暂未写入草稿；在右侧修正后会自动写入：\(message)")
            return
        case .pending: return
        }
        let edits = snapshot.edits(against: entries)
        guard !edits.isEmpty else { return }
        let draft = text
        let rewritten: String
        do {
            rewritten = try await Self.edit(draft, edits: edits, client: client, directory: directory)
        } catch {
            if generation == formGeneration { formError = Self.formMessage(for: error) }
            return
        }
        // 写的过程中草稿被手改了 / 撤销了：这次作废，表单的修改按新草稿再算一次。
        guard generation == formGeneration else { return }
        guard text == draft else {
            startFormWrite()
            return
        }
        // 写的过程中用户又改了表单的话，那次修改自己的去抖会再排一次写入。
        formWrittenText = rewritten
        form = form.markingApplied(snapshot)
        text = rewritten
        scheduleValidation(delay: .zero)
    }

    private func discardFormEdits() {
        formGeneration += 1
        formDebounceTask?.cancel()
        formDebounceTask = nil
        formWritesInFlight = 0
        formBlocked = false
        formWrittenText = nil
        formError = nil
        hasPendingFormEdits = false
    }

    private static func formMessage(for error: Error) -> String {
        if case GitConfigSaveError.invalid(let message) = error {
            return String(localized: "git 拒绝了表单的修改：\(message)")
        }
        return GitErrorPresentation.message(for: error)
    }

    /// 直接让 git 按 `edits` 改写草稿（不经表单）。草稿本身有语法错误时 git 拒绝，返回错误文案。
    func apply(_ edits: [GitConfigEdit]) async -> String? {
        guard let client, let directory = fileURL?.deletingLastPathComponent() else { return nil }
        do {
            text = try await Self.edit(text, edits: edits, client: client, directory: directory)
            scheduleValidation(delay: .zero)
            return nil
        } catch GitConfigSaveError.invalid(let message) {
            return String(localized: "配置文本有语法错误，请先在文本视图中修正：\(message)")
        } catch {
            return GitErrorPresentation.message(for: error)
        }
    }

    @concurrent
    private static func edit(_ text: String, edits: [GitConfigEdit], client: GitClient, directory: URL) async throws -> String {
        try await client.editConfig(text, edits: edits, near: directory)
    }

    func reset() {
        validationTask?.cancel()
        discardFormEdits()
        fileURL = nil
        original = Data()
        text = ""
        entries = []
        form = ConfigFormValues()
        hasLoaded = false
        loadError = nil
        validation = .pending
        externallyModified = false
    }
}
