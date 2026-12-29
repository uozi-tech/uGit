import AppKit
import Foundation
import UControlKit

/// 全 App 打开着的窗口（`WindowModel`，弱引用）。命令行的 `reveal` / `review` 要把某个仓库摆到用户眼前：
/// 有打开该仓库的窗口就用它，否则用最前面的窗口打开；一扇窗口都没有（后台启动）就先露出界面，
/// 等新窗口建好（`register`）再执行。
@MainActor
final class WindowRegistry {
    private final class Box {
        weak var model: WindowModel?
        init(_ model: WindowModel) { self.model = model }
    }

    private var boxes: [Box] = []
    private var pending: [(WindowModel) -> Void] = []
    /// 露出界面（回到 Dock、激活、放回 / 新开窗口）。测试换成空操作。
    var showGUI: () -> Void = { BackgroundWindowController.shared.showGUI() }

    var windows: [WindowModel] {
        boxes.compactMap(\.model)
    }

    func register(_ model: WindowModel) {
        boxes.removeAll { $0.model == nil || $0.model === model }
        boxes.append(Box(model))
        let actions = pending
        pending.removeAll()
        for action in actions { action(model) }
    }

    func unregister(_ model: WindowModel) {
        boxes.removeAll { $0.model == nil || $0.model === model }
    }

    /// 当前打开着的仓库路径。
    var openRepositoryPaths: [String] {
        windows.compactMap { $0.repository?.root.path }
    }

    /// 在某个窗口里执行 `action`：优先已打开 `path` 的窗口，其次最后注册（通常是最前）的窗口。
    func present(preferring path: String?, _ action: @escaping (WindowModel) -> Void) {
        showGUI()
        let key = path.map(RepositoryAccess.normalized)
        let target = windows.first { window in
            guard let key, let root = window.repository?.root.path else { return false }
            return RepositoryAccess.normalized(root) == key
        } ?? windows.last
        if let target {
            action(target)
        } else {
            pending.append(action)
        }
    }
}
