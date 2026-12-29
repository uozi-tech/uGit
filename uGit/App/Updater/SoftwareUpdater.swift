import Foundation
import Observation

/// 自动更新开不开（计划 D8 / Q14）。只有正式构建、不在测试宿主里、Info.plist 配齐 feed 与公钥时才启动 Sparkle。
///
/// Debug 构建和 Release 共用 bundle id 与 Info.plist 里的生产 feed：要是放开，开发版会被检查、甚至被「升级」成线上
/// 正式版，所以 Debug 一律不建 Sparkle 的 updater（菜单项与设置开关显示但禁用）。
enum UpdaterAvailability: Equatable {
    case enabled
    /// App 作为单元测试宿主：不碰网络、不碰 Sparkle 写在用户偏好里的状态。
    case runningTests
    /// Debug 构建（`make build` / Xcode 运行）。
    case debugBuild
    /// Info.plist 缺 `SUFeedURL` 或 `SUPublicEDKey`：Sparkle 启动会弹配置错误，不如不启动。
    case notConfigured

    static func resolve(info: [String: Any]?, isDebugBuild: Bool, isRunningTests: Bool) -> UpdaterAvailability {
        if isRunningTests { return .runningTests }
        if isDebugBuild { return .debugBuild }
        func nonEmpty(_ key: String) -> Bool {
            guard let value = info?[key] as? String else { return false }
            return !value.trimmingCharacters(in: .whitespaces).isEmpty
        }
        guard nonEmpty("SUFeedURL"), nonEmpty("SUPublicEDKey") else { return .notConfigured }
        return .enabled
    }

    /// 本进程的判定。
    static var current: UpdaterAvailability {
        resolve(info: Bundle.main.infoDictionary, isDebugBuild: isDebugBuild, isRunningTests: AppServices.isRunningTests)
    }

    static var isDebugBuild: Bool {
#if DEBUG
        true
#else
        false
#endif
    }

    /// 设置页里说明为什么开关是灰的；能用时为 nil。
    var disabledReason: String? {
        switch self {
        case .enabled: nil
        case .runningTests, .debugBuild: String(localized: "调试构建不检查更新，仅正式版自动更新。")
        case .notConfigured: String(localized: "此构建未配置更新源，无法检查更新。")
        }
    }
}

/// `SoftwareUpdater` 依赖的那几项 Sparkle 能力。真实实现是 `SparkleUpdaterDriver`（全 App 唯一 import Sparkle
/// 的文件）；测试换成桩，不联网、不弹 Sparkle 的窗口。
protocol UpdaterDriver: AnyObject {
    /// 能不能现在手动检查（Sparkle 正在检查 / 下载 / 等安装时为 false）。
    var canCheckForUpdates: Bool { get }
    /// 定时自动检查（Sparkle 自己存在偏好 `SUEnableAutomaticChecks` 下）。
    var automaticallyChecksForUpdates: Bool { get set }
    /// 上面两项变化时回调（Sparkle 的 KVO，主线程）。
    var onStateChange: (() -> Void)? { get set }
    /// Sparkle 要退出 App 装更新前问一次：返回 true 表示推迟，准备好后调用传入的 `resume` 继续。
    var shouldPostponeRelaunch: ((_ resume: @escaping @MainActor () -> Void) -> Bool)? { get set }
    func start()
    func checkForUpdates()
}

/// App 级的自动更新入口：「uGit ▸ 检查更新…」与设置 ▸ 通用 ▸ 更新都读它。
///
/// 只镜像 Sparkle 的状态，不另存偏好：自动检查开关就是 Sparkle 的 `automaticallyChecksForUpdates`。
/// 装更新要退出重启时，先经 `postponeRelaunch`（`QuitGuard.postponeWhileBusy`）等进行中的 git 写操作收尾。
@Observable
final class SoftwareUpdater {
    let availability: UpdaterAvailability
    @ObservationIgnored private let driver: (any UpdaterDriver)?

    private(set) var canCheckForUpdates = false
    private(set) var automaticallyChecksForUpdates = false

    /// - Parameters:
    ///   - makeDriver: 只在 `availability == .enabled` 时调用（Debug / 测试宿主里根本不建 Sparkle 的 updater）。
    ///   - postponeRelaunch: Sparkle 退出重启前的闸门，返回 true 表示推迟。
    init(
        availability: UpdaterAvailability,
        makeDriver: () -> any UpdaterDriver,
        postponeRelaunch: @escaping (_ resume: @escaping @MainActor () -> Void) -> Bool
    ) {
        self.availability = availability
        guard availability == .enabled else {
            driver = nil
            return
        }
        let driver = makeDriver()
        self.driver = driver
        driver.shouldPostponeRelaunch = postponeRelaunch
        driver.onStateChange = { [weak self] in self?.syncFromDriver() }
        driver.start()
        syncFromDriver()
    }

    /// 设置页的开关能不能拨。
    var isActive: Bool { driver != nil }

    /// 「检查更新…」菜单项可点：updater 在跑，且 Sparkle 当前允许手动检查。
    var isCheckMenuEnabled: Bool { isActive && canCheckForUpdates }

    func checkForUpdates() {
        guard isCheckMenuEnabled else { return }
        driver?.checkForUpdates()
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        guard let driver else { return }
        driver.automaticallyChecksForUpdates = enabled
        syncFromDriver()
    }

    private func syncFromDriver() {
        guard let driver else { return }
        if canCheckForUpdates != driver.canCheckForUpdates { canCheckForUpdates = driver.canCheckForUpdates }
        if automaticallyChecksForUpdates != driver.automaticallyChecksForUpdates {
            automaticallyChecksForUpdates = driver.automaticallyChecksForUpdates
        }
    }
}
