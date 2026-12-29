import AgentProviders
import AppKit
import Foundation
import GitKit
import HostingKit
import SwiftData
import SwiftUI
import UControlKit
@testable import uGit

/// 画廊的舞台：每条记录、每个主题都重搭一份会话（新的 `UIFixture`：内存仓库库、私有 defaults、隔离的 git；
/// 新的托管桩、AI、窗口模型），状态互不串。演示仓库由 `scripts/ui-gallery/make-workspace.sh` 事先生成在假家目录，
/// 所有会话共用、**只读**（记录里只摆状态、开弹窗，不跑写操作）。
@MainActor
final class UICatalogStage {
    /// 假家目录（同时是宿主进程的 `CFFIXED_USER_HOME`，界面上路径显示为 `~/…`）。
    let home: URL

    init(home: URL) { self.home = home }

    /// 仓库状态（`make-workspace.sh` 的场景目录）。
    enum Scenario: String, CaseIterable {
        /// 宣传片同款 lumen：三处未提交改动、两个工作树、tag、合并过的功能分支，origin 指向 git.example.com。
        case dirty
        /// 干净工作区，两条储藏。
        case clean
        /// 合并停在冲突上（README 冲突、CHANGELOG 已暂存、一处未暂存）。
        case merge
        /// 变基停在 1/2 的冲突上。
        case rebase
        /// 分离头指针（HEAD~3）。
        case detached
        /// 刚 git init、还没有提交，一个未跟踪文件。
        case empty
        /// 工作区干净；AI 工具开的工作树（`.claude/worktrees/agent-…`）有独有提交和未提交的改动，另一个工作树在别处。
        case agents
    }

    func path(_ scenario: Scenario) -> String {
        switch scenario {
        case .dirty: home.appendingPathComponent("Developer/lumen").path
        case .empty: home.appendingPathComponent("Scenarios/empty/notes").path
        default: home.appendingPathComponent("Scenarios/\(scenario.rawValue)/lumen").path
        }
    }

    /// 欢迎页 / ⌘K 里的仓库（lumen 排第一、最近打开）。
    var libraryPaths: [String] {
        ["lumen", "lumen-server", "lumen-ios", "design-tokens", "release-notes", "lumen-web", "docs-site", "infra"]
            .map { home.appendingPathComponent("Developer/\($0)").path }
    }

    /// 一份会话：夹具 + 托管 + 助手 + 窗口模型。
    final class Session {
        let fixture: UIFixture
        let stub: HostingStub
        let hosting: HostingServices
        let ai: AIServices
        let hub: AgentHub
        let window: WindowModel

        init(fixture: UIFixture, stub: HostingStub, hosting: HostingServices, ai: AIServices, hub: AgentHub, window: WindowModel) {
            self.fixture = fixture; self.stub = stub; self.hosting = hosting
            self.ai = ai; self.hub = hub; self.window = window
        }

        var repository: RepositoryModel { window.repository! }

        /// 整窗（标题栏 / 导航轨 / 状态栏 / 内容卡），状态由 `window` 决定。
        func shell() -> some View {
            MainWindowView(window: window).environment(hosting)
        }

        /// 设置窗口（全部依赖都是私有实例，同 `SettingsUITests.makeRoot`）。
        func settings(_ tab: SettingsRoot.Tab) -> some View {
            fixture.defaults.set(tab.rawValue, forKey: SettingsRoot.tabKey)
            let home = fixture.scratch.appendingPathComponent("home", isDirectory: true)
            return SettingsRoot(
                environment: fixture.environment,
                ai: ai,
                control: ControlGateSettings(keys: ControlProtocol.defaultsKeys, defaults: fixture.defaults),
                background: BackgroundServiceSettings(
                    loginItemIdentifier: "com.uozi.uGit.BackgroundLauncher",
                    defaults: fixture.defaults,
                    loginItemService: StubLoginItemService()
                ),
                skills: SkillManagerModel(installers: UGitSkills.catalog.installers(homeDirectoryURL: home))
            )
            .environment(hosting)
            .defaultAppStorage(fixture.defaults)
        }

        func close() {
            window.closeRepository()
        }
    }

    /// 搭一份会话。
    /// - Parameters:
    ///   - library: 仓库列表里的路径（第一条最近打开）；`nil` 用 `libraryPaths`。
    ///   - signedIn: 有没有一个 Gitea 账号（git.example.com，请求全走 `HostingStub`）。
    ///   - aiConfigured: 有没有配好的模型服务（内存 store，不联网）。
    func session(library: [String]? = nil, signedIn: Bool = true, aiConfigured: Bool = true) throws -> Session {
        let fixture = try UIFixture()
        let paths = library ?? libraryPaths
        try fixture.seed(paths)
        // 「最近打开」相对现在（seed 默认是 1970 年）：第一条最近。
        for record in try fixture.container.mainContext.fetch(FetchDescriptor<RepositoryRecord>()) {
            let rank = paths.firstIndex(of: record.path) ?? 0
            record.lastOpenedAt = Date().addingTimeInterval(-Double(rank) * 5 * 3600 - 60)
        }
        try fixture.container.mainContext.save()
        fixture.library.reload()

        let stub = HostingStub()
        PromoHostingState().install(on: stub)
        // PR #42 的讨论（宣传片的桩没有）：一条评论 + 一条通过的审阅。
        let api = "https://git.example.com/api/v1/repos/lumen/lumen"
        stub.on("\(api)/issues/42/comments", json: """
        [ { "id": 31, "user": { "id": 5, "login": "alex", "full_name": "Alex Park" },
            "body": "表格里中英文混排时列宽还会抖一下，**合并前**再看看？",
            "html_url": "https://git.example.com/lumen/lumen/pulls/42#issuecomment-31", "created_at": "2026-11-17T09:00:00+08:00" } ]
        """)
        stub.on("\(api)/pulls/42/reviews", json: """
        [ { "id": 13, "user": { "id": 1, "login": "lin.xiao", "full_name": "林晓" }, "state": "APPROVED", "body": "可以合了",
            "comments_count": 0, "submitted_at": "2026-11-17T10:00:00+08:00" } ]
        """)
        // Issue 页：三个进行中的 Issue（列表接口不看 state，画廊只拍「进行中」）；#12 有正文、标签和一条评论。
        let issue12 = """
        { "id": 912, "number": 12, "title": "中英文混排时表格列宽抖动", "state": "open",
          "body": "## 复现\\n\\n1. 打开含中文列名的表\\n2. 横向滚动\\n\\n- [x] macOS 26 复现\\n- [ ] 定位到列宽计算",
          "user": { "id": 5, "login": "alex", "full_name": "Alex Park" },
          "labels": [ { "id": 1, "name": "bug", "color": "d73a4a" }, { "id": 3, "name": "表格", "color": "0e8a16" } ], "comments": 1,
          "assignees": [ { "id": 1, "login": "lin.xiao", "full_name": "林晓" } ],
          "milestone": { "id": 2, "title": "v2.4", "state": "open", "due_on": "2026-12-01T00:00:00+08:00" },
          "html_url": "https://git.example.com/lumen/lumen/issues/12",
          "created_at": "2026-11-16T09:00:00+08:00", "updated_at": "2026-11-18T15:00:00+08:00", "pull_request": null }
        """
        stub.on("\(api)/issues", json: """
        [ \(issue12),
          { "id": 913, "number": 13, "title": "支持导出 CSV", "state": "open", "user": { "id": 1, "login": "lin.xiao" },
            "labels": [ { "name": "enhancement", "color": "a2eeef" } ], "comments": 0,
            "created_at": "2026-11-15T09:00:00+08:00", "updated_at": "2026-11-17T11:00:00+08:00", "pull_request": null },
          { "id": 911, "number": 11, "title": "深色模式下选中行对比度不足", "state": "open", "user": { "id": 5, "login": "alex" },
            "labels": [], "comments": 3,
            "created_at": "2026-11-10T09:00:00+08:00", "updated_at": "2026-11-14T11:00:00+08:00", "pull_request": null } ]
        """)
        stub.on("\(api)/issues/12", json: issue12)
        stub.on("\(api)/labels", json: """
        [ { "id": 1, "name": "bug", "color": "d73a4a", "description": "功能不符合预期" },
          { "id": 2, "name": "enhancement", "color": "a2eeef", "description": "新功能或改进" },
          { "id": 3, "name": "表格", "color": "0e8a16" } ]
        """)
        stub.on("\(api)/assignees", json: """
        [ { "id": 1, "login": "lin.xiao", "full_name": "林晓" }, { "id": 5, "login": "alex", "full_name": "Alex Park" } ]
        """)
        stub.on("\(api)/milestones", json: """
        [ { "id": 2, "title": "v2.4", "state": "open", "due_on": "2026-12-01T00:00:00+08:00" },
          { "id": 4, "title": "v2.5", "state": "open" } ]
        """)
        stub.on("\(api)/issues/12/comments", json: """
        [ { "id": 41, "user": { "id": 1, "login": "lin.xiao", "full_name": "林晓" },
            "body": "能稳定复现，应该是列宽在`字体回退`时被重算了。改动保存在 `conf.d/upstream-<name>.conf`，只同步到它自己的部署目标。", "created_at": "2026-11-18T15:00:00+08:00" } ]
        """)
        let accounts = AccountStore(defaults: fixture.defaults, tokens: InMemoryTokenStore(), isDevelopmentBuild: true)
        if signedIn {
            try accounts.upsert(HostingAccount(
                endpoint: PromoHostingState.endpoint, login: "lin.xiao", id: 1, name: "林晓",
                emails: [HostingEmail(email: "lin.xiao@example.com", isVerified: true, isPrimary: true)],
                token: "gallery-token-not-real"))
        }
        let hosting = HostingServices(accounts: accounts, clientConfiguration: stub.configuration, oauthInfo: nil,
                                      loadAvatarData: PromoAvatars.load)

        let ai = AIServices.inMemory(defaults: fixture.defaults)
        if aiConfigured {
            let provider = try ai.add(ProviderDraft(name: "演示模型", kind: .openai, baseURL: "https://llm.example.invalid/v1"),
                                      apiKey: "sk-gallery-not-real")
            ai.select(providerID: provider.id, model: "demo-model")
        }
        let environment = fixture.environment
        let hub = AgentHub(ai: ai, access: RepositoryAccess(defaults: fixture.defaults),
                           reviews: ReviewCenter(client: { environment.client }), hosting: hosting,
                           chats: AgentHub.makeChatContainer(inMemory: true))
        let window = WindowModel(library: fixture.library, environment: fixture.environment,
                                 credentials: fixture.credentials, hub: hub)
        window.defaults = fixture.defaults
        return Session(fixture: fixture, stub: stub, hosting: hosting, ai: ai, hub: hub, window: window)
    }

    /// 在会话里打开一个场景仓库、切到某页，等首轮刷新和该页的数据落地。
    func open(_ scenario: Scenario, section: WorkspaceSection = .changes, in session: Session) async throws {
        let path = path(scenario)
        guard FileManager.default.fileExists(atPath: path) else {
            throw UICatalogError("场景仓库不存在：\(path)（先跑 scripts/ui-gallery/make-workspace.sh）")
        }
        session.window.open(path: path)
        let repository = session.repository
        await UICatalog.wait(15) { repository.lastRefreshedAt != nil }
        guard repository.lastRefreshedAt != nil else { throw UICatalogError("仓库首轮刷新超时：\(path)") }
        if section != .changes { session.window.selectSection(section) }
        await UICatalog.wait(10) {
            switch section {
            case .history: repository.history.hasLoaded
            // 图谱上的工作树芯片要等工作树列表。
            case .graph: repository.graph.hasLoaded && repository.worktreesPage.hasLoaded
            case .branches, .stashes: repository.refsLoaded
            case .worktrees: repository.worktreesPage.hasLoaded
            case .config: repository.configEditor.hasLoaded
            case .changes, .pullRequests, .issues: true
            }
        }
    }
}

struct UICatalogError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
