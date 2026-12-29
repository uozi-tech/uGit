import Foundation

/// 用户给某个仓库选的清理基准（docs/branch-cleanup.md §2）：清理窗口里改了基准就记在这里，窗口重扫、命令行
/// `cleanup-scan` / `cleanup-apply`（没带 `--base` 时）和执行前的复核都用它，不会出现扫描用 A、复核用默认的情况。
///
/// 存在 `DefaultsKey.cleanupBases`（字典：`RepositoryAccess.normalized(仓库路径)` → 基准，如 `origin/dev`）。
/// 测试宿主里 `shared` 用私有 suite；测试自己建实例时传 `UserDefaults(suiteName:)`。
nonisolated final class CleanupBaseChoices: @unchecked Sendable {
    // UserDefaults 本身线程安全；这里不另存状态，所以可以跨线程用。
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// App 与命令行共用的一份。
    static let shared = CleanupBaseChoices(
        defaults: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            ? UserDefaults(suiteName: "uGitTests.cleanupBases.\(UUID().uuidString)") ?? .standard
            : .standard
    )

    /// 全部选择（键已经规范化），交给 `CleanupScanService.Options.baseOverrides`。
    var all: [String: String] {
        (defaults.dictionary(forKey: DefaultsKey.cleanupBases) as? [String: String]) ?? [:]
    }

    func base(for repositoryPath: String) -> String? {
        all[RepositoryAccess.normalized(repositoryPath)]
    }

    /// 记下（`nil` 或空串 = 清掉，回到自动）。
    func set(_ base: String?, for repositoryPath: String) {
        var values = all
        let key = RepositoryAccess.normalized(repositoryPath)
        if let base = base?.trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty {
            values[key] = base
        } else {
            values[key] = nil
        }
        if values.isEmpty {
            defaults.removeObject(forKey: DefaultsKey.cleanupBases)
        } else {
            defaults.set(values, forKey: DefaultsKey.cleanupBases)
        }
    }
}
