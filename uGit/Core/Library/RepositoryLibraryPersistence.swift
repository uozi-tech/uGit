import SwiftData

/// 仓库库的写盘接口。App 里是 `SwiftDataLibraryPersistence`（上下文自己的 `save()`，失败记系统日志）；
/// 测试注入会失败的实现，验证 `RepositoryLibrary` 失败时撤回改动、记日志、留下原因给窗口提示。
protocol RepositoryLibraryPersistence {
    /// 把上下文里的改动写盘；失败就抛出，`RepositoryLibrary` 负责撤回。
    func save(_ context: ModelContext) throws
    /// 写盘失败时记一条日志（`message` 是错误的本地化描述）。
    func logSaveFailure(_ message: String)
}
