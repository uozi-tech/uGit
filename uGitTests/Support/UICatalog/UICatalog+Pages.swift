import AppKit
import GitKit
import SwiftUI
@testable import uGit

/// 历史 / 图谱 / 分支 / 储藏 / 工作树 / 配置页。
extension UICatalog {
    static let historySrc = "uGit/UI/History/HistoryView.swift"
    static let graphSrc = "uGit/UI/Graph/GraphView.swift"
    static let branchesSrc = "uGit/UI/Branches/BranchesView.swift"
    static let stashSrc = "uGit/UI/Stash/StashView.swift"
    static let worktreesSrc = "uGit/UI/Worktree/WorktreesView.swift"
    static let configSrc = "uGit/UI/Config/ConfigEditorView.swift"

    /// 历史页选中一个提交（`pick` 从已加载的提交里挑），等详情读完。
    @MainActor static func selectCommit(_ session: Session, _ pick: ([GitCommit]) -> GitCommit?) async {
        let repository = session.repository
        let history = repository.history
        guard let commit = pick(history.commits) else { return }
        history.select(sha: commit.sha, repository: repository.root, client: repository.client)
        await wait { history.selectedCommit != nil && !history.isLoadingDetail }
    }

    @MainActor static var history: [UICatalogEntry] {
        [
            shell("历史/列表/未选择", source: historySrc, symbol: "HistoryView", section: .history),
            shell("历史/详情/单提交", source: "uGit/UI/History/CommitSummaryHeader.swift", symbol: "CommitSummaryHeader",
                  section: .history, setup: { await selectCommit($0) { $0.first } }),
            shell("历史/详情/合并提交", source: "uGit/UI/History/CommitSummaryHeader.swift", symbol: "metaLine",
                  section: .history, setup: { await selectCommit($0) { $0.first { $0.parents.count > 1 } } }),
            shell("历史/比较/范围", source: historySrc, symbol: "CompareColumn", note: "多选 3 个提交", section: .history,
                  setup: { s in
                      let repository = s.repository
                      let shas = repository.history.commits.prefix(3).map(\.sha)
                      repository.history.select(shas: Array(shas), repository: repository.root, client: repository.client)
                      await wait { repository.history.comparison != nil }
                  }),
            shell("历史/列表/分离头指针", source: historySrc, symbol: "HistoryView", scenario: .detached, section: .history),
            shell("历史/列表/空", source: historySrc, symbol: "placeholder", scenario: .empty, section: .history),
        ]
    }

    @MainActor static var graph: [UICatalogEntry] {
        [
            shell("图谱/列表/正常", source: graphSrc, symbol: "GraphView", section: .graph),
            shell("图谱/详情/选中提交", source: "uGit/UI/History/CommitInspector.swift", symbol: "CommitInspector",
                  section: .graph, setup: { s in
                      let graph = s.repository.graph
                      guard let merge = graph.snapshot.commits.first(where: { $0.parents.count > 1 }) else { return }
                      graph.select(sha: merge.sha)
                      await wait { graph.detail.commit != nil && !graph.detail.isLoading }
                  }),
            shell("图谱/搜索/有结果", source: graphSrc, symbol: "GraphListColumn", section: .graph,
                  setup: { await $0.repository.graph.applySearch("sync") }),
            shell("图谱/搜索/无结果·已全部加载", source: graphSrc, symbol: "GraphPlaceholder", section: .graph,
                  setup: { await $0.repository.graph.applySearch("zzz-不存在") }),
            shell("图谱/列表/空", source: graphSrc, symbol: "GraphPlaceholder", scenario: .empty, section: .graph),
        ]
    }

    @MainActor static var branches: [UICatalogEntry] {
        [
            shell("分支/列表/未选择", source: branchesSrc, symbol: "BranchListColumn", section: .branches),
            shell("分支/详情/当前分支", source: branchesSrc, symbol: "BranchDetailColumn", section: .branches,
                  setup: { s in selectBranch(s) { $0.isHead } }),
            shell("分支/详情/本地分支", source: branchesSrc, symbol: "BranchDetailColumn", section: .branches,
                  setup: { s in selectBranch(s) { !$0.isHead && !$0.isRemote } }),
            shell("分支/详情/多选", source: branchesSrc, symbol: "BranchDetailColumn", section: .branches,
                  setup: { s in
                      let r = s.repository
                      for branch in r.branches.filter({ !$0.isRemote }).prefix(3) {
                          r.branchesPage.click(branch, .toggle, visible: { [] }, repository: r.root, client: r.client, remoteNames: r.remoteNames)
                      }
                  }),
            shell("分支/列表/分离头指针", source: branchesSrc, symbol: "BranchListColumn", scenario: .detached,
                  section: .branches),
        ]
    }

    @MainActor static func selectBranch(_ session: Session, _ pick: (GitBranch) -> Bool) {
        let repository = session.repository
        guard let branch = repository.branches.first(where: pick) else { return }
        repository.branchesPage.select(branch, repository: repository.root, client: repository.client,
                                       remoteNames: repository.remoteNames)
    }

    @MainActor static var stash: [UICatalogEntry] {
        [
            shell("储藏/列表/空", source: stashSrc, symbol: "StashListColumn", note: "工作区有改动：顶部是储藏条",
                  section: .stashes),
            shell("储藏/详情/正常", source: stashSrc, symbol: "StashDetailColumn", scenario: .clean, section: .stashes,
                  setup: { s in
                      let repository = s.repository
                      guard let entry = repository.stashes.first else { return }
                      repository.stashPage.select(entry, repository: repository.root, client: repository.client)
                      await wait { !repository.stashPage.isLoading }
                  }),
            shell("储藏/顶部条/有冲突", .component, source: stashSrc, symbol: "WorkingTreeStashBanner", scenario: .merge,
                  section: .stashes),
        ]
    }

    static let worktreeDetailSrc = "uGit/UI/Worktree/WorktreeDetailView.swift"
    static let worktreeOverviewSrc = "uGit/UI/Worktree/WorktreeOverview.swift"

    /// 工作树页选中第一个非主工作树（有 AI 工具开的 `agent-…` 时选它）并切到 `tab`，等该标签读完。
    @MainActor static func selectWorktreeTab(_ session: Session, _ tab: WorktreeDetailTab) async {
        let repository = session.repository
        let page = repository.worktreesPage
        page.detailTab = tab
        let linked = page.worktrees.filter { !$0.isMain }
        page.selectedPath = (linked.first { $0.displayName.hasPrefix("agent-") } ?? linked.first)?.path
        repository.refreshWorktreeDetail()
        await wait {
            switch tab {
            case .overview: page.summaries.pending.isEmpty && page.changes.phase != .loading && !page.history.isLoading
            case .changes: page.changes.phase != .loading
            case .commits: page.history.hasLoaded
            case .graph: page.graph.hasLoaded
            }
        }
    }

    @MainActor static var worktrees: [UICatalogEntry] {
        [
            shell("工作树/列表/多条", source: worktreesSrc, symbol: "WorktreeListColumn", section: .worktrees),
            shell("工作树/详情/概览", source: worktreeOverviewSrc, symbol: "WorktreeOverview", section: .worktrees,
                  setup: { await selectWorktreeTab($0, .overview) }),
            shell("工作树/详情/改动", source: worktreeDetailSrc, symbol: "WorktreeChangesSection", section: .worktrees,
                  setup: { await selectWorktreeTab($0, .changes) }),
            shell("工作树/详情/提交", source: worktreeDetailSrc, symbol: "WorktreeCommitsSection", section: .worktrees,
                  setup: { s in
                      await selectWorktreeTab(s, .commits)
                      let history = s.repository.worktreesPage.history
                      if let sha = history.list.commits.first?.sha { history.select(sha: sha) }
                      await wait { history.detail.commit != nil && !history.detail.isLoading }
                  }),
            shell("工作树/详情/图谱", source: worktreeDetailSrc, symbol: "WorktreeGraphSection", section: .worktrees,
                  setup: { await selectWorktreeTab($0, .graph) }),
            shell("工作树/详情/图谱·窄窗口选中提交", source: worktreeDetailSrc, symbol: "WorktreeGraphSection",
                  size: CGSize(width: 1000, height: 700), note: "详情放不下两列时退成上下排", section: .worktrees,
                  setup: { s in
                      await selectWorktreeTab(s, .graph)
                      let graph = s.repository.worktreesPage.graph
                      guard let sha = graph.snapshot.commits.first(where: { $0.parents.count == 1 })?.sha else { return }
                      graph.select(sha: sha)
                      await wait { graph.detail.commit != nil && !graph.detail.isLoading }
                  }),
            shell("工作树/详情/所有工作树的图谱", source: worktreeDetailSrc, symbol: "WorktreeGraphSection", section: .worktrees,
                  setup: { s in
                      s.repository.worktreesPage.graphScope = .all
                      await selectWorktreeTab(s, .graph)
                  }),
            shell("工作树/列表/仅主工作树", source: worktreesSrc, symbol: "WorktreeListColumn", scenario: .clean,
                  section: .worktrees),
            shell("工作树/列表/显示选项", .menu, source: worktreesSrc, symbol: "WorktreeListOptionsPanel", section: .worktrees,
                  setup: { await selectWorktreeTab($0, .overview) },
                  after: { _, host in await UICatalogInteract.click("排序、筛选与显示", in: host, exact: true) }),
            shell("工作树/详情/概览·AI 工作树", source: worktreeOverviewSrc, symbol: "WorktreeOverview",
                  note: "生成的名字：列表与概览的标题换成最后一次提交的标题；有改动、领先基准的提交；别处的工作树显示路径",
                  scenario: .agents, section: .worktrees, setup: { await selectWorktreeTab($0, .overview) }),
            shell("工作树/详情/概览·窄窗口", source: worktreeOverviewSrc, symbol: "WorktreeOverview",
                  size: CGSize(width: 1000, height: 700), note: "状态卡放不下三张横排时竖排", scenario: .agents,
                  section: .worktrees,
                  setup: { await selectWorktreeTab($0, .overview) }),
        ]
    }

    @MainActor static var config: [UICatalogEntry] {
        [
            shell("配置/干净", source: configSrc, symbol: "ConfigEditorView", section: .config),
            shell("配置/未保存", source: configSrc, symbol: "ConfigStatusChip", section: .config, setup: { s in
                let editor = s.repository.configEditor
                editor.text += "[pull]\n\trebase = true\n"
            }),
            shell("配置/语法错误", source: configSrc, symbol: "ConfigStatusChip", section: .config, setup: { s in
                let editor = s.repository.configEditor
                editor.text += "[pull\n\trebase = true\n"
                await editor.waitForValidation()
            }),
        ]
    }
}
