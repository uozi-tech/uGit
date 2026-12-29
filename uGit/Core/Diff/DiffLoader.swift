import Foundation
import GitKit

/// diff 区要显示的内容。文本 diff 带着已构建好的版式；其余情形各有占位文案。
///
/// **非文本内容的扩展点**：新的内容类型（子模块、LFS 指针……）在加载时由 `DiffContentClassifier`
/// 识别（加进 `DiffLoader.classifiers`），渲染核心（`DiffDocumentView`）不用改：
/// - 只需要一段说明 + 图标的，返回 `.placeholder(DiffPlaceholder)`，界面不用动；
/// - 要专门界面的，加一个 case，再在 `DiffContentView.loaded(_:)` 里加一个分支（`switch` 是穷尽的，
///   漏了编译不过）。`.image` 与 `.submodule` 就是这么接进来的（LFS 指针只要说明，走 `.placeholder`）。
nonisolated enum DiffContent: Sendable {
    case text(DiffLayout)
    /// 图片：新旧两侧的位图（已降采样）与尺寸、字节数。
    case image(DiffImagePair)
    /// 子模块指向的提交变了（旧 → 新、dirty）；界面上有「打开子模块」「更新到记录的提交」。
    case submodule(GitSubmoduleChange)
    case binary
    /// 超过阈值，先不渲染；用户点「仍然显示」后带 `force` 重新加载。
    case tooLarge(bytes: Int, lines: Int)
    case modeChanged(old: String, new: String)
    /// 重命名 / 复制且内容没变。
    case renamed(from: String, to: String)
    /// 没有文本改动（空文件新增等）。
    case empty
    /// 通用的非文本占位：图标 + 标题 + 说明（给 classifier 用，不用改界面）。
    case placeholder(DiffPlaceholder)

    /// 文本 diff 的版式；其他内容为 `nil`。
    var textLayout: DiffLayout? {
        if case .text(let layout) = self { return layout }
        return nil
    }
}

/// 非文本内容的通用占位（见 `DiffContent.placeholder`）。
nonisolated struct DiffPlaceholder: Sendable, Equatable {
    /// SF Symbol 名。
    var systemImage: String
    var title: String
    /// 补充说明（可多行，可空）。
    var detail: String = ""
    /// 可选中复制的等宽信息（如子模块的提交 sha、LFS 的 oid / size），逐行显示。
    var monospacedLines: [String] = []
}

/// 加载时识别特殊内容的扩展点：拿到解析好的单文件 diff（以及能读文件内容的上下文），能处理就返回
/// 要显示的内容，不认识就返回 `nil` 交给下一个 / 默认的文本处理。按 `DiffLoader.classifiers` 的顺序跑，
/// 都在后台执行。
nonisolated protocol DiffContentClassifier: Sendable {
    func content(for file: GitFileDiff, context: DiffClassifierContext) async throws -> DiffContent?
}

/// classifier 能用的上下文：这次请求（仓库、比较对象、路径）与 git 客户端（读 blob 用
/// `DiffBlobSource.sides(for:file:)` + `DiffBlobSource.read`）。
nonisolated struct DiffClassifierContext: Sendable {
    var request: DiffLoader.Request
    var client: GitClient
}

/// 跑 diff → 判断大小 → 解析 → 识别特殊内容 → 构建版式。整个过程在后台执行。
nonisolated enum DiffLoader {
    /// 原始补丁超过 5 MB 或 20 万行时先不渲染。
    static let maxBytes = 5 * 1024 * 1024
    static let maxLines = 200_000
    /// 首次加载时为确定文件末尾而预读新侧全文的上限（同语法状态读全文的上限）。
    static let trailingProbeMaxBytes = DiffSyntaxStates.maxBlobBytes

    /// 特殊内容识别器（顺序即优先级）：子模块、LFS 指针（要排在图片前面，见 `DiffLFSClassifier`）、图片。
    static let classifiers: [any DiffContentClassifier] = [DiffSubmoduleClassifier(), DiffLFSClassifier(), DiffImageClassifier()]

    struct Request: Sendable, Equatable {
        var repository: URL
        var target: GitDiffTarget
        var paths: [String]
        var force = false
        /// 空白处理（偏好里的「忽略空白」，由 `DiffSlot` 填）。
        var whitespace: GitDiffWhitespace = .none
        /// 能当图片也能当文本看的文件（SVG）这次按图片看。
        var preferImage = false
        /// 制表符宽度（偏好里的「制表符宽度」，由 `DiffSlot` 填）。
        var tabWidth = DiffLayout.tabWidth
    }

    /// `revealed`：要保留展开的新侧行号（同一文件重载时沿用），非空时顺带补读新侧全文。
    @concurrent
    static func load(_ request: Request, client: GitClient, revealed: IndexSet = IndexSet()) async throws -> DiffContent {
        let data = try await client.rawDiff(in: request.repository, target: request.target, paths: request.paths,
                                            whitespace: request.whitespace)
        try Task.checkCancellation()
        if !request.force, let tooLarge = tooLarge(data) { return tooLarge }
        let files = try GitDiffParser.parse(data)
        guard let file = files.first else { return .empty }
        if let special = try await classify(file, context: DiffClassifierContext(request: request, client: client)) {
            return special
        }
        let content = content(for: file, options: options(for: request, file: file))
        guard case .text(let layout) = content, layout.options.expandable else { return content }
        if !revealed.isEmpty {
            guard let source = try await DiffBlobSource.newSideLines(for: request, file: file, client: client) else { return content }
            return .text(layout.expanded(source: source, revealed: revealed))
        }
        // 最后一个 hunk 之后的行数要读过全文才知道：新侧不大就顺手读进来，首次显示就不会在其实已到文件末尾时
        // 还画「⋯ 后面还有内容 / 展开」（展开时也不用再读一次）。大文件照旧等展开时再读。
        guard layout.hasUnknownTrailingGap,
              let source = try await DiffBlobSource.newSideLines(for: request, file: file, client: client,
                                                                 maxBytes: trailingProbeMaxBytes)
        else { return content }
        return .text(layout.expanded(source: source, revealed: revealed))
    }

    /// 按 `classifiers` 的顺序认特殊内容；都不认识为 `nil`（交给默认的文本处理）。
    /// 储藏页一次读出整个 stash 的 diff，逐文件显示时也跑这一步（`DiffSlot.show(_:classifyingWith:)`）。
    static func classify(_ file: GitFileDiff, context: DiffClassifierContext) async throws -> DiffContent? {
        for classifier in classifiers {
            if let content = try await classifier.content(for: file, context: context) { return content }
            try Task.checkCancellation()
        }
        return nil
    }

    /// 版式选项：工作区 / 暂存区 / 提交 / 比较的改动文件能展开上下文（新增、删除、未跟踪的整份文件都在 diff
    /// 里，没什么可展开）；空白模式随请求。
    static func options(for request: Request, file: GitFileDiff) -> DiffLayout.Options {
        var options = DiffLayout.Options(whitespace: request.whitespace, tabWidth: request.tabWidth)
        switch (request.target, file.change) {
        case (.untracked, _), (_, .added), (_, .deleted):
            options.expandable = false
        default:
            // 还要知道新侧从哪读（读不到新侧的不给展开）。
            options.expandable = !file.hunks.isEmpty && DiffBlobSource.sides(for: request.target, file: file).new != nil
        }
        return options
    }

    /// 拆出来便于单测：给定原始补丁字节，得出要显示什么（不跑 classifier、不展开）。
    static func content(for data: Data, force: Bool) throws -> DiffContent {
        if !force, let tooLarge = tooLarge(data) { return tooLarge }
        let files = try GitDiffParser.parse(data)
        guard let file = files.first else { return .empty }
        return content(for: file)
    }

    private static func tooLarge(_ data: Data) -> DiffContent? {
        let lines = lineCount(data)
        return data.count > maxBytes || lines > maxLines ? .tooLarge(bytes: data.count, lines: lines) : nil
    }

    /// 文本 diff 顺带按 hunk 内连续行推好语法行首状态（`DiffSyntaxStates.fromHunks`，线性一遍、在后台）；
    /// 整份文件的状态表由 `DiffSlot` 之后再读全文升级。
    static func content(for file: GitFileDiff, options: DiffLayout.Options = DiffLayout.Options()) -> DiffContent {
        if file.isBinary { return .binary }
        if !file.hunks.isEmpty {
            let syntax = DiffSyntaxStates.fromHunks(file, language: DiffSyntaxLanguage.forPath(file.path))
            return .text(DiffLayout(file: file, options: options, syntax: syntax))
        }
        switch file.change {
        case .modeChanged:
            return .modeChanged(old: file.oldMode ?? "", new: file.newMode ?? "")
        case .renamed, .copied:
            return .renamed(from: file.oldPath ?? "", to: file.newPath ?? "")
        default:
            if let old = file.oldMode, let new = file.newMode, old != new {
                return .modeChanged(old: old, new: new)
            }
            return .empty
        }
    }

    static func lineCount(_ data: Data) -> Int {
        data.withUnsafeBytes { buffer in
            var count = 0
            for byte in buffer where byte == 0x0A { count += 1 }
            return count
        }
    }

    /// 在后台按新的展开行重新排版（10 万行的版式不在主线程上建）。
    @concurrent
    static func relayout(_ layout: DiffLayout, source: DiffSourceLines?, revealed: IndexSet) async -> DiffLayout {
        layout.expanded(source: source, revealed: revealed)
    }

    /// 在后台按新的选项（制表符宽度）重新排版。
    @concurrent
    static func relayout(_ layout: DiffLayout, options: DiffLayout.Options) async -> DiffLayout {
        layout.relaid(options: options)
    }
}

/// diff 某一侧的文件内容从哪读。
nonisolated enum DiffBlobSource: Sendable, Equatable {
    /// 暂存区（`:<path>`）。
    case index(String)
    /// 某个版本（`<rev>:<path>`）。
    case revision(String, String)
    /// 工作区里的文件（磁盘）。
    case workingTree(String)
    /// 两个修订的合并基础里的版本（三点比较的旧侧：`merge-base <base> <head>` 算出来再读 `<那个提交>:<path>`）；
    /// 没有共同祖先时读不到。
    case mergeBase(String, String, String)

    /// 读文件内容的上限：超过就当读不到（图片 diff 显示占位，展开上下文不可用）。
    static let maxBytes = 64 * 1024 * 1024

    /// 比较对象的旧 / 新两侧：
    /// - 工作区：旧 = 暂存区，新 = 磁盘；
    /// - 暂存区：旧 = HEAD，新 = 暂存区；
    /// - 提交：旧 = 第一个父提交（`<sha>^`，根提交读不到即为空），新 = 该提交；
    /// - 未跟踪：只有新 = 磁盘；
    /// - 比较（历史页多选）：新 = head；两点（含「所选改动」的 `旧^` / 空树起点）旧 = base，三点旧 = 两者的
    ///   合并基础（读的时候才算 `merge-base`，见 `mergeBase`）。
    /// 新增文件没有旧侧、删除文件没有新侧；重命名时旧侧用旧路径。
    static func sides(for target: GitDiffTarget, file: GitFileDiff) -> (old: DiffBlobSource?, new: DiffBlobSource?) {
        let old = file.oldPath
        let new = file.newPath
        switch target {
        case .workingTree:
            return (old.map { .index($0) }, new.map { .workingTree($0) })
        case .staged:
            return (old.map { .revision("HEAD", $0) }, new.map { .index($0) })
        case .commit(let sha):
            return (old.map { .revision("\(sha)^", $0) }, new.map { .revision(sha, $0) })
        case .untracked(let path):
            return (nil, .workingTree(new ?? path))
        case .compare(let base, let head, let threeDot):
            let oldSide: DiffBlobSource? = old.map { threeDot ? .mergeBase(base, head, $0) : .revision(base, $0) }
            return (oldSide, new.map { .revision(head, $0) })
        }
    }

    /// 字节数（不读内容）；对象 / 文件不存在为 `nil`。三点比较的旧侧要先算合并基础，这里不支持，为 `nil`。
    func byteCount(repository: URL, client: GitClient) async throws -> Int? {
        switch self {
        case .index(let path):
            return try await client.blobSize(in: repository, revision: nil, path: path)
        case .revision(let revision, let path):
            return try await client.blobSize(in: repository, revision: revision, path: path)
        case .mergeBase:
            return nil
        case .workingTree(let path):
            return (try? FileManager.default.attributesOfItem(atPath: repository.appendingPathComponent(path).path))?[.size] as? Int
        }
    }

    /// 读出字节；对象 / 文件不存在或超过上限为 `nil`。
    func read(repository: URL, client: GitClient) async throws -> Data? {
        switch self {
        case .index(let path):
            return try await client.blob(in: repository, revision: nil, path: path).flatMap(Self.capped)
        case .revision(let revision, let path):
            return try await client.blob(in: repository, revision: revision, path: path).flatMap(Self.capped)
        case .mergeBase(let base, let head, let path):
            guard let revision = try await client.mergeBase(base, head, in: repository) else { return nil }
            return try await client.blob(in: repository, revision: revision, path: path).flatMap(Self.capped)
        case .workingTree(let path):
            let url = repository.appendingPathComponent(path)
            guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
                  size <= Self.maxBytes
            else { return nil }
            return try? Data(contentsOf: url)
        }
    }

    private static func capped(_ data: Data) -> Data? {
        data.count <= maxBytes ? data : nil
    }

    /// 展开上下文用的新侧全文；读不到为 `nil`。在后台读、切行。
    @concurrent
    /// `maxBytes`：先查大小，超过就不读（返回 `nil`）。
    static func newSideLines(for request: DiffLoader.Request, file: GitFileDiff, client: GitClient,
                             maxBytes: Int? = nil) async throws -> DiffSourceLines? {
        guard let source = sides(for: request.target, file: file).new else { return nil }
        if let maxBytes {
            guard let size = try await source.byteCount(repository: request.repository, client: client), size <= maxBytes else { return nil }
        }
        guard let data = try await source.read(repository: request.repository, client: client) else { return nil }
        return DiffSourceLines(data: data)
    }
}
