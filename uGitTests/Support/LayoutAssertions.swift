import AppKit
import UDesignKit

/// AppKit 界面的自适应检查：没有东西伸出 `root`，按钮没被旁边的文字挤窄。返回问题描述，空表示没问题。
enum LayoutAssertions {
    static func problems(in root: NSView) -> [String] {
        var problems: [String] = []
        func walk(_ view: NSView) {
            for child in view.subviews where !child.isHidden {
                // 滚动区和输入框里的文字本来就可以比外框大，由裁剪管。
                if child is NSClipView { continue }
                let frame = child.convert(child.bounds, to: root)
                if frame.maxX > root.bounds.maxX + 1 || frame.minX < -1 || frame.maxY > root.bounds.maxY + 1 || frame.minY < -1 {
                    problems.append("\(type(of: child)) 超出边界：\(frame)，外框 \(root.bounds.size)")
                }
                if let button = child as? UDButtonView, button.title.count <= 10,
                   button.frame.width < button.intrinsicContentSize.width - 1 {
                    problems.append("按钮「\(button.title)」被挤窄：\(button.frame.width) < \(button.intrinsicContentSize.width)")
                }
                if !(child is NSControl) { walk(child) }
            }
        }
        walk(root)
        return problems
    }
}
