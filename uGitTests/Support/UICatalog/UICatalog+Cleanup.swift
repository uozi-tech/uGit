import AppKit
import GitKit
import HostingKit
import SwiftUI
import UDesignKit
@testable import uGit

/// 「仓库 ▸ 清理分支与工作树…」窗口（docs/branch-cleanup.md §4）。演示仓库现建、真扫描，各种合并方式都有一条。
///
/// 扫描中的两张（首次 / 重扫）靠一个会卡住的远端：origin 指向本地裸仓库，`remote.origin.uploadpack` 前面先 `sleep`，
/// 打开「先获取远端」后 fetch 就停在那里，截图时模型正好在扫描中。
extension UICatalog {
    static let cleanupSize = CGSize(width: 1120, height: 720)

    /// 记录里的类型名 → 源码文件。
    private static let cleanupSources: [String: String] = [
        "CleanupWindowView": "uGit/UI/Cleanup/CleanupWindowView.swift",
        "CleanupCard": "uGit/UI/Cleanup/CleanupWindowView.swift",
        "CleanupScanOptionsPanel": "uGit/UI/Cleanup/CleanupWindowView.swift",
        "CleanupScopePicker": "uGit/UI/Cleanup/CleanupWindowView.swift",
        "CleanupFooter": "uGit/UI/Cleanup/CleanupWindowView.swift",
        "CleanupApplyProgressView": "uGit/UI/Cleanup/CleanupWindowView.swift",
        "CleanupConfirmModal": "uGit/UI/Cleanup/CleanupWindowView.swift",
        "CleanupScanStatusView": "uGit/UI/Cleanup/CleanupScanStatusView.swift",
        "CleanupListColumn": "uGit/UI/Cleanup/CleanupListView.swift",
        "CleanupRepositoryNotice": "uGit/UI/Cleanup/CleanupListView.swift",
        "CleanupDetail": "uGit/UI/Cleanup/CleanupDetailView.swift",
        "CleanupBaseMenu": "uGit/UI/Cleanup/CleanupListView.swift",
    ]

    @MainActor static var cleanup: [UICatalogEntry] {
        [
            cleanupEntry("清理/全部", note: "压缩合并的分支的证据详情", symbol: "CleanupDetail", focus: "branch:refs/heads/feature/search"),
            cleanupEntry("清理/未选中", note: "没选中时右栏只有一行轻提示，主信息在左栏"),
            cleanupEntry("清理/需确认的工作树", note: "AI 留下的工作树：有未提交改动，删前归档", symbol: "CleanupDetail",
                         focusWorktree: "agent-a3f9", filter: .review),
            cleanupEntry("清理/保留：没合并的提交", symbol: "CleanupDetail", focus: "branch:refs/heads/experiment/cache", filter: .keep),
            cleanupEntry("清理/孤儿目录", note: "不在 worktree list 里的残留目录：移到废纸篓", symbol: "CleanupDetail",
                         focusWorktree: "agent-5e02", filter: .review),
            cleanupEntry("清理/扫描中/首次", note: "还没有任何仓库的结果：整张卡写进度、正在扫的仓库、取消",
                         symbol: "CleanupScanStatusView", demo: CleanupDemo(slowRemote: true, waitForScan: false)) { model in
                model.fetchFirst = true
                model.scan()
                await wait(2) { false }
            },
            cleanupEntry("清理/扫描中/首次进行到一半", note: "已经扫完的仓库先进列表；列表顶上写「正在扫描 1 / 2 个仓库」与正在扫的仓库；筛选还不带数量",
                         symbol: "CleanupScanStatusView", demo: CleanupDemo(slowSecondRepository: true, waitForScan: false)) { model in
                model.fetchFirst = true
                model.scan()
                await wait(10) { !model.sections.isEmpty }
                await wait(1) { false }
            },
            cleanupEntry("清理/扫描中/重扫部分过期", note: "orbit 已经重扫完；lumen 还在扫：只有它变淡，分组头写「正在扫描」",
                         symbol: "CleanupScanStatusView", focus: "branch:refs/heads/feature/search",
                         demo: CleanupDemo(slowRemote: true, fastSecondRepository: true)) { model in
                model.fetchFirst = true
                model.scan()
                await wait(10) { model.sections.contains { !$0.isStale && $0.target.title == "orbit" } }
                await wait(1) { false }
            },
            cleanupEntry("清理/扫描中/首次已取消", note: "一个仓库都没扫到就取消：整卡「扫描已取消」+「重新扫描」，不停在转圈",
                         symbol: "CleanupScanStatusView", demo: CleanupDemo(slowRemote: true, waitForScan: false)) { model in
                model.fetchFirst = true
                model.scan()
                await wait(1) { false }
                model.cancelScan()
            },
            cleanupEntry("清理/扫描中/取消后留下部分结果", note: "扫到一半取消：到了的仓库留着，列表顶上写「扫描已取消」+「重新扫描」",
                         symbol: "CleanupScanStatusView", demo: CleanupDemo(slowSecondRepository: true, waitForScan: false)) { model in
                model.fetchFirst = true
                model.scan()
                await wait(10) { !model.sections.isEmpty }
                model.cancelScan()
            },
            cleanupEntry("清理/还没定基准", note: "atlas 有 trunk 和 dev、没有 main / remote：提示块 +「选择基准…」，不是错误样式",
                         symbol: "CleanupRepositoryNotice", demo: CleanupDemo(ambiguousRepository: true)),
            cleanupEntry("清理/仓库没有提交", note: "空仓库：一句不吓人的说明（只在「全部」筛选下出现）",
                         symbol: "CleanupRepositoryNotice", demo: CleanupDemo(emptyRepository: true)),
            cleanupEntry("清理/文件夹不在了", note: "列表里的仓库目录已经删掉了：中性提示块（不是错误）+「从仓库列表移除」，不跑 git",
                         symbol: "CleanupRepositoryNotice", demo: CleanupDemo(missingRepository: true, onlyMain: true)),
            cleanupEntry("清理/仓库报错", note: "git 出错（HEAD 坏了）：错误样式的提示块，保留 git 的原始输出",
                         symbol: "CleanupRepositoryNotice", demo: CleanupDemo(corruptRepository: true)),
            cleanupRestrictedOrganizationEntry(),
            cleanupEntry("清理/下拉/对比基准", .popover, note: "分组头的「相对 main · 自动」下拉：自动 / 候选分支（面板按位置合成）",
                         symbol: "CleanupBaseMenu", dropdown: .base),
            cleanupEntry("清理/长列表", note: "一个仓库 60 多个已合并的分支（AI 与依赖机器人留下的）", symbol: "CleanupListColumn",
                         demo: CleanupDemo(extraBranches: 60)),
            cleanupEntry("清理/筛选为空", note: "这一档没有项：左栏空状态带「查看全部」", symbol: "CleanupCard",
                         filter: .safe, demo: CleanupDemo(onlyMain: true)),
            cleanupEntry("清理/下拉/扫描选项", .popover, note: "「先获取远端」「包含远端分支」是扫描参数，收进一个下拉（面板按位置合成在触发器下方）",
                         symbol: "CleanupScanOptionsPanel", dropdown: .options),
            cleanupEntry("清理/下拉/扫描范围", .popover, note: "面板按位置合成在触发器下方", symbol: "CleanupScopePicker", dropdown: .scope),
            cleanupEntry("清理/确认", note: "清理所选前的确认框", symbol: "CleanupConfirmModal") { model in model.isConfirming = true },
            cleanupEntry("清理/执行中", note: "底栏：几项 / 共几项与仓库、正在做的一步、进度条、「取消」；删掉的行就地变淡标「已删除」，不挪位置",
                         symbol: "CleanupApplyProgressView", demo: CleanupDemo(slowPush: true)) { model in
                model.executionTuning.remoteBranchBatch = 4
                model.apply()
                await wait(15) { if case .deleting(.remoteBranch, _, _, _)? = model.applyProgress?.step { return true }; return false }
                await wait(0.3) { false }
            },
            cleanupEntry("清理/执行中/正在停止", note: "点了「取消」：按钮变「正在停止…」不能再点，等正在推送的那一批做完，之后的不再开始",
                         symbol: "CleanupApplyProgressView", demo: CleanupDemo(slowPush: true)) { model in
                model.executionTuning.remoteBranchBatch = 4
                model.apply()
                await wait(15) { if case .deleting(.remoteBranch, _, _, _)? = model.applyProgress?.step { return true }; return false }
                model.cancelApply()
                await wait(0.3) { false }
            },
            cleanupEntry("清理/已清理可撤销", note: "底栏：结果 + 查看归档 / 撤销（10 秒内）/ 完成", symbol: "CleanupFooter") { model in
                model.apply()
                await wait(15) { model.lastRun != nil && !model.isScanning }
            },
            UICatalogEntry("清理/空范围", .window, source: cleanupSources["CleanupCard"] ?? "", symbol: "CleanupCard",
                           size: cleanupSize, note: "范围里没有仓库：整张卡一个空状态") { stage in
                let session = try stage.session(library: [])
                let model = CleanupModel(library: session.fixture.library, environment: session.fixture.environment,
                                         credentials: nil, store: nil, center: CleanupCenter())
                model.present(scope: .all)
                await wait { model.hasScanned && !model.isScanning }
                return UICatalogRender(CleanupWindowView(model: model).customWindowChrome(), cleanup: { session.close() })
            },
        ]
    }

    private static let restrictedRemote = "https://github.com/nginxui/lumen.git"

    /// 读 PR 被组织挡住（组织还没批准 uGit 这个 OAuth App）：提醒是中文说明，右侧「去 GitHub 批准」。
    /// OAuth 登录的 github.com 账号 + 配好的 client id；API 全走桩，一律回 403，不联网。
    @MainActor private static func cleanupRestrictedOrganizationEntry() -> UICatalogEntry {
        UICatalogEntry("清理/读取 PR 失败/组织未批准", .window, source: cleanupSources["CleanupRepositoryNotice"] ?? "",
                       symbol: "CleanupRepositoryNotice", size: cleanupSize,
                       note: "组织开了 OAuth App 访问限制：中文说明（不带 GitHub 的英文原文）+「去 GitHub 批准」") { stage in
            let session = try stage.session(library: [])
            let stub = HostingStub()
            let body = try JSONSerialization.data(withJSONObject: ["message": "Although you appear to have the correct authorization credentials, the `nginxui` organization has enabled OAuth App access restrictions, meaning that data access to third-parties is limited."])
            stub.fallback { _ in (403, body) }
            let accounts = AccountStore(defaults: session.fixture.defaults, tokens: InMemoryTokenStore(), isDevelopmentBuild: true)
            try accounts.upsert(HostingAccount(endpoint: .gitHubDotCom, login: "lin-xiao", id: 1, name: "林晓",
                                               token: "gallery-token-not-real", tokenKind: .oauth))
            let hosting = HostingServices(accounts: accounts, clientConfiguration: stub.configuration,
                                          oauthInfo: [GitHubOAuthSettings.clientIDKey: "Ov23liGalleryDemo"], loadAvatarData: { _ in nil })
            let model = try await makeCleanupDemo(session.fixture, demo: CleanupDemo(restrictedOrganization: true, waitForScan: false))
            model.hosting = hosting
            model.fetchFirst = true
            model.present(scope: .all)
            await wait(15) { model.hasScanned && !model.isScanning }
            await wait(15) { model.measuring.isEmpty }
            return UICatalogRender(CleanupWindowView(model: model).customWindowChrome(), cleanup: { session.close() })
        }
    }

    /// 画廊里叠在标题栏下的下拉面板。
    enum CleanupDropdown { case scope, options, base }

    /// 演示仓库的变体。
    struct CleanupDemo {
        /// origin 指向会卡住的本地裸仓库（扫描中的截图用）。
        var slowRemote = false
        /// 第二个仓库 orbit（排在 lumen 后面），origin 会卡住：「先获取远端」扫描时 lumen 先到、orbit 一直在扫。
        var slowSecondRepository = false
        /// 第二个仓库 orbit，没有 remote（重扫时很快扫完）。
        var fastSecondRepository = false
        /// 再加一个定不了基准的仓库 atlas（`trunk` 与 `dev`，没有 main / master / remote）。
        var ambiguousRepository = false
        /// 再加一个还没有提交的仓库 sketch。
        var emptyRepository = false
        /// 再加一个 git 读不了的仓库 broken（HEAD 写坏了）。
        var corruptRepository = false
        /// 再加一个文件夹已经不在了的仓库 old-prototype（加进列表后整个目录删掉）。
        var missingRepository = false
        /// 再加这么多个已合并的分支（长列表）。
        var extraBranches = 0
        /// 只有 main（什么都不用清）。
        var onlyMain = false
        /// origin 写成 github.com 上 nginxui 组织的仓库（`url.<裸仓库>.insteadOf` 让 fetch 走本地，不联网）：
        /// 托管桩回组织限制 OAuth App 的 403，读 PR 失败。
        var restrictedOrganization = false
        /// origin 上另有 12 个已合并的远端分支，扫描含远端分支；推送在远端先卡 30 秒（截执行中的图：停在删远端分支那一步）。
        var slowPush = false
        /// 等首轮扫描与占用空间量完再返回；否则返回还没扫过的模型，`after` 在挂载前跑。
        var waitForScan = true
    }

    @MainActor private static func cleanupEntry(
        _ id: String, _ kind: UICatalogEntry.Kind = .window, note: String? = nil, symbol: String = "CleanupWindowView",
        focus: String? = nil, focusWorktree: String? = nil, filter: CleanupModel.Filter = .all,
        demo: CleanupDemo = CleanupDemo(), dropdown: CleanupDropdown? = nil,
        after: (@MainActor (CleanupModel) async -> Void)? = nil
    ) -> UICatalogEntry {
        UICatalogEntry(id, kind, source: cleanupSources[symbol] ?? "uGit/UI/Cleanup/CleanupWindowView.swift", symbol: symbol,
                       size: cleanupSize, note: note) { stage in
            let session = try stage.session(library: [])
            let model = try await makeCleanupDemo(session.fixture, demo: demo)
            model.filter = filter
            if let focus { model.focusedID = model.allRows.first { $0.item.id == focus }?.id }
            if let focusWorktree {
                model.focusedID = model.allRows.first {
                    ($0.item.kind == "worktree" || $0.item.kind == "directory") && ($0.item.path ?? "").hasSuffix(focusWorktree)
                }?.id
            }
            // 还没扫过的模型（首次扫描中）：挂载前就让它开扫。
            if !demo.waitForScan { await after?(model) }
            // 渲染结束前会话（临时目录与 git 包装脚本）都要活着：`after` 里还要真的执行清理。
            // 下拉面板：离屏窗口里点不开标题栏上的触发器（标题栏视图截走点击、AX 树也可能是空的），
            // 直接把面板按真实位置（触发器正下方 6pt）叠上去。
            return UICatalogRender(
                CleanupWindowView(model: model).customWindowChrome()
                    .overlay(alignment: dropdown == .options ? .topTrailing : .topLeading) {
                        switch dropdown {
                        case .scope?:
                            UDMenu(width: 260, head: CleanupScopePicker.menuTitle, items: CleanupScopePicker.items(model))
                                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                                .padding(.top, WindowChromeMetrics.titleBarHeight - 4 + 6)
                                .padding(.leading, WindowChromeMetrics.trafficLightsInset + 118)
                        case .options?:
                            AppKitIntrinsic {
                                let panel = CleanupScanOptionsPanel(model: model)
                                panel.widthAnchor.constraint(equalToConstant: 320).isActive = true
                                return panel
                            }
                                .background { RoundedRectangle(cornerRadius: 9).fill(UD.overlay) }
                                .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                                .padding(.top, WindowChromeMetrics.titleBarHeight - 4 + 6)
                                .padding(.trailing, UD.Layout.cardInset + 4 + 26 + 8)
                        case .base?:
                            if let section = model.visibleSections.first {
                                UDMenu(width: CleanupBaseMenu.width, head: CleanupBaseMenu.head, items: CleanupBaseMenu.items(model: model, section: section))
                                    .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                                    .padding(.top, WindowChromeMetrics.titleBarHeight + 92)
                                    .padding(.leading, UD.Layout.cardInset + 92)
                            }
                        case nil:
                            EmptyView()
                        }
                    },
                after: { _ in
                    if demo.waitForScan { await after?(model) }
                },
                cleanup: { session.close() }
            )
        }
    }

    /// 演示仓库 lumen：普通合并、压缩合并、AI 留下的带改动工作树、没合并的实验分支、subtree split 的孤儿分支。
    @MainActor static func makeCleanupDemo(_ fixture: UIFixture, demo: CleanupDemo = CleanupDemo()) async throws -> CleanupModel {
        let repo = try await fixture.makeRepository("lumen")
        try await fixture.git("config", "user.name", "林晓", in: repo)
        try await fixture.git("config", "user.email", "lin.xiao@example.com", in: repo)
        try await fixture.commit(["README.md": "# Lumen\n", "Sources/App.swift": "let app = 1\n"], message: "初始化", in: repo)

        if !demo.onlyMain {
            try await fixture.git("switch", "--quiet", "-c", "fix/typo", in: repo)
            try await fixture.commit(["README.md": "# Lumen\n\n笔记应用。\n"], message: "修正 README 的错别字", in: repo)
            try await fixture.git("switch", "--quiet", "main", in: repo)
            try await fixture.git("merge", "--quiet", "--no-ff", "--no-edit", "fix/typo", in: repo)

            try await fixture.git("switch", "--quiet", "-c", "feature/search", in: repo)
            try await fixture.commit(["Sources/Search.swift": "struct Search {}\n"], message: "搜索：建索引", in: repo)
            try await fixture.commit(["Sources/Search.swift": "struct Search { var query = \"\" }\n"], message: "搜索：查询框", in: repo)
            try await fixture.git("switch", "--quiet", "main", in: repo)
            try await fixture.git("merge", "--quiet", "--squash", "feature/search", in: repo)
            try await fixture.git("commit", "--quiet", "-m", "搜索 (#12)", in: repo)

            try await fixture.git("switch", "--quiet", "-c", "experiment/cache", in: repo)
            try await fixture.commit(["Sources/Cache.swift": "final class Cache {}\n"], message: "试验：磁盘缓存", in: repo)
            try await fixture.git("switch", "--quiet", "main", in: repo)

            try await fixture.git("switch", "--quiet", "--orphan", "_split_docs", in: repo)
            try await fixture.commit(["docs/index.md": "# Docs\n"], message: "docs split", in: repo)
            try await fixture.git("switch", "--quiet", "-f", "main", in: repo)

            let worktrees = repo.appendingPathComponent(".claude/worktrees", isDirectory: true)
            try FileManager.default.createDirectory(at: worktrees, withIntermediateDirectories: true)
            try ".claude/\n".write(to: repo.appendingPathComponent(".git/info/exclude"), atomically: true, encoding: .utf8)
            let agent = worktrees.appendingPathComponent("agent-a3f9")
            try await fixture.git("worktree", "add", "--quiet", "-b", "agent/a3f9", agent.path, "main", in: repo)
            try "let app = 2\n".write(to: agent.appendingPathComponent("Sources/App.swift"), atomically: true, encoding: .utf8)
            try "临时笔记\n".write(to: agent.appendingPathComponent("NOTES.md"), atomically: true, encoding: .utf8)
            let done = worktrees.appendingPathComponent("agent-77c1")
            try await fixture.git("worktree", "add", "--quiet", "--detach", done.path, "main", in: repo)

            // 记录已经没了、目录还在的残留（AI 工具删了记录没删目录）。
            let leftover = worktrees.appendingPathComponent("agent-5e02")
            try FileManager.default.createDirectory(at: leftover.appendingPathComponent("Sources"), withIntermediateDirectories: true)
            try "draft\n".write(to: leftover.appendingPathComponent("Sources/Draft.swift"), atomically: true, encoding: .utf8)
            try "临时笔记\n".write(to: leftover.appendingPathComponent("NOTES.md"), atomically: true, encoding: .utf8)
        }

        if demo.extraBranches > 0 {
            // 直接写 packed-refs（逐个 git branch 太慢）：都指向 main，都是「已合并」。
            let head = try await fixture.git("rev-parse", "main", in: repo)
            let prefixes = ["agent", "renovate/deps", "feature", "fix"]
            var packed = "# pack-refs with: peeled fully-peeled sorted \n"
            for index in 0..<demo.extraBranches {
                packed += "\(head) refs/heads/\(prefixes[index % prefixes.count])/task-\(String(format: "%03d", index))\n"
            }
            try packed.write(to: repo.appendingPathComponent(".git/packed-refs"), atomically: true, encoding: .utf8)
        }

        if demo.slowRemote {
            let bare = fixture.scratch.appendingPathComponent("lumen-origin.git", isDirectory: true)
            try await fixture.git("clone", "--quiet", "--bare", repo.path, bare.path, in: repo)
            try await fixture.git("remote", "add", "origin", bare.path, in: repo)
            try await fixture.git("fetch", "--quiet", "origin", in: repo)
            // 之后的 fetch（「先获取远端」）在 upload-pack 之前卡 30 秒：截图时还在扫描中。
            try await fixture.git("config", "remote.origin.uploadpack", "sleep 30; git-upload-pack", in: repo)
        }

        if demo.restrictedOrganization {
            let bare = fixture.scratch.appendingPathComponent("lumen-github.git", isDirectory: true)
            try await fixture.git("clone", "--quiet", "--bare", repo.path, bare.path, in: repo)
            try await fixture.git("remote", "add", "origin", restrictedRemote, in: repo)
            try await fixture.git("config", "url.\(bare.path).insteadOf", restrictedRemote, in: repo)
            try await fixture.git("fetch", "--quiet", "origin", in: repo)
        }

        if demo.slowPush {
            let bare = fixture.scratch.appendingPathComponent("lumen-origin.git", isDirectory: true)
            try await fixture.git("init", "--quiet", "--bare", "--initial-branch=main", bare.path, in: repo)
            try await fixture.git("remote", "add", "origin", bare.path, in: repo)
            let names = ["fix/typo", "release/1.2", "release/1.3", "renovate/swift-format", "renovate/sparkle", "agent/a1b2", "agent/c3d4",
                         "agent/e5f6", "docs/readme", "chore/ci", "feature/onboarding", "feature/export"]
            _ = try await fixture.environment.runner.run(["push", "--quiet", "origin", "main:refs/heads/main"] + names.map { "main:refs/heads/\($0)" },
                                                         in: repo)
            try await fixture.git("fetch", "--quiet", "origin", in: repo)
            try await fixture.git("remote", "set-head", "origin", "main", in: repo)
            try await fixture.git("config", "remote.origin.receivepack", "sleep 30; git-receive-pack", in: repo)
        }

        var repositories = [repo]
        if demo.slowSecondRepository || demo.fastSecondRepository {
            let orbit = try await fixture.makeRepository("orbit")
            try await fixture.commit(["README.md": "# Orbit\n"], message: "init", in: orbit)
            try await fixture.git("switch", "--quiet", "-c", "fix/readme", in: orbit)
            try await fixture.commit(["README.md": "# Orbit\n\n轨道。\n"], message: "README", in: orbit)
            try await fixture.git("switch", "--quiet", "main", in: orbit)
            try await fixture.git("merge", "--quiet", "--no-ff", "--no-edit", "fix/readme", in: orbit)
            if demo.slowSecondRepository {
                let bare = fixture.scratch.appendingPathComponent("orbit-origin.git", isDirectory: true)
                try await fixture.git("clone", "--quiet", "--bare", orbit.path, bare.path, in: orbit)
                try await fixture.git("remote", "add", "origin", bare.path, in: orbit)
                try await fixture.git("fetch", "--quiet", "origin", in: orbit)
                try await fixture.git("config", "remote.origin.uploadpack", "sleep 30; git-upload-pack", in: orbit)
            }
            repositories.append(orbit)
        }
        if demo.ambiguousRepository {
            // 没有 main / master、没有 remote，本地有两个分支：自动规则定不了基准，要用户选。
            let atlas = try await fixture.makeRepository("atlas")
            try await fixture.commit(["README.md": "# Atlas\n"], message: "init", in: atlas)
            try await fixture.git("branch", "-m", "trunk", in: atlas)
            try await fixture.git("branch", "dev", in: atlas)
            repositories.append(atlas)
        }
        if demo.emptyRepository {
            repositories.append(try await fixture.makeRepository("sketch"))
        }
        if demo.corruptRepository {
            let broken = try await fixture.makeRepository("broken")
            try await fixture.commit(["README.md": "# Broken\n"], message: "init", in: broken)
            repositories.append(broken)
        }
        if demo.missingRepository {
            let old = try await fixture.makeRepository("old-prototype")
            try await fixture.commit(["README.md": "# Old\n"], message: "init", in: old)
            repositories.append(old)
        }
        _ = await fixture.library.add(repositories)
        if demo.missingRepository, let old = repositories.last {
            // 加进列表之后把整个目录删掉（同用户删掉的临时目录）。
            try FileManager.default.removeItem(at: old)
        }
        if demo.corruptRepository, let broken = repositories.last {
            // 加进列表之后再弄坏：对象库没了，git 读不了任何提交。
            try FileManager.default.removeItem(at: broken.appendingPathComponent(".git/objects"))
        }
        let store = CleanupStore(directory: fixture.scratch.appendingPathComponent("cleanup-store", isDirectory: true),
                                 trashDirectory: fixture.scratch.appendingPathComponent("Trash", isDirectory: true))
        let model = CleanupModel(library: fixture.library, environment: fixture.environment, credentials: nil,
                                 store: store, center: CleanupCenter())
        model.includeRemote = demo.slowPush
        guard demo.waitForScan else { return model }
        model.present(scope: .all)
        await wait(15) { model.hasScanned && !model.isScanning }
        await wait(15) { model.measuring.isEmpty }
        return model
    }
}
