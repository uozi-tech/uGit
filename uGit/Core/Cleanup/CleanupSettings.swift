import Foundation
import Observation

/// 清理的偏好（docs/branch-cleanup.md §5）。和命令行门禁开关存在同一个 defaults 里（测试宿主是私有 suite）。
@Observable
final class CleanupSettings {
    @ObservationIgnored private let defaults: UserDefaults

    /// 「允许命令行直接清理『可清理』项」：打开后 `cleanup-apply` 里全是 safe 项时不弹审阅面板；
    /// 有任何「需确认」项照旧弹。默认关。
    var autoApplySafe: Bool {
        didSet {
            guard autoApplySafe != oldValue else { return }
            defaults.set(autoApplySafe, forKey: DefaultsKey.cleanupAutoApplySafe)
        }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        autoApplySafe = defaults.bool(forKey: DefaultsKey.cleanupAutoApplySafe)
    }
}
