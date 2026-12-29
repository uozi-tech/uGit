import AppKit
import Foundation
import Testing
@testable import uGit

/// M7 / Q14：Sparkle 自动更新的包装逻辑。全程用桩 driver，不建 Sparkle 的 updater、不联网、
/// 不碰 Sparkle 写在用户偏好里的 `SUEnableAutomaticChecks`。
@Suite("自动更新")
struct SoftwareUpdaterTests {
    /// 记录调用的 `UpdaterDriver` 桩；`emit()` 模拟 Sparkle 的 KVO 回调。
    final class StubDriver: UpdaterDriver {
        var canCheckForUpdates = true
        var automaticallyChecksForUpdates = true
        var onStateChange: (() -> Void)?
        var shouldPostponeRelaunch: ((_ resume: @escaping @MainActor () -> Void) -> Bool)?
        var starts = 0
        var checks = 0

        func start() { starts += 1 }
        func checkForUpdates() { checks += 1 }
        func emit() { onStateChange?() }
    }

    private static let configured: [String: Any] = [
        "SUFeedURL": "https://uozi-apps.oss-cn-shenzhen.aliyuncs.com/uGit/appcast.xml",
        "SUPublicEDKey": "ZkS07iKmIlPCyTcEyY8jFluP/0HKIpy7vCpPZGeeIqI=",
    ]

    private static func makeUpdater(
        _ availability: UpdaterAvailability = .enabled,
        driver: StubDriver = StubDriver(),
        postpone: @escaping (_ resume: @escaping @MainActor () -> Void) -> Bool = { _ in false }
    ) -> SoftwareUpdater {
        SoftwareUpdater(availability: availability, makeDriver: { driver }, postponeRelaunch: postpone)
    }

    // MARK: - Debug / 测试宿主 / 配置门

    @Test("测试宿主优先于 Debug，Debug 优先于配置；Release 配齐 feed 与公钥才启用")
    func availabilityResolution() {
        let info = Self.configured
        #expect(UpdaterAvailability.resolve(info: info, isDebugBuild: true, isRunningTests: true) == .runningTests)
        #expect(UpdaterAvailability.resolve(info: info, isDebugBuild: true, isRunningTests: false) == .debugBuild)
        #expect(UpdaterAvailability.resolve(info: info, isDebugBuild: false, isRunningTests: false) == .enabled)
        #expect(UpdaterAvailability.resolve(info: [:], isDebugBuild: false, isRunningTests: false) == .notConfigured)
        #expect(UpdaterAvailability.resolve(info: nil, isDebugBuild: false, isRunningTests: false) == .notConfigured)
        var blankKey = info
        blankKey["SUPublicEDKey"] = "  "
        #expect(UpdaterAvailability.resolve(info: blankKey, isDebugBuild: false, isRunningTests: false) == .notConfigured)
        var noFeed = info
        noFeed["SUFeedURL"] = nil
        #expect(UpdaterAvailability.resolve(info: noFeed, isDebugBuild: false, isRunningTests: false) == .notConfigured)
    }

    @Test("本进程（Debug 测试宿主）判定为不启用；Info.plist 已配好生产 feed 与共享公钥")
    func currentProcessIsGated() {
        #expect(UpdaterAvailability.isDebugBuild)
        #expect(UpdaterAvailability.current == .runningTests)
        let info = Bundle.main.infoDictionary
        #expect(info?["SUFeedURL"] as? String == Self.configured["SUFeedURL"] as? String)
        #expect(info?["SUPublicEDKey"] as? String == Self.configured["SUPublicEDKey"] as? String)
        #expect(info?["SUScheduledCheckInterval"] as? Int == 14400)
        #expect(info?["SUEnableAutomaticChecks"] as? Bool == true)
        // 正式构建的 Info.plist 走同一份：去掉 Debug / 测试两道门就会启用。
        #expect(UpdaterAvailability.resolve(info: info, isDebugBuild: false, isRunningTests: false) == .enabled)
    }

    @Test("不启用时不建 driver：菜单与设置都禁用，检查与开关都不生效", arguments: [
        UpdaterAvailability.debugBuild, .runningTests, .notConfigured,
    ])
    func disabledNeverCreatesDriver(_ availability: UpdaterAvailability) {
        var made = 0
        let updater = SoftwareUpdater(
            availability: availability,
            makeDriver: { made += 1; return StubDriver() },
            postponeRelaunch: { _ in false }
        )
        #expect(made == 0)
        #expect(!updater.isActive)
        #expect(!updater.canCheckForUpdates)
        #expect(!updater.isCheckMenuEnabled)
        updater.checkForUpdates()
        updater.setAutomaticallyChecksForUpdates(true)
        #expect(!updater.automaticallyChecksForUpdates)
        #expect(availability.disabledReason != nil)
    }

    // MARK: - 菜单项可用性

    @Test("启用时启动 driver 并镜像初始状态")
    func enabledStartsDriver() {
        let driver = StubDriver()
        driver.automaticallyChecksForUpdates = false
        let updater = Self.makeUpdater(driver: driver)
        #expect(driver.starts == 1)
        #expect(updater.isActive)
        #expect(updater.canCheckForUpdates)
        #expect(!updater.automaticallyChecksForUpdates)
        #expect(UpdaterAvailability.enabled.disabledReason == nil)
    }

    @Test("「检查更新…」跟着 Sparkle 的 canCheckForUpdates 变灰 / 恢复")
    func menuFollowsCanCheck() {
        let driver = StubDriver()
        let updater = Self.makeUpdater(driver: driver)
        #expect(updater.isCheckMenuEnabled)

        driver.canCheckForUpdates = false   // Sparkle 开始检查 / 下载
        driver.emit()
        #expect(!updater.isCheckMenuEnabled)
        updater.checkForUpdates()
        #expect(driver.checks == 0, "Sparkle 忙时不重复发起检查")

        driver.canCheckForUpdates = true
        driver.emit()
        #expect(updater.isCheckMenuEnabled)
        updater.checkForUpdates()
        #expect(driver.checks == 1)
    }

    @Test("自动检查开关写进 Sparkle，Sparkle 那边改了也同步回来")
    func automaticChecksRoundTrip() {
        let driver = StubDriver()
        let updater = Self.makeUpdater(driver: driver)
        #expect(updater.automaticallyChecksForUpdates)

        updater.setAutomaticallyChecksForUpdates(false)
        #expect(!driver.automaticallyChecksForUpdates)
        #expect(!updater.automaticallyChecksForUpdates)

        // 用户在 Sparkle 的更新弹窗里勾了「自动检查」。
        driver.automaticallyChecksForUpdates = true
        driver.emit()
        #expect(updater.automaticallyChecksForUpdates)
    }

    // MARK: - 退出重启与 QuitGuard

    @Test("Sparkle 退出重启前的询问交给注入的闸门")
    func relaunchHookIsForwarded() throws {
        let driver = StubDriver()
        var asked = 0
        _ = Self.makeUpdater(driver: driver, postpone: { _ in asked += 1; return true })
        let hook = try #require(driver.shouldPostponeRelaunch)
        #expect(hook {})
        #expect(asked == 1)
    }

    @Test("后台写操作在跑：更新重启推迟到它结束；空闲时不推迟")
    func relaunchWaitsForQuitGuard() async throws {
        let quitGuard = QuitGuard()
        quitGuard.idlePollInterval = .milliseconds(20)
        quitGuard.reply = { _ in Issue.record("推迟更新重启不该答复 AppKit") }
        quitGuard.activate = {}
        let driver = StubDriver()
        _ = Self.makeUpdater(driver: driver, postpone: { [weak quitGuard] resume in
            quitGuard?.postponeWhileBusy(resume) ?? false
        })
        let hook = try #require(driver.shouldPostponeRelaunch)

        var resumed = 0
        #expect(hook { resumed += 1 } == false, "空闲时 Sparkle 直接继续")

        let operation = quitGuard.beginBackground("正在提交…")
        #expect(hook { resumed += 1 } == true)
        try await Task.sleep(for: .milliseconds(150))
        #expect(resumed == 0)

        quitGuard.endBackground(operation)
        #expect(await UIProbe.waitUntil(timeout: .seconds(5)) { resumed == 1 })
        #expect(quitGuard.shouldTerminate() == .terminateNow, "放行后 Sparkle 的退出事件直接退出")
    }
}
