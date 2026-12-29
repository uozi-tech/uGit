import Foundation
import SwiftData
@testable import uGit

/// 可以让写盘失败的仓库库持久化：`failing` 为假时照常写进上下文，为真时抛 `Failure`；记下每条失败日志。
final class FailingLibraryPersistence: RepositoryLibraryPersistence {
    struct Failure: LocalizedError {
        var errorDescription: String? { "磁盘已满（测试）" }
    }

    var failing = false
    private(set) var loggedFailures: [String] = []

    func save(_ context: ModelContext) throws {
        if failing { throw Failure() }
        try context.save()
    }

    func logSaveFailure(_ message: String) {
        loggedFailures.append(message)
    }
}
