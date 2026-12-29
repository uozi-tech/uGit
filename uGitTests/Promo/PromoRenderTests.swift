import AgentKit
import AgentProviders
import AgentRuntime
import AppKit
import GitKit
import HostingKit
import SwiftData
import SwiftUI
import Synchronization
import Testing
import UDesignKit
@testable import uGit

/// 宣传片素材（`docs/promo.md`）：把真实的 uGit 界面（同一份 `MainWindowView`）挂进离屏窗口，按 30 秒主版的分镜
/// 一步步驱动，每一步渲染一张 2x PNG，写一份 manifest（镜头 / 帧 / 建议停留 / 光标 / 取景框 / 实测数字）给合成器
/// （`scripts/promo/composer`）。默认跳过；`make promo` 设 `PROMO_OUT` 才跑。
///
/// 全程离线：演示仓库是脚本生成的虚构项目（`scripts/promo/make-demo-workspace.sh`，`@example.com`），托管走
/// `HostingStub`（`git.example.com`），提交说明与助手的模型服务都是固定输出的桩，头像在本地画。
///
/// 环境变量（经 xcodebuild 的 `TEST_RUNNER_` 前缀传进宿主进程）：
/// - `PROMO_OUT`：输出目录（`<out>/frames/<镜头>/NNN.png` + `<out>/manifest.json`）
/// - `PROMO_HOME`：假家目录（同时设成宿主的 `CFFIXED_USER_HOME`，界面上路径显示为 `~/Developer/…`）
/// - `PROMO_EXTRA_REPOS`：冒号分隔的其它仓库（⌘K 列表），第一个是 4 万提交的大仓库
/// - `PROMO_APPEARANCE`：`dark` / `light`
/// - `PROMO_ACCENT`：强调色（经 argument 域临时生效，不写用户偏好），默认蓝
nonisolated enum PromoConfig {
    static let enabled = ProcessInfo.processInfo.environment["PROMO_OUT"] != nil
}

@Suite("宣传片素材", .serialized, .enabled(if: PromoConfig.enabled))
@MainActor
struct PromoRender {
    static let windowSize = NSSize(width: 1280, height: 800)
    static let scale: CGFloat = 2

    // MARK: - manifest

    struct Frame: Codable {
        var file: String
        /// 建议停留（毫秒）：合成器按比例把它们铺满镜头时长。
        var holdMs: Int
        var note: String
        /// 光标位置（窗口坐标，左上原点，pt）；nil = 不显示。
        var cursor: [Double]?
        var click: Bool
    }

    struct Shot: Codable {
        var frames: [Frame] = []
        /// 取景框（窗口坐标，左上原点，pt）：合成器推近时对准它。
        var focus: [String: [Double]] = [:]
    }

    struct Manifest: Codable {
        var appearance: String
        var window: [Double]
        var scale: Double
        var shots: [String: Shot] = [:]
        /// 渲染时实测的数字（第 6 镜的字幕用）。
        var metrics: [String: Double] = [:]
        var renderedAt: String
    }

    /// 同一个窗口里连续出帧。
    final class Recorder {
        let window: NSWindow
        let root: URL
        var manifest: Manifest
        private var shot = "unnamed"
        private var cursor: NSPoint?

        init(window: NSWindow, root: URL, appearance: String) {
            self.window = window
            self.root = root
            manifest = Manifest(appearance: appearance, window: [PromoRender.windowSize.width, PromoRender.windowSize.height],
                                scale: PromoRender.scale, renderedAt: ISO8601DateFormatter().string(from: Date()))
        }

        func begin(_ name: String) throws {
            shot = name
            manifest.shots[name] = Shot()
            let directory = root.appendingPathComponent("frames/\(name)", isDirectory: true)
            try? FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        /// 窗口坐标（AppKit，左下原点）→ manifest 坐标（左上原点）。
        private func topLeft(_ rect: NSRect) -> [Double] {
            [rect.minX, PromoRender.windowSize.height - rect.maxY, rect.width, rect.height]
        }

        func focus(_ name: String, _ rect: NSRect?) {
            guard let rect, !rect.isEmpty else { return }
            manifest.shots[shot]?.focus[name] = topLeft(rect)
        }

        /// 光标移到某点（窗口坐标，左下原点）；之后的帧都带着它，直到 `hideCursor()`。
        func moveCursor(to point: NSPoint) { cursor = point }
        func hideCursor() { cursor = nil }

        /// 等界面稳定后渲染当前状态。
        func shoot(hold: Int, _ note: String = "", click: Bool = false, settle: Int = 250) async throws {
            await UIProbe.settle(settle)
            // 窗口框架（含红绿灯和标题栏）；拿不到就退回内容视图。
            let view = window.contentView?.superview ?? window.contentView!
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            let size = view.bounds.size
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                       pixelsWide: Int(size.width * PromoRender.scale),
                                       pixelsHigh: Int(size.height * PromoRender.scale),
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            rep.size = size
            view.cacheDisplay(in: view.bounds, to: rep)
            let index = manifest.shots[shot]?.frames.count ?? 0
            let file = "frames/\(shot)/" + String(format: "%03d.png", index)
            try rep.representation(using: .png, properties: [:])!.write(to: root.appendingPathComponent(file))
            let cursorValue = cursor.map { [Double($0.x), Double(PromoRender.windowSize.height - $0.y)] }
            manifest.shots[shot]?.frames.append(Frame(file: file, holdMs: hold, note: note, cursor: cursorValue, click: click))
        }

        func write() throws {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(manifest).write(to: root.appendingPathComponent("manifest.json"))
        }
    }

    // MARK: - 环境

    private static var environmentValues: [String: String] { ProcessInfo.processInfo.environment }

    /// 强调色只在本进程临时生效：放进 argument（volatile）域，`AccentState` 跟着 defaults 通知切色；
    /// 它的 `didSet` 发现存的值已经相同就不写，用户的偏好域不会被改。
    private static func applyAccent() {
        guard let raw = environmentValues["PROMO_ACCENT"], AccentColor(rawValue: raw) != nil else { return }
        let defaults = UserDefaults.standard
        var argument = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        argument[AccentState.key] = raw
        defaults.setVolatileDomain(argument, forName: UserDefaults.argumentDomain)
        NotificationCenter.default.post(name: UserDefaults.didChangeNotification, object: defaults)
    }

    /// 演示用的固定文案：agent 推来的审阅、AI 起草的提交说明、助手的问答。
    enum Script {
        static let reviewSummary = "feat: 笔记置顶，列表按更新时间排序"
        static let reviewDescription = "给 Note 加 isPinned；NoteStore 新增 sorted，置顶在前、其余按 updatedAt 倒序。README 补一行特性说明。"
        static let commitTitle = "feat(store): 置顶优先，按更新时间排序"
        static let commitBody = "NoteStore 新增 sorted：先比 isPinned，再按 updatedAt 倒序，列表页直接用它。"
        static let question = "最近谁在改同步引擎？"
        static let gitArguments = ["log", "--all", "-i", "--grep=sync", "--format=%h %an %s"]
        static let answer = """
        同步引擎基本都是 **Alex Park** 在改：

        - `feat(sync)` 增量同步引擎雏形、冲突时保留两份副本
        - `chore(sync)` 同步日志降噪
        - `fix(sync)` 跨时区的 updatedAt 比较（还在 `fix/sync-timezone` 分支上，没合进 main）

        `feature/sync-engine` 是王一舟合进 main 的。
        """
    }

    // MARK: - 镜头

    @Test("30 秒主版：全部镜头")
    func render() async throws {
        let env = Self.environmentValues
        let root = URL(fileURLWithPath: try #require(env["PROMO_OUT"]), isDirectory: true)
        let home = try #require(env["PROMO_HOME"])
        let appearance = env["PROMO_APPEARANCE"] == "light" ? "light" : "dark"
        let lumen = home + "/Developer/lumen"
        let extras = (env["PROMO_EXTRA_REPOS"] ?? "").split(separator: ":").map(String.init)
        let large = try #require(extras.first)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // 兜底：`URLSession.shared`（AsyncImage 等）上的 http(s) 请求一律拦下记账，结尾断言为空。
        URLProtocol.registerClass(PromoNetworkGuard.self)
        defer { URLProtocol.unregisterClass(PromoNetworkGuard.self) }

        // 仓库库：内存库，「最近打开」相对现在（seed 默认是 1970 年）。
        let fixture = try UIFixture()
        try fixture.seed([lumen] + extras)
        for record in try fixture.container.mainContext.fetch(FetchDescriptor<RepositoryRecord>()) {
            let rank = ([lumen] + extras).firstIndex(of: record.path) ?? 0
            record.lastOpenedAt = Date().addingTimeInterval(-Double(rank) * 5 * 3600 - 60)
        }
        try fixture.container.mainContext.save()
        fixture.library.reload()
        Self.applyAccent()

        // 托管：一个假 Gitea 账号 + HostingStub；头像本地画。
        let hostingState = PromoHostingState()
        let stub = HostingStub()
        hostingState.install(on: stub)
        let accounts = AccountStore(defaults: fixture.defaults, tokens: InMemoryTokenStore(), isDevelopmentBuild: true)
        try accounts.upsert(HostingAccount(
            endpoint: PromoHostingState.endpoint, login: "lin.xiao", id: 1, name: "林晓",
            emails: [HostingEmail(email: "lin.xiao@example.com", isVerified: true, isPrimary: true)],
            token: "demo-token-not-real"))
        let hosting = HostingServices(accounts: accounts, clientConfiguration: stub.configuration, oauthInfo: nil,
                                      loadAvatarData: PromoAvatars.load)

        // AI：内存里的一个假 provider；提交说明与助手都换成固定输出的桩。
        let ai = AIServices.inMemory(defaults: fixture.defaults)
        let provider = try ai.add(ProviderDraft(name: "演示模型", kind: .openai, baseURL: "https://llm.example.invalid/v1"),
                                  apiKey: "sk-demo-not-real")
        ai.select(providerID: provider.id, model: "demo-model")
        let environment = fixture.environment
        let hub = AgentHub(ai: ai, access: RepositoryAccess(defaults: fixture.defaults),
                           reviews: ReviewCenter(client: { environment.client }), hosting: hosting,
                           chats: AgentHub.makeChatContainer(inMemory: true))
        let assistantProvider = ScriptedAssistantProvider([
            [.toolCall(LLMToolCall(id: "c1", name: "run_git",
                                   argumentsJSON: Self.json(["args": Script.gitArguments])))],
            [.text(Script.answer)],
        ])
        hub.makeProvider = { _ in assistantProvider }

        let model = WindowModel(library: fixture.library, environment: fixture.environment,
                                credentials: fixture.credentials, hub: hub)
        let window = UIProbe.makeWindow(size: Self.windowSize,
                                        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView])
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.appearance = NSAppearance(named: appearance == "dark" ? .darkAqua : .aqua)
        window.contentView = NSHostingView(rootView: MainWindowView(window: model).environment(hosting))
        window.makeKeyAndOrderFront(nil)
        defer { model.closeRepository(); UIProbe.close(window); _ = fixture }
        await UIProbe.settle(400)

        let recorder = Recorder(window: window, root: root, appearance: appearance)
        model.open(path: lumen)
        let repository = try #require(model.repository)
        #expect(await UIProbe.waitUntil(timeout: .seconds(20)) { repository.lastRefreshedAt != nil && !repository.changes.sections.isEmpty })

        try await shootReview(recorder, model: model, repository: repository, hub: hub)
        try await shootStaging(recorder, repository: repository)
        try await shootCommitMessage(recorder, repository: repository)
        try await shootHosting(recorder, model: model, repository: repository, hosting: hosting, state: hostingState)
        try await shootSpeed(recorder, model: model, large: large)
        model.open(path: lumen)
        let reopened = try #require(model.repository)
        #expect(await UIProbe.waitUntil(timeout: .seconds(20)) { reopened.lastRefreshedAt != nil })
        try await shootGraph(recorder, model: model, repository: reopened)
        try await shootAssistant(recorder, model: model, repository: reopened)
        try recorder.write()
        #expect(stub.requests.allSatisfy { $0.url.host() == "git.example.com" })
        #expect(PromoNetworkGuard.attempts.isEmpty, "渲染期间有真实网络请求：\(PromoNetworkGuard.attempts)")
    }

    /// 第 2 镜：agent 经 `ugitctl review` 推来的提交审阅（同 `ControlHandler.review` 组的请求）。
    private func shootReview(_ recorder: Recorder, model: WindowModel, repository: RepositoryModel, hub: AgentHub) async throws {
        try recorder.begin("review")
        model.selectSection(.changes)
        let paths = ["Sources/Lumen/NoteStore.swift", "Sources/Lumen/Note.swift", "README.md"]
        let diff = String(decoding: try await repository.client.rawCommitPreview(addingPaths: paths, in: repository.root), as: UTF8.self)
        let request = ReviewCenter.Request(
            id: UUID(), repositoryPath: repository.root.path, repositoryTitle: repository.root.lastPathComponent,
            summary: Script.reviewSummary, description: Script.reviewDescription, paths: paths, diff: diff, createdAt: Date())
        let reviews = hub.reviews
        let pending = Task { await reviews.submit(request, timeout: .seconds(600)) }
        #expect(await UIProbe.waitUntil { reviews.pending(forRepository: repository.root.path) != nil })
        try await recorder.shoot(hold: 2500, "审阅面板", settle: 600)
        if let commit = UIProbe.button("提交", in: recorder.window), let frame = UIProbe.windowFrame(of: commit, in: recorder.window) {
            recorder.focus("commit", frame)
        }
        reviews.reject(request.id)
        _ = await pending.value
    }

    /// 第 3 镜：更改页选中 NoteStore.swift，拖选功能那一段（调试残留不收），按「暂存所选」。
    private func shootStaging(_ recorder: Recorder, repository: RepositoryModel) async throws {
        try recorder.begin("staging")
        let changes = repository.changes
        // Note.swift 整个文件先暂存（镜头里它已经在「已暂存」里）。
        if let note = changes.sections.flatMap(\.items).first(where: { $0.path == "Sources/Lumen/Note.swift" }) {
            repository.stage([note])
            #expect(await UIProbe.waitUntil { changes.sections.contains { $0.kind == .staged } && !repository.isBusy })
        }
        let item = try #require(changes.sections.flatMap(\.items).first { $0.path.hasSuffix("NoteStore.swift") && $0.section != .staged })
        changes.select(item, repository: repository.root, client: repository.client)
        #expect(await UIProbe.waitUntil(timeout: .seconds(10)) {
            if case .loaded(.text) = changes.diff.state { return !changes.diff.isLoading }
            return false
        })
        await UIProbe.settle(400)
        let content = try #require(recorder.window.contentView)
        let container = try #require(UIProbe.views(of: DiffContainerView.self, in: content).first)
        recorder.focus("diff", container.convert(container.bounds, to: nil))
        recorder.moveCursor(to: NSPoint(x: 640, y: 300))
        try await recorder.shoot(hold: 900, "更改页 + diff", settle: 300)

        let document = container.document
        guard case .loaded(.text(let layout)) = changes.diff.state else { return }
        // 第二个 hunk（extension）里的新增行；第一个 hunk 的调试残留不选。
        let target = layout.rows.indices.filter { layout.rows[$0].kind == .added && layout.rows[$0].hunk == 1 }
        func point(_ row: Int) -> NSPoint {
            NSPoint(x: 160, y: document.geometry.y(forRow: row) + document.geometry.lineHeight / 2)
        }
        if let first = target.first {
            recorder.focus("selection", document.convert(NSRect(x: 0, y: document.geometry.y(forRow: first) - 40,
                                                                width: document.bounds.width,
                                                                height: CGFloat(target.count) * document.geometry.lineHeight + 80), to: nil))
        }
        for count in 1...max(target.count, 1) where !target.isEmpty {
            UIProbe.drag(document, through: target.prefix(count).map(point))
            recorder.moveCursor(to: document.convert(point(target[count - 1]), to: nil))
            try await recorder.shoot(hold: count == target.count ? 900 : 110, "选中 \(count) 行", click: count == 1, settle: 90)
        }
        if let stage = await UIProbe.waitForNode(in: recorder.window, where: { $0.isButton && $0.label == "暂存所选" }),
           let frame = UIProbe.windowFrame(of: stage, in: recorder.window) {
            recorder.focus("stageButton", frame)
            recorder.moveCursor(to: NSPoint(x: frame.midX, y: frame.midY))
            try await recorder.shoot(hold: 500, "光标到「暂存所选」", settle: 120)
            stage.press()
            #expect(await UIProbe.waitUntil { !repository.isBusy && changes.diffSelection.lineIDs(in: layout).isEmpty })
            await UIProbe.waitUntil(timeout: .seconds(5)) {
                if case .loaded(.text(let after)) = changes.diff.state { return after.rows.filter { $0.kind == .added }.count == 1 }
                return false
            }
            try await recorder.shoot(hold: 1400, "已暂存所选", click: true, settle: 400)
        } else {
            Issue.record("没找到「暂存所选」按钮")
        }
    }

    /// 第 4 镜：提交编辑区「生成」→ AI 起草（桩，固定输出）→ 逐字出现 → 提交。
    private func shootCommitMessage(_ recorder: Recorder, repository: RepositoryModel) async throws {
        try recorder.begin("ai")
        let gate = PromoGate()
        let reply = Self.json(["title": Script.commitTitle, "description": Script.commitBody])
        let transport = StubCompletionTransport(reply: reply)
        repository.commitMessageGenerator = CommitMessageGenerator(transport: { request in
            await gate.wait()
            return try transport.respond(request)
        })
        let window = recorder.window
        if let summary = UIProbe.node(identifier: "commit-summary", in: window), let frame = UIProbe.windowFrame(of: summary, in: window) {
            recorder.focus("editor", NSRect(x: frame.minX - 12, y: frame.minY - 150, width: frame.width + 24, height: frame.height + 172))
        }
        guard let generate = UIProbe.button("生成", in: window), let frame = UIProbe.windowFrame(of: generate, in: window) else {
            Issue.record("没找到「生成」按钮")
            return
        }
        recorder.moveCursor(to: NSPoint(x: frame.midX, y: frame.midY))
        try await recorder.shoot(hold: 500, "光标到「生成」", settle: 200)
        repository.generateCommitMessage()
        try await recorder.shoot(hold: 700, "生成中", click: true, settle: 250)
        await gate.open()
        #expect(await UIProbe.waitUntil { !repository.commitAssist.isGenerating })
        let draft = repository.changes.draft
        #expect(draft.summary == Script.commitTitle)

        // 逐字出现：结果回填后从空开始按字打回去（真实编辑区在渲染，每几个字一帧）。
        recorder.moveCursor(to: NSPoint(x: frame.midX + 40, y: frame.midY - 30))
        draft.summary = ""
        draft.body = ""
        let title = Array(Script.commitTitle)
        var typed = 0
        while typed < title.count {
            typed = min(title.count, typed + 2)
            draft.summary = String(title.prefix(typed))
            try await recorder.shoot(hold: 70, "标题 \(typed)/\(title.count)", settle: 40)
        }
        let body = Array(Script.commitBody)
        typed = 0
        while typed < body.count {
            typed = min(body.count, typed + 6)
            draft.body = String(body.prefix(typed))
            try await recorder.shoot(hold: 60, "正文 \(typed)/\(body.count)", settle: 40)
        }
        try await recorder.shoot(hold: 900, "说明写好", settle: 150)

        if let commit = await UIProbe.waitForNode(in: window, where: { $0.isButton && $0.label.hasPrefix("提交到") }),
           let commitFrame = UIProbe.windowFrame(of: commit, in: window) {
            recorder.moveCursor(to: NSPoint(x: commitFrame.midX, y: commitFrame.midY))
            try await recorder.shoot(hold: 450, "光标到「提交」", settle: 120)
        }
        let before = repository.status?.branch.oid
        repository.commit()
        #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { !repository.isBusy && repository.status?.branch.oid != before })
        try await recorder.shoot(hold: 500, "已提交", click: true, settle: 300)
        recorder.hideCursor()
    }

    /// 第 5 镜：历史页顶部多了刚才那次提交，CI 由进行中变成通过；再看一眼 PR 列表。
    private func shootHosting(_ recorder: Recorder, model: WindowModel, repository: RepositoryModel,
                              hosting: HostingServices, state: PromoHostingState) async throws {
        try recorder.begin("hosting")
        let head = try #require(repository.status?.branch.oid)
        state.setPending(sha: head)
        model.selectSection(.history)
        let history = repository.history
        #expect(await UIProbe.waitUntil(timeout: .seconds(20)) { history.hasLoaded && history.commits.first?.sha == head })
        history.select(sha: head, repository: repository.root, client: repository.client)
        let hostingModel = hosting.model(for: repository)
        #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { hostingModel.context != nil })
        #expect(await UIProbe.waitUntil(timeout: .seconds(10)) {
            history.detail?.commit.sha == head && !history.diff.isLoading && hostingModel.statuses.summary(for: head) != nil
        })
        await hosting.avatars.waitUntilIdle()
        await hostingModel.statuses.waitUntilIdle()
        let content = try #require(recorder.window.contentView)
        if let table = UIProbe.views(of: NSTableView.self, in: content).first(where: { !$0.isHiddenOrHasHiddenAncestor }) {
            recorder.focus("list", table.enclosingScrollView.map { $0.convert($0.bounds, to: nil) } ?? table.convert(table.bounds, to: nil))
        }
        if let badge = UIProbe.button("CI 状态", exact: false, in: recorder.window) ?? UIProbe.nodes(in: recorder.window).first(where: { $0.label.contains("进行中") }),
           let frame = UIProbe.windowFrame(of: badge, in: recorder.window) {
            recorder.focus("badge", frame)
        }
        try await recorder.shoot(hold: 1300, "新提交，CI 进行中", settle: 500)
        state.setSuccess(sha: head)
        hostingModel.statuses.refresh(head)
        #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { hostingModel.statuses.state(for: head) == .success })
        try await recorder.shoot(hold: 1500, "CI 通过", settle: 300)

        model.selectSection(.pullRequests)
        #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { hostingModel.pullRequestsLoaded && !hostingModel.pullRequests.isEmpty })
        let pulls = hostingModel.pullRequests
        if let first = pulls.first { hostingModel.selectedPullRequestNumber = first.number }
        #expect(await UIProbe.waitUntil(timeout: .seconds(10)) {
            pulls.allSatisfy { hostingModel.statuses.summary(for: $0.head.sha) != nil }
        })
        await hostingModel.statuses.waitUntilIdle()
        await hosting.avatars.waitUntilIdle()
        try await recorder.shoot(hold: 1600, "PR 列表", settle: 600)
        model.selectSection(.history)
    }

    /// 第 6 镜：⌘K 输入「mono」切到 4 万提交的仓库，历史首屏铺满；记下实测的首屏耗时。
    private func shootSpeed(_ recorder: Recorder, model: WindowModel, large: String) async throws {
        try recorder.begin("speed")
        model.isSwitcherPresented = true
        try await recorder.shoot(hold: 500, "⌘K 弹出", settle: 400)
        let content = try #require(recorder.window.contentView)
        // 更改页保活着，它的过滤框也在视图树里：按占位文字找切换器的搜索框。
        guard let field = UIProbe.editableTextFields(in: content).first(where: { ["搜索仓库名或路径", "搜索仓库、分支、tag、提交、文件或命令"].contains($0.placeholderString ?? "") }) else {
            Issue.record("切换器里没找到搜索框")
            return
        }
        for character in "mono" {
            await UIProbe.type(String(character), into: field, in: recorder.window)
            try await recorder.shoot(hold: 140, "输入 \(character)", settle: 100)
        }
        try await recorder.shoot(hold: 450, "过滤结果", settle: 150)
        await UIProbe.press(UIProbe.Key.returnKey, in: recorder.window)
        let repository = try #require(model.repository)
        #expect(repository.root.path == large)
        let history = repository.history
        #expect(await UIProbe.waitUntil(timeout: .seconds(30)) { history.hasLoaded && !history.commits.isEmpty })
        let duration = try #require(history.firstPageDuration)
        let milliseconds = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        recorder.manifest.metrics["firstPageMs"] = milliseconds.rounded()
        let count = try await repository.client.runner.run(["rev-list", "--count", "HEAD"], in: repository.root, options: .readOnly)
        recorder.manifest.metrics["largeCommits"] = Double(count.trimmedStdout) ?? 0
        try await recorder.shoot(hold: 900, "首屏", settle: 250)
        if let first = history.commits.first {
            history.select(sha: first.sha, repository: repository.root, client: repository.client)
            await UIProbe.waitUntil { history.detail?.commit.sha == first.sha && !history.diff.isLoading }
        }
        try await recorder.shoot(hold: 1400, "选中最新提交", settle: 300)
        if let table = UIProbe.views(of: NSTableView.self, in: content).first(where: { !$0.isHiddenOrHasHiddenAncestor }),
           let clip = table.enclosingScrollView?.contentView {
            recorder.focus("list", clip.convert(clip.bounds, to: nil))
            // 先慢后快地往下滚（每帧一个位置，合成器按帧硬切）。
            for step in 1...10 {
                clip.scroll(to: NSPoint(x: 0, y: CGFloat(step * step) * 24))
                table.enclosingScrollView?.reflectScrolledClipView(clip)
                try await recorder.shoot(hold: 70, "滚动 \(step)", settle: 50)
            }
        }
    }

    /// 第 7 镜：Git Graph，再切到工作树列表。
    private func shootGraph(_ recorder: Recorder, model: WindowModel, repository: RepositoryModel) async throws {
        try recorder.begin("graph")
        model.selectSection(.graph)
        let graph = repository.graph
        #expect(await UIProbe.waitUntil(timeout: .seconds(20)) { graph.hasLoaded && !graph.isLoading })
        try await recorder.shoot(hold: 900, "图谱", settle: 600)
        if let merge = graph.snapshot.commits.first(where: { $0.parents.count > 1 }) {
            graph.select(sha: merge.sha)
            try await recorder.shoot(hold: 1300, "选中合并提交", settle: 400)
        }
        model.selectSection(.worktrees)
        let worktrees = repository.worktreesPage
        #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { worktrees.hasLoaded && worktrees.worktrees.count >= 3 })
        worktrees.selectedPath = worktrees.worktrees.first { !$0.isMain }?.path
        try await recorder.shoot(hold: 1500, "工作树", settle: 600)
    }

    /// 第 8 镜：右侧助手面板问一句，工具调用（真跑一条只读 git log）→ 回答（固定文案）。
    private func shootAssistant(_ recorder: Recorder, model: WindowModel, repository: RepositoryModel) async throws {
        try recorder.begin("assistant")
        model.selectSection(.history)
        #expect(await UIProbe.waitUntil(timeout: .seconds(20)) { repository.history.hasLoaded })
        if let head = repository.history.commits.first {
            repository.history.select(sha: head.sha, repository: repository.root, client: repository.client)
            await UIProbe.waitUntil { repository.history.detail?.commit.sha == head.sha && !repository.history.diff.isLoading }
        }
        let assistant = try #require(model.assistant)
        assistant.isPresented = true
        assistant.ensureSession()
        try await recorder.shoot(hold: 500, "助手面板", settle: 600)
        recorder.focus("panel", NSRect(x: Self.windowSize.width - 400, y: 30, width: 400, height: Self.windowSize.height - 70))
        assistant.ask(Script.question)
        let session = try #require(assistant.session)
        try await recorder.shoot(hold: 700, "提问", settle: 200)
        await session.waitUntilIdle()
        try await recorder.shoot(hold: 2600, "回答", settle: 600)
    }

    // MARK: - 小工具

    static func json(_ object: Any) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
    }
}

/// 拦下 `URLSession.shared` 上的 http(s) 请求（宣传片渲染全程离线）。
nonisolated final class PromoNetworkGuard: URLProtocol, @unchecked Sendable {
    private static let recorded = Mutex<Set<String>>([])
    static var attempts: [String] { recorded.withLock { $0.sorted() } }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url, url.scheme == "http" || url.scheme == "https" else { return false }
        recorded.withLock { _ = $0.insert(url.absoluteString) }
        return true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

/// 提交说明桩的闸门：先出一帧「生成中」，再放行。
actor PromoGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

/// 假 Gitea（`https://git.example.com`）：仓库详情、PR 列表、每个提交的 CI 状态。
nonisolated final class PromoHostingState: Sendable {
    static let endpoint = HostingEndpoint.gitea("https://git.example.com")!
    private static let base = "https://git.example.com/api/v1/repos/lumen/lumen"
    private let pending = Mutex<String?>(nil)

    func setPending(sha: String) { pending.withLock { $0 = sha } }
    func setSuccess(sha: String) { pending.withLock { if $0 == sha { $0 = nil } } }

    func install(on stub: HostingStub) {
        // 不给 avatar_url：PR 列表的头像走 AsyncImage（真网络），没地址就画首字母占位。
        let owner = #"{"id":2,"login":"lumen","full_name":"Lumen"}"#
        let repository = """
        {"name":"lumen","full_name":"lumen/lumen","owner":\(owner),"private":true,"fork":false,"archived":false,
         "html_url":"https://git.example.com/lumen/lumen","clone_url":"https://git.example.com/lumen/lumen.git",
         "default_branch":"main","updated_at":"2026-11-17T08:00:00+08:00","permissions":{"admin":true,"push":true,"pull":true}}
        """
        stub.on(Self.base, json: repository)
        func user(_ id: Int, _ login: String, _ name: String) -> String {
            #"{"id":\#(id),"login":"\#(login)","full_name":"\#(name)"}"#
        }
        let iso = ISO8601DateFormatter()
        func ago(_ hours: Double) -> String { iso.string(from: Date().addingTimeInterval(-hours * 3600)) }
        func pull(_ number: Int, _ title: String, _ head: String, _ author: String, updated: String) -> String {
            """
            {"id":\(number),"number":\(number),"title":"\(title)","body":"","state":"open","draft":false,"user":\(author),
             "head":{"ref":"\(head)","sha":"\(String(repeating: String(number), count: 40).prefix(40))","repo":\(repository)},
             "base":{"ref":"main","sha":"0000000000000000000000000000000000000000","repo":\(repository)},
             "html_url":"https://git.example.com/lumen/lumen/pulls/\(number)",
             "created_at":"\(updated)","updated_at":"\(updated)"}
            """
        }
        stub.on(Self.base + "/pulls", json: "[" + [
            pull(42, "feat(editor): 表格列对齐", "feature/markdown-tables", user(4, "mia", "Mia Chen"), updated: ago(0.6)),
            pull(41, "fix(sync): 跨时区的 updatedAt 比较", "fix/sync-timezone", user(5, "alex", "Alex Park"), updated: ago(14)),
        ].joined(separator: ",") + "]")
        stub.fallback { [self] request in
            let path = request.path.removingPercentEncoding ?? request.path
            guard path.hasPrefix("/api/v1/repos/lumen/lumen/commits/"), path.hasSuffix("/statuses") else { return nil }
            let sha = path.split(separator: "/").dropLast().last.map(String.init) ?? ""
            let running = self.pending.withLock { $0 == sha }
            // PR 的假 head（数字串）：一个通过、一个失败，显得真实一点。
            let failed = sha.hasPrefix("41")
            let state = running ? "pending" : (failed ? "failure" : "success")
            func status(_ id: Int, _ context: String, _ state: String, _ text: String) -> String {
                """
                {"id":\(id),"context":"\(context)","status":"\(state)","description":"\(text)",
                 "target_url":"https://git.example.com/lumen/lumen/actions/runs/\(id)",
                 "created_at":"2026-11-17T08:00:00+08:00","updated_at":"2026-11-17T08:0\(id):00+08:00"}
                """
            }
            let body = "[" + status(1, "ci/build", state, running ? "构建中" : "构建通过") + ","
                + status(2, "ci/test", state, running ? "测试中" : (failed ? "2 个用例失败" : "全部通过")) + "]"
            return (200, Data(body.utf8))
        }
    }
}

/// 头像：本地画的渐变圆 + 首字（不联网）。按候选地址里的 email 参数或 `/avatars/<login>` 找人。
nonisolated enum PromoAvatars {
    private static let people: [String: (initial: String, hue: CGFloat)] = [
        "lin.xiao": ("林", 0.58), "mia": ("M", 0.92), "yizhou": ("王", 0.08), "alex": ("A", 0.40),
        "zhou.ning": ("周", 0.75), "sam": ("S", 0.15), "lumen": ("L", 0.66),
    ]

    static let load: AvatarImageStore.LoadData = { url in
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var key: String?
        if let email = components?.queryItems?.first(where: { $0.name == "email" })?.value {
            key = email.split(separator: "@").first.map(String.init)
        } else if url.host() == "git.example.com", url.path().hasPrefix("/avatars/") {
            key = url.lastPathComponent
        }
        guard let key, let person = people[key] else { return nil }
        return png(initial: person.initial, hue: person.hue)
    }

    static func png(initial: String, hue: CGFloat, size: Int = 128) -> Data? {
        let space = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let top = NSColor(hue: hue, saturation: 0.55, brightness: 0.95, alpha: 1).cgColor
        let bottom = NSColor(hue: hue, saturation: 0.75, brightness: 0.70, alpha: 1).cgColor
        let gradient = CGGradient(colorsSpace: space, colors: [top, bottom] as CFArray, locations: [0, 1])!
        context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: CGFloat(size)), end: .zero, options: [])
        let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString, CGFloat(size) * 0.46, nil)
        let text = NSAttributedString(string: initial, attributes: [
            .font: font, .foregroundColor: CGColor(gray: 1, alpha: 0.95),
        ])
        let line = CTLineCreateWithAttributedString(text)
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        context.textPosition = CGPoint(x: (CGFloat(size) - bounds.width) / 2 - bounds.minX,
                                       y: (CGFloat(size) - bounds.height) / 2 - bounds.minY)
        CTLineDraw(line, context)
        guard let image = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }
}
