import Foundation
import Testing
import UControlKit
@testable import uGit

/// 命令行动作翻成 uGit 自己的状态：仓库列表、reveal、draft-message（桩模型）、review 的各种结局。
/// 门禁见 `ControlGateTests`，端到端（真 socket + 真 `ugitctl`）见 `ControlEndToEndTests`。
@Suite("命令行动作")
@MainActor
struct ControlHandlerTests {
    @Test("repos：列出已管理的仓库，带只读与打开状态；不含令牌之类的东西")
    func repos() async throws {
        let harness = try await ControlHarness()
        harness.enable()
        harness.access.setReadOnly(true, for: harness.path)
        let response = await harness.send(ControlRequest(id: "1", action: .repos))
        #expect(response.ok)
        let repository = try #require(response.repositories?.first)
        #expect(response.repositories?.count == 1)
        #expect(RepositoryAccess.normalized(repository.path) == RepositoryAccess.normalized(harness.path))
        #expect(repository.readOnly)
        #expect(!repository.open)

        let accounts = await harness.send(ControlRequest(id: "2", action: .accounts))
        #expect(accounts.ok)
        #expect(accounts.accounts == [])
    }

    @Test("reveal：提交解析成完整 sha，文件转成相对路径，交给窗口定位")
    func reveal() async throws {
        let harness = try await ControlHarness()
        harness.enable()
        let head = try await harness.git("rev-parse", "HEAD")
        let response = await harness.send(ControlRequest(
            id: "1", action: .reveal, repository: harness.path, ref: "HEAD", path: harness.repository.appendingPathComponent("README.md").path))
        #expect(response.ok)
        let target = try #require(harness.revealed.last)
        #expect(target.commit == head)
        #expect(target.file == "README.md")

        let missing = await harness.send(ControlRequest(id: "2", action: .reveal, repository: harness.path, ref: "no-such-ref"))
        #expect(missing.code == "commit_not_found")
        let outside = await harness.send(ControlRequest(id: "3", action: .reveal, repository: harness.path, path: "../elsewhere.txt"))
        #expect(outside.code == ManagedRepositoryResolver.pathOutsideCode)
        #expect(harness.revealed.count == 1)
    }

    @Test("draft-message：没配模型 → ai_not_configured；暂存区为空 → nothing_to_commit")
    func draftMessagePreconditions() async throws {
        let transport = StubCompletionTransport(reply: "{\"title\":\"x\"}")
        let harness = try await ControlHarness(generator: transport.generator)
        harness.enable()
        #expect(await harness.send(ControlRequest(id: "1", action: .draftMessage, repository: harness.path)).code == "ai_not_configured")
        try harness.configureAI()
        #expect(await harness.send(ControlRequest(id: "2", action: .draftMessage, repository: harness.path)).code == "nothing_to_commit")
        #expect(transport.requests.isEmpty, "没有 diff 时不该发请求")
    }

    @Test("draft-message：按暂存区（或 --path 的文件）生成；diff 进请求体，结果不提交")
    func draftMessage() async throws {
        let transport = StubCompletionTransport(reply: "{\"title\":\"添加笔记\",\"description\":\"记录一下\"}")
        let harness = try await ControlHarness(generator: transport.generator)
        harness.enable()
        try harness.configureAI()
        try harness.write("notes.txt", "remember the milk\n")

        let response = await harness.send(ControlRequest(id: "1", action: .draftMessage, repository: harness.path, paths: ["notes.txt"]))
        #expect(response.ok, "\(response.code) \(response.message)")
        #expect(response.commitMessage?.title == "添加笔记")
        #expect(response.commitMessage?.description == "记录一下")

        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://llm.example.invalid/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        #expect(body.contains("remember the milk"))
        #expect(body.contains("stub-model"))

        // 只是预览：真实暂存区与提交历史都没动。
        #expect(try await harness.git("diff", "--cached", "--name-only").isEmpty)
        #expect(try await harness.git("rev-list", "--count", "HEAD") == "1")
    }

    @Test("review：用户确认 → 按改过的说明提交指定路径，返回新提交")
    func reviewApproved() async throws {
        let harness = try await ControlHarness()
        harness.enable(writes: true)
        try harness.write("notes.txt", "remember the milk\n")
        try harness.write("other.txt", "not part of this commit\n")

        let pending = Task { @MainActor in
            await harness.send(ControlRequest(id: "1", action: .review, repository: harness.path, summary: "Add notes",
                                              description: "draft", paths: ["notes.txt"], timeout: 60))
        }
        let request = try #require(await harness.waitForPendingReview())
        #expect(request.summary == "Add notes")
        #expect(request.paths == ["notes.txt"])
        #expect(request.diff.contains("remember the milk"))
        #expect(!request.diff.contains("not part of this commit"))
        // 第二个审阅不能插队。
        let second = await harness.send(ControlRequest(id: "2", action: .review, repository: harness.path, summary: "again", timeout: 1))
        #expect(second.code == "review_pending")

        await harness.reviews.approve(request.id, summary: "添加笔记", description: "用户改过的说明")
        let response = await pending.value
        #expect(response.ok)
        #expect(response.code == "committed")
        let sha = try #require(response.review?.commit)
        #expect(try await harness.git("rev-parse", "HEAD") == sha)
        #expect(try await harness.git("log", "-1", "--format=%B") == "添加笔记\n\n用户改过的说明")
        #expect(try await harness.git("show", "--name-only", "--format=", "HEAD") == "notes.txt")
        #expect(try await harness.git("status", "--porcelain").contains("other.txt"))
        #expect(harness.reviews.pending.isEmpty)
    }

    @Test("review：用户拒绝 / 超时都不提交")
    func reviewRejectedAndTimeout() async throws {
        let harness = try await ControlHarness()
        harness.enable(writes: true)
        try harness.write("notes.txt", "x\n")
        try await harness.git("add", "notes.txt")

        let rejected = Task { @MainActor in
            await harness.send(ControlRequest(id: "1", action: .review, repository: harness.path, summary: "s", timeout: 60))
        }
        let request = try #require(await harness.waitForPendingReview())
        harness.reviews.reject(request.id)
        #expect(await rejected.value.code == "review_rejected")

        let timedOut = await harness.send(ControlRequest(id: "2", action: .review, repository: harness.path, summary: "s", timeout: 1))
        #expect(timedOut.code == "review_timeout")
        #expect(timedOut.review?.decision == "withdrawn")
        #expect(try await harness.git("rev-list", "--count", "HEAD") == "1")
        #expect(harness.reviews.pending.isEmpty)
    }

    @Test("review：路径越界、缺标题直接拒绝，不进审阅")
    func reviewValidation() async throws {
        let harness = try await ControlHarness()
        harness.enable(writes: true)
        let outside = await harness.send(ControlRequest(
            id: "1", action: .review, repository: harness.path, summary: "s", paths: ["../../etc/hosts"]))
        #expect(outside.code == ManagedRepositoryResolver.pathOutsideCode)
        let gitDir = await harness.send(ControlRequest(id: "2", action: .review, repository: harness.path, summary: "s", paths: [".git/config"]))
        #expect(gitDir.code == ManagedRepositoryResolver.pathOutsideCode)
        let noSummary = await harness.send(ControlRequest(id: "3", action: .review, repository: harness.path, summary: "  "))
        #expect(noSummary.code == ControlFailureCode.invalidRequest)
        let unmanaged = await harness.send(ControlRequest(id: "4", action: .review, repository: "/tmp", summary: "s"))
        #expect(unmanaged.code == ManagedRepositoryResolver.notFoundCode)
        #expect(harness.reviews.pending.isEmpty)
    }
}

/// `ReviewCenter` 本身：提交失败留着审阅、空标题、调用方断开即撤回。
@Suite("审阅中心")
@MainActor
struct ReviewCenterTests {
    private func makeRequest(_ harness: ControlHarness, paths: [String] = []) -> ReviewCenter.Request {
        ReviewCenter.Request(id: UUID(), repositoryPath: harness.path, repositoryTitle: "project", summary: "s",
                             description: "", paths: paths, diff: "diff", createdAt: Date())
    }

    @Test("提交失败（没有可提交的东西）：审阅留着、记下原因；空标题不提交")
    func failureKeepsRequest() async throws {
        let harness = try await ControlHarness()
        let request = makeRequest(harness)
        let waiting = Task { @MainActor in await harness.reviews.submit(request, timeout: .seconds(60)) }
        _ = try #require(await harness.waitForPendingReview())

        await harness.reviews.approve(request.id, summary: "   ", description: "")
        #expect(harness.reviews.failures[request.id] != nil)
        #expect(harness.reviews.request(id: request.id) != nil)

        await harness.reviews.approve(request.id, summary: "nothing staged", description: "")
        #expect(harness.reviews.failures[request.id] != nil, "暂存区为空时 git commit 失败，原因要留给面板显示")
        #expect(harness.reviews.request(id: request.id) != nil)
        #expect(!harness.reviews.committing.contains(request.id))

        harness.reviews.reject(request.id)
        #expect(await waiting.value == .rejected)
        #expect(harness.reviews.failures[request.id] == nil)
        #expect(try await harness.git("rev-list", "--count", "HEAD") == "1")
    }

    @Test("调用方取消（客户端断开）：审阅撤回")
    func cancellationWithdraws() async throws {
        let harness = try await ControlHarness()
        let request = makeRequest(harness)
        let waiting = Task { @MainActor in await harness.reviews.submit(request, timeout: .seconds(60)) }
        _ = try #require(await harness.waitForPendingReview())
        waiting.cancel()
        #expect(await waiting.value == .withdrawn)
        #expect(await UIProbe.waitUntil { harness.reviews.pending.isEmpty })
    }

    @Test("新审阅进来时通知 app（露出窗口），提交后通知刷新")
    func hooks() async throws {
        let harness = try await ControlHarness()
        try harness.write("a.txt", "a\n")
        var shown: [UUID] = []
        var refreshed: [String] = []
        harness.reviews.onRequest = { shown.append($0.id) }
        harness.reviews.onCommitted = { refreshed.append($0) }
        let request = makeRequest(harness, paths: ["a.txt"])
        let waiting = Task { @MainActor in await harness.reviews.submit(request, timeout: .seconds(60)) }
        _ = try #require(await harness.waitForPendingReview())
        #expect(shown == [request.id])
        await harness.reviews.approve(request.id, summary: "add a", description: "")
        guard case .committed(let sha, let summary, _) = await waiting.value else {
            Issue.record("应当提交成功")
            return
        }
        #expect(summary == "add a")
        #expect(try await harness.git("rev-parse", "HEAD") == sha)
        #expect(refreshed == [harness.path])
    }
}
