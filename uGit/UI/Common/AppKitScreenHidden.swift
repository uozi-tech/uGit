import AppKit
import SwiftUI

extension EnvironmentValues {
    /// 这块内容所在的功能页当前是不是被藏起来了（U6 页面保活的后台页）。
    ///
    /// 切页只改 `.opacity(0)` + `.allowsHitTesting(false)`，SwiftUI 那边看不见、点不到，但 **AppKit 不知道**：
    /// 后台页里的 NSTableView / 自绘 diff 视图照样在窗口上登记光标矩形和跟踪区（I 形光标漏到上层、悬停
    /// 高亮在看不见的表里跳）。承载原生视图的 representable 读这个值，把自己的根视图设成 hidden——隐藏
    /// 视图的光标矩形和跟踪区由 AppKit 自己作废。照搬 uTable `4673741`。
    @Entry var appKitScreenHidden: Bool = false
}

extension NSView {
    /// 等着在这一轮更新之后藏起来的视图（它们里面有焦点）。
    private static let pendingHide = NSHashTable<NSView>.weakObjects()

    /// representable 的 `updateNSView` 里调用；只在值真的变了时才写，避免让窗口无谓地重算光标矩形。
    ///
    /// 焦点在里面时推到更新之后再藏：藏起第一响应者，AppKit 会当场让它交出焦点，SwiftUI 的焦点同步跟着回来读
    /// 正在更新的视图图，一次切页就是二十来条「Cycle detected through attribute」。
    func applyScreenHidden(_ hidden: Bool) {
        guard hidden, !isHidden, let focused = window?.firstResponder as? NSView, focused.isDescendant(of: self) else {
            Self.pendingHide.remove(self)
            if isHidden != hidden { isHidden = hidden }
            return
        }
        guard !Self.pendingHide.contains(self) else { return }
        Self.pendingHide.add(self)
        DispatchQueue.main.async { [weak self] in
            // 这期间又切回来的不藏。
            guard let self, Self.pendingHide.contains(self) else { return }
            Self.pendingHide.remove(self)
            isHidden = true
        }
    }
}
