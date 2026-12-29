import AppKit
import GitKit
import SwiftUI
@testable import uGit

/// 整窗记录的构造助手，加上欢迎页、外壳（标题栏 / 状态栏 / 操作条）与全局弹窗。截的是真 `MainWindowView`。
extension UICatalog {
    typealias Session = UICatalogStage.Session
    typealias Scenario = UICatalogStage.Scenario

    // MARK: 构造助手

    /// 一条整窗记录。`scenario == nil` = 不打开仓库（欢迎页）。
    @MainActor static func shell(
        _ id: String, _ kind: UICatalogEntry.Kind = .window, source: String, symbol: String,
        size: CGSize = UICatalogEntry.windowSize, note: String? = nil,
        scenario: Scenario? = .dirty, section: WorkspaceSection = .changes,
        library: (@MainActor (UICatalogStage) -> [String])? = nil, signedIn: Bool = true, aiConfigured: Bool = true,
        setup: @escaping @MainActor (Session) async throws -> Void = { _ in },
        after: (@MainActor (Session, NSView) async -> Void)? = nil
    ) -> UICatalogEntry {
        UICatalogEntry(id, kind, source: source, symbol: symbol, size: size, note: note) { stage in
            let session = try stage.session(library: library?(stage), signedIn: signedIn, aiConfigured: aiConfigured)
            if let scenario { try await stage.open(scenario, section: section, in: session) }
            if scenario != nil, section == .branches || section == .worktrees {
                // 两页的「已合并」标记在后台扫：先扫完再截，免得有时有、有时没有。
                let repository = session.repository
                await wait { repository.refsLoaded }
                repository.ensureCleanupHints()
                await wait(15) { !repository.cleanupHints.isScanning }
            }
            try await setup(session)
            var afterMount: (@MainActor (NSView) async -> Void)?
            if let after {
                afterMount = { host in await after(session, host) }
            }
            return UICatalogRender(session.shell(), after: afterMount, cleanup: {
                session.close()
                // 并排等记录改的是全局 diff 偏好：每条结束都放回默认。
                DiffPreferences.shared.viewMode = .unified
            })
        }
    }

    /// 选中更改页里路径以 `suffix` 结尾的那个文件（`section` 限定分区），等 diff 落地。
    @MainActor static func selectChange(_ suffix: String, in section: ChangeSection? = nil, _ session: Session) async {
        let repository = session.repository
        let changes = repository.changes
        guard let item = changes.sections.flatMap(\.items).first(where: {
            $0.path.hasSuffix(suffix) && (section == nil || $0.section == section)
        }) else {
            print("[ui-gallery]   更改页里没有 \(suffix)")
            return
        }
        changes.select(item, repository: repository.root, client: repository.client)
        await wait {
            if case .loading = changes.diff.state { return false }
            return !changes.diff.isLoading
        }
    }

    /// 清理审阅停在哪一段：审阅中、点了「清理」正在执行、执行完的结果汇总。
    enum CleanupReviewStage { case reviewing, applying, finished }

    /// 挂一个清理审阅（不等结果；会话关掉时随之丢弃）。
    @MainActor static func presentCleanupReview(_ session: Session, stage: CleanupReviewStage = .reviewing) async {
        let center = CleanupCenter()
        session.hub.cleanups = center
        let root = session.repository.root.path
        let home = NSHomeDirectory()
        func item(_ id: String, kind: String, name: String, verdict: String, reasons: [String], path: String? = nil,
                  branch: String? = nil, unique: Int? = nil, changes: ControlCleanupChanges? = nil) -> CleanupCenter.Item {
            CleanupCenter.Item(repositoryPath: root, repositoryTitle: "lumen", item: ControlCleanupItem(
                id: id, kind: kind, name: name, path: path, branch: branch, verdict: verdict, reasons: reasons,
                uniqueCommitCount: unique, changes: changes, token: "0123456789abcdef"))
        }
        let worktree = "\(home)/Developer/lumen/.claude/worktrees/agent-a3f9"
        let items = [
            item("worktree:\(worktree)", kind: "worktree", name: worktree, verdict: "review",
                 reasons: ["merged_ancestor", "uncommitted_unlanded"], path: worktree, branch: "agent/a3f9",
                 changes: ControlCleanupChanges(landing: "unlanded", tracked: ["src/App.swift"], untracked: ["notes.md"], ignored: [],
                                                trackedCount: 1, untrackedCount: 1, ignoredCount: 0)),
            item("branch:refs/heads/agent/a3f9", kind: "branch", name: "agent/a3f9", verdict: "review",
                 reasons: ["merged_ancestor", "checked_out"]),
            item("branch:refs/heads/feature/search", kind: "branch", name: "feature/search", verdict: "safe", reasons: ["content_in_base"]),
            item("branch:refs/heads/fix/typo", kind: "branch", name: "fix/typo", verdict: "safe", reasons: ["merged_ancestor"]),
            item("branch:refs/heads/_split_docs", kind: "branch", name: "_split_docs", verdict: "review", reasons: ["orphan_history"]),
        ]
        let request = CleanupCenter.Request(id: UUID(), items: items, createdAt: Date())
        Task { _ = await center.submit(request, timeout: .seconds(120)) }
        await wait { !center.pending.isEmpty }
        guard stage != .reviewing else { return }
        // 没勾 `_split_docs`。
        let chosen = items.filter { !$0.item.id.hasSuffix("_split_docs") }
        center.approve(request.id, selected: Set(chosen.map(\.id)))
        center.beginApplying(request.id, total: chosen.count, cancellation: CleanupExecutor.Cancellation())
        let target = CleanupScanService.Target(path: root, title: "lumen")
        func done(_ entry: CleanupCenter.Item, _ status: CleanupExecutor.Status, message: String? = nil, archive: String? = nil,
                  log: String? = nil) -> CleanupExecutor.Result {
            CleanupExecutor.Result(id: entry.item.id, kind: entry.item.kind, name: entry.item.name, status: status, message: message,
                                   archive: archive, logEntry: log)
        }
        let archive = "\(home)/Library/Application Support/uGit/Cleanup/Archives/2026-11-27-agent-a3f9"
        let finished = [
            done(chosen[0], .deleted, archive: archive),
            done(chosen[1], .deleted, log: "c1a2"),
            done(chosen[2], .stale, message: "扫描之后它又有变化，重新扫描后再确认"),
            done(chosen[3], .deleted, log: "c1a3"),
        ]
        center.record(request.id, repository: target, event: .verifying)
        if stage == .applying {
            for result in finished.prefix(2) { center.record(request.id, repository: target, event: .finished(result)) }
            center.record(request.id, repository: target, event: .started(ids: [chosen[2].item.id], step: .branch))
            return
        }
        var results = finished.map {
            ControlCleanupResult(repository: root, id: $0.id, kind: $0.kind, name: $0.name, status: $0.status.rawValue,
                                 message: $0.message, archive: $0.archive, logEntry: $0.logEntry)
        }
        let skipped = items.last!
        results.append(ControlCleanupResult(repository: root, id: skipped.item.id, kind: "branch", name: skipped.item.name,
                                            status: "skipped", message: "审阅时没有勾选"))
        center.complete(request.id, results: results)
    }

    static let windowSrc = "uGit/UI/Shell/MainWindowView.swift"
    static let titleBarSrc = "uGit/UI/Shell/TitleBar.swift"
    static let statusBarSrc = "uGit/UI/Shell/WindowStatusBar.swift"

    // MARK: 欢迎页

    @MainActor static var welcome: [UICatalogEntry] {
        [
            shell("欢迎页/空", source: windowSrc, symbol: "WelcomeView", note: "仓库列表里一个都没有",
                  scenario: nil, library: { _ in [] }),
            shell("欢迎页/仓库列表/目录分组", source: "uGit/UI/Library/RepositoryLibraryList.swift",
                  symbol: "RepositoryLibraryList", scenario: nil, library: { $0.previewLibrary }),
            shell("欢迎页/仓库列表/最近组", source: "uGit/UI/Library/RepositoryLibraryList.swift",
                  symbol: "RepositoryLibraryList", note: "超过 7 个仓库时置顶「最近」", scenario: nil),
        ]
    }

    // MARK: 外壳

    @MainActor static var shell: [UICatalogEntry] {
        [
            shell("标题栏/同步按钮/推送", source: titleBarSrc, symbol: "SyncControl", note: "merge 场景领先 origin 1 个提交",
                  scenario: .merge),
            shell("标题栏/同步按钮/获取", source: titleBarSrc, symbol: "SyncControl", note: "与上游一致", scenario: .clean),
            shell("标题栏/分支选择器/分离头指针", source: "uGit/UI/Shell/BranchPicker.swift", symbol: "BranchSelector",
                  scenario: .detached),
            shell("标题栏/仓库下拉/分组列表", .popover, source: titleBarSrc, symbol: "RepositoryPickerPanel",
                  note: "行尾：有未提交改动的强调色圆点、领先 / 落后上游的 ↑n ↓n",
                  after: { session, host in
                      _ = await UICatalogInteract.click("lumen", in: host)
                      // 打开下拉会把各仓库的指示器排进后台队列：等它跑完再截。
                      await session.window.library.indicators.waitUntilIdle()
                  }),
            shell("标题栏/分支下拉/分支", .popover, source: "uGit/UI/Shell/BranchPicker.swift", symbol: "BranchPickerPanel",
                  after: { _, host in await UICatalogInteract.click("切换分支", in: host) }),
            shell("导航轨/无仓库", source: "uGit/UI/Shell/NavRail.swift", symbol: "NavRail", note: "8 个图标都禁用",
                  scenario: nil),
            shell("状态栏/提示/成功", .component, source: statusBarSrc, symbol: "WindowStatusBar", scenario: .clean,
                  setup: { $0.window.showNotice("已推送到 origin/main", kind: .success) }),
            shell("状态栏/提示/警告", .component, source: statusBarSrc, symbol: "WindowStatusBar", scenario: .clean,
                  setup: { $0.window.showNotice("2 个目录不是 Git 仓库", kind: .warning) }),
            shell("状态栏/提示/撤销丢弃", .component, source: statusBarSrc, symbol: "WindowStatusBar", scenario: .clean,
                  setup: { $0.window.showNotice("已丢弃 2 个文件的改动", kind: .success, action: .undoDiscard(UUID())) }),
            shell("操作条/合并/冲突未解", .component, source: "uGit/UI/Shell/OperationBanner.swift", symbol: "OperationBanner",
                  scenario: .merge),
            shell("操作条/变基/冲突未解", .component, source: "uGit/UI/Shell/OperationBanner.swift", symbol: "OperationBanner",
                  scenario: .rebase),
            shell("主窗口/助手栏展开", .panel, source: windowSrc, symbol: "MainWindowView.card",
                  setup: { $0.window.assistant?.isPresented = true }),
        ]
    }

    // MARK: 全局弹窗

    @MainActor static var modals: [UICatalogEntry] {
        let overlays = "uGit/UI/Shell/RepositoryOverlays.swift"
        return [
            shell("弹窗/⌘K/列表", .panel, source: "uGit/UI/Shell/RepositorySwitcher.swift", symbol: "RepositorySwitcher",
                  setup: { $0.window.isSwitcherPresented = true }),
            shell("弹窗/⌘K/空库", .panel, source: "uGit/UI/Shell/RepositorySwitcher.swift", symbol: "RepositorySwitcher",
                  scenario: nil, library: { _ in [] }, setup: { $0.window.isSwitcherPresented = true }),
            shell("弹窗/重命名仓库", .sheet, source: windowSrc, symbol: "AliasEditor",
                  setup: { s in s.window.aliasEditing = s.window.currentItem }),
            shell("弹窗/移除仓库确认", .alert, source: windowSrc, symbol: "removalCandidate",
                  setup: { s in s.window.removalCandidate = s.window.currentItem }),
            shell("弹窗/非仓库目录", .alert, source: windowSrc, symbol: "nonRepositoryFolder", scenario: nil,
                  setup: { s in s.window.nonRepositoryFolder = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents/草稿") }),
            shell("弹窗/退出确认", .alert, source: windowSrc, symbol: "quitConfirmation",
                  setup: { $0.window.quitConfirmation = QuitGuard.Confirmation(activities: ["正在推送…"]) }),
            shell("弹窗/git 身份/首次启动", .sheet, source: "uGit/UI/Shell/GitIdentitySheet.swift", symbol: "GitIdentitySheet",
                  scenario: nil, setup: { s in
                      s.window.identityPrompt = GitIdentityPrompt(reason: .onboarding, repository: nil, current: GitIdentity(),
                                                                  client: s.fixture.environment.client, onFinish: { _ in })
                  }),
            shell("弹窗/git 身份/提交前", .sheet, source: "uGit/UI/Shell/GitIdentitySheet.swift", symbol: "GitIdentitySheet",
                  setup: { s in
                      s.window.identityPrompt = GitIdentityPrompt(reason: .beforeCommit, repository: s.repository.root,
                                                                  current: GitIdentity(name: "林晓"),
                                                                  client: s.fixture.environment.client, onFinish: { _ in })
                  }),
            shell("弹窗/清理审阅", .sheet, source: "uGit/UI/Cleanup/CleanupReviewSheet.swift", symbol: "CleanupReviewSheet",
                  note: "命令行 cleanup-apply 推来的待清理项（docs/branch-cleanup.md §5）",
                  setup: { s in await presentCleanupReview(s) }),
            shell("弹窗/清理审阅/执行中", .sheet, source: "uGit/UI/Cleanup/CleanupReviewSheet.swift", symbol: "CleanupReviewSheet",
                  note: "点了「清理」：面板留着，行上逐项标结果，底栏进度 + 取消",
                  setup: { s in await presentCleanupReview(s, stage: .applying) }),
            shell("弹窗/清理审阅/已完成", .sheet, source: "uGit/UI/Cleanup/CleanupReviewSheet.swift", symbol: "CleanupReviewSheet",
                  note: "执行完的结果汇总：删了几项、没删成的原因、归档位置、怎么恢复，点「完成」关",
                  setup: { s in await presentCleanupReview(s, stage: .finished) }),
            shell("弹窗/失败提示/带输出", .alert, source: overlays, symbol: "RepositoryAlertModal", setup: { s in
                s.repository.alert = RepositoryAlert(
                    title: "推送失败", message: "远端拒绝了推送：远端有本地没有的提交。先拉取再推送。",
                    detail: """
                    To https://git.example.com/lumen/lumen.git
                     ! [rejected]        main -> main (fetch first)
                    error: failed to push some refs to 'https://git.example.com/lumen/lumen.git'
                    hint: Updates were rejected because the remote contains work that you do not
                    hint: have locally.
                    """)
            }),
            shell("弹窗/失败提示/钩子彩色输出", .alert, source: overlays, symbol: "TerminalOutputText", setup: { s in
                // lint-staged + eslint 风格的 hook 输出：`\r` 刷新的进度、16 色 / 256 色、粗体、暗淡、下划线。
                let e = "\u{1B}"
                s.repository.alert = RepositoryAlert(
                    title: "提交失败", message: "git 命令失败（退出码 1），输出如下。",
                    detail: """
                    \(e)[2m→ Running tasks for staged files…\(e)[0m\r\(e)[K\(e)[33m⚠\(e)[0m Running tasks for staged files…
                    \(e)[31m✖\(e)[39m eslint --fix \(e)[2m[FAILED]\(e)[22m
                    \(e)[32m✔\(e)[39m prettier --write

                    \(e)[4msrc/App.tsx\(e)[24m
                      \(e)[2m12:7\(e)[22m  \(e)[1;31merror\(e)[0m  'unused' is assigned a value but never used  \(e)[2mno-unused-vars\(e)[22m
                      \(e)[2m30:1\(e)[22m  \(e)[38;5;208mwarning\(e)[0m  Unexpected console statement  \(e)[2mno-console\(e)[22m

                    \(e)[1;31m✖ 2 problems (1 error, 1 warning)\(e)[0m
                    \(e)[36mhusky\(e)[0m - pre-commit script failed (code 1)
                    """)
            }),
            shell("弹窗/失败提示/锁文件", .alert, source: overlays, symbol: "RepositoryAlertModal", setup: { s in
                s.repository.alert = RepositoryAlert(
                    title: "暂存失败", message: "另一个 git 进程似乎正在运行（index.lock 已存在）。",
                    detail: "fatal: Unable to create '.git/index.lock': File exists.",
                    recovery: .removeLockFile(s.repository.root.appendingPathComponent(".git/index.lock").path))
            }),
            shell("弹窗/二次确认/丢弃全部", .alert, source: windowSrc, symbol: "RepositoryConfirmation", setup: { s in
                s.repository.confirmation = RepositoryConfirmation(
                    title: "丢弃全部未暂存的改动？", message: "3 个文件的改动会被丢弃，丢弃前会先备份，可以在状态栏撤销。",
                    confirmTitle: "丢弃", action: {})
            }),
        ]
    }
}

extension UICatalogStage {
    /// 欢迎页「目录分组」用的列表：两组目录。
    var previewLibrary: [String] {
        ["Developer/lumen", "Developer/lumen-server", "Developer/lumen-ios", "Scenarios/clean/lumen", "Scenarios/empty/notes"]
            .map { home.appendingPathComponent($0).path }
    }
}
