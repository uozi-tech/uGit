import Foundation
import Observation
import OSLog
import GitKit

/// 一块 diff 区的加载状态。
enum DiffState {
    case idle
    case loading
    case loaded(DiffContent)
    case failed(String)
}

/// 管理一块 diff 区的加载：后来者优先（新请求取消旧的，取消会终止 git 进程）。
///
/// 同一请求重新加载（比如文件监听触发刷新、换了空白模式）时保留旧内容，只在完成后替换，不闪空白；
/// 已展开的上下文按新侧行号保留，重载时一并补读。
@Observable
final class DiffSlot {
    private(set) var state: DiffState = .idle
    private(set) var request: DiffLoader.Request?
    /// 加载中（含「保留旧内容的后台重载」）。
    private(set) var isLoading = false
    /// 正在补读文件 / 重排版（展开上下文）。
    private(set) var isExpanding = false
    /// 这块 diff 区用的空白模式（来自 `DiffPreferences.whitespace`，`DiffContentView` 同步）。
    private(set) var whitespace: GitDiffWhitespace
    /// SVG 这类既能看文本也能看图的文件，当前按图片看。换文件时复位。
    private(set) var prefersImage = false
    /// 制表符宽度（来自 `DiffPreferences.tabWidth`，`DiffContentView` 同步）。
    private(set) var tabWidth: Int

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var expandTask: Task<Void, Never>?
    /// 读新旧全文、升级语法状态表（首次加载显示后在后台跑）。
    @ObservationIgnored private var syntaxTask: Task<Void, Never>?
    @ObservationIgnored private var relayoutTask: Task<Void, Never>?
    @ObservationIgnored private let preferences: DiffPreferences
    @ObservationIgnored private var token = 0
    /// 最近一次加载用的客户端（展开上下文、切空白模式要再跑 git）。
    @ObservationIgnored private var client: GitClient?
    private static let log = Logger(subsystem: "com.uozi.uGit", category: "diff")

    init(preferences: DiffPreferences = .shared) {
        self.preferences = preferences
        whitespace = preferences.whitespace
        tabWidth = preferences.tabWidth
    }

    private func cancelTasks() {
        task?.cancel()
        expandTask?.cancel()
        syntaxTask?.cancel()
        relayoutTask?.cancel()
    }

    func load(_ newRequest: DiffLoader.Request, client: GitClient) {
        var request = newRequest
        let isReload = self.request.map { Self.sameTarget($0, request) } ?? false
        // 用户已经点过「仍然显示」的大文件，刷新时不要又退回占位。
        if isReload, self.request?.force == true { request.force = true }
        if !isReload { prefersImage = false }
        request.whitespace = whitespace
        request.preferImage = prefersImage
        request.tabWidth = tabWidth
        // 同一文件重载时保留已展开的行。
        let revealed = isReload ? (state.textLayout?.revealed ?? IndexSet()) : IndexSet()
        self.request = request
        self.client = client
        cancelTasks()
        isExpanding = false
        token += 1
        let current = token
        isLoading = true
        if !isReload {
            state = .loading
        }
        let readsBlobs = preferences.syntaxHighlighting
        task = Task { [weak self] in
            let result: DiffState
            do {
                var content = try await DiffLoader.load(request, client: client, revealed: revealed)
                // 重载时旧内容还在屏上：等全文的语法状态一起换，免得跨行注释先按 hunk 退路上色再变回来。
                if isReload, readsBlobs {
                    content = await DiffLoader.withBlobSyntax(content, request: request, client: client)
                }
                result = .loaded(content)
            } catch is CancellationError {
                return
            } catch {
                result = .failed(GitErrorPresentation.message(for: error))
            }
            guard let self, self.token == current else { return }
            self.state = result
            self.isLoading = false
            if !isReload, readsBlobs, case .loaded(let content) = result { self.upgradeSyntax(content, request: request, client: client) }
        }
    }

    /// 首次加载显示之后，后台读新旧全文推语法状态，读完换进当前版式（id 不变，正文只清行缓存重画）。
    private func upgradeSyntax(_ content: DiffContent, request: DiffLoader.Request, client: GitClient) {
        guard case .text(let layout) = content, DiffSyntaxStates.wantsBlobs(layout.file) else { return }
        let current = token
        syntaxTask = Task { [weak self] in
            guard case .text(let upgraded) = await DiffLoader.withBlobSyntax(content, request: request, client: client),
                  let syntax = upgraded.syntax, syntax.usesOldBlob || syntax.usesNewBlob,
                  let self, !Task.isCancelled, self.token == current,
                  case .loaded(.text(let latest)) = self.state
            else { return }
            self.state = .loaded(.text(latest.withSyntax(syntax)))
        }
    }

    /// 换制表符宽度：已显示的文本 diff 在后台重排版（不重跑 git），之后的加载按新宽度。
    func setTabWidth(_ width: Int) {
        guard width != tabWidth else { return }
        tabWidth = width
        request?.tabWidth = width
        guard case .loaded(.text(let layout)) = state else { return }
        var options = layout.options
        options.tabWidth = width
        let current = token
        relayoutTask?.cancel()
        relayoutTask = Task { [weak self] in
            let relaid = await DiffLoader.relayout(layout, options: options)
            guard let self, !Task.isCancelled, self.token == current,
                  case .loaded(.text(let latest)) = self.state, latest.id == layout.id
            else { return }
            self.state = .loaded(.text(relaid.withSyntax(latest.syntax)))
        }
    }

    /// 「文件过大，仍然显示」。
    func forceLoad(client: GitClient) {
        guard var request else { return }
        request.force = true
        load(request, client: client)
    }

    /// 换空白模式：有请求就按新模式重跑（保留旧内容直到新结果出来）。
    func setWhitespace(_ mode: GitDiffWhitespace) {
        guard mode != whitespace else { return }
        whitespace = mode
        if let request, let client { load(request, client: client) }
    }

    /// SVG：在文本 / 图片之间切换。
    func setPrefersImage(_ value: Bool) {
        guard value != prefersImage else { return }
        prefersImage = value
        if let request, let client { load(request, client: client) }
    }

    /// 点折叠行：补读新侧全文（第一次）→ 算出要露出的行 → 后台重排版。期间若换了文件或重载，结果作废。
    func expand(_ action: DiffExpandAction) {
        guard case .loaded(.text(let layout)) = state, layout.options.expandable,
              let request, let client
        else { return }
        expandTask?.cancel()
        let current = token
        isExpanding = true
        expandTask = Task { [weak self] in
            var source = layout.source
            if source == nil {
                source = try? await DiffBlobSource.newSideLines(for: request, file: layout.file, client: client)
            }
            // 被取消 = 新的展开或重载接手了（转圈归它管）；没被取消却作废了（如改制表符宽度换了版式），要自己收起转圈。
            guard let self, !Task.isCancelled else { return }
            guard self.token == current, case .loaded(.text(let shown)) = self.state, shown.id == layout.id else {
                self.isExpanding = false
                return
            }
            guard let source else {
                Self.log.error("展开上下文：读不到 \(layout.file.path, privacy: .public) 的新侧内容")
                self.isExpanding = false
                return
            }
            var revealed = layout.revealed
            if let range = action.revealedLines(in: layout, sourceLineCount: source.count) {
                revealed.insert(integersIn: range)
            }
            let expanded = await DiffLoader.relayout(layout, source: source, revealed: revealed)
            guard !Task.isCancelled else { return }
            guard self.token == current, case .loaded(.text(let latest)) = self.state, latest.id == layout.id else {
                self.isExpanding = false
                return
            }
            // 期间语法状态表可能已经升级（版式 id 不变），用最新的。
            self.state = .loaded(.text(expanded.withSyntax(latest.syntax)))
            self.isExpanding = false
        }
    }

    /// 同一个文件 / 目标的重载（忽略 force / 空白 / 图片标记）。
    private static func sameTarget(_ lhs: DiffLoader.Request, _ rhs: DiffLoader.Request) -> Bool {
        lhs.repository == rhs.repository && lhs.target == rhs.target && lhs.paths == rhs.paths
    }

    /// 直接显示已经算好的内容（储藏页一次读出整个 stash 的 diff，不再逐文件跑 git）。
    func show(_ content: DiffContent) {
        cancelTasks()
        token += 1
        task = nil
        request = nil
        state = .loaded(content)
        isLoading = false
        isExpanding = false
        prefersImage = false
    }

    /// 已经解析好的单文件 diff（储藏页一次读出整个 stash），先跑一遍 classifier（子模块 / LFS / 图片）再显示；
    /// 都不认识就按默认的文本 / 占位处理。`context` 给 classifier 读两侧文件用。
    func show(_ file: GitFileDiff, classifyingWith context: DiffClassifierContext) {
        show(.empty)
        state = .loading
        isLoading = true
        let current = token
        task = Task { [weak self] in
            let special = try? await DiffLoader.classify(file, context: context)
            guard let self, !Task.isCancelled, self.token == current else { return }
            let content = special ?? DiffLoader.content(for: file, options: DiffLayout.Options(tabWidth: self.tabWidth))
            self.state = .loaded(content)
            self.isLoading = false
            if self.preferences.syntaxHighlighting { self.upgradeSyntax(content, request: context.request, client: context.client) }
        }
    }

    func clear() {
        cancelTasks()
        token += 1
        task = nil
        request = nil
        state = .idle
        isLoading = false
        isExpanding = false
        prefersImage = false
    }
}

extension DiffState {
    /// 已加载的文本版式。
    var textLayout: DiffLayout? {
        if case .loaded(let content) = self { return content.textLayout }
        return nil
    }
}
