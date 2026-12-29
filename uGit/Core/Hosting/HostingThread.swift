import Foundation
import HostingKit
import Observation

/// 一次读取的状态（评论、候选人等）。
enum HostingLoadState: Equatable {
    case idle
    case loading
    case loaded
    case failed(String)
}

/// 有对话、能改标题正文的托管条目：PR 与 Issue。
protocol HostingThreadSubject: Equatable {
    var number: Int { get }
    var title: String { get }
    var body: String { get set }
    var author: HostingUser? { get }
    var htmlURL: URL? { get }
}

extension HostingPullRequest: HostingThreadSubject {}
extension HostingIssue: HostingThreadSubject {}

/// 条目与平台之间的三步：重读、改标题 / 正文（nil 的不发）、读对话。PR 与 Issue 各给一份。
struct HostingThreadSource<Subject: HostingThreadSubject> {
    var fetch: @MainActor (any HostingClient, _ owner: String, _ name: String, _ number: Int) async throws -> Subject
    var update: @MainActor (any HostingClient, _ owner: String, _ name: String, _ number: Int, _ title: String?, _ body: String?) async throws -> Subject
    var comments: @MainActor (any HostingClient, _ owner: String, _ name: String, _ number: Int) async throws -> [HostingComment]
}

/// PR / Issue 详情里两边一样的那部分：对话、按号存的回复草稿与发送、正文任务勾选框写回、编辑标题正文、编辑权限。
///
/// 归详情模型所有（`PullRequestDetailModel.thread` / `IssueDetailModel.thread`）。条目本身由所属模型拿着：
/// `current` 读详情栏显示的那份，`replace` 交回平台上的新版本。
@Observable
final class HostingThread<Subject: HostingThreadSubject> {
    @ObservationIgnored weak var host: RepositoryHostingModel?
    @ObservationIgnored private let source: HostingThreadSource<Subject>
    @ObservationIgnored var current: () -> Subject? = { nil }
    @ObservationIgnored var replace: (Subject) -> Void = { _ in }
    /// 评论发出去之后（Issue 用来给评论数加一）。
    @ObservationIgnored var onCommentPosted: () -> Void = {}

    /// 正在显示的条目号。
    private(set) var number: Int?
    private(set) var comments: [HostingComment] = []
    private(set) var commentsLoad: HostingLoadState = .idle
    private(set) var isPosting = false
    private(set) var postError: String?
    /// 正在把勾选框的改动写回平台（这期间别的勾选框先不让点）。
    private(set) var isSavingTask = false
    /// 勾选没写回去的原因（含「正文已被别人改过」）。
    private(set) var taskError: String?
    /// 编辑标题 / 描述的对话框；nil 时不显示。
    var editDraft: HostingEditDraft<Subject>?
    private(set) var isSavingEdit = false
    private(set) var editError: String?

    /// 每个条目一份回复草稿：切走再回来还在（不丢输入）。
    private var drafts: [Int: String] = [:]
    /// 读过的对话（按条目号，最近用过的在后）：切回来先显示它，后台再重读。网络慢（GitHub 往返一两秒）时点回看过的
    /// 条目不用再等。只留最近 `commentsCacheLimit` 个。
    @ObservationIgnored private var commentsCache: [Int: [HostingComment]] = [:]
    @ObservationIgnored private var commentsCacheOrder: [Int] = []
    private static var commentsCacheLimit: Int { 40 }
    @ObservationIgnored private var commentsTask: Task<Void, Never>?

    init(source: HostingThreadSource<Subject>) {
        self.source = source
    }

    // MARK: - 切换 / 读取

    /// 换了条目（或没有选中）：清掉上一个的对话、错误和编辑框，读新的对话。
    /// - `commentsKnownEmpty`：刚新建的条目，一定没有评论，不读。
    /// - `commentCount`：列表接口给的评论数。为 0 时先当作没有评论直接显示（不转圈），后台照样读一次核对；
    ///   读过的条目也先显示上次读到的，后台重读后再换。
    func show(_ number: Int?, commentsKnownEmpty: Bool = false, commentCount: Int? = nil) {
        guard number != self.number else { return }
        self.number = number
        postError = nil
        uploadFailure = nil
        taskError = nil
        editDraft = nil
        editError = nil
        commentsTask?.cancel()
        if commentsKnownEmpty {
            comments = []
            commentsLoad = .loaded
            return
        }
        if let number, let cached = commentsCache[number] {
            comments = cached
            commentsLoad = .loaded
        } else if commentCount == 0 {
            comments = []
            commentsLoad = .loaded
        } else {
            comments = []
            commentsLoad = .idle
        }
        guard number != nil else { return }
        // 已经先显示了（缓存 / 评论数为 0）：后台核对失败就保留显示的，不换成报错。
        reloadComments(silently: commentsLoad == .loaded)
    }

    /// 托管位置变了（换 remote / 账号）：连草稿、读过的对话一起清空。
    func reset() {
        show(nil)
        uploadFailure = nil
        drafts = [:]
        commentsCache = [:]
        commentsCacheOrder = []
    }

    private func remember(_ comments: [HostingComment], for number: Int) {
        commentsCache[number] = comments
        commentsCacheOrder.removeAll { $0 == number }
        commentsCacheOrder.append(number)
        while commentsCacheOrder.count > Self.commentsCacheLimit {
            commentsCache[commentsCacheOrder.removeFirst()] = nil
        }
    }

    /// 重读对话。已有的评论先留着，读到新的再换。`silently`：失败时不报错（后台核对用；用户点刷新时要报）。
    func reloadComments(silently: Bool = false) {
        guard let host, let context = host.context, let number else { return }
        let client = host.services.client(for: context.account)
        let source = source
        commentsTask?.cancel()
        if commentsLoad != .loaded { commentsLoad = .loading }
        commentsTask = Task { [weak self] in
            do {
                let list = try await source.comments(client, context.owner, context.name, number)
                guard let self, !Task.isCancelled, self.isCurrent(context, number) else { return }
                self.comments = list
                self.commentsLoad = .loaded
                self.remember(list, for: number)
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled, self.isCurrent(context, number), !silently else { return }
                self.commentsLoad = .failed(HostingErrorPresentation.message(for: error))
            }
        }
    }

    /// 等这一轮对话读取结束（测试用）。
    func waitForComments() async {
        await commentsTask?.value
    }

    private func isCurrent(_ context: RepositoryHostingModel.Context, _ number: Int) -> Bool {
        host?.context == context && self.number == number
    }

    // MARK: - 回复

    var draft: String {
        get { number.flatMap { drafts[$0] } ?? "" }
        set {
            guard let number else { return }
            drafts[number] = newValue.isEmpty ? nil : newValue
            if postError != nil { postError = nil }
        }
    }

    var canPost: Bool {
        !isPosting && uploadingCount == 0 && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - 贴图

    /// 图没传上去。GitHub 不开放上传接口时带上图和网页地址，界面给「复制图片，到网页上贴」。
    struct UploadFailure: Equatable {
        var message: String
        var image: CommentImage?
        var webURL: URL?
    }

    /// 正在上传的图数（草稿里有它们的占位，传完前不让发送）。
    private(set) var uploadingCount = 0
    private(set) var uploadFailure: UploadFailure?

    /// 把图插进草稿 `range`（UTF-16）处：先放占位 `![正在上传 名字…](uploading-…)`，后台逐张上传，传完把占位换成
    /// `![名字](地址)`；传失败就去掉占位、原因写进 `uploadFailure`。占位按原文查找替换，传的过程中继续打字、
    /// 切到别的条目都不影响。返回插入后光标该在的位置。
    @discardableResult
    func insertImages(_ images: [CommentImage], at range: NSRange) -> Int {
        guard let host, let context = host.context, let number, !images.isEmpty else { return range.location }
        let client = host.services.client(for: context.account)
        let webURL = current()?.htmlURL
        let text = draft as NSString
        let safe = NSRange(location: min(range.location, text.length),
                           length: min(range.length, max(0, text.length - min(range.location, text.length))))
        let uploads = images.map { image in (image: image, placeholder: Self.placeholder(for: image)) }
        // 前后不是行首 / 行尾时补换行，图各占一行（同 GitHub 网页）。
        let before = safe.location > 0 && text.character(at: safe.location - 1) != 0x0A ? "\n" : ""
        let after = NSMaxRange(safe) < text.length && text.character(at: NSMaxRange(safe)) != 0x0A ? "\n" : ""
        let inserted = before + uploads.map(\.placeholder).joined(separator: "\n") + after
        drafts[number] = text.replacingCharacters(in: safe, with: inserted)
        uploadFailure = nil
        uploadingCount += uploads.count
        Task { [weak self] in
            for upload in uploads {
                let result: Result<URL, any Error>
                do {
                    result = .success(try await client.uploadCommentImage(owner: context.owner, name: context.name, number: number, upload.image))
                } catch {
                    result = .failure(error)
                }
                self?.finishUpload(upload.image, placeholder: upload.placeholder, result: result, number: number, webURL: webURL, platform: context.platform)
            }
        }
        return safe.location + (inserted as NSString).length
    }

    func dismissUploadFailure() {
        uploadFailure = nil
    }

    private func finishUpload(_ image: CommentImage, placeholder: String, result: Result<URL, any Error>,
                              number: Int, webURL: URL?, platform: HostingPlatform) {
        uploadingCount = max(0, uploadingCount - 1)
        let current = drafts[number] ?? ""
        switch result {
        case .success(let url):
            let markdown = "![\(Self.altText(image.filename))](\(url.absoluteString))"
            if current.contains(placeholder) { drafts[number] = current.replacingOccurrences(of: placeholder, with: markdown) }
        case .failure(let error):
            if error is CancellationError { return }
            var remaining = current.replacingOccurrences(of: placeholder + "\n", with: "")
            remaining = remaining.replacingOccurrences(of: placeholder, with: "")
            drafts[number] = remaining.isEmpty ? nil : remaining
            guard self.number == number else { return }
            uploadFailure = Self.uploadFailure(error, image: image, webURL: webURL, platform: platform)
        }
    }

    static func uploadFailure(_ error: any Error, image: CommentImage, webURL: URL?, platform: HostingPlatform) -> UploadFailure {
        let isGitHub = platform != .gitea
        let refused: Bool = {
            if error as? CommentImageUploadError == .unsupported { return true }
            guard let hosting = error as? HostingError else { return false }
            switch hosting {
            case .notFound, .forbidden: return true
            case .http(let status, _): return status == 422
            default: return false
            }
        }()
        if isGitHub, refused {
            return UploadFailure(
                message: String(localized: "GitHub 没有开放评论图片的上传接口，当前账号传不上去。可以复制这张图，到网页上粘贴进评论。"),
                image: image,
                webURL: webURL
            )
        }
        if error as? CommentImageUploadError == .unsupported {
            return UploadFailure(message: String(localized: "这个 Gitea 版本不支持上传附件，「\(image.filename)」没有传上去。"))
        }
        if case HostingError.http(413, _)? = error as? HostingError {
            return UploadFailure(message: String(localized: "「\(image.filename)」超过了站点允许的附件大小，没有传上去。"))
        }
        return UploadFailure(message: String(localized: "「\(image.filename)」没有传上去：\(HostingErrorPresentation.message(for: error))"))
    }

    /// 占位里的随机串让同名的两张图各自找得到自己。
    static func placeholder(for image: CommentImage) -> String {
        let token = UUID().uuidString.prefix(8).lowercased()
        return "![" + String(localized: "正在上传 \(altText(image.filename))…") + "](uploading-\(token))"
    }

    /// Markdown 替代文字里不能有方括号和换行。
    static func altText(_ filename: String) -> String {
        String(filename.map { "[]\n\r".contains($0) ? " " : $0 })
    }

    /// 头像用的当前账号。
    var account: HostingAccount? { host?.context?.account }

    /// 把草稿发成一条评论（PR 与 Issue 都是 `issues/{n}/comments`）。成功后清空草稿、接到对话末尾；
    /// 失败时草稿原样留着，原因写在 `postError`。
    func postComment() async {
        guard let host, let context = host.context, let number, canPost else { return }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let client = host.services.client(for: context.account)
        isPosting = true
        postError = nil
        defer { isPosting = false }
        do {
            let created = try await client.createIssueComment(owner: context.owner, name: context.name, number: number, body: text)
            guard host.context == context else { return }
            // 发的过程中又改了草稿（或切走了）：只在草稿还是发出去的那份时清掉。
            if drafts[number]?.trimmingCharacters(in: .whitespacesAndNewlines) == text { drafts[number] = nil }
            guard self.number == number else { return }
            if !comments.contains(where: { $0.id == created.id }) { comments.append(created) }
            if case .failed = commentsLoad {} else { commentsLoad = .loaded }
            if commentsLoad == .loaded { remember(comments, for: number) }
            onCommentPosted()
        } catch is CancellationError {
            return
        } catch {
            guard host.context == context, self.number == number else { return }
            postError = HostingErrorPresentation.message(for: error)
        }
    }

    // MARK: - 编辑权限

    /// 当前账号能不能改标题、正文（含勾选框）：作者本人，或对仓库有推送 / 管理权限。
    /// 权限还不知道（没读到仓库详情、平台没给）时允许，平台拒绝时按原话提示。
    func canEdit(_ subject: Subject) -> Bool {
        guard let host, let context = host.context else { return false }
        return HostingEditPermission.canEdit(author: subject.author, login: context.account.login,
                                             permissions: host.repositoryDetail?.permissions)
    }

    // MARK: - 任务勾选框

    /// 勾选 / 取消勾选正文里第 `taskIndex` 个任务项，并把改后的正文写回平台。
    ///
    /// 界面先乐观地换成改后的正文；写回前重读一次，在最新正文里翻转同一项（任务数、该项文字或勾选状态对不上就放弃，
    /// 换成最新正文并提示「已被别人改过」）；写回失败把界面换回平台上的正文，原因写进 `taskError`。
    func toggleTask(_ taskIndex: Int) async {
        guard let host, let context = host.context, let number, !isSavingTask,
              let seen = current(), seen.number == number, canEdit(seen),
              let optimisticBody = MarkdownTaskToggle.toggling(seen.body, taskIndex: taskIndex) else { return }
        let client = host.services.client(for: context.account)
        isSavingTask = true
        taskError = nil
        defer { isSavingTask = false }
        var optimistic = seen
        optimistic.body = optimisticBody
        replace(optimistic)

        let latest: Subject
        do {
            latest = try await source.fetch(client, context.owner, context.name, number)
        } catch {
            guard host.context == context else { return }
            replace(seen)
            if self.number == number, !(error is CancellationError) {
                taskError = String(localized: "勾选未保存：\(HostingErrorPresentation.message(for: error))")
            }
            return
        }
        guard host.context == context else { return }
        guard let body = MarkdownTaskToggle.toggling(latest: latest.body, seen: seen.body, taskIndex: taskIndex) else {
            replace(latest)
            if self.number == number { taskError = String(localized: "正文已被他人修改，已刷新，请重新勾选。") }
            return
        }
        do {
            let updated = try await source.update(client, context.owner, context.name, number, nil, body)
            guard host.context == context else { return }
            replace(updated)
        } catch {
            guard host.context == context else { return }
            replace(latest)
            if self.number == number, !(error is CancellationError) {
                taskError = String(localized: "勾选未保存：\(HostingErrorPresentation.message(for: error))")
            }
        }
    }

    func dismissTaskError() {
        taskError = nil
    }

    // MARK: - 编辑标题 / 描述

    /// 打开编辑对话框，填上现在的标题和描述。
    func beginEdit(_ subject: Subject) {
        guard canEdit(subject), subject.number == number else { return }
        editDraft = HostingEditDraft(subject)
        editError = nil
    }

    func cancelEdit() {
        guard !isSavingEdit else { return }
        editDraft = nil
        editError = nil
    }

    /// 保存：只发改了的字段（没改的不发，平台上别人同时改的那部分不被覆盖）。成功后换掉条目、关掉对话框；
    /// 失败时对话框留着、草稿不丢，原因写进 `editError`。什么都没改就直接关掉。
    func saveEdit() async {
        guard let host, let context = host.context, let draft = editDraft, draft.canSave, !isSavingEdit else { return }
        let title = draft.changedTitle, body = draft.changedBody
        guard title != nil || body != nil else {
            editDraft = nil
            return
        }
        let client = host.services.client(for: context.account)
        isSavingEdit = true
        editError = nil
        defer { isSavingEdit = false }
        do {
            let updated = try await source.update(client, context.owner, context.name, draft.number, title, body)
            guard host.context == context else { return }
            replace(updated)
            if editDraft?.number == draft.number { editDraft = nil }
        } catch is CancellationError {
            return
        } catch {
            guard host.context == context, editDraft?.number == draft.number else { return }
            editError = HostingErrorPresentation.message(for: error)
        }
    }
}

/// 编辑标题 / 描述的草稿。
struct HostingEditDraft<Subject: HostingThreadSubject>: Equatable {
    /// 打开对话框时的那份（只发改过的字段）。
    let original: Subject
    var title: String
    var body: String

    init(_ subject: Subject) {
        original = subject
        title = subject.title
        body = subject.body
    }

    var number: Int { original.number }
    var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 标题不能为空。
    var canSave: Bool { !trimmedTitle.isEmpty }
    /// 改过的标题（去掉首尾空白）；没改为 nil。
    var changedTitle: String? { trimmedTitle == original.title ? nil : trimmedTitle }
    /// 改过的正文；没改为 nil。
    var changedBody: String? { body == original.body ? nil : body }
}

/// 谁能改 PR / Issue 的标题、正文：作者本人（不分大小写），或对仓库有推送 / 管理权限；权限不知道时放行，交给平台判断。
nonisolated enum HostingEditPermission {
    static func canEdit(author: HostingUser?, login: String, permissions: HostingRepositoryPermissions?) -> Bool {
        if let author = author?.login, author.caseInsensitiveCompare(login) == .orderedSame { return true }
        guard let permissions else { return true }
        return permissions.push || permissions.admin
    }

    /// 改标签、负责人、里程碑要对仓库有写权限（作者本人也不够）；不知道权限时允许，平台拒绝时按原话提示。
    static func canTriage(permissions: HostingRepositoryPermissions?) -> Bool {
        guard let permissions else { return true }
        return permissions.push || permissions.admin
    }
}

/// 按页读的列表（已结束的 PR、Issue）：首页、下一页、各自的读取中 / 失败。下一页按 `id` 去重并入。
struct HostingPagedList<Item> {
    private(set) var items: [Item] = []
    private(set) var loaded = false
    private(set) var isLoading = false
    private(set) var error: String?
    private(set) var page = 0
    private(set) var hasMore = false
    private(set) var isLoadingMore = false
    /// 加载下一页失败的原因（列表底部显示，带重试）；首页失败走 `error`。
    private(set) var moreError: String?

    /// 能不能接着读下一页。
    var canLoadMore: Bool { loaded && hasMore && !isLoading && !isLoadingMore }

    mutating func beginFirstPage() {
        isLoading = true
        isLoadingMore = false
        moreError = nil
    }

    mutating func applyFirstPage(_ items: [Item], hasMore: Bool) {
        self.items = items
        page = 1
        self.hasMore = hasMore
        error = nil
        loaded = true
        isLoading = false
    }

    mutating func failFirstPage(_ message: String) {
        error = message
        loaded = true
        isLoading = false
    }

    mutating func beginNextPage() {
        isLoadingMore = true
        moreError = nil
    }

    mutating func applyNextPage<ID: Hashable>(_ fresh: [Item], hasMore: Bool, id: (Item) -> ID) {
        let ids = Set(fresh.map(id))
        items = items.filter { !ids.contains(id($0)) } + fresh
        page += 1
        self.hasMore = hasMore
        isLoadingMore = false
    }

    mutating func failNextPage(_ message: String) {
        moreError = message
        isLoadingMore = false
    }

    /// 直接改条目（换掉某一条、挪走、插到最前），不动分页状态。
    mutating func modifyItems(_ change: (inout [Item]) -> Void) {
        change(&items)
    }
}
