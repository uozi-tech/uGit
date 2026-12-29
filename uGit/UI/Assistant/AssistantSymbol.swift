/// 助手 / AI 入口的图标：消息气泡，与 uTerm 的 Agent 开关（`bubble.left` / `.fill`）一致。全应用的助手入口
///（标题栏开关、面板标题与空状态、菜单项、设置 › AI 页签）都用它；「生成提交说明」这类 AI 生成动作仍是 `sparkles`。
nonisolated enum AssistantSymbol {
    /// 常规（未展开 / 列表里的入口）。
    static let outline = "bubble.left"
    /// 选中态（标题栏开关在助手面板开着时）。
    static let filled = "bubble.left.fill"
}
