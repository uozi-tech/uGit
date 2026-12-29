import Testing

/// 进程内驱动的界面测试（把视图挂进测试窗口，经 AX / 按键 / 鼠标事件操作）。
///
/// 全部串行：它们共用 key window、字段编辑器和主 runloop，并行时按键会落进别的用例的窗口。
/// 各子套件在各自文件里以 `extension UITests` 的嵌套套件挂进来，`.serialized` 对嵌套套件同样生效。
/// 公共件见 `Support/UIProbe.swift`（驱动方式与限制）和 `Support/UIFixture.swift`（数据隔离）。
@Suite("界面行为", .serialized)
enum UITests {}
