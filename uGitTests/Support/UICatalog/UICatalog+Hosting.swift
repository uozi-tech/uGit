import AgentRuntime
import AppKit
import GitKit
import HostingKit
import SwiftUI
@testable import uGit

/// PR 页、窗口内弹窗（仓库对话框 / 分支对话框 / 克隆 / 新建仓库）、内置助手、设置窗口。
extension UICatalog {
    static let pullRequestsSrc = "uGit/UI/PullRequests/PullRequestsView.swift"
    static let dialogsSrc = "uGit/UI/Shell/RepositoryDialogView.swift"
    static let branchDialogsSrc = "uGit/UI/Shell/RepositoryOverlays.swift"

    // MARK: PR

    @MainActor static func waitForPullRequests(_ session: Session) async -> RepositoryHostingModel {
        let model = session.hosting.model(for: session.repository)
        await wait(10) { model.listedPullRequestsLoaded }
        return model
    }

    /// 选中 #42 并切到「提交」/「改动文件」。桩里的 sha 是假的：换成演示仓库里真实的两端（`HEAD~3..HEAD`），
    /// 提交与改动文件就在本地读到，不去取 `refs/pull/42/head`。
    @MainActor static func showPullRequestTab(_ session: Session, _ tab: PullRequestChangesModel.Tab) async {
        let model = await waitForPullRequests(session)
        model.selectedPullRequestNumber = 42
        await wait(10) { model.pullRequestDetail.number == 42 && !model.pullRequestDetail.isLoadingDetail }
        let repository = session.repository
        guard var pullRequest = model.selectedPullRequest,
              let head = try? await repository.client.resolveCommit("HEAD", in: repository.root),
              let base = try? await repository.client.resolveCommit("HEAD~3", in: repository.root) else { return }
        pullRequest.head.sha = head
        pullRequest.base.sha = base
        model.replacePullRequest(pullRequest)
        let changes = model.pullRequestChanges
        changes.tab = tab
        await wait(10) { changes.range != nil && changes.files != nil && changes.history.hasLoaded }
        if tab == .commits {
            changes.history.select(sha: head)
            await wait(10) { changes.history.detail.files != nil }
        }
        try? await Task.sleep(for: .milliseconds(800))
    }

    /// 选中 #42，五位评审人各一种状态；名单按 Gitea 的样子给（审查过的人也在里面）。
    @MainActor static func showReviewerStatuses(_ s: Session) async {
        let people = [("lin.xiao", "APPROVED", false), ("alex", "REQUEST_CHANGES", false), ("mika", "COMMENT", false),
                      ("release-engineering-bot-with-a-long-name", "APPROVED", true), ("noah", "REQUEST_REVIEW", false)]
        let reviews = people.enumerated().map { index, person in
            """
            { "id": \(20 + index), "user": { "id": \(20 + index), "login": "\(person.0)" }, "state": "\(person.1)", "dismissed": \(person.2),
              "body": "看过了", "comments_count": 0, "submitted_at": "2026-11-17T1\(index):00:00+08:00" }
            """
        }
        s.stub.on("https://git.example.com/api/v1/repos/lumen/lumen/pulls/42/reviews", json: "[\(reviews.joined(separator: ","))]")
        let model = await waitForPullRequests(s)
        model.selectedPullRequestNumber = 42
        try? await Task.sleep(for: .milliseconds(1200))
        guard var pullRequest = model.selectedPullRequest else { return }
        pullRequest.requestedReviewers = people.enumerated().map { HostingUser(id: Int64(20 + $0.offset), login: $0.element.0) }
        pullRequest.requestedReviewersMayIncludeReviewed = true
        model.replacePullRequest(pullRequest)
        try? await Task.sleep(for: .milliseconds(400))
    }

    @MainActor static var pullRequests: [UICatalogEntry] {
        [
            shell("PR/列表/有数据", source: pullRequestsSrc, symbol: "PullRequestListColumn", note: "Gitea 桩：两个进行中的 PR",
                  section: .pullRequests, setup: { _ = await waitForPullRequests($0) }),
            shell("PR/列表/操作提示", source: pullRequestsSrc, symbol: "HostingOperationBanner",
                  note: "建好 PR 后列表顶上的一行提示：图标、文字与关闭按钮同一条中线", section: .pullRequests,
                  after: { s, _ in
                      let model = await waitForPullRequests(s)
                      model.reportOperation(.succeeded("已创建 #451：dev"))
                      try? await Task.sleep(for: .milliseconds(400))
                  }),
            shell("PR/详情/进行中", source: "uGit/UI/PullRequests/PullRequestDetailView.swift",
                  symbol: "PullRequestDetailColumn", section: .pullRequests,
                  // 挂载后再选：挂载时托管模型会重新解析目标，解析前选中的会被清掉。
                  after: { s, _ in
                      let model = await waitForPullRequests(s)
                      model.selectedPullRequestNumber = 42
                      try? await Task.sleep(for: .milliseconds(1200))
                  }),
            shell("PR/详情/评审人状态", source: "uGit/UI/PullRequests/PullRequestReviewersRow.swift",
                  symbol: "PullRequestReviewersRow", note: "批准、要求修改、评论过、已撤销、等待审查各一位，含一个很长的名字",
                  section: .pullRequests, after: { s, _ in await showReviewerStatuses(s) }),
            shell("PR/详情/评审人状态（窄窗口）", source: "uGit/UI/PullRequests/PullRequestReviewersRow.swift",
                  symbol: "PullRequestReviewersRow", size: CGSize(width: 900, height: 700), note: "同上，放不下时换行",
                  section: .pullRequests, after: { s, _ in await showReviewerStatuses(s) }),
            shell("PR/详情/等审查", source: "uGit/UI/PullRequests/PullRequestDetailView.swift",
                  symbol: "PullRequestMergeSection", note: "main 要 2 个批准、已有 1 个，必需检查 ci/* 已通过：逐条列出条件，给「满足条件后自动合并」",
                  section: .pullRequests,
                  after: { s, _ in
                      let api = "https://git.example.com/api/v1/repos/lumen/lumen"
                      s.stub.on("\(api)/branches/main", json: """
                      { "name": "main", "protected": true, "required_approvals": 2, "enable_status_check": true,
                        "status_check_contexts": ["ci/*"], "user_can_merge": true, "user_can_push": false }
                      """)
                      s.stub.on("\(api)/issues/42/timeline", json: "[]")
                      let model = await waitForPullRequests(s)
                      model.selectedPullRequestNumber = 42
                      try? await Task.sleep(for: .milliseconds(1200))
                  }),
            shell("PR/详情/提交", source: "uGit/UI/PullRequests/PullRequestChangesViews.swift",
                  symbol: "PullRequestCommitsTab", note: "head / base 换成演示仓库的 HEAD 与 HEAD~3", section: .pullRequests,
                  after: { s, _ in await showPullRequestTab(s, .commits) }),
            shell("PR/详情/改动文件", source: "uGit/UI/PullRequests/PullRequestChangesViews.swift",
                  symbol: "PullRequestFilesTab", note: "三点比较 HEAD~3...HEAD，自动选中第一个文件", section: .pullRequests,
                  after: { s, _ in await showPullRequestTab(s, .files) }),
            shell("PR/解析/未登录", source: pullRequestsSrc, symbol: "HostingEmptyState", section: .pullRequests,
                  signedIn: false, setup: { _ in try? await Task.sleep(for: .milliseconds(600)) }),
            shell("PR/解析/无远端", source: "uGit/UI/PullRequests/PublishRepositoryPanel.swift",
                  symbol: "PublishRepositoryPanel", scenario: .empty, section: .pullRequests,
                  setup: { _ in try? await Task.sleep(for: .milliseconds(600)) }),
        ]
    }

    // MARK: Issue

    static let issuesSrc = "uGit/UI/Issues/IssuesView.swift"

    @MainActor static func waitForIssues(_ session: Session) async -> IssuesModel {
        let model = session.hosting.model(for: session.repository)
        await wait(10) { model.issues.list(.open).loaded }
        return model.issues
    }

    @MainActor static var issues: [UICatalogEntry] {
        [
            shell("Issue/列表/有数据", source: issuesSrc, symbol: "IssueListColumn", note: "Gitea 桩：三个进行中的 Issue",
                  section: .issues, setup: { _ = await waitForIssues($0) }),
            shell("Issue/列表/筛选中", source: issuesSrc, symbol: "IssueFilterBar", note: "按标签 bug、指派给我（桩不看条件）",
                  section: .issues, after: { s, _ in
                      let issues = await waitForIssues(s)
                      issues.labelFilter = "bug"
                      issues.scope = .assignedToMe
                      await wait(10) { issues.list(.open).loaded }
                  }),
            shell("Issue/详情/进行中", source: "uGit/UI/Issues/IssueDetailView.swift",
                  symbol: "IssueDetailColumn", section: .issues,
                  // 挂载后再选：挂载时托管模型会重新解析目标，解析前选中的会被清掉。
                  after: { s, _ in
                      let issues = await waitForIssues(s)
                      if let issue = issues.list(.open).items.first(where: { $0.number == 12 }) { issues.select(issue) }
                      try? await Task.sleep(for: .milliseconds(1200))
                  }),
        ]
    }

    // MARK: 弹窗

    /// 仓库对话框记录：在历史页上开（提交列表已加载，`pick` 拿得到提交）。
    @MainActor static func dialog(_ id: String, symbol: String, note: String? = nil,
                                  section: WorkspaceSection = .history,
                                  _ make: @escaping @MainActor (RepositoryModel) -> RepositoryDialog?) -> UICatalogEntry {
        shell(id, .sheet, source: dialogsSrc, symbol: symbol, note: note, section: section, setup: { s in
            s.repository.dialog = make(s.repository)
        })
    }

    @MainActor static func branchDialog(_ id: String, symbol: String, note: String? = nil,
                                        _ make: @escaping @MainActor (RepositoryModel) -> BranchDialog?) -> UICatalogEntry {
        shell(id, .sheet, source: branchDialogsSrc, symbol: symbol, note: note, section: .branches, setup: { s in
            s.repository.branchDialog = make(s.repository)
        })
    }

    @MainActor static var sheets: [UICatalogEntry] {
        [
            dialog("历史/弹窗/基于提交新建分支", symbol: "CreateBranchAtCommitDialog") { r in
                r.history.commits.first.map { .createBranch(at: $0) }
            },
            dialog("历史/弹窗/打 tag", symbol: "CreateTagDialog") { r in r.history.commits.first.map { .createTag(at: $0) } },
            dialog("历史/弹窗/改说明", symbol: "RewordDialog") { r in r.history.commits.first.map { .reword($0) } },
            dialog("历史/弹窗/压缩", symbol: "SquashDialog") { r in
                let commits = Array(r.history.commits.prefix(3))
                return commits.isEmpty ? nil
                    : .squash(commits, message: commits.reversed().map(\.subject).joined(separator: "\n\n"))
            },
            dialog("历史/弹窗/拣选到…", symbol: "CherryPickTargetDialog") { r in
                r.history.commits.first.map { .cherryPickTo([$0]) }
            },
            dialog("分支/弹窗/删除 tag", symbol: "DeleteTagDialog", section: .branches) { r in
                r.tags.first.map { .deleteTag($0) }
            },
            dialog("储藏/弹窗/全选", symbol: "StashComposerDialog", section: .changes) { r in
                .stash(StashDraft(sections: r.changes.sections))
            },
            dialog("工作树/新建/新分支", symbol: "AddWorktreeDialog", section: .worktrees) { _ in .addWorktree(WorktreeDraft()) },
            dialog("工作树/删除/普通", symbol: "RemoveWorktreeDialog", section: .worktrees) { r in
                r.worktreesPage.worktrees.first { !$0.isMain }.map { .removeWorktree($0) }
            },
            branchDialog("分支/弹窗/新建", symbol: "CreateBranchDialog") { _ in .create(startPoint: nil) },
            branchDialog("分支/弹窗/重命名", symbol: "RenameBranchDialog") { r in
                r.branches.first { $0.isHead }.map { .rename($0) }
            },
            branchDialog("分支/弹窗/删除本地", symbol: "DeleteBranchDialog") { r in
                r.branches.first { !$0.isHead && !$0.isRemote }.map { .delete($0) }
            },
            branchDialog("分支/弹窗/删除多个", symbol: "DeleteBranchesDialog") { r in .deleteMany(r.branches) },
            branchDialog("分支/弹窗/带改动切换", symbol: "SwitchWithChangesDialog") { _ in
                .switchWithChanges(target: .local("feature/markdown-tables"))
            },
            branchDialog("分支/弹窗/选分支/合并", symbol: "ChooseBranchDialog") { _ in .chooseBranch(.merge, preselected: nil) },
            branchDialog("分支/弹窗/选分支/变基", symbol: "ChooseBranchDialog") { _ in .chooseBranch(.rebase, preselected: nil) },
            shell("克隆/URL/空", .sheet, source: "uGit/UI/Clone/CloneSheet.swift", symbol: "URLCloneSourceView", scenario: nil,
                  setup: { $0.window.presentClone() }),
            shell("克隆/Gitea/列表", .sheet, source: "uGit/UI/Clone/HostedCloneSourceTab.swift", symbol: "HostedCloneSourceView",
                  note: "Gitea 桩里没有仓库列表接口：看到的是读取失败 / 空态", scenario: nil, setup: { s in
                      s.window.presentClone()
                      s.window.clone?.selectedTab = "gitea"
                      try? await Task.sleep(for: .milliseconds(600))
                  }),
            shell("新建仓库/新建/空", .sheet, source: "uGit/UI/NewRepository/NewRepositorySheet.swift",
                  symbol: "NewRepositorySheet", scenario: nil, setup: { $0.window.presentNewRepository() }),
        ]
    }

    // MARK: 助手

    @MainActor static var assistant: [UICatalogEntry] {
        let src = "uGit/UI/Assistant/AssistantPanel.swift"
        return [
            shell("助手/空对话", .panel, source: src, symbol: "AssistantPanel",
                  setup: { $0.window.assistant?.isPresented = true }),
            shell("助手/对话/消息", .panel, source: src, symbol: "AssistantPanel", setup: { session in
                session.window.assistant?.isPresented = true
                session.window.assistant?.ensureSession()
                session.window.assistant?.session?.restore(messages: conversation)
            }),
            shell("助手/不可用/无服务", .panel, source: src, symbol: "AssistantPanel.unavailable", aiConfigured: false,
                  setup: { $0.window.assistant?.isPresented = true }),
            shell("助手/不可用/无仓库", .panel, source: src, symbol: "AssistantPanel.unavailable", scenario: nil,
                  setup: { $0.window.assistant?.isPresented = true }),
        ]
    }

    /// 一轮典型的问答：每步一条消息、一个工具调用，最后是带标题、列表和行内代码的回答。
    private static let conversation: [AgentMessage] = {
        func step(_ id: String, _ name: String, _ arguments: String, _ result: String, text: String? = nil) -> [AgentMessage] {
            [.assistant(content: text, toolCalls: [AgentToolCall(id: id, name: name, arguments: arguments)]),
             .toolResult(toolCallID: id, content: result, isError: false)]
        }
        return [.user("昨天推送失败是什么原因？")]
            + step("1", "git_status", "{}", "## main...origin/main [ahead 2]", text: "先看一下当前分支和最近的推送记录。")
            + step("2", "git_log", #"{"limit":5}"#, "a1b2c3 fix(push): retry")
            + step("3", "run_git", #"{"args":["remote","-v"]}"#, "origin  git@example.com:demo/app.git")
            + [.assistant(content: """
            ## 原因

            远端拒绝了推送，因为 `origin/main` 上有 2 个本地没有的提交。这不是网络问题，重试多少次结果都一样。

            ## 怎么处理

            - 先拉取并变基，把本地的提交接到远端最新的提交后面
            - 有冲突的话，更改页会逐个列出来
            - 确认测试通过后再推送一次

            需要我现在执行 `git pull --rebase` 吗？
            """, toolCalls: [])]
    }()

    // MARK: 设置

    @MainActor static func settingsPage(_ id: String, _ tab: SettingsRoot.Tab, symbol: String, note: String? = nil,
                                        signedIn: Bool = true, aiConfigured: Bool = true) -> UICatalogEntry {
        UICatalogEntry(id, .window, source: "uGit/UI/Settings/\(symbol).swift", symbol: symbol,
                       size: UICatalogEntry.settingsSize, note: note) { stage in
            let session = try stage.session(signedIn: signedIn, aiConfigured: aiConfigured)
            // 夹具的 git 是隔离配置的包装脚本（路径在临时目录）。不能换回自动检测：那样会读到本机真实的
            // ~/.gitconfig，把用户的姓名邮箱画进图里。这里只先校验一次，状态不停在「正在校验」。
            await session.fixture.environment.validate()
            // cleanup 捕获会话：夹具一释放就会删掉私有 defaults 域（页签记忆在里面）。
            return UICatalogRender(session.settings(tab), cleanup: { session.close() })
        }
    }

    @MainActor static var settings: [UICatalogEntry] {
        [
            settingsPage("设置/通用", .general, symbol: "GeneralSettingsView"),
            settingsPage("设置/Git", .git, symbol: "GitSettingsView"),
            settingsPage("设置/集成", .integrations, symbol: "IntegrationsSettingsView", note: "测试宿主里什么都检测不到"),
            settingsPage("设置/账号/列表", .accounts, symbol: "AccountsSettingsView"),
            settingsPage("设置/账号/空", .accounts, symbol: "AccountsSettingsView", signedIn: false),
            settingsPage("设置/AI/服务列表", .ai, symbol: "AISettingsView"),
            settingsPage("设置/AI/无服务", .ai, symbol: "AISettingsView", aiConfigured: false),
            settingsPage("设置/命令行与技能", .cli, symbol: "CLISettingsView"),
            settingsPage("设置/关于", .about, symbol: "AboutSettingsView", note: "没有更新器：不显示「更新」组"),
        ]
    }
}
