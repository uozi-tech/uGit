import Combine
import Foundation
import OSLog
import Sparkle

/// `UpdaterDriver` 的 Sparkle 2 实现：持有 `SPUStandardUpdaterController`（标准的更新弹窗、下载进度、
/// 「安装并重新启动」），自己当 `SPUUpdaterDelegate` 把退出重启前的闸门交给 `SoftwareUpdater`。
///
/// 全 App 只有这个文件 `import Sparkle`（`SourceGuardTests` 守着），其余代码只认 `UpdaterDriver`。
/// 只在 `UpdaterAvailability.enabled`（正式构建）时创建；Debug / 测试宿主里不存在。
final class SparkleUpdaterDriver: NSObject, UpdaterDriver, SPUUpdaterDelegate {
    private static let log = Logger(subsystem: "com.uozi.uGit", category: "update")

    var onStateChange: (() -> Void)?
    var shouldPostponeRelaunch: ((_ resume: @escaping @MainActor () -> Void) -> Bool)?

    // startingUpdater: false：先接好 KVO 与回调，`start()` 时再启动，第一次定时检查的回调不会丢。
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false,
        updaterDelegate: self,
        userDriverDelegate: nil
    )
    private var cancellables: Set<AnyCancellable> = []

    var canCheckForUpdates: Bool { controller.updater.canCheckForUpdates }

    var automaticallyChecksForUpdates: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { controller.updater.automaticallyChecksForUpdates = newValue }
    }

    func start() {
        let updater = controller.updater
        // 两项都是 KVO 兼容属性；Sparkle 在主线程改它们，回调里再切回主 actor（同 uTable 的 SoftwareUpdater）。
        updater.publisher(for: \.canCheckForUpdates)
            .sink { [weak self] _ in Task { @MainActor in self?.onStateChange?() } }
            .store(in: &cancellables)
        updater.publisher(for: \.automaticallyChecksForUpdates)
            .sink { [weak self] _ in Task { @MainActor in self?.onStateChange?() } }
            .store(in: &cancellables)
        controller.startUpdater()
        Self.log.info("updater started, automatic checks: \(updater.automaticallyChecksForUpdates, privacy: .public)")
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }

    // MARK: - SPUUpdaterDelegate

    func updater(
        _ updater: SPUUpdater,
        shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        // Sparkle 在主线程调这个委托，也要求在主线程调回 installHandler；QuitGuard 推迟后从主 actor 调它。
        // ObjC block 导进来不是 Sendable，这里显式担保后包成主 actor 闭包。
        nonisolated(unsafe) let handler = installHandler
        let postponed = shouldPostponeRelaunch?({ handler() }) ?? false
        if postponed {
            Self.log.notice("relaunch for \(item.displayVersionString, privacy: .public) postponed until git writes finish")
        }
        return postponed
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        Self.log.notice("relaunching to install update")
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        Self.log.error("update aborted: \(error.localizedDescription, privacy: .public)")
    }
}

extension SoftwareUpdater {
    /// App 用的那一份：正式构建接 Sparkle，退出重启前先等 `QuitGuard` 认定的进行中写操作收尾。
    static func live(quitGuard: QuitGuard) -> SoftwareUpdater {
        SoftwareUpdater(
            availability: .current,
            makeDriver: { SparkleUpdaterDriver() },
            postponeRelaunch: { [weak quitGuard] resume in
                quitGuard?.postponeWhileBusy(resume) ?? false
            }
        )
    }
}
