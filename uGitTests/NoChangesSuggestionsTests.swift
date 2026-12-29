import Testing
@testable import uGit

/// 「没有本地改动」页的建议卡片挑选（纯值），照 GitHub Desktop `no-changes.tsx` 的 `renderRemoteAction`。
@Suite("没有本地改动的建议卡片")
struct NoChangesSuggestionsTests {
    private static let hosted = NoChangesContext.Hosting(platform: "GitHub", defaultBranch: "main",
                                                        pullRequestsLoaded: true, openPullRequest: nil)

    private func context(
        branch: String? = "feature", hasCommits: Bool = true, hasRemotes: Bool = true,
        sync: SyncAction? = .fetch, remote: String? = "origin", operation: Bool = false,
        hosting: NoChangesContext.Hosting? = nil, editor: String? = "Zed", web: String? = nil
    ) -> NoChangesContext {
        NoChangesContext(branch: branch, hasCommits: hasCommits, hasRemotes: hasRemotes, syncAction: sync, remote: remote,
                         operationInProgress: operation, hosting: hosting, editorName: editor, webPlatform: web)
    }

    private func remoteCard(_ context: NoChangesContext) -> NoChangesSuggestion? {
        context.suggestions.first(where: \.isPrimary)
    }

    @Test("始终有「在编辑器中打开」「在 Finder 中显示」；有托管网页才有「在 GitHub 查看」，排在最后")
    func fixedCards() {
        #expect(context(hasRemotes: false, sync: nil, editor: nil).suggestions.filter { !$0.isPrimary }
                == [.openInEditor(editor: nil), .revealInFinder])
        #expect(context(web: "Gitea").suggestions.suffix(3).map(\.id) == ["open-in-editor", "reveal-in-finder", "view-on-web"])
        #expect(context(web: "Gitea").suggestions.last == .viewOnWeb(platform: "Gitea"))
    }

    @Test("远端卡片：没有 remote → 发布仓库；没有上游 → 发布分支；落后 → 拉取；领先 → 推送；推荐强推 → 不给")
    func remoteStates() {
        #expect(remoteCard(context(hasRemotes: false, sync: nil)) == .publishRepository)
        #expect(remoteCard(context(sync: .publish(remote: "upstream"))) == .publishBranch(remote: "upstream", branch: "feature"))
        #expect(remoteCard(context(sync: .pull(behind: 3, ahead: 1))) == .pull(remote: "origin", branch: "feature", behind: 3))
        #expect(remoteCard(context(sync: .push(ahead: 2))) == .push(remote: "origin", branch: "feature", ahead: 2))
        #expect(remoteCard(context(sync: .forcePush(ahead: 2))) == nil)
        // 远端卡片总在最前。
        #expect(context(sync: .push(ahead: 2)).suggestions.first?.id == "push")
    }

    @Test("分离头指针、还没有提交、合并 / 变基进行中：不给远端卡片")
    func noRemoteCard() {
        #expect(remoteCard(context(branch: nil, sync: nil)) == nil)
        #expect(remoteCard(context(hasCommits: false, hasRemotes: false, sync: nil)) == nil)
        #expect(remoteCard(context(sync: .push(ahead: 1), operation: true)) == nil)
    }

    @Test("与上游同步：托管仓库的非默认分支 → 创建 PR；已有 PR → 查看 PR；默认分支、没托管、PR 列表没读到 → 不给")
    func pullRequests() {
        #expect(remoteCard(context(hosting: Self.hosted)) == .createPullRequest(branch: "feature", platform: "GitHub"))
        var withPR = Self.hosted
        withPR.openPullRequest = .init(number: 42, title: "加功能")
        #expect(remoteCard(context(hosting: withPR)) == .viewPullRequest(number: 42, title: "加功能", platform: "GitHub"))
        #expect(remoteCard(context(branch: "main", hosting: Self.hosted)) == nil)
        #expect(remoteCard(context(hosting: nil)) == nil)
        var loading = Self.hosted
        loading.pullRequestsLoaded = false
        #expect(remoteCard(context(hosting: loading)) == nil, "PR 列表没读到时不先建议「创建」")
        // 落后 / 领先优先于 PR。
        #expect(remoteCard(context(sync: .push(ahead: 1), hosting: withPR))?.id == "push")
        // 相对默认分支没有新提交：没东西可合并，不建议建 PR；还没比完（nil）照常给。
        var nothingNew = Self.hosted
        nothingNew.commitsAheadOfDefault = 0
        #expect(remoteCard(context(hosting: nothingNew)) == nil)
        nothingNew.commitsAheadOfDefault = 2
        #expect(remoteCard(context(hosting: nothingNew)) == .createPullRequest(branch: "feature", platform: "GitHub"))
    }

    @Test("只有写操作在仓库忙时置灰；快捷键与菜单一致")
    func idleAndHints() {
        #expect(NoChangesSuggestion.push(remote: "origin", branch: "a", ahead: 1).needsIdleRepository)
        #expect(NoChangesSuggestion.pull(remote: "origin", branch: "a", behind: 1).needsIdleRepository)
        #expect(NoChangesSuggestion.publishBranch(remote: "origin", branch: "a").needsIdleRepository)
        #expect(!NoChangesSuggestion.revealInFinder.needsIdleRepository)
        #expect(!NoChangesSuggestion.openInEditor(editor: nil).needsIdleRepository)
        #expect(NoChangesSuggestion.push(remote: "o", branch: "a", ahead: 1).menuHint.shortcut == "⌘P")
        #expect(NoChangesSuggestion.pull(remote: "o", branch: "a", behind: 1).menuHint.shortcut == "⇧⌘P")
        #expect(NoChangesSuggestion.createPullRequest(branch: "a", platform: "GitHub").menuHint == .init(menu: "分支", item: "新建 PR…", shortcut: "⌥⌘R"))
        #expect(NoChangesSuggestion.openInEditor(editor: nil).menuHint.shortcut == "⇧⌘A")
        #expect(NoChangesSuggestion.revealInFinder.menuHint.shortcut == "⇧⌘F")
        #expect(NoChangesSuggestion.viewOnWeb(platform: "GitHub").menuHint.shortcut == "⌥⌘G")
        #expect(NoChangesSuggestion.publishRepository.menuHint.shortcut == nil)
    }

    @Test("菜单路径：没有说明的建议拿它当第二行，也是键帽的悬停提示")
    func menuPaths() {
        #expect(NoChangesSuggestion.revealInFinder.menuPath == "「仓库」菜单 › 在 Finder 中显示")
        #expect(NoChangesSuggestion.createPullRequest(branch: "a", platform: "GitHub").menuPath == "「分支」菜单 › 新建 PR…")
        #expect(NoChangesSuggestion.revealInFinder.detail == nil)
        #expect(NoChangesSuggestion.viewOnWeb(platform: "Gitea").detail == nil)
    }

    @Test("标题下的状态句：分支 + 相对上游的领先 / 落后；没有上游、分离头指针、还没有提交各有说法")
    func summary() {
        func summary(branch: String? = "main", hasCommits: Bool = true, sync: SyncAction? = .fetch,
                     upstream: String? = "origin/main", head: String? = "351342e") -> String {
            NoChangesContext(branch: branch, hasCommits: hasCommits, hasRemotes: true, syncAction: sync, remote: "origin",
                             upstream: upstream, headShortSHA: head).summary
        }
        #expect(summary() == "分支 main 上没有未提交的改动，与 origin/main 同步。")
        #expect(summary(sync: .push(ahead: 2)) == "分支 main 上没有未提交的改动，领先 origin/main 2 个提交。")
        #expect(summary(sync: .pull(behind: 3, ahead: 0)) == "分支 main 上没有未提交的改动，落后 origin/main 3 个提交。")
        #expect(summary(sync: .pull(behind: 3, ahead: 1)) == "分支 main 上没有未提交的改动，领先 origin/main 1 个、落后 3 个提交。")
        #expect(summary(sync: .forcePush(ahead: 2)) == "分支 main 上没有未提交的改动，与 origin/main 已分叉。")
        // 没有上游（还没发布 / 上游已删除）：不提远端，发布的事交给下面的建议。
        #expect(summary(sync: .publish(remote: "origin"), upstream: nil) == "分支 main 上没有未提交的改动。")
        #expect(summary(sync: .fetch, upstream: nil) == "分支 main 上没有未提交的改动。")
        #expect(summary(branch: nil, sync: nil, upstream: nil) == "当前是分离头指针（351342e），工作区没有未提交的改动。")
        #expect(summary(branch: nil, sync: nil, upstream: nil, head: nil) == "当前是分离头指针，工作区没有未提交的改动。")
        #expect(summary(hasCommits: false, sync: nil, upstream: nil, head: nil).hasPrefix("仓库还没有提交"))
    }

    @Test("编辑器卡片：有编辑器时按钮带名字；没有时说明里提示去设置 › 集成")
    func editorCard() {
        #expect(NoChangesSuggestion.openInEditor(editor: "Zed").actionTitle == "在 Zed 中打开")
        #expect(NoChangesSuggestion.openInEditor(editor: nil).actionTitle == "在编辑器中打开")
        #expect(NoChangesSuggestion.openInEditor(editor: nil).detail?.contains("设置 › 集成") == true)
    }
}
