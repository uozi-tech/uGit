import SwiftUI
import UDesignKit

/// 自绘输入区（回复框、提交框、小输入框）的底和闲置边：日间白底 + 细边，暗夜白 6% 填充、无边；聚焦是强调色描边 + 3pt 柔环。
/// 和 UDesignKit 1.22.9 的 `UD.inputFill` / `UD.inputBorder` 同值；升到那一版后改用 token、删掉这里。
enum InputSurface {
    static let fill = UD.dyn(.white(0.06), .hex(0xFFFFFF))
    static let border = UD.dyn(.white(0), .black(0.12))
}
