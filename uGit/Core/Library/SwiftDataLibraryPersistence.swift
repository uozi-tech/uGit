import OSLog
import SwiftData

/// App 用的仓库库写盘：直接 `ModelContext.save()`，失败写进 `library` 类别的系统日志。
struct SwiftDataLibraryPersistence: RepositoryLibraryPersistence {
    private static let log = Logger(subsystem: "com.uozi.uGit", category: "library")

    func save(_ context: ModelContext) throws {
        try context.save()
    }

    func logSaveFailure(_ message: String) {
        Self.log.error("library save failed: \(message, privacy: .public)")
    }
}
