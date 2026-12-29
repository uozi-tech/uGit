import Foundation
import Testing
import UControlKit
@testable import uGit

/// 验收链路（计划 §7 M5）：AI 工具经 `ugit` 技能「生成 message → 推到 app 审阅 → 用户确认提交」。
///
/// 真起一个 UControlKit 的 `ControlSocketServer`（uGit 的请求 / 响应类型 + 真实 `ControlHandler`），
/// 用仓库里的 `scripts/ugitctl` 连它：`ugitctl review --draft --path …` 先让 uGit 用（桩）模型写说明，
/// 再把提交推进 `ReviewCenter`；这里**代替用户**在审阅面板上改标题、点提交，最后看提交真的落进了仓库，
/// 客户端拿到新提交的 sha。唯一没覆盖的是用户在真窗口里点按钮那一下（`ReviewSheet` 的按钮直接调
/// `ReviewCenter.approve`，与这里调用的是同一个方法）。
@Suite("命令行端到端", .serialized)
@MainActor
struct ControlEndToEndTests {
    /// `ugitctl` 在仓库里的位置：uGitTests/Control/ → 仓库根。
    nonisolated private static let clientPath = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "scripts/ugitctl").path

    /// 必须落在 `/tmp`：测试宿主的临时目录是 `/var/folders/…` 长路径，加上文件名会顶穿 `sun_path` 的 104 字节。
    private static func makeSocketURL() -> URL {
        URL(fileURLWithPath: "/tmp/ugit-ctl-\(UUID().uuidString.prefix(8)).sock")
    }

    private func startServer(_ harness: ControlHarness, at socketURL: URL) async throws -> ControlSocketServer<ControlRequest, ControlResponse> {
        var limits = ControlProtocol.serverLimits
        // 出问题时秒级失败；审阅等待期间靠 `ControlActivity.touch()` 续期，2 秒一次。
        limits.handlerIdleTimeout = 10
        limits.heartbeatInterval = 1
        let handler = harness.handler
        let server = ControlSocketServer<ControlRequest, ControlResponse>(
            socketURL: socketURL, appName: "uGit", limits: limits, handler: { request in await handler.handle(request) })
        #expect(server.start() == nil)
        for _ in 0..<250 where !FileManager.default.fileExists(atPath: socketURL.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(FileManager.default.fileExists(atPath: socketURL.path), "socket 没有在 5 秒内就绪")
        return server
    }

    /// 在后台线程跑客户端：handler 在 MainActor 上，主线程不能被 `waitUntilExit()` 堵住。
    nonisolated private static func runClient(_ arguments: [String], socket: URL, in directory: URL) async throws -> (output: String, status: Int32) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                do {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                    process.arguments = ["python3", "-I", clientPath] + arguments
                    var environment = ProcessInfo.processInfo.environment
                    environment["UGIT_CONTROL_SOCKET"] = socket.path
                    process.environment = environment
                    process.currentDirectoryURL = directory
                    let output = Pipe()
                    process.standardOutput = output
                    process.standardError = output
                    try process.run()
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    continuation.resume(returning: (String(decoding: data, as: UTF8.self), process.terminationStatus))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func json(_ text: String) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any], "不是 JSON：\(text)")
    }

    @Test("ugitctl review --draft：生成说明 → 进审阅 → 用户改标题确认 → 提交落地，客户端拿到 sha")
    func draftReviewConfirmCommit() async throws {
        try #require(FileManager.default.fileExists(atPath: Self.clientPath), "找不到 \(Self.clientPath)")
        let transport = StubCompletionTransport(reply: "{\"title\":\"添加购物清单\",\"description\":\"记下要买的东西。\"}")
        let harness = try await ControlHarness(generator: transport.generator)
        harness.enable(writes: true)
        try harness.configureAI()
        try harness.write("notes.txt", "remember the milk\n")
        try harness.write("scratch.txt", "not part of the commit\n")

        let socket = Self.makeSocketURL()
        let server = try await startServer(harness, at: socket)
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: socket)
        }

        // 客户端在仓库目录里跑（`--repo` 缺省为当前目录），相对路径由客户端转成绝对路径。
        let repository = harness.repository
        let client = Task.detached {
            try await Self.runClient(["review", "--draft", "--path", "notes.txt", "--timeout", "120"], socket: socket, in: repository)
        }

        // 审阅进入 app 状态：说明来自模型，diff 只含 --path 指定的文件，真实暂存区没动。
        let request = try #require(await harness.waitForPendingReview(), "审阅没有进入 ReviewCenter")
        #expect(request.summary == "添加购物清单")
        #expect(request.description == "记下要买的东西。")
        #expect(request.paths == ["notes.txt"])
        #expect(request.diff.contains("remember the milk"))
        #expect(!request.diff.contains("not part of the commit"))
        #expect(try await harness.git("diff", "--cached", "--name-only").isEmpty)
        #expect(try await harness.git("rev-list", "--count", "HEAD") == "1", "用户确认之前不能提交")
        #expect(transport.requests.count == 1)

        // 模拟用户：改一下标题，点「提交」。
        await harness.reviews.approve(request.id, summary: "添加购物清单（牛奶）", description: request.description)

        let (output, status) = try await client.value
        #expect(status == 0, "退出码 \(status)：\(output)")
        let response = try json(output)
        #expect(response["ok"] as? Bool == true)
        #expect(response["code"] as? String == "committed")
        let review = try #require(response["review"] as? [String: Any])
        let sha = try #require(review["commit"] as? String)
        #expect(review["summary"] as? String == "添加购物清单（牛奶）")

        #expect(try await harness.git("rev-parse", "HEAD") == sha)
        #expect(try await harness.git("log", "-1", "--format=%s") == "添加购物清单（牛奶）")
        #expect(try await harness.git("show", "--name-only", "--format=", "HEAD") == "notes.txt")
        #expect(try await harness.git("status", "--porcelain") == "?? scratch.txt")
    }

    @Test("ugitctl 经真 socket：门禁拒绝的码与退出码（主开关 3 / 写开关 3 / 只读 3 / 越界 4）")
    func gatesThroughClient() async throws {
        try #require(FileManager.default.fileExists(atPath: Self.clientPath))
        let harness = try await ControlHarness()
        let socket = Self.makeSocketURL()
        let server = try await startServer(harness, at: socket)
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: socket)
        }
        let repository = harness.repository

        let ping = try await Self.runClient(["ping"], socket: socket, in: repository)
        #expect(ping.status == 0, "\(ping.output)")
        #expect((try json(ping.output)["app"] as? [String: Any])?["controlEnabled"] as? Bool == false)

        let disabled = try await Self.runClient(["repos"], socket: socket, in: repository)
        #expect(try json(disabled.output)["code"] as? String == "control_disabled")
        #expect(disabled.status == 3)

        harness.enable(writes: false)
        let repos = try await Self.runClient(["repos"], socket: socket, in: repository)
        #expect(repos.status == 0, "\(repos.output)")
        let writes = try await Self.runClient(["review", "--summary", "s"], socket: socket, in: repository)
        #expect(try json(writes.output)["code"] as? String == "writes_disabled")
        #expect(writes.status == 3)

        harness.enable(writes: true)
        harness.access.setReadOnly(true, for: harness.path)
        let readOnly = try await Self.runClient(["review", "--summary", "s"], socket: socket, in: repository)
        #expect(try json(readOnly.output)["code"] as? String == "repository_readonly")
        #expect(readOnly.status == 3)

        let outside = try await Self.runClient(["reveal", "--path", "/etc/hosts"], socket: socket, in: repository)
        #expect(try json(outside.output)["code"] as? String == "path_outside_repository")
        #expect(outside.status == 4)

        let notFound = try await Self.runClient(["reveal"], socket: socket, in: URL(fileURLWithPath: "/tmp"))
        #expect(try json(notFound.output)["code"] as? String == "repository_not_found")
        #expect(notFound.status == 4)
        #expect(harness.reviews.pending.isEmpty)
    }

    @Test("ugitctl cleanup scan：字段名与服务端对得上；客户端在 worktree 里跑时它被保留，--all 不需要仓库参数")
    func cleanupScanThroughClient() async throws {
        try #require(FileManager.default.fileExists(atPath: Self.clientPath))
        let harness = try await ControlHarness()
        harness.enable()
        let worktree = harness.fixture.scratch.appendingPathComponent("project-wt", isDirectory: true)
        try await harness.git("worktree", "add", "--quiet", "-b", "parked", worktree.path)
        let socket = Self.makeSocketURL()
        let server = try await startServer(harness, at: socket)
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: socket)
        }

        // 在 worktree 里跑（它没加进库，所以用 --repo 指主仓库）：客户端把当前目录经 cwd 传过去，worktree 判成 in_use。
        let scan = try await Self.runClient(["cleanup", "scan", "--repo", harness.path], socket: socket, in: worktree)
        #expect(scan.status == 0, "\(scan.output)")
        let cleanup = try #require(try json(scan.output)["cleanup"] as? [String: Any])
        let repositories = try #require(cleanup["repositories"] as? [[String: Any]])
        let items = try #require(repositories.first?["items"] as? [[String: Any]])
        let linked = try #require(items.first { ($0["kind"] as? String) == "worktree" && ($0["branch"] as? String) == "parked" })
        #expect(linked["reasons"] as? [String] == ["in_use"])
        #expect(linked["verdict"] as? String == "keep")

        let all = try await Self.runClient(["cleanup", "scan", "--all", "--include-remote", "--format", "text"], socket: socket, in: URL(fileURLWithPath: "/tmp"))
        #expect(all.status == 0, "\(all.output)")
        #expect(all.output.contains("[keep  ] worktree"))
        #expect(all.output.contains("main_worktree"))
    }

    @Test("ugitctl cleanup apply --from：按扫描结果挑「可清理」项 → 用户在面板确认 → 删除；log 看记录，undo 恢复")
    func cleanupApplyThroughClient() async throws {
        try #require(FileManager.default.fileExists(atPath: Self.clientPath))
        let harness = try await ControlHarness()
        harness.enable(writes: true)
        try await harness.git("branch", "done")
        let sha = try await harness.git("rev-parse", "done")
        let socket = Self.makeSocketURL()
        let server = try await startServer(harness, at: socket)
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: socket)
        }

        let scan = try await Self.runClient(["cleanup", "scan"], socket: socket, in: harness.repository)
        #expect(scan.status == 0, "\(scan.output)")
        let scanFile = harness.fixture.scratch.appendingPathComponent("scan.json")
        try Data(scan.output.utf8).write(to: scanFile)

        async let applied = Self.runClient(["cleanup", "apply", "--from", scanFile.path, "--format", "text"],
                                           socket: socket, in: harness.repository)
        let pending = try #require(await harness.waitForPendingCleanup())
        // 只有 safe 项被挑进来（main 是 keep，主工作树是 keep）。
        #expect(pending.items.map(\.item.id) == ["branch:refs/heads/done"])
        harness.cleanups.approve(pending.id, selected: Set(pending.items.map(\.id)))
        let result = try await applied
        #expect(result.status == 0, "\(result.output)")
        #expect(result.output.contains("[deleted    ] branch"))
        #expect(result.output.contains("ugitctl cleanup undo"))
        #expect(try await harness.git("branch", "--list", "done").isEmpty)

        let log = try await Self.runClient(["cleanup", "log"], socket: socket, in: harness.repository)
        let entries = try #require(try json(log.output)["cleanupLog"] as? [[String: Any]])
        let entry = try #require(entries.first?["id"] as? String)
        let undo = try await Self.runClient(["cleanup", "undo", entry, "--format", "text"], socket: socket, in: harness.repository)
        #expect(undo.status == 0, "\(undo.output)")
        #expect(undo.output.contains("[restored   ]"))
        #expect(try await harness.git("rev-parse", "done") == sha)
    }
}
