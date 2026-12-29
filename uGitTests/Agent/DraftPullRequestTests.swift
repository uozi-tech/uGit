import AgentKit
import AgentProviders
import AgentRuntime
import AppKit
import Foundation
import GitKit
import HostingKit
import SwiftUI
import Testing
@testable import uGit

/// M6 助手工具 `draft_pull_request`：按当前分支相对目标分支的提交与 diff 起草 PR（或用给定的标题 / 正文），
/// 填进新建 PR 表单并切到 PR 页；不创建 PR。真实 git（`UIFixture`），托管 API 走 `HostingStub`，AI 走假传输。
@Suite("助手：起草 PR", .serialized)
@MainActor
struct DraftPullRequestTests {
    @MainActor
    final class Harness {
        let fixture: UIFixture
        let model: RepositoryModel
        let hosting: HostingServices
        let hostingModel: RepositoryHostingModel
        let context: GitAgentContext
        var sections: [WorkspaceSection] = []

        /// main 上一个提交（也当作 origin/main），feature 分支再两个提交；remote 指向一个 Gitea 地址、有对应账号。
        init() async throws {
            fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["a.txt": "a\n"], message: "init", in: url)
            try await fixture.git("remote", "add", "origin", "https://git.example.com:3000/jacky/repo.git", in: url)
            try await fixture.git("update-ref", "refs/remotes/origin/main", "HEAD", in: url)
            try await fixture.git("switch", "--quiet", "-c", "feature", in: url)
            try await fixture.commit(["b.txt": "b\n"], message: "add b", in: url)
            try await fixture.commit(["c.txt": "c\n"], message: "add c", in: url)
            model = try await fixture.openRepository(url)
            let model = model
            #expect(await UIProbe.waitUntil {
                model.lastRefreshedAt != nil && model.branches.contains { $0.kind == .remote("origin") && $0.name == "main" }
            })

            let accounts = AccountStore(defaults: UserDefaults(suiteName: "uGitTests.accounts.\(UUID().uuidString)")!,
                                        tokens: InMemoryTokenStore(), isDevelopmentBuild: true)
            try accounts.upsert(HostingAccount(endpoint: .gitea("https://git.example.com:3000")!, login: "jacky", id: 7, token: "pat"))
            hosting = HostingServices(accounts: accounts, clientConfiguration: HostingStub().configuration, oauthInfo: nil)
            hostingModel = hosting.model(for: model)
            await hostingModel.syncTarget()
            #expect(hostingModel.context != nil)
            context = GitAgentContext(root: url, client: model.client, readOnly: false,
                                      bridge: AgentRepositoryBridge(repository: model, hosting: hosting))
            model.onRequestSection = { [weak self] in self?.sections.append($0) }
        }

        func run(_ arguments: String) async throws -> AgentToolResult {
            try await DraftPullRequestTool().run(arguments: arguments, context: context)
        }
    }

    @Test("给定标题 / 正文：填进表单草稿（目标是默认分支），切到 PR 页；没推送时提醒")
    func explicitTitleAndBody() async throws {
        let harness = try await Harness()
        defer { harness.model.stop() }
        #expect(GitAgentTools.all(readOnly: true).contains { $0.schema.name == "draft_pull_request" })
        #expect(DraftPullRequestTool().approvalRequirement(arguments: "{}") == .none)

        let result = try await harness.run(#"{"title":"Add b and c","body":"两个文件"}"#)
        #expect(!result.isError)
        #expect(result.content.contains("2 个提交"))
        #expect(result.content.contains("还没推送"))
        let draft = try #require(harness.hostingModel.pullRequestDraft)
        #expect(draft.base == "main")
        #expect(draft.title == "Add b and c")
        #expect(draft.body == "两个文件")
        #expect(harness.sections == [.pullRequests])
    }

    @Test("不给标题：用配置的模型按提交列表 + 三点 diff 生成（PR 提示词）；没配模型、找不到目标分支、和当前分支相同时报错")
    func generatedAndFailures() async throws {
        let harness = try await Harness()
        defer { harness.model.stop() }

        await #expect(throws: AgentToolFailure.self) { _ = try await harness.run("{}") }
        await #expect(throws: AgentToolFailure.self) { _ = try await harness.run(#"{"base":"nope","title":"x"}"#) }
        await #expect(throws: AgentToolFailure.self) { _ = try await harness.run(#"{"base":"feature","title":"x"}"#) }
        #expect(harness.hostingModel.pullRequestDraft == nil)

        let ai = AIServices.inMemory(defaults: harness.fixture.defaults)
        let provider = try ai.add(ProviderDraft(name: "Stub", kind: .openai, baseURL: "https://llm.example.invalid/v1"), apiKey: "k")
        ai.select(providerID: provider.id, model: "m")
        harness.model.ai = ai
        let transport = StubCompletionTransport(reply: #"{"title":"新增 b 与 c","description":"- 加了 b\n- 加了 c"}"#)
        harness.model.commitMessageGenerator = transport.generator

        let result = try await harness.run("{}")
        #expect(result.content.contains("新增 b 与 c"))
        let draft = try #require(harness.hostingModel.pullRequestDraft)
        #expect(draft.title == "新增 b 与 c")
        #expect(draft.body == "- 加了 b\n- 加了 c")
        let request = try #require(transport.requests.first?.httpBody.map { String(decoding: $0, as: UTF8.self) })
        #expect(request.contains("Pull Request"))
        #expect(request.contains("add b") && request.contains("add c"))
        #expect(request.contains("c.txt"))
        #expect(!request.contains("a.txt"), "三点 diff 只含分支自己的改动")
    }
}

extension UITests {
    /// 界面部分放进串行的界面测试组（挂测试窗口，不和别的窗口测试并行）。
    @Suite("新建 PR 表单（助手草稿）")
    struct PullRequestDraftForm {
        @Test("PR 页：有草稿就打开新建表单，标题 / 正文已填好，读走后清空草稿")
        func formPicksUpDraft() async throws {
            let harness = try await DraftPullRequestTests.Harness()
            defer { harness.model.stop() }
            harness.hostingModel.pullRequestDraft = .init(base: "main", title: "Drafted title", body: "Drafted body")
            let view = PullRequestsView(repository: harness.model).environment(harness.hosting)
            let window = await UIProbe.mount(view, size: NSSize(width: 1000, height: 640))
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)
            #expect(await UIProbe.waitUntil { harness.hostingModel.pullRequestDraft == nil })
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "新建 PR" } != nil)
            #expect(await UIProbe.waitUntil {
                UIProbe.editableTextFields(in: content).contains { $0.stringValue == "Drafted title" }
            })
            let texts = UIProbe.views(of: NSTextView.self, in: content).map(\.string)
            #expect(texts.contains("Drafted body"))
        }
    }
}
