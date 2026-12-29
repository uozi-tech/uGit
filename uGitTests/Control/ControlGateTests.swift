import Foundation
import Testing
import UControlKit
@testable import uGit

/// 命令行接口的门禁矩阵（计划 §6.2）：`control.enabled` → `control.allowWrites` → 仓库级只读，
/// 每个动作在每种开关组合下的结果都钉死在这里。改门禁的人先让这里红。
@Suite("命令行门禁矩阵")
@MainActor
struct ControlGateTests {
    /// 门禁本身拒绝时的码。别的失败（找不到 remote、AI 没配）说明已经过了门禁。
    private static let gateCodes: Set<String> = [
        ControlFailureCode.controlDisabled, "writes_disabled", ControlProtocol.repositoryReadOnlyCode,
    ]

    private func request(_ action: ControlAction, _ harness: ControlHarness) -> ControlRequest {
        // 参数给齐，确保失败只可能来自门禁（标题 / 编号缺失之类的校验不能抢先报错）。
        ControlRequest(id: UUID().uuidString, action: action, repository: harness.path, number: 1, title: "t",
                       summary: "s", timeout: 1, cleanupItems: [ControlCleanupSelection(id: "branch:refs/heads/x", token: "t")],
                       entries: ["x"])
    }

    @Test("动作的门禁等级与「是否写仓库」是固定表")
    func actionTable() {
        let mutation: Set<ControlAction> = [.prCreate, .review, .cleanupApply, .cleanupUndo]
        // `cleanup-undo` 的仓库来自每条记录，在 handler 里逐条判只读。
        let writesRepository: Set<ControlAction> = [.prCreate, .review, .cleanupApply]
        for action in ControlAction.allCases {
            switch action {
            case .ping: #expect(action.gate == .always)
            default: #expect(action.gate == (mutation.contains(action) ? .mutation : .enabled), "\(action.rawValue)")
            }
            #expect(action.writesRepository == writesRepository.contains(action), "\(action.rawValue)")
        }
        let longLived: Set<ControlAction> = [.review, .cleanupScan, .cleanupApply]
        for action in ControlAction.allCases {
            #expect((action.occupancy == .longLived) == longLived.contains(action), "\(action.rawValue)")
        }
        // 线上 rawValue 随 ugitctl 与技能发版，不能改。
        #expect(ControlAction.allCases.map(\.rawValue) == [
            "ping", "repos", "accounts", "pr-list", "pr-view", "pr-create", "ci-status", "draft-message", "reveal", "review",
            "cleanup-scan", "cleanup-apply", "cleanup-log", "cleanup-undo",
        ])
    }

    @Test("主开关关：ping 照常，其余一律 control_disabled，并带上开关状态")
    func controlDisabled() async throws {
        let harness = try await ControlHarness()
        for action in ControlAction.allCases {
            let response = await harness.send(request(action, harness))
            if action == .ping {
                #expect(response.ok)
                #expect(response.app?.controlEnabled == false)
            } else {
                #expect(response.code == ControlFailureCode.controlDisabled, "\(action.rawValue) → \(response.code)")
                #expect(response.app?.controlEnabled == false, "\(action.rawValue) 拒绝时要报告开关状态")
            }
        }
        #expect(harness.reviews.pending.isEmpty)
        #expect(harness.revealed.isEmpty)
    }

    @Test("主开关开、写开关关：读动作过门禁，pr-create / review 是 writes_disabled")
    func writesDisabled() async throws {
        let harness = try await ControlHarness()
        harness.enable(writes: false)
        for action in ControlAction.allCases {
            let response = await harness.send(request(action, harness))
            if action.gate == .mutation {
                #expect(response.code == "writes_disabled", "\(action.rawValue) → \(response.code)")
            } else {
                #expect(!Self.gateCodes.contains(response.code), "\(action.rawValue) 不该被门禁拦：\(response.code)")
            }
        }
        #expect(harness.reviews.pending.isEmpty)
    }

    @Test("两个开关都开、仓库只读：写动作 repository_readonly，读动作不受影响")
    func repositoryReadOnly() async throws {
        let harness = try await ControlHarness()
        harness.enable(writes: true)
        harness.access.setReadOnly(true, for: harness.path)
        for action in ControlAction.allCases {
            let response = await harness.send(request(action, harness))
            if action.writesRepository {
                #expect(response.code == ControlProtocol.repositoryReadOnlyCode, "\(action.rawValue) → \(response.code)")
            } else {
                #expect(!Self.gateCodes.contains(response.code), "\(action.rawValue) 不该被门禁拦：\(response.code)")
            }
        }
        // 只读按仓库判：经子目录指过去也一样。
        let sub = harness.repository.appendingPathComponent("docs")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        var review = request(.review, harness)
        review.repository = sub.path
        #expect(await harness.send(review).code == ControlProtocol.repositoryReadOnlyCode)
        #expect(harness.reviews.pending.isEmpty)
    }

    @Test("全部放开：写动作过门禁（这里没有改动、没有 remote，落到各自的业务错误）")
    func everythingAllowed() async throws {
        let harness = try await ControlHarness()
        harness.enable(writes: true)
        #expect(await harness.send(request(.review, harness)).code == "nothing_to_commit")
        #expect(await harness.send(request(.prCreate, harness)).code == "remote_not_found")
        #expect(await harness.send(request(.draftMessage, harness)).code == "ai_not_configured")
        let reveal = await harness.send(request(.reveal, harness))
        #expect(reveal.ok)
    }

    @Test("handler 接上之前一律 app_not_ready（含 ping）")
    func notReady() async {
        let suite = "uGitTests.control.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ControlGateSettings(keys: ControlProtocol.defaultsKeys, defaults: defaults)
        settings.isEnabled = true
        let handler = ControlHandler(settings: settings)
        let response = await handler.handle(ControlRequest(id: "1", action: .ping))
        #expect(response.code == ControlFailureCode.appNotReady)
        #expect(defaults.object(forKey: ControlProtocol.defaultsKeys.enabled) as? Bool == true)
    }
}
