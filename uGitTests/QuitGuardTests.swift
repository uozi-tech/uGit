import AppKit
import Foundation
import Testing
@testable import uGit

/// U11：⌘Q 时有写操作在跑先确认；确认后取消操作再退出，取消则不退出。
@Suite("退出确认")
struct QuitGuardTests {
    /// 打开一个真实仓库的窗口；`quitGuard` 的答复记进 `replies`，不碰 `NSApp`。
    @MainActor
    final class Harness {
        let fixture: UIFixture
        let guardian = QuitGuard()
        let window: WindowModel
        var replies: [Bool] = []

        init() async throws {
            fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            window = fixture.makeWindowModel()
            window.quitGuard = guardian
            guardian.register(window)
            guardian.activate = {}
            guardian.reply = { [unowned self] in self.replies.append($0) }
            window.open(path: url.path)
        }

        var repository: RepositoryModel { window.repository! }

        /// 起一个 10 秒的「写操作」（可被取消）。
        func startLongOperation() {
            repository.perform("正在推送…", kind: .push, failureTitle: "推送失败") {
                try await Task.sleep(for: .seconds(10))
            }
        }
    }

    @Test("没有操作在跑：直接退出，不弹确认")
    @MainActor
    func idleTerminatesNow() async throws {
        let harness = try await Harness()
        defer { harness.window.closeRepository() }
        #expect(harness.guardian.shouldTerminate() == .terminateNow)
        #expect(harness.window.quitConfirmation == nil)
    }

    @Test("有操作在跑：延后退出并在窗口里确认；选「不退出」答复 false、操作继续")
    @MainActor
    func busyAsksThenCancel() async throws {
        let harness = try await Harness()
        defer { harness.repository.cancelForQuit(); harness.window.closeRepository() }
        harness.startLongOperation()

        #expect(harness.guardian.shouldTerminate() == .terminateLater)
        let confirmation = try #require(harness.window.quitConfirmation)
        #expect(confirmation.activities == ["正在推送…"])
        #expect(confirmation.message.contains("正在推送…"))
        // 再按一次 ⌘Q 不重复弹。
        #expect(harness.guardian.shouldTerminate() == .terminateLater)

        harness.guardian.cancelQuit()
        #expect(harness.replies == [false])
        #expect(harness.window.quitConfirmation == nil)
        #expect(harness.repository.activity != nil)
    }

    @Test("选「退出」：取消操作、等它收尾后答复 true")
    @MainActor
    func busyConfirmCancelsThenQuits() async throws {
        let harness = try await Harness()
        defer { harness.window.closeRepository() }
        harness.guardian.settleTimeout = .seconds(8)
        harness.startLongOperation()
        _ = harness.guardian.shouldTerminate()

        let started = ContinuousClock.now
        harness.guardian.confirmQuit()
        #expect(await UIProbe.waitUntil(timeout: .seconds(9)) { !harness.replies.isEmpty })
        #expect(harness.replies == [true])
        #expect(harness.repository.activity == nil, "操作应已被取消")
        #expect(ContinuousClock.now - started < .seconds(5), "取消后应当很快收尾，不该等满超时")
    }

    @Test("自动更新重启：空闲时不推迟")
    @MainActor
    func updateRelaunchIdleProceeds() async throws {
        let harness = try await Harness()
        defer { harness.window.closeRepository() }
        var resumed = 0
        #expect(harness.guardian.postponeWhileBusy { resumed += 1 } == false)
        try await Task.sleep(for: .milliseconds(100))
        #expect(resumed == 0, "没推迟就不该再调 resume（Sparkle 自己接着走）")
        #expect(harness.replies.isEmpty)
    }

    @Test("自动更新重启：窗口里有写操作时推迟，操作收尾后才放行，不弹退出确认")
    @MainActor
    func updateRelaunchWaitsForWindowOperation() async throws {
        let harness = try await Harness()
        defer { harness.window.closeRepository() }
        harness.guardian.idlePollInterval = .milliseconds(20)
        harness.startLongOperation()

        var resumed = 0
        #expect(harness.guardian.postponeWhileBusy { resumed += 1 })
        try await Task.sleep(for: .milliseconds(200))
        #expect(resumed == 0, "操作还在跑，不能放行重启")
        #expect(harness.window.quitConfirmation == nil, "装更新推迟时不弹「中断操作」的确认")
        #expect(harness.repository.activity != nil, "推迟期间不取消用户的操作")

        harness.repository.cancelForQuit()   // 模拟操作自然收尾
        #expect(await UIProbe.waitUntil(timeout: .seconds(5)) { resumed == 1 })
        #expect(harness.replies.isEmpty, "放行重启不经 AppKit 答复，之后 Sparkle 的退出事件再走 shouldTerminate")
        #expect(harness.guardian.shouldTerminate() == .terminateNow)
    }
}

extension UITests {
    /// 退出确认框挂在主窗口里，按钮经 AX 按下。
    @Suite("退出确认框")
    struct QuitConfirmationUI {
        @Test("确认框显示操作名；按「退出」答复退出；标题「退出 uGit？」")
        func modalConfirms() async throws {
            let harness = try await QuitGuardTests.Harness()
            defer { harness.window.closeRepository() }
            harness.startLongOperation()
            _ = harness.guardian.shouldTerminate()

            let window = await UIProbe.mount(MainWindowView(window: harness.window), size: NSSize(width: 1100, height: 700))
            defer { UIProbe.close(window) }
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("退出 uGit？") } != nil)
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("还有操作正在进行") } != nil)
            let quit = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "退出" })
            #expect(quit.press())
            #expect(await UIProbe.waitUntil { harness.replies == [true] })
        }
    }
}
