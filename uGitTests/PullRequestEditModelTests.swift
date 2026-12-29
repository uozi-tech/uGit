import Foundation
import HostingKit
import Testing
@testable import uGit

/// PR 详情里改正文：任务勾选框写回（先重读、冲突放弃、失败回滚）、编辑标题 / 描述对话框。托管 API 走 `HostingStub`。
@Suite("PR 详情：勾选框与编辑", .serialized)
@MainActor
struct PullRequestEditModelTests {
    typealias Harness = PullRequestDetailHarness

    /// JSON 字符串里的正文（换行写成 `\n` 转义）。
    private static let tasksJSON = "Plan:\\n\\n- [ ] lint\\n- [ ] test"
    private static let tasksBody = "Plan:\n\n- [ ] lint\n- [ ] test"

    /// 选中 #6，单个 PR 的接口返回带任务项的正文。
    private func harnessWithTasks() async throws -> Harness {
        let harness = try await Harness()
        harness.stub.on("\(Harness.api)/pulls/6", json: Harness.pullJSON(body: Self.tasksJSON))
        await harness.select()
        #expect(harness.pullRequest?.body == Self.tasksBody)
        return harness
    }

    @Test("能不能改：作者本人；或有推送 / 管理权限；权限不知道时允许；都不是则只读")
    func editPermission() {
        func pull(author: String?) -> HostingPullRequest {
            HostingPullRequest(number: 1, title: "t", author: author.map { HostingUser(id: 1, login: $0) },
                               head: HostingPullRequestRef(ref: "f", sha: "a"), base: HostingPullRequestRef(ref: "main", sha: "b"))
        }
        let readOnly = HostingRepositoryPermissions(admin: false, push: false, pull: true)
        #expect(HostingEditPermission.canEdit(author: pull(author: "Jacky").author, login: "jacky", permissions: readOnly), "作者本人（不分大小写）")
        #expect(HostingEditPermission.canEdit(author: pull(author: "other").author, login: "jacky", permissions: HostingRepositoryPermissions(push: true)))
        #expect(HostingEditPermission.canEdit(author: pull(author: "other").author, login: "jacky", permissions: HostingRepositoryPermissions(admin: true)))
        #expect(HostingEditPermission.canEdit(author: pull(author: "other").author, login: "jacky", permissions: nil), "拿不准就允许，交给平台判断")
        #expect(!HostingEditPermission.canEdit(author: pull(author: "other").author, login: "jacky", permissions: readOnly))
        #expect(!HostingEditPermission.canEdit(author: pull(author: nil).author, login: "jacky", permissions: readOnly))
    }

    @Test("勾选：先重读最新正文，再 PATCH 只带 body（翻转那一项），用返回的 PR 换掉列表里的")
    func toggleWritesBack() async throws {
        let harness = try await harnessWithTasks()
        defer { harness.stop() }
        let reads = harness.requests("GET", "/pulls/6").count
        harness.stub.on("\(Harness.api)/pulls/6", method: "PATCH", json: Harness.pullJSON(body: "Plan:\\n\\n- [ ] lint\\n- [x] test"))

        await harness.detail.thread.toggleTask(1)
        #expect(harness.requests("GET", "/pulls/6").count == reads + 1, "写回前重读一次")
        let body = try #require(harness.jsonBody(harness.requests("PATCH", "/pulls/6").last))
        #expect(body.count == 1, "只发正文：\(body)")
        #expect(body["body"] as? String == "Plan:\n\n- [ ] lint\n- [x] test")
        #expect(harness.pullRequest?.body == "Plan:\n\n- [ ] lint\n- [x] test")
        #expect(harness.detail.thread.taskError == nil)
        #expect(!harness.detail.thread.isSavingTask)
    }

    @Test("勾选：最新正文里上面多了内容照样翻同一项；任务项对不上就放弃、换成最新正文并提示已被改过")
    func toggleConflict() async throws {
        let harness = try await harnessWithTasks()
        defer { harness.stop() }

        // 别人在上面加了一段：同一项还对得上。
        harness.stub.on("\(Harness.api)/pulls/6", json: Harness.pullJSON(body: "Note.\\n\\n\(Self.tasksJSON)"))
        harness.stub.on("\(Harness.api)/pulls/6", method: "PATCH", json: Harness.pullJSON(body: "Note.\\n\\nPlan:\\n\\n- [x] lint\\n- [ ] test"))
        await harness.detail.thread.toggleTask(0)
        #expect(harness.jsonBody(harness.requests("PATCH", "/pulls/6").last)?["body"] as? String == "Note.\n\nPlan:\n\n- [x] lint\n- [ ] test")
        #expect(harness.detail.thread.taskError == nil)

        // 别人把第二项改了名：放弃，不发 PATCH。
        let patches = harness.requests("PATCH", "/pulls/6").count
        harness.stub.on("\(Harness.api)/pulls/6", json: Harness.pullJSON(body: "Note.\\n\\nPlan:\\n\\n- [x] lint\\n- [ ] e2e"))
        await harness.detail.thread.toggleTask(1)
        #expect(harness.requests("PATCH", "/pulls/6").count == patches)
        #expect(harness.pullRequest?.body == "Note.\n\nPlan:\n\n- [x] lint\n- [ ] e2e", "换成平台上的最新正文")
        #expect(harness.detail.thread.taskError?.contains("已被他人修改") == true)

        // 关掉提示后再勾，在新正文上照常写回。
        harness.detail.thread.dismissTaskError()
        harness.stub.on("\(Harness.api)/pulls/6", method: "PATCH", json: Harness.pullJSON(body: "Note.\\n\\nPlan:\\n\\n- [x] lint\\n- [x] e2e"))
        await harness.detail.thread.toggleTask(1)
        #expect(harness.pullRequest?.body == "Note.\n\nPlan:\n\n- [x] lint\n- [x] e2e")
        #expect(harness.detail.thread.taskError == nil)
    }

    @Test("勾选：写回失败（无权限）回滚成平台上的正文，原因带平台原话；重读失败也回滚")
    func toggleFailureRollsBack() async throws {
        let harness = try await harnessWithTasks()
        defer { harness.stop() }
        harness.stub.on("\(Harness.api)/pulls/6", method: "PATCH", status: 403, json: #"{"message":"user does not have write access"}"#)
        await harness.detail.thread.toggleTask(0)
        #expect(harness.pullRequest?.body == Self.tasksBody, "乐观改过的正文换回去")
        #expect(harness.detail.thread.taskError?.contains("user does not have write access") == true)
        #expect(!harness.detail.thread.isSavingTask)

        harness.detail.thread.dismissTaskError()
        harness.stub.on("\(Harness.api)/pulls/6", status: 500, json: #"{"message":"boom"}"#)
        let patches = harness.requests("PATCH", "/pulls/6").count
        await harness.detail.thread.toggleTask(0)
        #expect(harness.requests("PATCH", "/pulls/6").count == patches, "重读失败就不写")
        #expect(harness.pullRequest?.body == Self.tasksBody)
        #expect(harness.detail.thread.taskError != nil)
    }

    @Test("编辑：只发改过的字段；成功后换掉 PR、关掉对话框；标题为空不能保存；没改就直接关")
    func editSaves() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        await harness.select()
        let pullRequest = try #require(harness.pullRequest)
        let detail = harness.detail

        detail.thread.beginEdit(pullRequest)
        #expect(detail.thread.editDraft?.title == "feat: 新功能")
        #expect(detail.thread.editDraft?.body == "## Summary\n\nFixes `foo`.")

        // 没改：不发请求，直接关。
        await detail.thread.saveEdit()
        #expect(detail.thread.editDraft == nil)
        #expect(harness.requests("PATCH", "/pulls/6").isEmpty)

        // 标题清空：不能保存。
        detail.thread.beginEdit(pullRequest)
        detail.thread.editDraft?.title = "   "
        #expect(detail.thread.editDraft?.canSave == false)
        await detail.thread.saveEdit()
        #expect(harness.requests("PATCH", "/pulls/6").isEmpty)
        #expect(detail.thread.editDraft != nil)

        // 只改标题（前后空白去掉）：请求体只有 title。
        detail.thread.editDraft?.title = "  feat: 改过的标题 "
        harness.stub.on("\(Harness.api)/pulls/6", method: "PATCH", json: """
        { "id": 902, "number": 6, "user": { "id": 7, "login": "jacky" }, "title": "feat: 改过的标题", "body": "## Summary\\n\\nFixes `foo`.",
          "state": "open", "merged": false, "mergeable": true, "html_url": "https://git.example.com:3000/jacky/repo/pulls/6",
          "head": { "ref": "feature/x", "sha": "\(Harness.headSHA)", "repo": null },
          "base": { "ref": "main", "sha": "2222222222222222222222222222222222222222", "repo": null } }
        """)
        await detail.thread.saveEdit()
        let body = try #require(harness.jsonBody(harness.requests("PATCH", "/pulls/6").last))
        #expect(body.count == 1)
        #expect(body["title"] as? String == "feat: 改过的标题")
        #expect(detail.thread.editDraft == nil)
        #expect(detail.thread.editError == nil)
        #expect(harness.pullRequest?.title == "feat: 改过的标题")
        #expect(harness.model.pullRequests.first?.title == "feat: 改过的标题", "列表里的那份也换掉")
    }

    @Test("编辑：保存失败时对话框和草稿都留着，原因写进 editError；切到别的 PR 关掉对话框")
    func editFailureKeepsDraft() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        await harness.select()
        let pullRequest = try #require(harness.pullRequest)
        let detail = harness.detail

        detail.thread.beginEdit(pullRequest)
        detail.thread.editDraft?.body = "新的描述"
        harness.stub.on("\(Harness.api)/pulls/6", method: "PATCH", status: 403, json: #"{"message":"user does not have write access"}"#)
        await detail.thread.saveEdit()
        #expect(harness.jsonBody(harness.requests("PATCH", "/pulls/6").last)?["body"] as? String == "新的描述")
        #expect(harness.jsonBody(harness.requests("PATCH", "/pulls/6").last)?["title"] == nil)
        #expect(detail.thread.editDraft?.body == "新的描述", "草稿不丢")
        #expect(detail.thread.editError?.contains("user does not have write access") == true)
        #expect(!detail.thread.isSavingEdit)
        #expect(harness.pullRequest?.body == "## Summary\n\nFixes `foo`.")

        detail.thread.cancelEdit()
        #expect(detail.thread.editDraft == nil)
        #expect(detail.thread.editError == nil)

        detail.thread.beginEdit(pullRequest)
        detail.show(nil)
        #expect(detail.thread.editDraft == nil)
    }
}
